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
  json_set_record "${NODES_FILE}" "$tag" "$node_json" || return 1
  json_set_record "${SECRETS_FILE}" "$tag" "$secret_json" || return 1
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
    vless-reality|vless-xhttp-reality|vless-grpc-reality) return 0 ;;
    vless-ws-cdn|vless-xhttp-cdn|vless-grpc-cdn) return 0 ;;
    vless-ws-argo|vless-xhttp-argo|vless-grpc-argo) return 0 ;;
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
    if ! [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || [ "${port}" -gt 65535 ]; then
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
  local tmp level
  if ! retire_legacy_otter_nodes; then
    print_err "旧 Otter 退役未完成，拒绝生成配置。"
    return 1
  fi
  if ! xray_validate_topology; then
    return 1
  fi
  level="$(manager_env_or_setting "log_level" "warning")"
  case "${level}" in
    debug|info|warning|error|none) ;;
    *) level="warning" ;;
  esac
  tmp="$(mktemp "${BASE_DIR}/.config.XXXXXX")" || return 1
  local cfg_tmp="${tmp}.json"
  if ! xray_render_json "" "$level" >"${cfg_tmp}"; then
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
  chmod 600 "${cfg_tmp}" || { rm -f "${tmp}" "${cfg_tmp}"; return 1; }
  render_aux_configs || { rm -f "${tmp}" "${cfg_tmp}"; print_err "生成 TUIC/Hysteria2 配置失败。"; return 1; }
  mv "${cfg_tmp}" "${CONFIG_FILE}" || { rm -f "${tmp}" "${cfg_tmp}"; return 1; }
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
  mapfile -t NODE_META < <(node_meta "$1")
  [ "${#NODE_META[@]}" -eq 25 ] || return 1
  NODE_META=("${NODE_META[@]%$'\r'}")
}

xray_render_json() {
  local only="$1" level="${2:-warning}" allowed fastopen bbr=false
  allowed="$(sysctl -n net.ipv4.tcp_allowed_congestion_control 2>/dev/null || true)"
  if [[ " $allowed " == *' bbr '* ]]; then bbr=true; fi
  fastopen="$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || true)"
  [[ "$fastopen" =~ ^[0-9]{1,9}$ ]] || fastopen=0
  jq -n --rawfile nodes "$NODES_FILE" --rawfile secrets "$SECRETS_FILE" \
    --arg only "$only" --arg level "$level" --arg mode "$(xhttp_mode_value)" --argjson extra "$(xhttp_extra_json)" \
    --argjson bbr "$bbr" --argjson client_tfo "$((10#$fastopen & 1))" --argjson server_tfo "$((10#$fastopen & 2))" '
    def sockopt($tfo):
      {tcpKeepAliveIdle:30, tcpKeepAliveInterval:15}
      + (if $tfo > 0 then {tcpFastOpen:true} else {} end)
      + (if $bbr then {tcpCongestion:"bbr"} else {} end);
    def transport($network; $path; $sni):
      {network:$network} +
      (if $network == "ws" then {wsSettings:{path:$path}}
       elif $network == "grpc" then {grpcSettings:{serviceName:($path|ltrimstr("/"))}}
       elif $network == "xhttp" then {xhttpSettings:({path:$path,host:$sni,mode:$mode} + $extra)}
       elif $network == "tcp" then {} else error("invalid transport") end);
    def alpn($network):
      if $network == "ws" then ["http/1.1"] elif $network == "grpc" then ["h2"] else ["h2","http/1.1"] end;
    def inbound($tag; $node; $secret):
      if $node.protocol == "tuic-v5" or $node.protocol == "hy2" then empty
      elif ($secret.uuid // "") == "" then error("missing UUID for \($tag)")
      else
        ($node.protocol | split("-")) as $parts |
        ($parts[-1]) as $kind |
        (if $node.protocol == "vless-reality" then "tcp" else $parts[1] end) as $network |
        (if $kind == "reality" then $node.reality_server
         elif $kind == "cdn" then (if ($node.cdn_sni // "") == "" then $node.preferred_domain else $node.cdn_sni end)
         elif $kind == "argo" then "" else error("invalid protocol") end) as $sni |
        ({id:$secret.uuid,name:($node.name // "")} + (if $network == "tcp" then {flow:"xtls-rprx-vision"} else {} end)) as $client |
        (if $kind == "reality" then
           {security:"reality",sockopt:sockopt($server_tfo),realitySettings:{show:false,dest:($sni+":443"),xver:0,
             serverNames:[$sni],privateKey:$secret.private_key,shortIds:($node.short_id | split(",") | map(select(.!="")))}}
         elif $kind == "cdn" then
           {security:"tls",sockopt:sockopt($server_tfo),tlsSettings:{serverName:$sni,alpn:alpn($network),enableSessionResumption:true,
             certificates:[{certificateFile:$node.certificate_path,keyFile:$node.key_path}]}}
         else {security:"none"} end) as $security |
        {tag:$tag, listen:(if $kind == "argo" then "127.0.0.1" else "0.0.0.0" end), port:($node.port|tonumber), protocol:"vless",
         settings:{clients:[$client],decryption:"none"},streamSettings:(transport($network; ($node.ws_path // ""); $sni) + $security)}
      end;
    ($nodes | fromjson) as $records | ($secrets | fromjson) as $credentials |
    if ($records | type) != "object" or ($credentials | type) != "object" then error("invalid node data")
    elif $only != "" then inbound($only; $records[$only]; $credentials[$only])
    else {log:{loglevel:$level},
          inbounds:[($records | keys[]) as $tag | inbound($tag; $records[$tag]; $credentials[$tag])],
          outbounds:[{protocol:"freedom",tag:"direct",streamSettings:{sockopt:sockopt($client_tfo)}}]}
    end'
}

render_inbound_for_tag() {
  [ -n "$1" ] || return 1
  xray_render_json "$1"
}
