#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
. "$ROOT/lib/resources.sh"
export RESOURCE_PROC_ROOT="$T/proc" RESOURCE_DISABLE_OTHER_MANAGERS=1
mkdir -p "$T/proc/self" "$T/cg/parent/child"
printf 'MemTotal: 1048576 kB\n' >"$T/proc/meminfo"
printf '0::/parent/child\n' >"$T/proc/self/cgroup"
printf '1 0 0:1 / %s rw - cgroup2 cgroup rw\n' "$T/cg" >"$T/proc/self/mountinfo"
printf 'max\n' >"$T/cg/memory.max"
printf '268435456\n' >"$T/cg/parent/memory.max"
printf '536870912\n' >"$T/cg/parent/child/memory.max"
printf '67108864\n' >"$T/cg/parent/child/memory.high"
resource_probe
[ "$RESOURCE_CAPACITY_MB" = 256 ] && [ "$RESOURCE_HIGH_MB" = 64 ]
printf '134217728\n' >"$T/cg/parent/child/memory.max"
resource_probe; [ "$RESOURCE_CAPACITY_MB" = 128 ]
printf '1 0 0:1 /parent %s rw - cgroup2 cgroup rw\n' "$T/cg/parent" >"$T/proc/self/mountinfo"
resource_probe; [ "$RESOURCE_CAPACITY_MB" = 128 ]
printf '3:memory:/parent/child\n' >"$T/proc/self/cgroup"
printf '1 0 0:1 / %s rw - cgroup memory rw,memory\n' "$T/cg" >"$T/proc/self/mountinfo"
printf '9223372036854771712\n' >"$T/cg/memory.limit_in_bytes"
printf '134217728\n' >"$T/cg/parent/memory.limit_in_bytes"
printf '268435456\n' >"$T/cg/parent/child/memory.limit_in_bytes"
resource_probe; [ "$RESOURCE_CAPACITY_MB" = 128 ]
NODES_FILE="$T/nodes.json"; RESOURCE_NODE_FILES="$NODES_FILE:$T/other.json"
printf '{"a":{"protocol":"vless-ws-argo"},"b":{"protocol":"hy2"}}\n' >"$NODES_FILE"
printf '{"a":{"protocol":"vless-argo"},"b":{"protocol":"snell"}}\n' >"$T/other.json"
resource_budget
[ "$RESOURCE_ARGO_COUNT" = 2 ] && [ "$RESOURCE_AUX_COUNT" = 2 ] && [ "$RESOURCE_CORE_COUNT" = 2 ]
[ "$((RESOURCE_CORE_MB * RESOURCE_CORE_COUNT + RESOURCE_WORKER_MB * (RESOURCE_ARGO_COUNT + RESOURCE_AUX_COUNT) + RESOURCE_RESERVE_MB + RESOURCE_SUB_MB))" -le "$RESOURCE_CAPACITY_MB" ]
rm "$T/cg/parent/child/memory.limit_in_bytes"
resource_probe; [ -n "$RESOURCE_REASON" ] && [ "$RESOURCE_CAPACITY_MB" -le 256 ]
rm "$T/proc/self/mountinfo"
resource_probe; [ "$RESOURCE_CAPACITY_MB" = 256 ] && [ "$RESOURCE_HIERARCHY" = unknown ]
printf 'PASS resource regression: v1/v2 ancestors, subtree mount, pressure, shared budget, unreadable/unknown hierarchy\n'
