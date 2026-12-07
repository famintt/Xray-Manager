#!/usr/bin/env bash
set -Eeuo pipefail

umask 077

# 订阅链接（测试版）：
#   - 只在 127.0.0.1 上跑一个静态 HTTP 服务（darkhttpd / python3 -m http.server）；
#   - 用第二个 cloudflared 临时隧道把它暴露成 https://<random>.trycloudflare.com/<token>.txt；
#   - token 为 32 位随机 hex，路径不可猜；订阅内容是全部节点链接的 base64。
#   - 不占用 NAT 机的公网端口：本地端口仅 loopback，公网走 Cloudflare 443。

sub_dir() { printf '%s/sub' "${BASE_DIR}"; }
# SEC-01：公网静态服务只暴露 public 子目录。token、links.txt、url、.report-* 这些
# 含凭据/明文节点的文件必须留在 0700 的私有目录里，不能与 index.html 同目录对外。
sub_public_dir() { printf '%s/public' "$(sub_dir)"; }
sub_url_file() { printf '%s/url' "$(sub_dir)"; }
sub_http_log() { printf '%s/sub-http.log' "${LOG_DIR}"; }
sub_tunnel_log() { printf '%s/sub.cloudflared.log' "${LOG_DIR}"; }
sub_http_pid_file() { printf '%s/sub-http.pid' "${RUNTIME_DIR}"; }
sub_tunnel_pid_file() { printf '%s/sub-tunnel.pid' "${RUNTIME_DIR}"; }

sub_enabled() {
  case "$(manager_env_or_setting "sub" "")" in
  1 | on | yes | true) return 0 ;;
  esac
  [ "$(get_setting "sub_enabled" "0")" = "1" ]
}

sub_mode() {
  local mode
  mode="$(manager_env_or_setting "sub_mode" "temp")"
  case "${mode}" in
  worker | substore | temp) printf '%s' "${mode}" ;;
  *) printf 'temp' ;;
  esac
}

_sub_valid_ipv4() {
  local ip="$1" octet
  [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a octets
  IFS=. read -r -a octets <<<"${ip}"
  for octet in "${octets[@]}"; do
    # 不接受浏览器/curl 可能按八进制解释的前导零。
    [[ "${octet}" == 0 || "${octet}" != 0* ]] && [ "$((10#${octet}))" -le 255 ] || return 1
  done
}

_sub_valid_ipv6() {
  local ip="$1" groups group count=0 compressed=0 tail
  [[ "${ip}" == *:* ]] && [[ "${ip}" =~ ^[0-9a-fA-F:.]+$ ]] || return 1
  [[ "${ip}" != :* || "${ip}" == ::* ]] && [[ "${ip}" != *: || "${ip}" == *:: ]] || return 1
  if [[ "${ip}" == *.* ]]; then
    tail="${ip##*:}"
    _sub_valid_ipv4 "${tail}" || return 1
    ip="${ip%${tail}}0:0"
  fi
  if [[ "${ip}" == *::* ]]; then
    compressed=1
    groups="${ip/::/:}"
    [[ "${groups}" != *::* ]] || return 1
    groups="${groups#:}"; groups="${groups%:}"
  else
    groups="${ip}"
    [[ "${groups}" != :* && "${groups}" != *: ]] || return 1
  fi
  local -a parts=()
  [ -z "${groups}" ] || IFS=: read -r -a parts <<<"${groups}"
  for group in "${parts[@]}"; do
    [[ "${group}" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
    count=$((count + 1))
  done
  if [ "${compressed}" = 1 ]; then [ "${count}" -lt 8 ]; else [ "${count}" -eq 8 ]; fi
}

_sub_valid_dns_host() {
  local host="$1" label
  [ "${#host}" -le 253 ] && [[ "${host}" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  [[ "${host}" != .* && "${host}" != *. && "${host}" != *..* ]] || return 1
  local -a labels
  IFS=. read -r -a labels <<<"${host}"
  for label in "${labels[@]}"; do
    [ "${#label}" -le 63 ] && [[ "${label}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
  done
}

# 共享给 Worker/Sub-Store。只接受明确的 host[:port][/base-path]；不修剪原值。
sub_validate_base_url() {
  local base="${1:-}" scheme rest authority host port="" path="" check item allow=0
  [ -n "${base}" ] && [[ "${base}" != *[[:space:][:cntrl:]]* ]] || return 1
  [[ "${base}" != *'?'* && "${base}" != *'#'* && "${base}" != *'\'* ]] || return 1
  [[ "${base}" == *'://'* ]] || base="https://${base}"
  scheme="${base%%://*}"; scheme="${scheme,,}"
  case "${scheme}" in https | http) ;; *) return 1 ;; esac
  rest="${base#*://}"; authority="${rest%%/*}"
  [ -n "${authority}" ] && [[ "${authority}" != *'@'* ]] || return 1
  [ "${rest}" = "${authority}" ] || path="/${rest#*/}"
  if [[ "${authority}" == \[* ]]; then
    [[ "${authority}" == *\]* ]] || return 1
    host="${authority#\[}"; host="${host%%\]*}"
    _sub_valid_ipv6 "${host}" || return 1
    check="${authority#*\]}"
    if [ -n "${check}" ]; then [[ "${check}" == :* ]] || return 1; port="${check#:}"; fi
    authority="[${host,,}]"
  else
    [[ "${authority}" != *:*:* ]] || return 1
    host="${authority%%:*}"
    [ "${authority}" = "${host}" ] || port="${authority#*:}"
    host="${host,,}"; host="${host%.}"
    if [[ "${host}" =~ ^[0-9.]+$ ]]; then _sub_valid_ipv4 "${host}" || return 1
    else _sub_valid_dns_host "${host}" || return 1; fi
    authority="${host}"
  fi
  # 带冒号却没有端口也属于无效输入。
  if [[ "${rest%%/*}" == *: ]]; then return 1; fi
  if [ -n "${port}" ]; then
    [[ "${port}" =~ ^[0-9]{1,5}$ ]] && [ "$((10#${port}))" -ge 1 ] && [ "$((10#${port}))" -le 65535 ] || return 1
    authority="${authority}:$((10#${port}))"
  fi
  # 路径仅允许 URL 路径字符和完整转义；拒绝会被客户端规范化的点段/编码分隔符。
  check="${path}"
  while [[ "${check}" == *%* ]]; do
    check="${check#*%}"
    [[ "${check}" =~ ^[0-9a-fA-F]{2} ]] || return 1
    case "${check:0:2}" in 2[eEfF] | 5[cC]) return 1 ;; esac
    check="${check:2}"
  done
  [[ "${path}" =~ ^[/A-Za-z0-9._~!\$\&\'\(\)\*+,\;=:@%-]*$ ]] || return 1
  case "/${path}/" in */./* | */../*) return 1 ;; esac
  while [[ "${path}" == */ ]]; do path="${path%/}"; done
  if [ "${scheme}" = http ]; then
    [ "$(manager_env_or_setting sub_allow_http 0)" = 1 ] || return 1
    local -a allowed=()
    check="$(manager_env_or_setting sub_http_allowed_hosts '')"
    read -r -a allowed <<<"${check//,/ }"
    for item in "${allowed[@]}"; do
      item="${item,,}"; item="${item#\[}"; item="${item%\]}"; item="${item%.}"
      [ "${host,,}" != "${item}" ] || allow=1
    done
    [ "${allow}" = 1 ] || return 1
  fi
  printf '%s://%s%s' "${scheme}" "${authority}" "${path}"
}

sub_worker_base() {
  local base
  base="$(manager_env_or_setting_raw sub_domain ''; printf '.')"
  base="${base%.}"
  sub_validate_base_url "${base}"
}

# A05：上报（写）与订阅读取（读）分离。只给读取方 sub_read_token 时，
# 拿到该 token 的人不能反向覆盖/篡改本机上报内容。
sub_report_token() {
  local t
  t="$(manager_env_or_setting "sub_report_token" "")"
  [ -n "${t}" ] && {
    printf '%s' "${t}"
    return 0
  }
  manager_env_or_setting "sub_token" ""
}

sub_read_token() {
  local t
  t="$(manager_env_or_setting "sub_read_token" "")"
  [ -n "${t}" ] && {
    printf '%s' "${t}"
    return 0
  }
  manager_env_or_setting "sub_token" ""
}

sub_worker_token() {
  sub_report_token
}

sub_token_is_split() {
  local report_token read_token
  report_token="$(sub_report_token)"
  read_token="$(sub_read_token)"
  [ -n "${report_token}" ] && [ -n "${read_token}" ] && [ "${report_token}" != "${read_token}" ]
}

sub_machine_identity_file() { printf '%s/machine-identity.json' "$(sub_dir)"; }

_sub_machine_slug() {
  local raw="$1"
  raw="$(printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
  [ -n "${raw}" ] || raw="node"
  printf '%s' "${raw:0:64}"
}

_sub_machine_identity_valid() {
  [ -f "$1" ] && [ ! -L "$1" ] && jq -e '
    .schema == 1 and (.machine_id | type == "string" and test("^xm-[0-9a-f]{32}$"))
    and (.legacy_key | type == "string") and (.display_name | type == "string")
  ' "$1" >/dev/null 2>&1
}

_sub_ensure_machine_identity() {
  local file tmp id legacy display
  file="$(sub_machine_identity_file)"
  if [ -e "${file}" ] || [ -L "${file}" ]; then
    _sub_machine_identity_valid "${file}" || { print_err "订阅机器身份文件无效，请先备份检查：${file}"; return 1; }
    return 0
  fi
  ensure_dir_mode "$(sub_dir)" 700 || return 1
  id="xm-$(generate_hex 16)" || return 1
  [[ "${id}" =~ ^xm-[0-9a-f]{32}$ ]] || return 1
  legacy="$(manager_env_or_setting sub_machine '')"
  [ -z "${legacy}" ] || legacy="$(_sub_machine_slug "${legacy}")"
  display="$(manager_env_or_setting_raw name ''; printf '.')"; display="${display%.}"
  if [ -z "${display}" ]; then
    display="$(manager_env_or_setting_raw sub_machine ''; printf '.')"; display="${display%.}"
  fi
  [ -n "${display}" ] || display="$(hostname 2>/dev/null || printf node)"
  tmp="$(mktemp "$(sub_dir)/.machine-identity.XXXXXX")" || return 1
  if ! jq -n --arg id "${id}" --arg legacy "${legacy}" --arg display "${display}" \
      '{schema:1,machine_id:$id,legacy_key:$legacy,display_name:$display}' >"${tmp}"; then
    rm -f "${tmp}"; return 1
  fi
  chmod 600 "${tmp}"
  # hard-link 创建不覆盖已有记录；并发首次调用只会保留同一份随机身份。
  ln "${tmp}" "${file}" 2>/dev/null || true
  rm -f "${tmp}"
  _sub_machine_identity_valid "${file}"
}

sub_machine_id() {
  _sub_ensure_machine_identity || return 1
  jq -jr '.machine_id' "$(sub_machine_identity_file)"
}

sub_machine_legacy_key() {
  _sub_ensure_machine_identity || return 1
  jq -jr '.legacy_key' "$(sub_machine_identity_file)"
}

sub_machine_display_name() {
  local display
  display="$(manager_env_or_setting_raw name ''; printf '.')"; display="${display%.}"
  if [ -n "${display}" ]; then printf '%s' "${display}"; return 0; fi
  _sub_ensure_machine_identity || return 1
  jq -jr '.display_name' "$(sub_machine_identity_file)"
}

sub_machine() {
  local raw
  _sub_ensure_machine_identity || return 1
  raw="$(manager_env_or_setting sub_machine '')"
  if [ -n "${raw}" ]; then _sub_machine_slug "${raw}"; return 0; fi
  raw="$(sub_machine_legacy_key)" || return 1
  if [ -n "${raw}" ]; then printf '%s' "${raw}"; else sub_machine_id; fi
}

sub_content_hash() {
  local file="$1"
  if command_exists sha256sum; then
    sha256sum "${file}" | awk '{print $1}'
  elif command_exists shasum; then
    shasum -a 256 "${file}" | awk '{print $1}'
  else
    openssl dgst -sha256 "${file}" | awk '{print $NF}'
  fi
}

# 上报到 sub-worker；成功时写入固定订阅链接。
sub_report() {
  local base token read_token machine file url header_file response_file status hash links_hash expected_hash manual
  base="$(sub_worker_base)" || {
    print_err "订阅地址无效或未获准使用 HTTP（sub_domain；默认要求 HTTPS）。"
    return 1
  }
  token="$(sub_worker_token)"
  [ -n "${token}" ] || {
    print_err "订阅设置缺少上报密钥（sub_report_token 或 sub_token）。"
    return 1
  }
  # A05/XR-03：旧实现检查的是大写环境变量，而设置实际存放在 settings 里
  # （sub_report_token/sub_read_token），条件恒真；且订阅 URL 仍拼上报 token，
  # 读取方等于拿到写权限。这里改用统一的判定函数，URL 用只读 token。
  if ! sub_token_is_split; then
    print_warn "当前有效上报/读取密钥未分离（相同或缺少只读密钥，读写同权）。建议设置不同的 sub_report_token/sub_read_token。"
  fi
  read_token="$(sub_read_token)"
  [ -n "${read_token}" ] || read_token="${token}"
  machine="$(sub_machine)" || return 1
  file="$(sub_file)"
  [ -s "${file}" ] || {
    print_err "订阅文件不存在：${file}"
    return 1
  }
  command_exists curl || {
    print_err "订阅上报需要 curl。"
    return 1
  }

  header_file="$(mktemp "$(sub_dir)/.report-header.XXXXXX")" || return 1
  response_file="$(mktemp "$(sub_dir)/.report-response.XXXXXX")" || {
    rm -f "${header_file}"
    return 1
  }
  chmod 600 "${header_file}" "${response_file}"
  # token 不进入 argv，避免 ps 可见
  printf 'Authorization: Bearer %s\nContent-Type: text/plain\n' "${token}" >"${header_file}"

  status="$(curl -sS --retry 2 --retry-delay 2 --connect-timeout 10 --max-time 30 \
    -o "${response_file}" -w '%{http_code}' \
    -X POST -H "@${header_file}" --data-binary "@${file}" \
    "${base}/api/v1/report/${machine}" 2>/dev/null || true)"
  if [ "${status}" != "200" ]; then
    print_err "订阅上报失败（HTTP ${status:-000}）；响应正文不写入日志。"
    rm -f "${header_file}" "${response_file}"
    return 1
  fi

  expected_hash="$(tr -d '[:space:]' <"$file" | sha256sum | awk '{print $1}')" || { rm -f "$header_file" "$response_file"; return 1; }
  if ! jq -es --arg hash "$expected_hash" 'length == 1 and (.[0] | type == "object" and .ok == true and .hash == $hash and (.manual | type == "boolean") and (.changed | type == "boolean") and (if .changed then (.nodes | type == "number" and . >= 0 and . == floor) else ((has("nodes") | not) or (.nodes | type == "number" and . >= 0 and . == floor)) end))' "$response_file" >/dev/null 2>&1; then
    print_err 'Worker 未确认本次上报内容（成功标志、摘要或节点回执无效）。'
    rm -f "$header_file" "$response_file"; return 1
  fi
  manual="$(jq -r '.manual' "$response_file")" || { rm -f "$header_file" "$response_file"; return 1; }
  hash="$(sub_content_hash "${file}" 2>/dev/null || true)"
  links_hash="$(sub_content_hash "$(sub_links_file)" 2>/dev/null || true)"
  url="${base}/sub/${machine}/$(url_encode "${read_token}")"
  printf '%s\n' "${url}" >"$(sub_url_file)"
  chmod 600 "$(sub_url_file)"
  set_setting "sub_url" "${url}" || true
  set_setting "sub_hash" "${hash}" || true
  set_setting "sub_links_hash" "${links_hash}" || true
  set_setting "sub_machine" "${machine}" || true
  rm -f "${header_file}" "${response_file}"
  if [ "$manual" = true ]; then
    print_warn 'Worker 已保存自动上报，但手工覆盖仍生效，客户端会继续读取手工节点。'
    return 1
  fi
  print_ok "订阅已上报：${url}"
  printf '全量原始节点：%s?format=links\nOTTO / Clash（含 Otter、Snell）：%s?format=clash&otter=1&snell=all\n' "$url" "$url"
  return 0
}

sub_local_port() {
  local port
  port="$(manager_env_or_setting "sub_port" "18080")"
  if ! [[ "${port}" =~ ^[0-9]+$ ]] || [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
    port=18080
  fi
  printf '%s' "${port}"
}

sub_token() {
  local dir token_file token
  dir="$(sub_dir)"
  token_file="${dir}/token"
  ensure_dir_mode "${dir}" 700
  if [ ! -s "${token_file}" ]; then
    generate_hex 16 >"${token_file}"
    chmod 600 "${token_file}"
  fi
  token="$(tr -d '\r\n' <"${token_file}")"
  if ! [[ "${token}" =~ ^[0-9a-f]{32}$ ]]; then
    generate_hex 16 >"${token_file}"
    chmod 600 "${token_file}"
    token="$(tr -d '\r\n' <"${token_file}")"
  fi
  printf '%s' "${token}"
}

# 对外发布体放在 public 子目录；HTTP 服务根目录即该目录。
sub_file() {
  printf '%s/%s.txt' "$(sub_public_dir)" "$(sub_token)"
}

# 明文节点链接是订阅的唯一可信源；<token>.txt 只是由它派生出的 base64 上传体。
sub_links_file() {
  printf '%s/links.txt' "$(sub_dir)"
}

# 生成订阅内容：节点链接一行一个，再整体 base64（订阅客户端标准格式）。
sub_build_file() {
  local dir pub token tmp links_tmp public_ip tag link
  dir="$(sub_dir)"
  pub="$(sub_public_dir)"
  ensure_dir_mode "${dir}" 700
  ensure_dir_mode "${pub}" 700
  token="$(sub_token)"
  # 串行探测：避免在部分 Alpine/Bash 组合下，命令替换内的并行 wait 反复空转。
  if [ -n "$(manager_env_or_setting "direct_host" "")" ] || [ -n "$(manager_env_or_setting "server_ip" "")" ]; then
    public_ip=""
  else
    public_ip="$(XM_IP_PROBE_PARALLEL=0 get_public_ip 2>/dev/null || true)"
  fi
  tmp="$(mktemp "${pub}/.sub.XXXXXX")" || return 1
  links_tmp="$(mktemp "${dir}/.links.XXXXXX")" || {
    rm -f "${tmp}"
    return 1
  }

  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    link="$(build_share_link "${tag}" "${public_ip}" 2>/dev/null || true)"
    [ -n "${link}" ] && printf '%s\n' "${link}" >>"${links_tmp}"
  done < <(iter_node_tags)

  if [ ! -s "${links_tmp}" ]; then
    rm -f "${tmp}" "${links_tmp}"
    print_warn "当前没有可写入订阅的节点。"
    return 1
  fi
  base64 <"${links_tmp}" | tr -d '\n' >"${tmp}"
  printf '\n' >>"${tmp}"
  chmod 600 "${tmp}" "${links_tmp}"
  mv -f "${links_tmp}" "${dir}/links.txt"
  mv -f "${tmp}" "${pub}/${token}.txt"
  chmod 600 "${dir}/links.txt" "${pub}/${token}.txt"
  # 私有目录里不应残留旧版放在同一层的上传体
  rm -f "${dir}/${token}.txt" 2>/dev/null || true
  return 0
}

# SEC-01/BUG-10: Match the executable and complete argv, including loopback,
# port and document root. The old private root is recognized only for cleanup.
sub_http_process_kind() {
  local pid="$1" port="$2" arg role expected_exe actual_exe public_dir private_dir
  local -a args=()
  [[ "${pid}" =~ ^[0-9]+$ ]] && [ -n "${port}" ] || return 1
  kill -0 "${pid}" 2>/dev/null || return 1
  [ -r "/proc/${pid}/cmdline" ] && [ -e "/proc/${pid}/exe" ] || return 1
  while IFS= read -r -d '' arg; do args+=("${arg}"); done <"/proc/${pid}/cmdline"
  [ "${#args[@]}" -gt 0 ] || return 1

  case "${args[0]}" in
  darkhttpd)
    role=darkhttpd
    [ "${#args[@]}" -eq 6 ] && [ "${args[2]}" = --port ] && [ "${args[3]}" = "${port}" ] &&
      [ "${args[4]}" = --addr ] && [ "${args[5]}" = 127.0.0.1 ] || return 1
    ;;
  python3)
    role=python3
    [ "${#args[@]}" -eq 8 ] && [ "${args[1]}" = -m ] && [ "${args[2]}" = http.server ] &&
      [ "${args[3]}" = "${port}" ] && [ "${args[4]}" = --bind ] &&
      [ "${args[5]}" = 127.0.0.1 ] && [ "${args[6]}" = --directory ] || return 1
    ;;
  *) return 1 ;;
  esac

  expected_exe="$(command -v "${role}" 2>/dev/null || true)"
  [ -n "${expected_exe}" ] || return 1
  expected_exe="$(readlink -f -- "${expected_exe}" 2>/dev/null || true)"
  actual_exe="$(readlink -f -- "/proc/${pid}/exe" 2>/dev/null || true)"
  [ -n "${expected_exe}" ] && [ "${expected_exe}" = "${actual_exe}" ] || return 1

  public_dir="$(sub_public_dir)"
  private_dir="$(sub_dir)"
  if [ "${role}" = darkhttpd ]; then
    [ "${args[1]}" = "${public_dir}" ] && { printf public; return 0; }
    [ "${args[1]}" = "${private_dir}" ] && { printf legacy; return 0; }
  else
    [ "${args[7]}" = "${public_dir}" ] && { printf public; return 0; }
    [ "${args[7]}" = "${private_dir}" ] && { printf legacy; return 0; }
  fi
  return 1
}

sub_http_process_ok() {
  [ "$(sub_http_process_kind "$1" "$2" 2>/dev/null || true)" = public ]
}

_sub_http_stop_verified() {
  local pid="$1" port="$2" kind birth
  birth="$(managed_proc_birth "${pid}")" || return 1
  kind="$(sub_http_process_kind "${pid}" "${port}" 2>/dev/null || true)"
  case "${kind}" in public | legacy) ;; *) return 1 ;; esac
  [ "$(managed_proc_birth "${pid}" 2>/dev/null || true)" = "${birth}" ] || return 0
  managed_pid_stop "${pid}" "${birth}"
}

sub_http_start() {
  local dir pub port log pid_file pid kind
  dir="$(sub_dir)"
  pub="$(sub_public_dir)"
  port="$(sub_local_port)"
  log="$(sub_http_log)"
  pid_file="$(sub_http_pid_file)"
  ensure_dir_mode "${dir}" 700
  ensure_dir_mode "${pub}" 700
  ensure_dir_mode "${LOG_DIR}" 700
  ensure_dir_mode "${RUNTIME_DIR}" 700
  # 防止目录列表泄露 token 文件名（darkhttpd 在无 index 时会列目录）
  printf 'not found\n' >"${pub}/index.html"
  chmod 600 "${pub}/index.html"

  pid="$(read_pid_file "${pid_file}" 2>/dev/null || true)"
  kind="$(sub_http_process_kind "${pid}" "${port}" 2>/dev/null || true)"
  if [ "${kind}" = public ]; then
    return 0
  fi
  # Only a verified legacy private-root server may be stopped during migration.
  if [ -n "${pid}" ]; then
    case "${kind}" in
    legacy) _sub_http_stop_verified "${pid}" "${port}" >/dev/null 2>&1 || true ;;
    *) rm -f "${pid_file}" ;;
    esac
  fi

  if ! command_exists darkhttpd && command_exists apk; then
    apk add --no-cache darkhttpd >/dev/null 2>&1 || true
  fi

  if command_exists darkhttpd; then
    (
      close_inherited_lock_fd || exit 1
      trap '' HUP
      exec darkhttpd "${pub}" --port "${port}" --addr 127.0.0.1
    ) >>"${log}" 2>&1 </dev/null &
  elif command_exists python3; then
    (
      close_inherited_lock_fd || exit 1
      trap '' HUP
      exec python3 -m http.server "${port}" --bind 127.0.0.1 --directory "${pub}"
    ) >>"${log}" 2>&1 </dev/null &
  else
    print_err "订阅服务需要 darkhttpd 或 python3，当前系统均不可用。"
    return 1
  fi
  pid=$!
  write_pid_file "${pid_file}" "${pid}"
  sleep 1
  if ! sub_http_process_ok "${pid}" "${port}"; then
    rm -f "${pid_file}"
    print_err "订阅 HTTP 服务启动失败，日志：${log}"
    return 1
  fi
  return 0
}

sub_tunnel_process_ok() {
  local pid="$1" port="$2"
  local -a proc_argv=()
  [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || return 1
  managed_proc_birth "${pid}" >/dev/null || return 1
  managed_proc_exe "${pid}" "${CLOUDFLARED_BIN}" || return 1
  managed_proc_argv "${pid}" || return 1
  [ "${#proc_argv[@]}" -eq 7 ] &&
    [ "${proc_argv[1]}" = tunnel ] &&
    [ "${proc_argv[2]}" = --no-autoupdate ] &&
    [ "${proc_argv[3]}" = --protocol ] &&
    [ "${proc_argv[4]}" = http2 ] &&
    [ "${proc_argv[5]}" = --url ] &&
    [ "${proc_argv[6]}" = "http://127.0.0.1:${port}" ] || return 1
  managed_proc_log "${pid}" "$(sub_tunnel_log)"
}

sub_tunnel_url_current() {
  local log domain url
  log="$(sub_tunnel_log)"
  grep -qF 'Registered tunnel connection' "${log}" || return 1
  domain="$(parse_trycloudflare_domain "${log}" 2>/dev/null || true)"
  [ -n "${domain}" ] || return 1
  url="$(cat "$(sub_url_file)" 2>/dev/null || true)"
  [ "${url}" = "https://${domain}/$(sub_token).txt" ]
}

_sub_tunnel_stop_verified() {
  local pid="$1" port="$2" birth
  birth="$(managed_proc_birth "${pid}")" || return 1
  sub_tunnel_process_ok "${pid}" "${port}" || return 1
  [ "$(managed_proc_birth "${pid}" 2>/dev/null || true)" = "${birth}" ] || return 0
  managed_pid_stop "${pid}" "${birth}"
}

sub_tunnel_stop() {
  local pid_file pid port
  pid_file="$(sub_tunnel_pid_file)"
  pid="$(read_pid_file "${pid_file}" 2>/dev/null || true)"
  port="$(sub_local_port)"
  if [ -n "${pid}" ]; then
    _sub_tunnel_stop_verified "${pid}" "${port}" >/dev/null 2>&1 || true
  fi
  rm -f -- "${pid_file}"
}

sub_tunnel_start() {
  local port log pid_file pid domain log_domain token url mem_limit
  port="$(sub_local_port)"
  log="$(sub_tunnel_log)"
  pid_file="$(sub_tunnel_pid_file)"
  ensure_dir_mode "${LOG_DIR}" 700
  ensure_dir_mode "${RUNTIME_DIR}" 700

  pid="$(read_pid_file "${pid_file}" 2>/dev/null || true)"
  if [ -n "${pid}" ] && sub_tunnel_process_ok "${pid}" "${port}" && sub_tunnel_url_current; then
    return 0
  fi
  if [ -n "${pid}" ]; then
    _sub_tunnel_stop_verified "${pid}" "${port}" >/dev/null 2>&1 || true
  fi
  rm -f -- "${pid_file}" "$(sub_url_file)"

  if [ ! -x "${CLOUDFLARED_BIN}" ]; then
    install_cloudflared_bin || return 1
  fi

  : >"${log}"
  chmod 600 "${log}"
  mem_limit="$(go_mem_limit_value argo 2>/dev/null || true)"
  (
    close_inherited_lock_fd || exit 1
    trap '' HUP
    [ -z "${mem_limit}" ] || export GOMEMLIMIT="${mem_limit}"
    export GOGC="$(go_gc_value "${mem_limit}")"
    exec "${CLOUDFLARED_BIN}" tunnel --no-autoupdate --protocol http2 --url "http://127.0.0.1:${port}"
  ) >>"${log}" 2>&1 </dev/null &
  pid=$!
  write_pid_file "${pid_file}" "${pid}"
  # 订阅隧道只用于测试分发，域名出现在 cloudflared 日志即可；跳过 DoH
  # 发布核验，避免弱网/NAT DNS 与 Bash 子 shell wait 组合卡住。
  domain="$(XM_ARGO_SKIP_DNS_VERIFY=1 wait_for_trycloudflare_domain_verified "${log}" 60 1 "${pid}" || true)"
  log_domain="$(parse_trycloudflare_domain "${log}" 2>/dev/null || true)"
  if [ -z "${domain}" ] || [ "${domain}" != "${log_domain}" ] || ! sub_tunnel_process_ok "${pid}" "${port}"; then
    _sub_tunnel_stop_verified "${pid}" "${port}" >/dev/null 2>&1 || true
    rm -f -- "${pid_file}"
    print_err "订阅临时隧道启动失败，日志：${log}"
    return 1
  fi

  token="$(sub_token)"
  url="https://${domain}/${token}.txt"
  printf '%s\n' "${url}" >"$(sub_url_file)"
  chmod 600 "$(sub_url_file)"
  set_setting "sub_domain" "${domain}" || true
  set_setting "sub_url" "${url}" || true
  print_ok "订阅链接已生成：${url}"
  return 0
}

sub_with_state_lock() {
  local acquired=0 status=0
  if ! lock_owned_by_self; then acquire_lock || return 1; acquired=1; fi
  "$@" || status=$?
  [ "$acquired" = 0 ] || release_lock || status=1
  return "$status"
}

sub_start() { sub_with_state_lock sub_start_locked; }
sub_start_locked() {
  sub_build_file || return 1
  if [ "$(sub_mode)" = "worker" ]; then
    sub_report || return 1
    return 0
  fi
  if [ "$(sub_mode)" = "substore" ]; then
    sub_report_substore || return 1
    return 0
  fi
  sub_http_start || return 1
  sub_tunnel_start || return 1
  if [ -s "$(sub_url_file)" ]; then
    print_ok "订阅链接：$(cat "$(sub_url_file)")"
  fi
  return 0
}

sub_http_stop() {
  local pid port kind pid_file
  pid_file="$(sub_http_pid_file)"
  pid="$(read_pid_file "${pid_file}" 2>/dev/null || true)"
  port="$(sub_local_port)"
  kind="$(sub_http_process_kind "${pid}" "${port}" 2>/dev/null || true)"
  case "${kind}" in
  public | legacy) _sub_http_stop_verified "${pid}" "${port}" >/dev/null 2>&1 || true ;;
  esac
  rm -f "${pid_file}"
}

sub_stop() {
  # 只停本实例记录在案的进程，不做全机 pkill。
  sub_http_stop
  sub_tunnel_stop
  rm -f "$(sub_url_file)"
}

sub_url() {
  if [ "$(sub_mode)" = "worker" ] || [ "$(sub_mode)" = "substore" ]; then
    if [ ! -s "$(sub_url_file)" ]; then
      sub_start >/dev/null 2>&1 || {
        print_err "订阅链接生成失败。"
        return 1
      }
    fi
    cat "$(sub_url_file)"
    return 0
  fi
  local pid port
  pid="$(read_pid_file "$(sub_tunnel_pid_file)" 2>/dev/null || true)"
  port="$(sub_local_port)"
  if [ -z "${pid}" ] || ! sub_tunnel_process_ok "${pid}" "${port}" || ! sub_tunnel_url_current; then
    sub_start >/dev/null 2>&1 || {
      print_err "订阅链接启动失败。"
      return 1
    }
  fi
  cat "$(sub_url_file)"
}

sub_status() {
  local url
  url="$(cat "$(sub_url_file)" 2>/dev/null || true)"
  echo "订阅服务：$(sub_enabled && echo 已启用 || echo 未启用)"
  echo "订阅模式：$(sub_mode)"
  if [ "$(sub_mode)" = "worker" ]; then
    echo "Worker 域名：$(sub_worker_base 2>/dev/null || echo 未配置)"
    echo "显示名称：$(sub_machine_display_name)"
    echo "机器 ID：$(sub_machine_id)"
    echo "订阅机器：$(sub_machine)"
    echo "订阅链接：${url:-未生成}"
    return 0
  fi
  if [ "$(sub_mode)" = "substore" ]; then
    echo "Sub-Store 后端：$(substore_base 2>/dev/null || echo 未配置)"
    echo "API 类型：$(substore_api 2>/dev/null || echo official)"
    echo "显示名称：$(sub_machine_display_name)"
    echo "机器 ID：$(sub_machine_id)"
    echo "订阅机器：$(sub_machine)"
    echo "共享模式：$( [ "$(manager_env_or_setting sub_shared '')" = 1 ] && echo "是 ($(substore_shared_name 2>/dev/null || echo 未配置))" || echo 否 )"
    echo "组合订阅：$(substore_collection 2>/dev/null || echo 未配置)"
    echo "上报目标：$(substore_target 2>/dev/null || echo SingBox)"
    echo "订阅链接：${url:-未生成}"
    return 0
  fi
  echo "HTTP 端口：127.0.0.1:$(sub_local_port)"
  echo "HTTP 进程：$([ -n "$(read_pid_file "$(sub_http_pid_file)" 2>/dev/null || true)" ] && echo running || echo stopped)"
  echo "隧道进程：$([ -n "$(read_pid_file "$(sub_tunnel_pid_file)" 2>/dev/null || true)" ] && echo running || echo stopped)"
  echo "订阅链接：${url:-未生成}"
}

ensure_sub() {
  sub_enabled || return 0
  sub_with_state_lock ensure_sub_locked
}
ensure_sub_locked() {
  sub_enabled || return 0
  # BUG-10：内容生成失败时不得上报——否则会把上一轮的旧 links.txt 当成新内容
  # 推送到 Worker（hash 未变还会静默跳过），节点增删后订阅长期不同步。
  if ! sub_build_file; then
    print_warn "订阅内容生成失败（可能暂无节点），已跳过本轮上报。"
    return 1
  fi
  if [ "$(sub_mode)" = "substore" ]; then
    local links_hash
    links_hash="$(sub_content_hash "$(sub_links_file)" 2>/dev/null || true)"
    if [ ! -s "$(sub_url_file)" ] || [ -z "${links_hash}" ] || [ "${links_hash}" != "$(get_setting "sub_links_hash" "")" ]; then
      sub_report_substore || return 1
    fi
    return 0
  fi
  if [ "$(sub_mode)" = "worker" ]; then
    local links_hash
    links_hash="$(sub_content_hash "$(sub_links_file)" 2>/dev/null || true)"
    # 以 links.txt（明文节点列表）为唯一变化判断源；内容没变就不产生任何上报。
    # 首次安装或上次上报失败时没有 sub_links_hash，会强制补报一次。
    if [ ! -s "$(sub_url_file)" ] || [ -z "${links_hash}" ] || [ "${links_hash}" != "$(get_setting "sub_links_hash" "")" ]; then
      sub_report || return 1
    fi
    return 0
  fi
  sub_http_start || return 1
  sub_tunnel_start || return 1
  return 0
}
