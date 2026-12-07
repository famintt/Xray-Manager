#!/usr/bin/env bash
# 官方 TUIC v5 / Hysteria2 sidecar 核心：按需安装、配置、启停。
set -Eeuo pipefail
umask 077

node_tags_by_protocol() {
  local proto="$1"
  [ -f "$NODES_FILE" ] || return 0
  jq -r --arg proto "$1" 'to_entries | sort_by(.key)[] | select(.value.protocol == $proto) | .key' "$NODES_FILE" 2>/dev/null | tr -d '\r'
}

need_tuic() { [ -n "$(node_tags_by_protocol "tuic-v5")" ]; }
need_hysteria() { [ -n "$(node_tags_by_protocol "hy2")" ]; }

aux_arch() {
  local arch
  arch="$(detect_arch)" || return 1
  case "${arch}" in
    amd64 | arm64 | armv7) printf '%s' "${arch}" ;;
    armv6)
      print_err "官方 sidecar 未提供 armv6 预编译包，请使用 armv7 或 arm64 系统。"
      return 1 ;;
    *) print_err "不支持的 sidecar 架构：${arch}"; return 1 ;;
  esac
}

install_tuic_core() {
  local arch asset expected
  arch="$(aux_arch)" || return 1
  asset="${TUIC_ASSET[$arch]:-}"; expected="${TUIC_SHA256[$arch]:-}"
  converge_aux_core tuic "$TUIC_BIN" "$TUIC_VERSION" "$arch" "$asset" "$expected"     "https://github.com/tuic-protocol/tuic/releases/download/${TUIC_VERSION}/${asset}" "${TUIC_MIRROR_BASE:-}"
}

install_hysteria_core() {
  local arch asset expected
  arch="$(aux_arch)" || return 1
  asset="${HYSTERIA_ASSET[$arch]:-}"; expected="${HYSTERIA_SHA256[$arch]:-}"
  converge_aux_core hysteria "$HYSTERIA_BIN" "$HYSTERIA_VERSION" "$arch" "$asset" "$expected"     "https://github.com/HyNetworks/hysteria/releases/download/${HYSTERIA_VERSION//\//%2F}/${asset}" "${HYSTERIA_MIRROR_BASE:-}"
}

ensure_tuic_core() { install_tuic_core; }
ensure_hysteria_core() { install_hysteria_core; }

ensure_aux_cores_for_env() {
  if [ -n "$(env_var "argo")" ]; then
    install_cloudflared_bin || return 1
  fi
  if [ -n "$(env_var "tupt")" ]; then
    ensure_tuic_core || return 1
  fi
  if [ -n "$(env_var "hypt")" ]; then
    ensure_hysteria_core || return 1
  fi
}

ensure_aux_cores_for_nodes() {
  if need_tuic; then ensure_tuic_core || return 1; fi
  if need_hysteria; then ensure_hysteria_core || return 1; fi
}

# 官方配置每进程只有一个监听。此检查必须在写入节点/秘密表之前运行。
aux_singleton_available() {
  local protocol="$1" tag="$2"
  case "$protocol" in tuic-v5|hy2) ;; *) return 0 ;; esac
  if ! jq -e --arg proto "$protocol" --arg tag "$tag" \
    'all(to_entries[]; .key == $tag or .value.protocol != $proto)' "${NODES_FILE}" >/dev/null; then
    print_err "${protocol} 只支持一个节点，请先删除现有同协议节点。"
    return 1
  fi
}

aux_port_valid() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]; }
aux_bandwidth_valid() { [[ "$1" =~ ^(0|[1-9][0-9]{0,8})$ ]]; }

# Flow control limits are ceilings, not preallocated buffers. Keep small
# containers conservative while giving high-BDP connections room to grow.
aux_quic_windows() {
  local memory=131072
  if declare -F effective_memory_kb >/dev/null; then memory="$(effective_memory_kb)" || return 1; fi
  [[ "$memory" =~ ^[1-9][0-9]{0,11}$ ]] || memory=131072
  if [ "$memory" -ge 524288 ]; then printf '16777216 67108864 33554432'
  elif [ "$memory" -ge 262144 ]; then printf '8388608 33554432 16777216'
  else printf '4194304 8388608 8388608'; fi
}

render_tuic_config() {
  local tag="$1" output="$2" port uuid password cert key stream connection send early=false windows value
  node_meta_array "$tag" || return 1
  port="${NODE_META[2]}"; uuid="${NODE_META[3]}"; password="${NODE_META[4]}"
  cert="${NODE_META[17]}"; key="${NODE_META[18]}"
  if ! aux_port_valid "$port" || ! valid_node_uuid "$uuid" || [ -z "$password" ]; then
    print_err "TUIC 节点 ${tag} 的端口、UUID 或密码无效。"
    return 1
  fi
  validate_certificate_pair "$cert" "$key" || { print_err "TUIC 节点 ${tag} 的 TLS 证书与私钥无效。"; return 1; }
  windows="$(aux_quic_windows)" || return 1
  read -r stream connection send <<<"$windows"
  # Early data changes replay semantics; preserve the default and require an
  # explicit opt-in for clients that support resumed zero-RTT handshakes.
  value="$(manager_env_or_setting tuic_zero_rtt 0)" || return 1
  case "$value" in 1|on|true) early=true ;; 0|off|false|'') ;; *) print_err 'tuic_zero_rtt 必须是 0 或 1。'; return 1 ;; esac
  jq -n --arg server "[::]:${port}" --arg uuid "$uuid" --arg password "$password" \
    --arg cert "$cert" --arg key "$key" --argjson stream "$stream" --argjson send "$send" --argjson early "$early" '{
      server:$server, users:{($uuid):$password}, certificate:$cert, private_key:$key,
      alpn:["h3"], congestion_control:"bbr", zero_rtt_handshake:$early, dual_stack:true, log_level:"warn",
      receive_window:$stream, send_window:$send
    }' >"$output"
}

render_hysteria_config() {
  local tag="$1" output="$2" port password cert key up down stream connection send windows
  node_meta_array "$tag" || return 1
  port="${NODE_META[2]}"; password="${NODE_META[4]}"
  cert="${NODE_META[17]}"; key="${NODE_META[18]}"
  up="${NODE_META[22]:-0}"; down="${NODE_META[23]:-0}"
  if ! aux_port_valid "$port" || [ -z "$password" ] || ! aux_bandwidth_valid "$up" || ! aux_bandwidth_valid "$down"; then
    print_err "Hysteria2 节点 ${tag} 的端口、密码或带宽无效。"
    return 1
  fi
  validate_certificate_pair "$cert" "$key" || { print_err "Hysteria2 节点 ${tag} 的 TLS 证书与私钥无效。"; return 1; }
  windows="$(aux_quic_windows)" || return 1
  read -r stream connection send <<<"$windows"
  # Hysteria 的 YAML 解析器接受 JSON。同样的编码保护密码与证书路径。
  jq -n --arg listen ":$port" --arg password "$password" --arg cert "$cert" --arg key "$key" \
    --argjson up "$up" --argjson down "$down" --argjson stream "$stream" --argjson connection "$connection" '
      {listen:$listen, tls:{cert:$cert, key:$key}, auth:{type:"password", password:$password},
       quic:{initStreamReceiveWindow:($stream / 2), maxStreamReceiveWindow:$stream,
             initConnReceiveWindow:($connection / 2), maxConnReceiveWindow:$connection}}
      # jq 的对象值里 `(A) + (B)` 不会被解析成加法（报 unexpected '+'），
      # 必须整体再包一层括号，否则整个 sidecar 配置生成直接失败。
      + (if $up == 0 and $down == 0 then {} else {bandwidth: (
          (if $up == 0 then {} else {up:("\($up) mbps")} end)
          + (if $down == 0 then {} else {down:("\($down) mbps")} end))} end)
    ' >"$output"
}

prepare_aux_configs() {
  local stage="$1" tags
  tags="$(jq -r '[to_entries[] | select(.value.protocol == "tuic-v5") | .key] | join("\n")' "${NODES_FILE}")" || return 1
  if [ -n "$tags" ]; then
    if [[ "$tags" == *$'\n'* ]]; then print_err "检测到多个 TUIC 节点。请删减至一个后再启动。"; return 1; fi
    render_tuic_config "$tags" "$stage/tuic.json" || return 1
  fi
  tags="$(jq -r '[to_entries[] | select(.value.protocol == "hy2") | .key] | join("\n")' "${NODES_FILE}")" || return 1
  if [ -n "$tags" ]; then
    if [[ "$tags" == *$'\n'* ]]; then print_err "检测到多个 Hysteria2 节点。请删减至一个后再启动。"; return 1; fi
    render_hysteria_config "$tags" "$stage/hysteria.yaml" || return 1
  fi
}

# A08/XR-14：sidecar 配置也走"先全量生成到暂存目录，再逐个原子替换"。
# 旧实现直接在目标路径上写，且工作区里一度出现"调用方 render_aux_configs 未定义"
# 的半成品状态——render_config 直接失败，节点明明写好了却起不来。
render_aux_configs() {
  local stage rc=0
  stage="$(mktemp -d "${BASE_DIR}/.aux.XXXXXX")" || return 1
  if ! prepare_aux_configs "${stage}"; then
    rm -rf "${stage}"
    return 1
  fi
  if [ -f "${stage}/tuic.json" ]; then
    mv -f "${stage}/tuic.json" "${TUIC_CONFIG_FILE}" || rc=1
  else
    # 节点已删除时清掉旧配置，否则 start_aux_services 会按旧文件把进程拉起来
    rm -f "${TUIC_CONFIG_FILE}"
  fi
  if [ -f "${stage}/hysteria.yaml" ]; then
    mv -f "${stage}/hysteria.yaml" "${HYSTERIA_CONFIG_FILE}" || rc=1
  else
    rm -f "${HYSTERIA_CONFIG_FILE}"
  fi
  chmod 600 "${TUIC_CONFIG_FILE}" "${HYSTERIA_CONFIG_FILE}" 2>/dev/null || true
  rm -rf "${stage}"
  return "${rc}"
}

aux_pid_alive() {
  local pid
  pid="$(read_pid_file "$1")" || return 1
  pid_matches_binary_or_alive "$pid" "$2"
}

aux_config_port() {
  local address
  address="$(jq -er '.server // .listen | strings' "$1")" || return 1
  local port="${address##*:}"
  aux_port_valid "$port" || return 1
  printf '%s\n' "$port"
}

aux_listener_ready() {
  local pid_file="$1" binary="$2" port="$3" pid
  pid="$(read_pid_file "$pid_file")" || return 1
  pid_matches_binary_or_alive "$pid" "$binary" || return 1
  # ss -H -aunp 的列序是「State Recv-Q Send-Q Local Peer」，本地地址在第 4 列，
  # 早期误写成第 2 列等于 UNCONN、第 5 列匹配端口，导致 sidecar 明明在监听
  # 也被判成"未就绪"（实测 tuic-server/hysteria 日志都已 server started）。
  # 这里不依赖固定列号：只要该行属于本进程，且任一字段以 ":PORT" 结尾即认为已绑。
  ss -H -aunp 2>/dev/null | awk -v port=":${port}" -v process="pid=${pid}," '
    index($0, process) {
      for (i = 1; i <= NF; i++) {
        if (length($i) >= length(port) && substr($i, length($i) - length(port) + 1) == port) {found=1; exit}
      }
    }
    END {exit !found}'
}

start_aux_one() {
  local label="$1" binary="$2" config="$3" pid_file="$4" log_file="$5" fmt="$6"
  shift 6
  local port pid n mem_limit low_port=0
  [ -f "$config" ] || return 0
  [ -x "$binary" ] || { print_err "${label} 二进制不存在：${binary}"; return 1; }
  port="$(aux_config_port "$config")" || return 1
  # Stage before the ready shortcut: this also migrates legacy permissions for
  # healthy processes, and staging errors must not kill a working instance.
  # 降权进程读不到 /usr/local/etc（部分系统 0700 root:root），因此把配置与证书
  # 暂存到 /var/lib/xray-manager/data 下再启动。
  local staged_config
  staged_config="${DATA_PLANE_DIR}/$(basename "$config")" || return 1
  stage_data_plane_config "$config" "$staged_config" "$fmt" || { print_err "${label} 配置暂存失败：${config}"; return 1; }
  if aux_listener_ready "$pid_file" "$binary" "$port"; then return 0; fi
  kill_pid_file "$pid_file" "$binary" || return 1
  rotate_log_file "$log_file" || true
  if [ "$port" -lt 1024 ]; then low_port=1; fi
  mem_limit="$(go_mem_limit_value hysteria)" || return 1
  (
    trap '' HUP
    close_inherited_lock_fd
    cd "${DATA_PLANE_DIR}" || exit 1
    [ -z "$mem_limit" ] || export GOMEMLIMIT="$mem_limit"
    XM_BIND_LOW_PORT="$low_port" run_data_plane "$binary" "${@//__CONFIG__/$staged_config}"
  ) >>"$log_file" 2>&1 </dev/null &
  pid=$!
  if ! write_pid_file "$pid_file" "$pid"; then
    # PID comes directly from our own asynchronous launch, even before exec.
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return 1
  fi
  for ((n=0; n<30; n++)); do
    if aux_listener_ready "$pid_file" "$binary" "$port"; then
      print_ok "${label} 已就绪（UDP ${port}）"
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.2
  done
  print_err "${label} 未就绪（UDP ${port}），日志：${log_file}"
  kill_pid_file "$pid_file" "$binary" || return 1
  return 1
}

start_tuic_service() {
  start_aux_one "TUIC" "${TUIC_BIN}" "${TUIC_CONFIG_FILE}" "${TUIC_PID_FILE}" "${LOG_DIR}/tuic.log" json -c "__CONFIG__"
}

start_hysteria_service() {
  start_aux_one "Hysteria2" "${HYSTERIA_BIN}" "${HYSTERIA_CONFIG_FILE}" "${HYSTERIA_PID_FILE}" "${LOG_DIR}/hysteria.log" yaml \
    server --disable-update-check -c "__CONFIG__"
}

start_aux_services() {
  local rc=0
  start_tuic_service || rc=1
  start_hysteria_service || rc=1
  return "$rc"
}

stop_aux_services() {
  local rc=0
  kill_pid_file "${TUIC_PID_FILE}" "${TUIC_BIN}" || rc=1
  kill_pid_file "${HYSTERIA_PID_FILE}" "${HYSTERIA_BIN}" || rc=1
  return "$rc"
}

ensure_aux_services() {
  ensure_aux_cores_for_nodes || { print_err "sidecar 核心准备失败，无法恢复服务。"; return 1; }
  start_aux_services || { print_err "sidecar 配置暂存或启动失败，请检查数据目录权限及 sidecar 日志。"; return 1; }
}
