#!/usr/bin/env bash
# Read-only resource discovery. Fixture roots never affect production defaults.
# memory.high is pressure information, never a hard capacity limit.
resource_memory_snapshot() (
  local proc="${RESOURCE_PROC_ROOT:-/proc}" fs="${RESOURCE_FS_ROOT:-}" host effective pressure=0 kind=none membership=''
  local _id controllers path line left right root mount fstype opts candidate='' best=-1 dir stop value kb found=0 unreadable=0
  host="$(awk '/^MemTotal:/ {print $2; exit}' "$proc/meminfo" 2>/dev/null)" || host=''
  [[ "$host" =~ ^[1-9][0-9]*$ ]] || host=131072
  effective="$host"
  if [ -r "$proc/self/cgroup" ] && [ -r "$proc/self/mountinfo" ]; then
    while IFS=: read -r _id controllers path; do
      case ",$controllers," in
        ,,) [ "$kind" = v1 ] || { kind=v2; membership="$path"; } ;;
        *,memory,*) kind=v1; membership="$path"; break ;;
      esac
    done <"$proc/self/cgroup"
    if [[ "$membership" == /* && "$membership" != *'/../'* && "$membership" != */.. ]]; then
      while IFS= read -r line; do
        [[ "$line" == *' - '* ]] || continue
        left="${line%% - *}"; right="${line#* - }"
        read -r _ _ _ root mount _ <<<"$left"
        read -r fstype _ opts <<<"$right"
        if [ "$kind" = v2 ]; then [ "$fstype" = cgroup2 ] || continue
        else [ "$fstype" = cgroup ] && [[ ",$opts," == *,memory,* ]] || continue; fi
        root="$(printf '%b' "$root")"; mount="$(printf '%b' "$mount")"
        [[ "$mount" == /* && "$mount" != *$'\n'* && "$root" != *$'\n'* ]] || continue
        case "$membership" in
          "$root") path='' ;;
          "${root%/}/"*) path="${membership#"${root%/}"}" ;;
          /) path='' ;; # cgroup namespace root; mountinfo may show the host path
          *) continue ;;
        esac
        # Namespace membership may name a host-relative group that is not
        # visible below this mount; still inspect visible mount hard limits.
        [ -d "${fs}${mount%/}${path}" ] || { path=''; unreadable=1; }
        if [ "${#root}" -gt "$best" ]; then candidate="${fs}${mount%/}${path}"; stop="${fs}${mount%/}"; best="${#root}"; fi
      done <"$proc/self/mountinfo"
    fi
    if [ -n "$candidate" ]; then
      dir="$candidate"
      while :; do
        if [ "$kind" = v2 ]; then path=memory.max; else path=memory.limit_in_bytes; fi
        if [ -r "$dir/$path" ]; then
          found=1; value="$(cat "$dir/$path" 2>/dev/null)" || value=''
          # v1 unlimited values and values above the host capacity cannot constrain it.
          kb="$(awk -v v="$value" -v h="$effective" 'BEGIN {if(v ~ /^[0-9]+$/ && v>0 && v<h*1024) printf "%.0f",int(v/1024)}')"
          [ -z "$kb" ] || effective="$kb"
        else unreadable=1; fi
        if [ "$kind" = v2 ] && [ -r "$dir/memory.high" ]; then
          value="$(cat "$dir/memory.high" 2>/dev/null)" || value=''
          kb="$(awk -v v="$value" -v p="$pressure" 'BEGIN {if(v ~ /^[0-9]+$/ && v>0 && v<1152921504606846976 && (p==0 || v<p*1024)) printf "%.0f",int(v/1024)}')"
          [ -z "$kb" ] || pressure="$kb"
        fi
        [ "$dir" != "$stop" ] || break
        dir="${dir%/*}"
        case "$dir/" in "$stop/"*) ;; *) break ;; esac
      done
    fi
  fi
  if [ "$found" != 1 ]; then
    [ "$effective" -le 262144 ] || effective=262144
  fi
  [ "$effective" -gt 0 ] || effective=1
  printf 'host_kb=%s\neffective_kb=%s\npressure_kb=%s\nhierarchy=%s\npath=%s\n' "$host" "$effective" "$pressure" "$kind" "$membership"
  if [ "$found" = 1 ] && [ "$unreadable" = 0 ]; then printf 'status=visible\n'
  else printf 'status=unknown-or-partial\n'; fi
)

effective_memory_kb() {
  resource_memory_snapshot | awk -F= '$1=="effective_kb" {print $2}'
}

# Compatibility interface for the shared multi-manager budget.
resource_probe() {
  local key value status=unknown
  RESOURCE_HOST_MB=0 RESOURCE_CAPACITY_MB=0 RESOURCE_HIGH_MB=0
  RESOURCE_CGROUP_PATH=unknown RESOURCE_HIERARCHY=unknown RESOURCE_REASON=""
  while IFS='=' read -r key value; do
    case "$key" in
      host_kb) RESOURCE_HOST_MB=$((value / 1024)) ;;
      effective_kb) RESOURCE_CAPACITY_MB=$((value / 1024)) ;;
      pressure_kb) RESOURCE_HIGH_MB=$((value / 1024)) ;;
      hierarchy) RESOURCE_HIERARCHY="$value" ;;
      path) RESOURCE_CGROUP_PATH="$value" ;;
      status) status="$value" ;;
    esac
  done < <(resource_memory_snapshot)
  [ "$RESOURCE_HIERARCHY" != none ] || RESOURCE_HIERARCHY=unknown
  [ -n "$RESOURCE_CGROUP_PATH" ] || RESOURCE_CGROUP_PATH=unknown
  [ "$status" = visible ] || RESOURCE_REASON="memory hierarchy unknown or partially visible"
  [ "$RESOURCE_CAPACITY_MB" -gt 0 ] || RESOURCE_CAPACITY_MB=1
}

resource_component_counts() {
  RESOURCE_ARGO_COUNT=0 RESOURCE_AUX_COUNT=0 RESOURCE_CORE_COUNT=1
  local file counts argo aux nodes manager files="${RESOURCE_NODE_FILES:-${NODES_FILE:-/nonexistent}}"
  local -A seen=()
  if [ "${RESOURCE_DISABLE_OTHER_MANAGERS:-0}" != 1 ]; then
    files+=":/usr/local/etc/singbox-manager/nodes.json:/usr/local/etc/xray-manager/nodes.json:/usr/local/etc/mihomo-manager/nodes.json"
  fi
  local -a all_files=()
  IFS=: read -r -a all_files <<<"$files"
  for file in "${all_files[@]}"; do
    [ -n "$file" ] && [ -z "${seen[$file]:-}" ] || continue
    seen[$file]=1
    [ -r "$file" ] && command -v jq >/dev/null 2>&1 || continue
    manager=xray
    case "$file" in */singbox-manager/nodes.json) manager=singbox ;; */mihomo-manager/nodes.json) manager=mihomo ;; esac
    [ "$file" != "${NODES_FILE:-}" ] || manager="${RESOURCE_MANAGER:-$manager}"
    counts="$(jq -er --arg manager "$manager" 'select(type == "object") | [(length),
      ([.[] | select((.protocol // "") | test("argo"))] | length),
      ([.[] | select(.protocol == "otter" or ($manager == "xray" and (.protocol == "tuic-v5" or .protocol == "hy2" or .protocol == "snell")) or ($manager == "mihomo" and .protocol == "snell"))] | length)] | @tsv' "$file" 2>/dev/null)" || continue
    IFS=$'	' read -r nodes argo aux <<<"$counts"
    if [ "$file" != "${NODES_FILE:-}" ] && [ "$nodes" -gt 0 ]; then RESOURCE_CORE_COUNT=$((RESOURCE_CORE_COUNT + 1)); fi
    RESOURCE_ARGO_COUNT=$((RESOURCE_ARGO_COUNT + argo)); RESOURCE_AUX_COUNT=$((RESOURCE_AUX_COUNT + aux))
  done
}

resource_budget() {
  resource_probe || return 1
  resource_component_counts || return 1
  local total="$RESOURCE_CAPACITY_MB" weight available pool_pct="${RESOURCE_POOL_PCT:-75}"
  RESOURCE_RESERVE_MB=$((total / 4)); [ "$RESOURCE_RESERVE_MB" -ge 24 ] || RESOURCE_RESERVE_MB=24
  # Subscription + non-Go overhead are reserved once for the whole managed stack.
  RESOURCE_SUB_MB=$((8 * RESOURCE_CORE_COUNT)); available=$((total - RESOURCE_RESERVE_MB - RESOURCE_SUB_MB))
  [ "$available" -gt 0 ] || { RESOURCE_REASON="capacity too small for managed processes"; return 1; }
  [[ "$pool_pct" =~ ^[1-9][0-9]?$ ]] && [ "$pool_pct" -le 85 ] || return 2
  [ "$available" -le "$((total * pool_pct / 100))" ] || available=$((total * pool_pct / 100))
  weight=$((4 * RESOURCE_CORE_COUNT + RESOURCE_ARGO_COUNT + RESOURCE_AUX_COUNT + 1))
  RESOURCE_WORKER_MB=$((available / weight)); RESOURCE_CORE_MB=$((RESOURCE_WORKER_MB * 4))
  [ "$RESOURCE_WORKER_MB" -gt 0 ] || { RESOURCE_REASON="too many components for capacity"; return 1; }
}

resource_go_limit_mb() {
  resource_budget || return 1
  case "${1:-core}" in core) printf '%s' "$RESOURCE_CORE_MB" ;; *) printf '%s' "$RESOURCE_WORKER_MB" ;; esac
}

resource_print_diagnostics() {
  resource_budget || { printf 'resource: unknown (%s)\n' "${RESOURCE_REASON:-probe failed}"; return 1; }
  printf '内存: 宿主=%s MiB 有效硬上限=%s MiB 压力阈值=%s MiB\n' "$RESOURCE_HOST_MB" "$RESOURCE_CAPACITY_MB" "$RESOURCE_HIGH_MB"
  printf '控制组: %s %s\n' "$RESOURCE_HIERARCHY" "$RESOURCE_CGROUP_PATH"
  printf '总预算: 系统预留=%s 订阅=%s 每核心=%s 每侧车=%s MiB; Argo=%s 其他侧车=%s\n' "$RESOURCE_RESERVE_MB" "$RESOURCE_SUB_MB" "$RESOURCE_CORE_MB" "$RESOURCE_WORKER_MB" "$RESOURCE_ARGO_COUNT" "$RESOURCE_AUX_COUNT"
  [ -z "$RESOURCE_REASON" ] || printf '资源诊断: %s\n' "$RESOURCE_REASON"
  local proc="${RESOURCE_PROC_ROOT:-/proc}"
  if [ -r "$proc/pressure/memory" ]; then printf '内存 PSI: '; head -n 2 "$proc/pressure/memory"; fi
}
