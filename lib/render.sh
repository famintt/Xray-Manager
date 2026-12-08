#!/usr/bin/env bash
set -eEuo pipefail
umask 077

rollback_new_node() {
  local tag="$1" cert_file="${2:-}" key_file="${3:-}"
  delete_node_records "$tag" || true
  remove_node_certificates "$tag" "$cert_file" "$key_file"
  render_config || true
  start_service || true
}

save_node_bundle() {
  local tag="$1" node_json="$2" secret_json="$3"
  json_set_record "${NODES_FILE}" "$tag" "$node_json"
  json_set_record "${SECRETS_FILE}" "$tag" "$secret_json"
  invalidate_port_caches
}

# Xray 不提供 sing-box 的 Clash API；保留空实现，确保 status 兼容。
clash_api_enabled() { return 1; }
clash_api_conn_summary() { return 1; }
clash_api_dump_connections() { return 0; }

xray_validate_config() {
  local file="$1"
  [ -x "${XRAY_BIN:-}" ] || return 0
  "${XRAY_BIN}" run -test -c "${file}" >/dev/null 2>&1
}

# XHTTP 默认与 v1.0.0 保持一致：mode=auto、不写 sc*。
# XM_XHTTP_MODE / XM_XHTTP_SC_* 仍作为显式的 fast 覆盖；默认不启用。
xhttp_mode_value() {
  local scope="${1:-direct}" mode="${XM_XHTTP_MODE:-}"
  if [ -z "${mode}" ]; then
    mode="auto"
  fi
  case "${mode}" in
    auto|packet-up|stream-up|stream-one) printf '%s' "${mode}" ;;
    *) printf '%s' "auto" ;;
  esac
}

xhttp_positive_env() {
  local key="$1" default="$2" min="$3" max="$4" value
  value="${!key:-}"
  if ! [[ "${value}" =~ ^[0-9]+$ ]]; then
    printf '%s' "${default}"
    return 0
  fi
  # Remove zero padding before integer comparisons and cap oversized values
  # before Bash's fixed-width arithmetic/test parser sees them.
  value="${value#"${value%%[!0]*}"}"
  value="${value:-0}"
  if [ "${#value}" -gt "${#max}" ]; then
    printf '%s' "${max}"
    return 0
  fi
  if [ "${value}" -gt "${max}" ]; then
    printf '%s' "${max}"
    return 0
  fi
  if [ "${value}" -lt "${min}" ]; then
    printf '%s' "${min}"
  else
    printf '%s' "${value}"
  fi
}

xhttp_extra_json() {
  local min max buffered
  local -a parts=()
  if [ -n "${XM_XHTTP_SC_MIN_POSTS_INTERVAL_MS:-}" ]; then
    min="$(xhttp_positive_env XM_XHTTP_SC_MIN_POSTS_INTERVAL_MS 30 0 1000)"
    parts+=("\"scMinPostsIntervalMs\":${min}")
  fi
  if [ -n "${XM_XHTTP_SC_MAX_EACH_POST_BYTES:-}" ]; then
    max="$(xhttp_positive_env XM_XHTTP_SC_MAX_EACH_POST_BYTES 1048576 1024 1048576)"
    parts+=("\"scMaxEachPostBytes\":${max}")
  fi
  if [ -n "${XM_XHTTP_SC_MAX_BUFFERED_POSTS:-}" ]; then
    buffered="$(xhttp_positive_env XM_XHTTP_SC_MAX_BUFFERED_POSTS 30 1 1024)"
    parts+=("\"scMaxBufferedPosts\":${buffered}")
  fi
  if [ "${#parts[@]}" -eq 0 ]; then
    printf '%s' '{}'
    return 0
  fi
  local IFS=','
  printf '{%s}\n' "${parts[*]}"
}

xhttp_settings_json() {
  local path="$1" host="$2" scope="${3:-direct}"
  xhttp_extra_json | jq -c --arg p "${path}" --arg h "${host}" --arg mode "$(xhttp_mode_value "${scope}")" \
    '{path:$p,host:$h,mode:$mode} + .'
}

# 与 sbm 的 tcp_fast_open/tcp_keep_alive 对齐；BBR 仅在内核实际可用时写入，
# 避免精简 NAT 内核因不存在的拥塞算法导致 Xray 拒绝启动。
_xray_sockopt_json() {
  if [ -n "${_XRAY_SOCKOPT_CACHE:-}" ]; then
    printf '%s' "${_XRAY_SOCKOPT_CACHE}"
    return 0
  fi
  local available
  available="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
  if printf '%s' "${available}" | grep -qw bbr; then
    _XRAY_SOCKOPT_CACHE='{"tcpFastOpen":true,"tcpKeepAliveIdle":30,"tcpKeepAliveInterval":15,"tcpCongestion":"bbr"}'
  else
    _XRAY_SOCKOPT_CACHE='{"tcpFastOpen":true,"tcpKeepAliveIdle":30,"tcpKeepAliveInterval":15}'
  fi
  printf '%s' "${_XRAY_SOCKOPT_CACHE}"
}

# ---------------------------------------------------------------------------
# 拓扑校验：渲染前用纯 shell 检查节点集合，不依赖 Xray 二进制，
# 把“端口冲突 / 协议非法 / 端口越界 / 单例协议重复 / Argo 模式非法”
# 这类结构性错误挡在写配置之前，避免生成一份 Xray 能加载但语义错误的配置。
# 测试可注入 XRAY_TOPOLOGY_ROWS（每行：tag<TAB>protocol<TAB>port<TAB>argo_mode）。
# ---------------------------------------------------------------------------
xray_topology_rows() {
  if [ -n "${XRAY_TOPOLOGY_ROWS:-}" ]; then
    printf '%s\n' "${XRAY_TOPOLOGY_ROWS}"
    return 0
  fi
  # This validation needs only protocol, port and Argo mode. Read all three
  # from nodes.json in one jq process instead of reopening both JSON files for
  # every node before render_config starts its per-node config generation.
  node_meta_bulk
}

xray_protocol_supported() {
  case "$1" in
    vless-*) return 0 ;;
    tuic-v5|hy2) return 0 ;;
    *) return 1 ;;
  esac
}

xray_validate_topology() {
  local rows tag protocol port argo_mode failed=0
  local -A seen_port=()
  local tuic_count=0 hy2_count=0 total=0
  rows="$(xray_topology_rows)" || { print_err "读取节点拓扑失败。"; return 1; }
  while IFS=$'\t' read -r tag protocol port argo_mode; do
    [ -n "${tag}" ] || continue
    total=$((total + 1))
    if ! xray_protocol_supported "${protocol}"; then
      print_err "拓扑校验：节点 ${tag} 的协议 ${protocol:-<空>} 不在支持列表（vless-*/tuic-v5/hy2）。"
      failed=1
      continue
    fi
    case "${port}" in
      ''|*[!0-9]*) print_err "拓扑校验：节点 ${tag} 的端口 ${port:-<空>} 不是数字。"; failed=1; continue ;;
    esac
    if [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
      print_err "拓扑校验：节点 ${tag} 的端口 ${port} 超出 1-65535。"
      failed=1
      continue
    fi
    if [ -n "${seen_port[${port}]:-}" ]; then
      print_err "拓扑校验：端口 ${port} 被 ${seen_port[${port}]} 与 ${tag} 同时占用。"
      failed=1
    else
      seen_port[${port}]="${tag}"
    fi
    case "${argo_mode}" in
      ''|temp|fixed|token) ;;
      *) print_err "拓扑校验：节点 ${tag} 的 Argo 模式 ${argo_mode} 非法（temp/fixed/token）。"; failed=1 ;;
    esac
    case "${protocol}" in
      tuic-v5) tuic_count=$((tuic_count + 1)) ;;
      hy2) hy2_count=$((hy2_count + 1)) ;;
    esac
  done <<<"${rows}"
  if [ "${tuic_count}" -gt 1 ]; then
    print_err "拓扑校验：TUIC sidecar 只能有一个，当前 ${tuic_count} 个。"
    failed=1
  fi
  if [ "${hy2_count}" -gt 1 ]; then
    print_err "拓扑校验：Hysteria2 sidecar 只能有一个，当前 ${hy2_count} 个。"
    failed=1
  fi
  if [ "${failed}" != 0 ]; then
    print_err "节点拓扑校验未通过，已拒绝生成配置（共 ${total} 个节点）。"
    return 1
  fi
  return 0
}

render_config() {
  local inbounds_json tmp tags level outbound_sockopt
  if ! retire_legacy_otter_nodes; then
    print_err "旧 Otter 退役未完成，拒绝生成配置。"
    return 1
  fi
  if ! xray_validate_topology; then
    return 1
  fi
  if ! tags="$(iter_node_tags)"; then
    print_err "读取节点列表失败。"
    return 1
  fi
  if ! inbounds_json="$(
    while IFS= read -r tag; do
      [ -n "${tag}" ] || continue
      render_inbound_for_tag "${tag}" || exit 1
    done <<<"$tags"
  )"; then
    print_err "生成 Xray 入站配置失败。"
    return 1
  fi
  if [ -n "${inbounds_json}" ]; then
    inbounds_json="$(printf '%s\n' "${inbounds_json}" | jq -s '.')" || return 1
  else
    inbounds_json='[]'
  fi
  level="$(manager_env_or_setting "log_level" "warning")"
  case "${level}" in
    debug|info|warning|error|none) ;;
    *) level="warning" ;;
  esac
  tmp="$(mktemp "${BASE_DIR}/.config.XXXXXX")"
  local cfg_tmp="${tmp}.json"
  outbound_sockopt="$(_xray_sockopt_json)"
  if ! jq -n --argjson inbounds "${inbounds_json}" --arg level "${level}" --argjson outbound_sockopt "${outbound_sockopt}" '{
    log: { loglevel: $level },
    inbounds: $inbounds,
    outbounds: [{ protocol: "freedom", tag: "direct", streamSettings: { sockopt: $outbound_sockopt } }]
  }' >"${cfg_tmp}"; then
    rm -f "${tmp}" "${cfg_tmp}"; print_err "写入 Xray 配置失败。"; return 1
  fi
  if ! xray_validate_config "${cfg_tmp}"; then
    if [ "${XM_DEBUG_RENDER:-0}" = "1" ]; then
      # XR-15：/tmp 是全局可读可写目录，失败的配置里含私钥与 UUID，
      # 且固定文件名会被其它用户预先占位（符号链接攻击）。改到 0700 日志目录。
      cp -f "${cfg_tmp}" "${LOG_DIR}/failed-config.json" 2>/dev/null || true
      chmod 600 "${LOG_DIR}/failed-config.json" 2>/dev/null || true
      "${XRAY_BIN}" run -test -c "${cfg_tmp}" 2>"${LOG_DIR}/validate.err" || true
      chmod 600 "${LOG_DIR}/validate.err" 2>/dev/null || true
    fi
    rm -f "${tmp}" "${cfg_tmp}"
    print_err "Xray 配置校验失败，已拒绝覆盖现有配置。"
    return 1
  fi
  chmod 600 "${cfg_tmp}"
  render_aux_configs || { rm -f "${tmp}" "${cfg_tmp}"; print_err "生成 TUIC/Hysteria2 配置失败。"; return 1; }
  mv "${cfg_tmp}" "${CONFIG_FILE}"
  rm -f "${tmp}"
}

node_meta() {
  local tag="$1"
  jq -n -r --arg tag "$tag" \
    --rawfile nodes "${NODES_FILE}" \
    --rawfile secrets "${SECRETS_FILE}" '
    ($nodes | fromjson | .[$tag] // {}) as $n |
    ($secrets | fromjson | .[$tag] // {}) as $s |
    [
      ($n.protocol // ""), ($n.name // ""), (($n.port // "") | tostring),
      ($s.uuid // ""), ($s.password // ""), ($s.private_key // ""),
      ($n.public_key // ""), ($n.short_id // ""), ($n.reality_server // ""),
      ($n.tls_server // ""), ($n.preferred_domain // ""), ($n.host_domain // ""),
      ($n.ws_path // ""), ($n.ws_mode // ""), (($n.cdn_port // "") | tostring),
      ($n.cdn_sni // ""), ($n.certificate_mode // ""), ($n.certificate_path // ""),
      ($n.key_path // ""), ($n.endpoint_domain // ""), ($n.argo_mode // ""),
      ($s.argo_token // ""), (($n.up_mbps // "") | tostring),
      (($n.down_mbps // "") | tostring), ($n.username // "")
    ] | .[]
  '
}

node_meta_array() {
  local tag="$1" i=0 _f
  NODE_META=()
  while IFS= read -r _f; do
    NODE_META[i++]="${_f%$'\r'}"
    [ "$i" -ge 25 ] && break
  done < <(node_meta "$tag")
  while [ "$i" -lt 25 ]; do NODE_META[i++]=""; done
}

_vless_inbound() {
  local tag="$1" name="$2" port="$3" uuid="$4" network="$5" security="$6"
  local sni="$7" path="$8" private_key="$9" short_id="${10}" cert_file="${11}" key_file="${12}" flow="${13}" xhttp_scope="${14:-direct}"
  # XR-09：Argo 入站只有 cloudflared 回源会连，默认只绑本机回环；
  # 直连/Reality/CDN 走公网口。listen_addr 由调用方按传输决定。
  local listen_addr="${15:-0.0.0.0}"
  local short_ids_json='[]' alpn_json='["h2","http/1.1"]' stream='{}' client='{}'
  [ -n "${flow}" ] && client="$(jq -n --arg u "$uuid" --arg n "$name" --arg f "$flow" '{id:$u,name:$n,flow:$f}')" || client="$(jq -n --arg u "$uuid" --arg n "$name" '{id:$u,name:$n}')"
  [ -n "${short_id}" ] && short_ids_json="$(printf '%s' "$short_id" | jq -R 'split(",")|map(select(.!=""))')"
  case "${network}" in
    ws) stream="$(jq -n --arg p "$path" '{network:"ws",wsSettings:{path:$p}}')" ;;
    xhttp) stream="$(jq -n --argjson xs "$(xhttp_settings_json "$path" "$sni" "$xhttp_scope")" '{network:"xhttp",xhttpSettings:$xs}')" ;;
    grpc) stream="$(jq -n --arg p "${path#/}" '{network:"grpc",grpcSettings:{serviceName:$p}}')" ;;
    tcp|raw) stream='{"network":"tcp"}' ;;
    *) stream='{"network":"tcp"}' ;;
  esac
  # sockopt 属于 outbound streamSettings，仅保留在 render_config 的 outbounds[] 中。
  if [ "${security}" = "reality" ]; then
    stream="$(printf '%s' "$stream" | jq --arg sni "$sni" --arg pk "$private_key" --argjson sids "$short_ids_json" '. + {security:"reality",realitySettings:{show:false,dest:($sni+":443"),xver:0,serverNames:[$sni],privateKey:$pk,shortIds:$sids}}')"
  elif [ "${security}" = "tls" ]; then
    [ "${network}" = "grpc" ] && alpn_json='["h2"]'
    stream="$(printf '%s' "$stream" | jq --arg sni "$sni" --arg cf "$cert_file" --arg kf "$key_file" --argjson alpn "$alpn_json" '. + {security:"tls",tlsSettings:{serverName:$sni,alpn:$alpn,certificates:[{certificateFile:$cf,keyFile:$kf}]}}')"
  else
    stream="$(printf '%s' "$stream" | jq '. + {security:"none"}')"
  fi
  jq -n --arg tag "$tag" --arg listen_addr "$listen_addr" --argjson port "$port" --argjson client "$client" --argjson stream "$stream" '{
    tag:$tag, listen:$listen_addr, port:$port, protocol:"vless",
    settings:{clients:[$client],decryption:"none"},
    streamSettings:$stream
  }'
}

render_inbound_for_tag() {
  local tag="$1" protocol name port uuid password private_key public_key short_id
  local reality_server tls_server preferred_domain host_domain ws_path ws_mode cdn_port cdn_sni
  local certificate_path key_path endpoint_domain argo_mode up_mbps down_mbps flow network security sni path
  node_meta_array "$tag"
  protocol="${NODE_META[0]}"; name="${NODE_META[1]}"; port="${NODE_META[2]}"
  uuid="${NODE_META[3]}"; password="${NODE_META[4]}"; private_key="${NODE_META[5]}"
  public_key="${NODE_META[6]}"; short_id="${NODE_META[7]}"; reality_server="${NODE_META[8]}"
  tls_server="${NODE_META[9]}"; preferred_domain="${NODE_META[10]}"; host_domain="${NODE_META[11]}"
  ws_path="${NODE_META[12]}"; ws_mode="${NODE_META[13]}"; cdn_port="${NODE_META[14]}"
  cdn_sni="${NODE_META[15]}"; certificate_path="${NODE_META[17]}"; key_path="${NODE_META[18]}"
  endpoint_domain="${NODE_META[19]}"; argo_mode="${NODE_META[20]}"
  case "$protocol" in
    vless-reality)
      _vless_inbound "$tag" "$name" "$port" "$uuid" tcp reality "$reality_server" "" "$private_key" "$short_id" "" "" "xtls-rprx-vision" ;;
    vless-xhttp-reality)
      _vless_inbound "$tag" "$name" "$port" "$uuid" xhttp reality "$reality_server" "$ws_path" "$private_key" "$short_id" "" "" "" "direct" ;;
    vless-grpc-reality)
      _vless_inbound "$tag" "$name" "$port" "$uuid" grpc reality "$reality_server" "$ws_path" "$private_key" "$short_id" "" "" "" ;;
    vless-ws-cdn|vless-xhttp-cdn|vless-grpc-cdn)
      network="${protocol#vless-}"; network="${network%-cdn}"
      sni="${cdn_sni:-$preferred_domain}"
      _vless_inbound "$tag" "$name" "$port" "$uuid" "$network" tls "$sni" "$ws_path" "" "" "$certificate_path" "$key_path" "" "cdn" ;;
    vless-ws-argo|vless-xhttp-argo|vless-grpc-argo)
      network="${protocol#vless-}"; network="${network%-argo}"
      # Quick Tunnel restarts allocate a different Host after this config is
      # rendered. Do not pin the loopback-only origin to the previous hostname.
      # The public link still uses the current endpoint for TLS SNI and Host.
      sni=''
      # XR-09：无 TLS 的 Argo 入站不得对公网裸奔（UUID 认证不足以防扫描/爆破）。
      _vless_inbound "$tag" "$name" "$port" "$uuid" "$network" none "$sni" "$ws_path" "" "" "" "" "" "argo" "127.0.0.1" ;;
    tuic-v5|hy2)
      # 官方 TUIC v5 / Hysteria2 由 sidecar 核心处理，不写入 Xray 配置。
      return 0 ;;
    *) print_warn "未知 Xray 协议：${protocol}"; return 1 ;;
  esac
}
