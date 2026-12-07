#!/usr/bin/env bash
set -Eeuo pipefail

umask 077

# 统一调优标准（2026-11-26）：
#   - 内存 <256MB：TCP 缓冲 16MB；>=256MB：32MB
#   - tcp_mem 按内存推导：low=1/4 max、pressure=1/2 max、max=RAM/4，上限 128MB
#   - tcp_wmem/tcp_rmem 默认 256KB，上限跟随内存档位
#   - fq quantum=18028 / initial_quantum=90140
#   - 不做测速/延迟推断/带宽档位：参数可重复、无网络依赖
NET_TUNE_FQ_QUANTUM="${NET_TUNE_FQ_QUANTUM:-18028}"
NET_TUNE_FQ_INITIAL_QUANTUM="${NET_TUNE_FQ_INITIAL_QUANTUM:-90140}"
NET_TUNE_TCP_LIMIT_OUTPUT_BYTES="${NET_TUNE_TCP_LIMIT_OUTPUT_BYTES:-4194304}"
NET_TUNE_SYSCTL_FILE="${NET_TUNE_SYSCTL_FILE:-/etc/sysctl.d/99-xray-manager-net-tune.conf}"
NET_TUNE_BUFFER_SMALL_MB=16
NET_TUNE_BUFFER_LARGE_MB=32
NET_TUNE_BUFFER_THRESHOLD_KB=262144
NET_TUNE_SOCKET_DEFAULT_BYTES=262144
NET_TUNE_TCP_MEM_MAX_CAP_BYTES=134217728

go_gc_requested() {
  [ "$(manager_env_or_setting "go_gc")" = "off" ] && return 0
  return 1
}

go_gc_value() {
  local limit="${1:-}" mb
  # Every caller has already computed its role's GOMEMLIMIT. Keep this policy
  # in step with that pool instead of re-probing cgroups for each environment.
  if [[ "${limit}" =~ ^([1-9][0-9]{0,8})MiB$ ]]; then
    mb="${BASH_REMATCH[1]}"
    if go_gc_requested; then printf 'off'
    elif [ "${mb}" -lt 128 ]; then printf '50'
    else printf '100'; fi
  else
    # Disabling collection without a finite memory limit permits unbounded
    # growth. An unknown budget keeps the Go runtime's standard target.
    printf '100'
  fi
}

net_tune_requested() {
  case "$(manager_env_or_setting "net_tune")" in
  1 | on | yes | true) return 0 ;;
  *) return 1 ;;
  esac
}

net_tune_number() {
  local key="$1"
  local default="$2"
  local value
  value="$(manager_env_or_setting "${key}" "")"
  if [[ "${value}" =~ ^[0-9]+$ ]]; then
    value="${value#"${value%%[!0]*}"}"
    if [ -n "${value}" ]; then printf '%s' "${value}"; return 0; fi
  fi
  printf '%s' "${default}"
}

net_tune_mem_kb() {
  local value="${NET_TUNE_MEM_KB:-}"
  if [[ "${value}" =~ ^[0-9]+$ ]]; then
    # Strip leading zeroes before the result is used in Bash arithmetic;
    # otherwise values such as 000512000 can be interpreted as octal.
    value="${value#"${value%%[!0]*}"}"
    if [ -n "${value}" ]; then printf '%s' "${value}"; return 0; fi
  fi
  # Reuse the shared cgroup-aware hard capacity when available. A host's RAM
  # can be far larger than the container that owns these socket allocations.
  if declare -F effective_memory_kb >/dev/null; then
    value="$(effective_memory_kb 2>/dev/null || true)"
    if [[ "${value}" =~ ^[0-9]+$ ]]; then
      value="${value#"${value%%[!0]*}"}"
      if [ -n "${value}" ]; then printf '%s' "${value}"; return 0; fi
    fi
  fi
  awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || printf '0'
}

net_tune_buffer_mb() {
  local value mem_kb
  value="$(manager_env_or_setting "net_tune_buffer_mb" "")"
  if [[ "${value}" =~ ^[0-9]+$ ]]; then
    value="${value#"${value%%[!0]*}"}"
    if [ -n "${value}" ]; then
      # net.core.{r,w}mem_max is a signed-int sysctl on supported kernels.
      # Keep byte conversion in range while preserving all valid prior values.
      if [ "${#value}" -gt 4 ] || { [ "${#value}" -eq 4 ] && [ "${value}" -gt 2047 ]; }; then value=2047; fi
      printf '%s' "${value}"
      return 0
    fi
  fi
  mem_kb="$(net_tune_mem_kb)"
  if [[ "${mem_kb}" =~ ^[0-9]+$ ]] &&
     { [ "${#mem_kb}" -lt "${#NET_TUNE_BUFFER_THRESHOLD_KB}" ] ||
       { [ "${#mem_kb}" -eq "${#NET_TUNE_BUFFER_THRESHOLD_KB}" ] && [ "${mem_kb}" -lt "${NET_TUNE_BUFFER_THRESHOLD_KB}" ]; }; }; then
    printf '%s' "${NET_TUNE_BUFFER_SMALL_MB}"
  else
    printf '%s' "${NET_TUNE_BUFFER_LARGE_MB}"
  fi
}

# tcp_mem 使用「页」为单位，返回 low pressure max。
net_tune_tcp_mem_pages() {
  local mem_kb page_size pages max_pages cap_pages floor_pages low pressure
  mem_kb="$(net_tune_mem_kb)"
  [[ "${mem_kb}" =~ ^[0-9]+$ ]] || mem_kb=262144
  mem_kb="${mem_kb#"${mem_kb%%[!0]*}"}"
  [ -n "${mem_kb}" ] || mem_kb=262144
  page_size="$(getconf PAGESIZE 2>/dev/null || printf '4096')"
  [[ "${page_size}" =~ ^[0-9]+$ ]] && [ "${page_size}" -gt 0 ] || page_size=4096
  cap_pages=$((NET_TUNE_TCP_MEM_MAX_CAP_BYTES / page_size))
  floor_pages=$((16 * 1024 * 1024 / page_size))
  # At 512 MiB of RAM the configured one-quarter TCP budget reaches its cap.
  # Compare before multiplying so bogus/extreme memory overrides cannot wrap
  # Bash's signed arithmetic; ordinary values retain the same page formula.
  if [ "${#mem_kb}" -gt 6 ] || { [ "${#mem_kb}" -eq 6 ] && [ "${mem_kb}" -ge 524288 ]; }; then
    max_pages="${cap_pages}"
  else
    pages=$((10#${mem_kb} * 1024 / page_size))
    [ "${pages}" -gt 0 ] || pages=262144
    max_pages=$((pages / 4))
  fi
  [ "${max_pages}" -gt "${cap_pages}" ] && max_pages="${cap_pages}"
  [ "${max_pages}" -lt "${floor_pages}" ] && max_pages="${floor_pages}"
  low=$((max_pages / 4))
  pressure=$((max_pages / 2))
  [ "${low}" -lt 1 ] && low=1
  [ "${pressure}" -le "${low}" ] && pressure=$((low + 1))
  printf '%s %s %s' "${low}" "${pressure}" "${max_pages}"
}

net_tune_values() {
  local buffer_mb
  NET_TUNE_FQ_QUANTUM="$(net_tune_number "net_tune_fq_quantum" "${NET_TUNE_FQ_QUANTUM}")"
  NET_TUNE_FQ_INITIAL_QUANTUM="$(net_tune_number "net_tune_fq_initial_quantum" "${NET_TUNE_FQ_INITIAL_QUANTUM}")"
  buffer_mb="$(net_tune_buffer_mb)"
  NET_TUNE_BUFFER_MB="${buffer_mb}"
  NET_TUNE_TCP_RMEM_MAX=$((buffer_mb * 1024 * 1024))
  NET_TUNE_TCP_WMEM_MAX=$((buffer_mb * 1024 * 1024))
  NET_TUNE_TCP_MEM="$(net_tune_tcp_mem_pages)"
  NET_TUNE_TCP_LIMIT_OUTPUT_BYTES="$(net_tune_number "net_tune_tcp_limit_output_bytes" "${NET_TUNE_TCP_LIMIT_OUTPUT_BYTES}")"
}

# 默认路由网卡；IPv4 无默认路由时回退 IPv6（IPv6-only 机器同样能调 fq）。
net_tune_default_iface() {
  local iface=""
  command_exists ip || return 1
  iface="$(ip route show default 2>/dev/null | awk 'NR==1 {for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}')"
  if [ -z "${iface}" ]; then
    iface="$(ip -6 route show default 2>/dev/null | awk 'NR==1 {for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}')"
  fi
  [ -n "${iface}" ] || return 1
  printf '%s' "${iface}"
}

net_tune_mtu() {
  local value
  value="$(manager_env_or_setting "net_tune_mtu" "")"
  if [[ "${value}" =~ ^[0-9]+$ ]] && [ "${value}" -ge 576 ] && [ "${value}" -le 9000 ]; then
    printf '%s' "${value}"
  fi
}

# Runtime values are journaled before mutation. No shared boot configuration is overwritten.
net_tune_state_dir() { printf '%s' "${NET_TUNE_STATE_DIR:-$BASE_DIR/network-tune}"; }
net_tune_state_file() { printf '%s/state.json' "$(net_tune_state_dir)"; }
net_tune_state_prepare() {
  local dir path owner mode
  dir="$(net_tune_state_dir)"; path="$dir"
  # A relative single-component path can make dirname return itself forever.
  # The default and all supported overrides are absolute state locations.
  [[ "$dir" == /* ]] || return 1
  while [ "$path" != / ]; do
    [ ! -L "$path" ] || return 1
    path="$(dirname "$path")"
  done
  mkdir -p "$dir" && chmod 0700 "$dir" || return 1
  path="$(net_tune_state_file)"
  [ ! -L "$path" ] || return 1
  if [ -e "$path" ]; then
    [ -f "$path" ] && [ "$(stat -c %h "$path")" = 1 ] || return 1
    owner="$(stat -c %u "$path")"; mode="$(stat -c %a "$path")"
    [ "$owner" = "$(id -u)" ] && [ "$((8#$mode & 0077))" = 0 ] || return 1
    jq -e '.format == 1 and (.items|type == "object")' "$path" >/dev/null || return 1
  else
    local tmp observed=''
    tmp="$(mktemp "$dir/.state.XXXXXX")" || return 1
    if command_exists tc; then
      local iface
      iface="$(net_tune_default_iface 2>/dev/null || true)"
      [ -z "$iface" ] || observed="$(tc qdisc show dev "$iface" 2>/dev/null || true)"
    fi
    jq -n --arg qdisc "$observed" '{format:1,observed_qdisc:$qdisc,items:{}}' >"$tmp" &&
      chmod 0600 "$tmp" && mv "$tmp" "$path" || { rm -f "$tmp"; return 1; }
  fi
}
net_tune_current() {
  case "$1" in
    sysctl) sysctl -n "$2" 2>/dev/null | awk '{$1=$1;print}' ;;
    mtu) ip -o link show dev "$2" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="mtu") {print $(i+1);exit}}' ;;
    *) return 1 ;;
  esac
}
net_tune_write() {
  case "$1" in
    sysctl) sysctl -w "$2=$3" >/dev/null 2>&1 ;;
    mtu) ip link set dev "$2" mtu "$3" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}
net_tune_record() {
  local kind="$1" key="$2" before="$3" after="$4" tmp state
  state="$(net_tune_state_file)"
  tmp="$(mktemp "$(net_tune_state_dir)/.state.XXXXXX")" || return 1
  jq --arg id "$kind:$key" --arg kind "$kind" --arg key "$key" --arg before "$before" --arg after "$after" \
    '.items[$id]={kind:$kind,key:$key,before:$before,after:$after}' "$state" >"$tmp" &&
    chmod 0600 "$tmp" && mv "$tmp" "$state" || { rm -f "$tmp"; return 1; }
}
net_tune_change() {
  local kind="$1" key="$2" desired="$3" current entry before after
  current="$(net_tune_current "$kind" "$key")" || return 0 # unsupported kernel key
  [ -n "$current" ] || return 0
  entry="$(jq -c --arg id "$kind:$key" '.items[$id] // empty' "$(net_tune_state_file)")" || return 1
  if [ -n "$entry" ]; then
    before="$(jq -r .before <<<"$entry")"; after="$(jq -r .after <<<"$entry")"
    if [ "$after" != "$desired" ] || { [ "$current" != "$before" ] && [ "$current" != "$after" ]; }; then
      print_warn "调优所有权冲突，保留当前值：$kind $key；请先检查并恢复原记录。"
      return 1
    fi
  else
    [ "$current" != "$desired" ] || return 0
    net_tune_record "$kind" "$key" "$current" "$desired" || return 1
  fi
  [ "$current" != "$desired" ] || return 0
  net_tune_write "$kind" "$key" "$desired" || return 1
  [ "$(net_tune_current "$kind" "$key")" = "$desired" ]
}
net_tune_plan_entries() {
  net_tune_values || return 1
  local key value iface mtu
  local -a entries=(
    net.core.wmem_max "$NET_TUNE_TCP_WMEM_MAX" net.core.rmem_max "$NET_TUNE_TCP_RMEM_MAX"
    net.core.wmem_default "$NET_TUNE_SOCKET_DEFAULT_BYTES" net.core.rmem_default "$NET_TUNE_SOCKET_DEFAULT_BYTES"
    net.core.default_qdisc fq
    net.ipv4.tcp_wmem "4096 $NET_TUNE_SOCKET_DEFAULT_BYTES $NET_TUNE_TCP_WMEM_MAX"
    net.ipv4.tcp_rmem "4096 $NET_TUNE_SOCKET_DEFAULT_BYTES $NET_TUNE_TCP_RMEM_MAX"
    net.ipv4.udp_wmem_min 16384 net.ipv4.udp_rmem_min 16384
    net.ipv4.tcp_mem "$NET_TUNE_TCP_MEM" net.ipv4.tcp_limit_output_bytes "$NET_TUNE_TCP_LIMIT_OUTPUT_BYTES"
    net.core.netdev_max_backlog 8192 net.core.somaxconn 4096 net.ipv4.tcp_max_syn_backlog 8192
    net.ipv4.tcp_fastopen 3 net.ipv4.tcp_mtu_probing 1 net.ipv4.tcp_tw_reuse 1
    net.ipv4.ip_local_port_range "10000 65535" net.ipv4.tcp_slow_start_after_idle 0
  )
  if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
    entries+=(net.ipv4.tcp_congestion_control bbr)
  fi
  local i
  for ((i=0; i<${#entries[@]}; i+=2)); do
    key="${entries[i]}"; value="${entries[i+1]}"
    printf 'sysctl\t%s\t%s\n' "$key" "$value"
  done
  mtu="$(net_tune_mtu)"; iface="$(net_tune_default_iface 2>/dev/null || true)"
  if [ -n "$mtu" ] && [ -n "$iface" ]; then printf 'mtu\t%s\t%s\n' "$iface" "$mtu"; fi
}
plan_network_tune() {
  local kind key desired current
  while IFS=$'\t' read -r kind key desired; do
    current="$(net_tune_current "$kind" "$key" 2>/dev/null || true)"
    printf '%s %s: %s -> %s\n' "$kind" "$key" "${current:-unsupported}" "$desired"
  done < <(net_tune_plan_entries)
  printf '%s\n' 'qdisc: 保留完整现有配置；不自动替换不可完整还原的根队列。' \
    'boot files: 不写入 sysctl.d 或 modules-load.d；历史文件无快照时保留。'
}
apply_network_tune() {
  case "${1:-}" in --dry-run|--plan) plan_network_tune; return ;; esac
  net_tune_requested || return 0
  [ "${XM_TEST_MODE:-0}" != 1 ] || return 0
  [ "$(id -u)" = 0 ] || return 1
  local kind key desired rc=0 took_lock=0
  if declare -F lock_owned_by_self >/dev/null && ! lock_owned_by_self; then
    acquire_lock || return 1; took_lock=1
  fi
  if ! net_tune_state_prepare; then
    print_err '无法安全写入调优快照，未修改内核。'
    [ "$took_lock" = 0 ] || release_lock
    return 1
  fi
  while IFS=$'\t' read -r kind key desired; do
    net_tune_change "$kind" "$key" "$desired" || rc=1
  done < <(net_tune_plan_entries)
  [ "$took_lock" = 0 ] || release_lock || rc=1
  if [ "$rc" = 0 ]; then _NET_TUNE_APPLIED=1; print_ok '网络调优已应用，原值记录可用于条件还原。'
  else print_warn '部分调优未应用；原值快照已保留。'; fi
  return "$rc"
}
restore_network_tune() {
  local dry=0 kind key before after current id tmp state rc=0 took_lock=0
  case "${1:-}" in --dry-run|--plan) dry=1 ;; esac
  state="$(net_tune_state_file)"
  if [ ! -f "$state" ]; then
    print_info '没有本版本的调优快照；不猜测或删除旧版 sysctl/modules-load 配置。'
    return 0
  fi
  [ ! -L "$state" ] || return 1
  if [ "$dry" = 0 ]; then
    if declare -F lock_owned_by_self >/dev/null && ! lock_owned_by_self; then
      acquire_lock || return 1; took_lock=1
    fi
    net_tune_state_prepare || { [ "$took_lock" = 0 ] || release_lock; return 1; }
  fi
  while IFS=$'\t' read -r id kind key before after; do
    current="$(net_tune_current "$kind" "$key" 2>/dev/null || true)"
    if [ "$current" != "$after" ] && [ "$current" != "$before" ]; then
      print_warn "保留外部修改：$kind $key 当前=$current，期望己方值=$after"
      rc=1; continue
    fi
    if [ "$dry" = 1 ]; then printf 'restore %s %s: %s -> %s\n' "$kind" "$key" "$current" "$before"; continue; fi
    if [ "$current" != "$before" ]; then
      net_tune_write "$kind" "$key" "$before" || { rc=1; continue; }
      [ "$(net_tune_current "$kind" "$key")" = "$before" ] || { rc=1; continue; }
    fi
    tmp="$(mktemp "$(net_tune_state_dir)/.state.XXXXXX")" || { rc=1; break; }
    jq --arg id "$id" 'del(.items[$id])' "$state" >"$tmp" && chmod 0600 "$tmp" && mv "$tmp" "$state" || {
      rm -f "$tmp"; rc=1; break;
    }
  done < <(jq -r '.items|to_entries[]|[.key,.value.kind,.value.key,.value.before,.value.after]|@tsv' "$state")
  if [ "$dry" = 0 ] && [ "$rc" = 0 ]; then rm -f "$state" || rc=1; _NET_TUNE_APPLIED=''; fi
  [ "$took_lock" = 0 ] || release_lock || rc=1
  return "$rc"
}
# Watchdog must not repeatedly replace a queue now managed by another administrator.
reapply_net_tune_qdisc() { return 0; }

net_tune_status() {
  local iface
  iface="$(net_tune_default_iface 2>/dev/null || true)"
  echo "------------------ BBR / TCP ------------------"
  sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc \
    net.core.rmem_max net.core.wmem_max net.core.rmem_default net.core.wmem_default \
    net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_mem \
    net.ipv4.tcp_limit_output_bytes net.ipv4.tcp_slow_start_after_idle \
    net.ipv4.tcp_fastopen net.ipv4.tcp_mtu_probing net.core.somaxconn \
    net.core.netdev_max_backlog 2>/dev/null || echo "(部分内核项不可用)"
  echo "------------------ fq qdisc -------------------"
  if [ -n "${iface}" ] && command_exists tc; then
    echo "网卡: ${iface}"
    tc qdisc show dev "${iface}" 2>/dev/null || echo "(无法读取)"
  else
    echo "(无 tc / 无法检测默认网卡)"
  fi
}

net_tune_display_values() {
  local iface mtu qdisc
  iface="$(net_tune_default_iface 2>/dev/null || printf '未检测到')"
  mtu="$(net_tune_mtu)"
  qdisc=""
  if [ -n "${iface}" ] && [ "${iface}" != "未检测到" ] && command_exists tc; then
    qdisc="$(tc qdisc show dev "${iface}" 2>/dev/null | head -n 1 || true)"
  fi
  printf '参数：fq quantum %s / initial_quantum %s；TCP 缓冲 %sMB；tcp_mem %s；limit_output %s 字节\n' \
    "$(hl_num "${NET_TUNE_FQ_QUANTUM}")" "$(hl_num "${NET_TUNE_FQ_INITIAL_QUANTUM}")" \
    "$(hl_num "${NET_TUNE_BUFFER_MB}")" "${NET_TUNE_TCP_MEM}" \
    "$(hl_num "${NET_TUNE_TCP_LIMIT_OUTPUT_BYTES}")"
  printf '网卡：%s | MTU：%s | qdisc：%s\n' \
    "${iface}" "${mtu:-保持系统默认}" "${qdisc:-不可用}"
}

net_tune_menu() {
  local choice
  while true; do
    net_tune_values
    print_header
    echo "BBR+FQ+统一网络调优（内存档位，无测速）"
    echo
    net_tune_display_values
    echo
    echo "1. 重新应用 BBR+FQ+TCP 缓冲"
    echo "2. 查看当前生效参数"
    echo "3. 只读查看变更计划"
    echo "4. 条件还原本版本调优"
    echo "0. 返回"
    echo
    read -r -p "请选择: " choice || return 0
    case "${choice}" in
    1)
      apply_network_tune
      pause_menu
      ;;
    2)
      echo
      net_tune_status
      echo
      pause_menu
      ;;
    3) plan_network_tune; pause_menu ;;
    4) restore_network_tune || print_warn "还原存在冲突，已保留记录。"; pause_menu ;;
    0) return 0 ;;
    *)
      print_warn "无效的选择。"
      sleep 1
      ;;
    esac
  done
}
