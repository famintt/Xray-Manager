#!/usr/bin/env bash
set -eEuo pipefail

umask 077

# 是否需要 cloudflared：当前环境显式启用 Argo，或已有 vless-argo 节点。
# 只有这两种情况才安装/保留 cloudflared——纯 Reality/WS/TUIC/HY2/SOCKS5 部署
# 不应白占 40MB+ 磁盘（旧版无条件安装的根因）。
argo_nodes_exist() {
  [ -f "${NODES_FILE}" ] || return 1
  jq -e 'to_entries | any(.value.protocol | endswith("-argo"))' "${NODES_FILE}" >/dev/null 2>&1
}

argo_required() {
  if command -v auto_argo_requested >/dev/null 2>&1 && auto_argo_requested; then
    return 0
  fi
  argo_nodes_exist
}

# cloudflared 是多个管理器共用的依赖。没有本项目节点/存活进程不能证明
# 其他管理器不会稍后启动；安装、升级与卸载均不自动回收它。
cleanup_unused_cloudflared() {
  if [ -e "${CLOUDFLARED_BIN}" ]; then print_info '保留共用 cloudflared，避免影响其他管理器稍后启动隧道。'; fi
  return 0
}

parse_trycloudflare_domain() {
  local log_file="$1"
  grep -aoE '[a-z0-9-]+\.trycloudflare\.com' "$log_file" 2>/dev/null | tail -n 1
}

wait_for_trycloudflare_domain() {
  local log_file="$1"
  local timeout="${2:-60}"
  local interval="${3:-2}"
  # 3.2:可传 cloudflared pid：进程假死/提前退出时立即失败，不等满 timeout（快速失败）
  local pid="${4:-}"
  local elapsed=0
  local domain=""

  while [ "${elapsed}" -lt "${timeout}" ]; do
    if [ -n "${pid}" ] && ! kill -0 "${pid}" 2>/dev/null; then
      print_warn "cloudflared 进程（pid ${pid}）已退出，停止等待临时域名。"
      return 1
    fi
    domain="$(parse_trycloudflare_domain "$log_file" || true)"
    if [ -n "$domain" ]; then
      printf '%s' "$domain"
      return 0
    fi
    sleep "${interval}"
    elapsed=$((elapsed + interval))
  done

  return 1
}

# fake-IP DNS（Clash/v2rayN 的 TUN 常用 198.18.0.0/15）会对任意域名作答，
# 这类地址不能证明域名真实存在，否则无效 Argo 域名会被误判为"已发布"。
argo_addr_is_fake_ip() {
  case "$1" in
  198.18.*|198.19.*) return 0 ;;
  *) return 1 ;;
  esac
}

# 本机解析出至少一个非 fake-IP 地址时才算真实命中。
argo_clock_seconds() {
  local uptime ignored
  if read -r uptime ignored </proc/uptime; then printf '%s' "${uptime%%.*}"
  else printf '%s' "$SECONDS"; fi
}

argo_local_resolution_real() {
  local domain="$1" budget="${2:-2}" addr
  # A resolver can block for minutes. Without an outer timer skip this fast
  # path and use curl's own deadline below.
  command_exists timeout || return 1
  if command_exists getent; then
    while read -r addr _; do
      [ -n "${addr}" ] || continue
      argo_addr_is_fake_ip "${addr}" || return 0
    done < <(timeout "$budget" getent ahosts "${domain}" 2>/dev/null)
    return 1
  fi
  if command_exists host; then
    while read -r addr; do
      [ -n "${addr}" ] || continue
      argo_addr_is_fake_ip "${addr}" || return 0
    done < <(timeout "$budget" host "${domain}" 2>/dev/null | awk '/has (IPv4|IPv6) address/{print $NF}')
    return 1
  fi
  return 1
}

argo_domain_resolvable() {
  local domain="$1" now deadline="${2:-}" budget local_budget
  [ -n "${domain}" ] || return 1
  now="$(argo_clock_seconds)"
  [ -n "$deadline" ] || deadline=$((now + 8))
  budget=$((deadline - now))
  [ "$budget" -gt 0 ] || return 1
  local_budget=2; [ "$budget" -ge 2 ] || local_budget=$budget

  # 快路径：本机确认真实解析即返回；fake-IP 应答不算（继续走 DoH 核验）。
  if argo_local_resolution_real "${domain}" "$local_budget"; then
    return 0
  fi

  # 本地解析不可用或未命中：查公共 DoH 记录（1.1.1.1 / dns.google 双源，绕开本机负缓存）。
  # A 与 AAAA 都查：TryCloudflare 域名可能只发布 IPv6（AAAA），仅看 A 会漏判；
  # 任一类型有记录即视为已发布。
  # 语义区分：
  #   DoH 应答"无记录"（确认未发布）           -> 返回失败，调用方重试
  #   DoH 网络不可达（无法核验，如墙内环境）   -> fail-open 放行并告警，
  #     调用者已确认 Registered tunnel connection，此时拒绝会让
  #     弱网机器的临时隧道永远写不进域名（v0.2.19 前的故障面）
  if command_exists curl && command_exists jq; then
    now="$(argo_clock_seconds)"; budget=$((deadline - now))
    [ "$budget" -gt 0 ] || return 1
    [ "$budget" -le 6 ] || budget=6
    # A2：2 源 × A/AAAA 四路并发核验（原串行最坏 4×6s→并行 ≈6s），
    # 语义与原实现一致：任一有记录→已发布；有应答但不含记录→未发布；
    # 全部不可达→fail-open（隧道日志已出现域名即放行，弱网不回滚）。
    local probe_tmp _f raw _i=0 _any_ok=0 _any_rec=0 _pid
    local base_url record_type
    local -a probe_pids=()
    probe_tmp="$(mktemp -d "${BASE_DIR}/.argodoh.XXXXXX" 2>/dev/null || true)"
    [ -n "${probe_tmp}" ] || probe_tmp="$(mktemp -d 2>/dev/null || true)"
    [ -n "${probe_tmp}" ] || probe_tmp="${TMPDIR:-/tmp}/argodoh.$$"
    mkdir -p "${probe_tmp}"
    for base_url in "https://1.1.1.1/dns-query?name=${domain}." "https://dns.google/resolve?name=${domain}."; do
      for record_type in A AAAA; do
        (
          cnt="$(curl -fsS --max-time "$budget" -H 'accept: application/dns-json' "${base_url}&type=${record_type}" 2>/dev/null | jq -r '[.Answer[]? | select(.type == 1 or .type == 28)] | length' 2>/dev/null || true)"
          if [[ "${cnt}" =~ ^[0-9]+$ ]]; then
            printf 'R%s' "${cnt}"
          else
            printf 'E'
          fi
        ) >"${probe_tmp}/${_i}" &
        probe_pids+=("$!")
        _i=$((_i + 1))
      done
    done
    # 不使用裸 wait：部分 Bash 5.2/5.3 在命令替换子 shell 中会继承父 shell
    # 的 job 表，裸 wait 对非子进程反复 ECHILD，导致 100% CPU 空转。
    for _pid in "${probe_pids[@]}"; do
      wait "${_pid}" 2>/dev/null || true
    done
    for _f in "${probe_tmp}"/*; do
      [ -f "${_f}" ] || continue
      raw="$(tr -d '\r\n' <"${_f}" 2>/dev/null || true)"
      case "${raw}" in
      R*)
        _any_ok=1
        if [ "${raw#R}" -gt 0 ] 2>/dev/null; then
          _any_rec=1
        fi
        ;;
      esac
    done
    rm -rf "${probe_tmp}"
    if [ "${_any_rec}" = "1" ]; then
      return 0
    fi
    if [ "${_any_ok}" = "1" ]; then
      return 1
    fi
    print_warn "公共 DoH 均不可达，无法核验 ${domain} 的 DNS 发布，按隧道注册结果放行。"
    return 0
  fi

  return 1
}

wait_for_trycloudflare_domain_verified() {
  local log_file="$1"
  local timeout="${2:-60}"
  # Third argument is retained for callers from older releases. A retry count
  # must not shorten or reset the overall domain + edge + DNS deadline.
  local pid="${4:-}"
  local domain='' now deadline remaining delay phase='域名分配' attempts=0 warned=0
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] || return 2
  now="$(argo_clock_seconds)"; deadline=$((now + timeout))
  while :; do
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      print_warn "cloudflared 进程已退出（等待阶段：$phase）。"; return 1
    fi
    now="$(argo_clock_seconds)"; remaining=$((deadline - now))
    [ "$remaining" -gt 0 ] || break
    domain="$(parse_trycloudflare_domain "$log_file" || true)"
    delay=1
    if [ -n "$domain" ]; then
      phase='边缘连接注册'
      if grep -qF 'Registered tunnel connection' "$log_file" 2>/dev/null; then
        phase='DNS 发布'; attempts=$((attempts + 1))
        if [ "${XM_ARGO_SKIP_DNS_VERIFY:-0}" = 1 ] || argo_domain_resolvable "$domain" "$deadline"; then
          printf '%s' "$domain"; return 0
        fi
        if [ "$warned" = 0 ]; then
          print_warn "临时域名 $domain 已注册边缘连接，DNS 尚未发布；在总计 $timeout 秒期限内继续核验。"
          warned=1
        fi
        delay=2
      fi
    fi
    now="$(argo_clock_seconds)"; remaining=$((deadline - now))
    [ "$remaining" -gt 0 ] || break
    [ "$delay" -le "$remaining" ] || delay=$remaining
    sleep "$delay"
  done
  print_warn "Argo 就绪等待超时（总期限 ${timeout}s，阶段：$phase，DNS 核验 ${attempts} 次）。"
  return 1
}

argo_backoff_delay() {
  local fail_count="$1"
  local delay=1 i
  for ((i = 1; i < fail_count && delay < 1800; i++)); do
    delay=$((delay * 2))
  done
  [ "${delay}" -gt 1800 ] && delay=1800
  printf '%s' "${delay}"
}

argo_edge_ip_version() {
  local has4 has6
  # 边缘 IP 族选择：优先 IPv4。很多 VPS 有公网 IPv6 地址和默认路由，但上游 IPv6
  # 实际不通；cloudflared 的 auto 会优先 IPv6，表现为预检查失败/不注册/Argo 530。
  # IPv4 可用时固定 4；仅 IPv6 的主机才用 6。可用 XM_CLOUDFLARED_EDGE_IP_VERSION
  # 显式覆盖（auto/4/6）。
  if [ -n "${XM_CLOUDFLARED_EDGE_IP_VERSION:-}" ]; then
    case "${XM_CLOUDFLARED_EDGE_IP_VERSION}" in
      4|6|auto) printf '%s' "${XM_CLOUDFLARED_EDGE_IP_VERSION}"; return 0 ;;
    esac
  fi

  # 本机有全局 IPv4 就直接走 IPv4 边缘，不依赖外部 ipify（部分 VPS 无法访问，
  # 会把双栈误判为单栈/auto；而 auto 在 IPv6 路由坏掉时又优先 IPv6）。
  if command_exists ip && ip -4 addr show scope global 2>/dev/null | grep -q 'inet '; then
    printf '4'
    return 0
  fi

  has4=false
  has6=false
  has_public_ipv4 && has4=true
  has_public_ipv6 && has6=true

  if [ "${has4}" = "true" ]; then
    if probe_edge_family "4"; then
      printf '4'
    else
      print_warn "IPv4 边缘（region1.v2.argotunnel.com）不可达，本机有 IPv4，保持 IPv4 边缘。"
      printf '4'
    fi
    return 0
  fi
  if [ "${has6}" = "true" ]; then
    if probe_edge_family "6"; then
      printf '6'
    else
      print_warn "IPv6 边缘（region1.v2.argotunnel.com）不可达，本机无 IPv4，保持 IPv6 边缘。"
      printf '6'
    fi
    return 0
  fi
  printf 'auto'
}

# 探测 Cloudflare 边缘注册服务（region1.v2.argotunnel.com:443）在指定 IP 族的可达性。
# 该端点并非 HTTP 站点：curl -f 对待 TLS 握手失败会误判为不可达（HTTPS GET 语义错误，
# 实际 TCP/TLS 均可达，属正常拒绝）。改为协议无关的 TCP 层连接测试：按目标族解析出
# 地址后直接建立 TCP 连接。优先解析族内地址 + bash /dev/tcp（不依赖 nc 的 -4/-6，BusyBox
# nc 不支持族参数）；getent 无族参数（部分 busybox）时以 curl 双保险回退。
probe_edge_family() {
  local fam="$1"
  local ip
  # Bash /dev/tcp 不支持 IPv6 字面量（含冒号会语法报错），IPv6 族改走 curl --ipv6 探测。
  if [ "${fam}" = "6" ]; then
    if command_exists curl; then
      local code=""
      code="$(curl -s --ipv6 --connect-timeout 4 --max-time 6 -o /dev/null -w '%{http_code}' \
        "https://region1.v2.argotunnel.com/" 2>/dev/null || true)"
      [[ "${code}" =~ ^[1-5][0-9]{2}$ ]] && return 0
    fi
    if command_exists nc; then
      timeout 4 nc -6 -z -w 3 region1.v2.argotunnel.com 443 >/dev/null 2>&1 && return 0
    fi
    return 1
  fi
  # getent ahostsv4 返回"族内全部地址 STREAM/PROTO"行，取首个地址
  ip="$(getent "ahostsv${fam}" region1.v2.argotunnel.com 2>/dev/null | awk 'NR==1{print $1}' || true)"
  if [ -n "${ip}" ] && [[ "${ip}" != *:* ]]; then
    if command_exists timeout; then
      timeout 4 bash -c "exec 3<>/dev/tcp/${ip}/443" >/dev/null 2>&1
    else
      bash -c "exec 3<>/dev/tcp/${ip}/443" >/dev/null 2>&1
    fi
    return $?
  fi
  # getent 无族参数：退化为不限族的 TCP 握手探测（仅诊断用，不影响已锁定返回族）
  if command_exists nc; then
    timeout 4 nc -z -w 3 region1.v2.argotunnel.com 443 >/dev/null 2>&1
    return $?
  fi
  command_exists curl && curl -fsS --max-time 4 "https://region1.v2.argotunnel.com" >/dev/null 2>&1
}

# 仅跟随公开 Release 网页重定向，不调用 GitHub REST/GraphQL API。
# 网页不提供可信资产摘要：只返回版本；安装器仍按固定摘要回退。
cloudflared_latest_info() {
  local resolved tag
  resolved="$(curl -fsSL --retry 1 --connect-timeout 10 --max-time 30 \
    -o /dev/null -w '%{url_effective}' "https://github.com/cloudflare/cloudflared/releases/latest" 2>/dev/null)" || return 1
  if [[ "$resolved" =~ ^https://github\.com/cloudflare/cloudflared/releases/tag/([0-9]{4}\.[0-9]+\.[0-9]+)$ ]]; then
    tag="${BASH_REMATCH[1]}"
    printf '%s ' "$tag"
    return 0
  fi
  return 1
}

cloudflared_latest_version() {
  local info
  info="$(cloudflared_latest_info "${1:-}" 2>/dev/null || true)"
  [ -n "${info}" ] || return 1
  printf '%s' "${info%% *}"
}

cloudflared_latest_digest() {
  local asset="$1" info digest
  info="$(cloudflared_latest_info "${asset}" 2>/dev/null || true)"
  [ -n "${info}" ] || return 1
  digest="${info#* }"
  [ -n "${digest}" ] || return 1
  printf '%s' "${digest}"
}

# ---- cloudflared 通道解析（latest 跟随官方最新，pin 严格固定） ----
cloudflared_pin_cache_file() {
  printf '%s/cloudflared-pin.env' "${BASE_DIR}"
}

# 解析官方最新 tag：只走 git 协议，不调用 GitHub REST/GraphQL API。
cloudflared_latest_tag() {
  local out tag
  command_exists git || return 1
  out="$(timeout 25 git ls-remote --tags --refs https://github.com/cloudflare/cloudflared 2>/dev/null)" || return 1
  tag="$(printf '%s\n' "$out" |
    sed -n 's#.*refs/tags/\([0-9]\{4\}\.[0-9]\{1,\}\.[0-9]\{1,\}\)$#\1#p' |
    sort -V | tail -n 1)"
  [ -n "$tag" ] || return 1
  printf '%s' "$tag"
}

# 读取本地 pin 缓存中某版本某架构的摘要；缓存只记录我们自己下载并计算过的值。
cloudflared_cached_digest() {
  local version="$1" arch="$2" file line
  file="$(cloudflared_pin_cache_file)"
  [ -r "$file" ] || return 1
  while IFS= read -r line; do
    case "$line" in
      "digest $version $arch "*) printf '%s' "${line##* }"; return 0 ;;
    esac
  done <"$file"
  return 1
}

# 记录摘要（同一 version+arch 覆盖，其他行保留）。
cloudflared_record_digest() {
  local version="$1" arch="$2" digest="$3" file tmp directory
  [[ "$version" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] || return 1
  case "$arch" in amd64|arm64|armv7|armv6) ;; *) return 1 ;; esac
  [[ "$digest" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
  file="$(cloudflared_pin_cache_file)" || return 1
  [ -n "$file" ] || return 1
  directory="$(dirname "$file")" || return 1
  mkdir -p "$directory" || return 1
  tmp="$(mktemp "$directory/.cloudflared-pin.XXXXXX")" || return 1
  if [ -r "$file" ]; then
    if ! awk -v v="$version" -v a="$arch" '!($1 == "digest" && $2 == v && $3 == a)' "$file" >"$tmp"; then
      rm -f "$tmp"; return 1
    fi
  fi
  if ! printf 'digest %s %s %s\n' "$version" "$arch" "$digest" >>"$tmp" ||
     ! chmod 0644 "$tmp" || ! mv -f "$tmp" "$file"; then
    rm -f "$tmp"; return 1
  fi
  return 0
}

cloudflared_installed_version() {
  local out
  if [ ! -x "${CLOUDFLARED_BIN}" ]; then
    printf '未安装（仅 Argo 节点需要）'
    return 0
  fi
  if [ -n "${CLOUDFLARED_VERSION_CACHE:-}" ]; then
    printf '%s' "${CLOUDFLARED_VERSION_CACHE}"
    return 0
  fi
  if command_exists timeout; then
    out="$(timeout 5 "${CLOUDFLARED_BIN}" version 2>/dev/null | head -n 1 || true)"
  else
    out="$("${CLOUDFLARED_BIN}" version 2>/dev/null | head -n 1 || true)"
  fi
  CLOUDFLARED_VERSION_CACHE="${out#cloudflared version }"
  printf '%s' "${CLOUDFLARED_VERSION_CACHE}"
}

cleanup_argo_pid() {
  local pid_file="$1"
  kill_pid_file "$pid_file"
}

stop_argo_node() {
  local tag="$1"
  kill_pid_file "${BASE_DIR}/runtime/${tag}.pid" "${CLOUDFLARED_BIN}"
}

# XR-12：cloudflared 启动参数（边缘 IPv4、HTTP/2、内存上限）原先散落三份实现，
# 任一处漏改就会出现"同一台机器两种行为"。统一从这里启动，调用方只负责
# 传日志、token（可选）与隧道子参数；PID 通过 CLOUDFLARED_LAST_PID 回传。
launch_cloudflared() {
  local log_file="$1" token="$2"
  shift 2
  local mem_limit
  local -a env_prefix=() args=(tunnel --no-autoupdate --protocol http2 --edge-ip-version "$(argo_edge_ip_version)")
  [ -z "${token}" ] || env_prefix+=(TUNNEL_TOKEN="${token}")
  mem_limit="$(go_mem_limit_value argo 2>/dev/null || true)"
  [ -z "${mem_limit}" ] || env_prefix+=(GOMEMLIMIT="${mem_limit}")
  env_prefix+=(GOGC="$(go_gc_value "${mem_limit}")")
  args+=("$@")
  (
    close_inherited_lock_fd
    trap '' HUP
    exec env "${env_prefix[@]}" "${CLOUDFLARED_BIN}" "${args[@]}"
  ) >>"${log_file}" 2>&1 </dev/null &
  CLOUDFLARED_LAST_PID="$!"
}

# 快速隧道分配阶段的可重试失败签名：Cloudflare API 限流（429）或瞬时网络错误
# 表现为 "failed to request quick Tunnel" / "Too Many Requests"；空响应则让
# cloudflared 报 "failed to parse quick Tunnel ID"。已拿到域名、进入边缘注册或
# DNS 核验阶段的失败不在此重试，交给共享 deadline 与 DNS 核验处理。
argo_quick_retryable_failure() {
  local log_file="$1"
  grep -Eqi 'failed to (parse|request) quick Tunnel|[Tt]oo [Mm]any [Rr]equests' "${log_file}" 2>/dev/null
}

# Quick Tunnel 分配可在 API 429/连接抖动后自愈，也可返回不含 id 的空响应。
# 仅对这类分配前失败重试：默认最多 5 次尝试，退避 2→4→8→16 秒（可由
# XM_ARGO_QUICK_MAX_ATTEMPTS / XM_ARGO_QUICK_RETRY_DELAY 覆盖），总时长仍受
# 调用方唯一的就绪 deadline 约束；退避被压缩到剩余期限前 1 秒以保留最后一次机会。
start_quick_argo_verified() {
  local log_file="$1" pid_file="$2" port="$3" timeout="${4:-60}"
  local deadline now remaining attempt=0 domain pid wait_s
  local max_attempts="${XM_ARGO_QUICK_MAX_ATTEMPTS:-5}" retry_delay="${XM_ARGO_QUICK_RETRY_DELAY:-2}"
  [[ "${max_attempts}" =~ ^[1-9][0-9]*$ ]] || max_attempts=5
  [[ "${retry_delay}" =~ ^[1-9][0-9]*$ ]] || retry_delay=2
  now="$(argo_clock_seconds)"; deadline=$((now + timeout))
  while :; do
    now="$(argo_clock_seconds)"; remaining=$((deadline - now))
    [ "$remaining" -gt 0 ] || return 1
    attempt=$((attempt + 1))
    : >"$log_file"
    launch_cloudflared "$log_file" '' --url "http://127.0.0.1:${port}"
    pid="$CLOUDFLARED_LAST_PID"
    write_pid_file "$pid_file" "$pid" || return 1
    if domain="$(wait_for_trycloudflare_domain_verified "$log_file" "$remaining" 1 "$pid")"; then
      printf '%s' "$domain"; return 0
    fi
    cleanup_argo_pid "$pid_file" || return 1
    [ "$attempt" -lt "$max_attempts" ] || return 1
    argo_quick_retryable_failure "$log_file" || return 1
    cp -- "$log_file" "${log_file}.attempt-${attempt}" || return 1
    now="$(argo_clock_seconds)"; remaining=$((deadline - now))
    [ "$remaining" -gt 1 ] || return 1
    wait_s="${retry_delay}"
    [ "${wait_s}" -lt "${remaining}" ] || wait_s=$((remaining - 1))
    [ "${wait_s}" -ge 1 ] || return 1
    print_warn "临时隧道分配暂时失败（第 ${attempt}/${max_attempts} 次，剩余 ${remaining}s），${wait_s}s 后重试。"
    sleep "${wait_s}"
    retry_delay=$((retry_delay * 2))
    [ "${retry_delay}" -le 30 ] || retry_delay=30
  done
}

# A core/config restart need not reallocate an otherwise unchanged Quick Tunnel.
# Verify the exact owned process, launch target, live executable bytes and the
# domain that this process registered before reusing its existing endpoint.
argo_quick_current() {
  local pid_file="$1" log_file="$2" port="$3" domain="$4" pid live_hash installed_hash arg prev='' target=0
  [ -n "$domain" ] && [ "$(parse_trycloudflare_domain "$log_file" 2>/dev/null)" = "$domain" ] || return 1
  grep -qF 'Registered tunnel connection' "$log_file" || return 1
  pid="$(read_pid_file "$pid_file" 2>/dev/null)" || return 1
  pid_matches_binary_or_alive "$pid" "$CLOUDFLARED_BIN" || return 1
  managed_proc_log "$pid" "$log_file" || return 1
  [ -r "/proc/$pid/cmdline" ] && [ -r "/proc/$pid/exe" ] || return 1
  while IFS= read -r -d '' arg; do
    if [ "$prev" = --url ] && [ "$arg" = "http://127.0.0.1:$port" ]; then target=1; fi
    prev="$arg"
  done <"/proc/$pid/cmdline"
  [ "$target" = 1 ] || return 1
  live_hash="$(sha256_file "/proc/$pid/exe")" && installed_hash="$(sha256_file "$CLOUDFLARED_BIN")" || return 1
  [ "$live_hash" = "$installed_hash" ]
}

start_argo_node() {
  local tag="$1"
  local mode port token log_file pid_file domain

  [ -x "${CLOUDFLARED_BIN}" ] || install_cloudflared_bin || return 1
  mode="$(node_value "$tag" "argo_mode")"
  port="$(node_value "$tag" "port")"
  log_file="${BASE_DIR}/logs/${tag}.cloudflared.log"
  pid_file="${BASE_DIR}/runtime/${tag}.pid"
  if [ "$mode" != token ]; then
    domain="$(node_value "$tag" endpoint_domain)"
    if argo_quick_current "$pid_file" "$log_file" "$port" "$domain"; then
      print_ok "复用已验证的临时 Argo 隧道（${domain}）。"
      return 0
    fi
  fi

  stop_argo_node "$tag" || return 1
  : >"${log_file}"
  chmod 600 "${log_file}"

  # token 模式的 endpoint_domain 是安装时提供的不变值：不得清空，
  # 否则每次服务重启后固定隧道链接会显示"尚未分配"（v0.2.18 回归）
  if [ "${mode}" != "token" ]; then
    # 启动前清空旧域名：临时隧道失败时分享链接不再显示失效地址
    json_set_field "${NODES_FILE}" "${tag}" "endpoint_domain" "" 2>/dev/null || true
  fi

  if [ "${mode}" = "token" ]; then
    token="$(secret_value "$tag" "argo_token")"
    # token 经环境变量传入，避免明文出现在进程命令行（ps 可见）
    launch_cloudflared "${log_file}" "${token}" run
    write_pid_file "${pid_file}" "${CLOUDFLARED_LAST_PID}"
    date +%s >"${BASE_DIR}/runtime/${tag}.started_at" 2>/dev/null || true
    # L13：token 模式下 cloudflared 全程静默（无 trycloudflare 域名可展示），
    # 对 endpoint_domain:443 快速探测一次给安装者即时反馈；刚启动时公网解析未就绪
    # 属正常，仅告警不阻断。
    if domain="$(node_value "$tag" "endpoint_domain" 2>/dev/null || true)" && [ -n "${domain}" ] && probe_tcp_port "${domain}" 443 3; then
      print_ok "Argo 固定隧道已启动（${domain}:443 可达）。"
    else
      print_warn "Argo 固定隧道进程已拉起${domain:+（域名 ${domain}）}，尚未通过本地 443 探测——公网发布可能需要数十秒，稍后可运行 status 复核。"
    fi
    return 0
  fi

  # 等待域名出现且确认公共 DNS 已发布（DoH 核验，防"看似成功实则不可解析"）；
  # 分配接口的短暂错误也共享同一个 60s 总期限。
  if domain="$(start_quick_argo_verified "${log_file}" "${pid_file}" "${port}" 60)"; then
    if ! json_set_field "${NODES_FILE}" "${tag}" "endpoint_domain" "${domain}"; then
      cleanup_argo_pid "${pid_file}"
      return 1
    fi
  else
    cleanup_argo_pid "${pid_file}"
    json_set_field "${NODES_FILE}" "${tag}" "endpoint_domain" "" 2>/dev/null || true
    print_err "等待 ${tag} 的临时 Argo 域名超时（含 DNS 发布确认）。"
    return 1
  fi
}

restart_all_argo_nodes() {
  # 9.3:jq 批量化——一次 bulk 拿到全部 (tag, protocol)，替代逐 tag node_value
  # node_meta_bulk 输出 4 列(key/protocol/port/argo_mode)：用占位列吸收多余字段，
  # 否则尾列拼接进 protocol 导致永远匹配不上 vless-argo（F-09）
  local tag protocol _port _argo metadata status=0
  metadata="$(node_meta_bulk)" || return 1
  while IFS=$'\t' read -r tag protocol _port _argo; do
    [ -n "${tag}" ] || continue
    case "${protocol}" in *-argo) ;; *) continue ;; esac
    # 尝试其余隧道，同时把任一失败传回事务验收。
    start_argo_node "$tag" || { print_warn "Argo 隧道 ${tag} 启动失败。"; status=1; }
  done <<<"$metadata"
  return "$status"
}
