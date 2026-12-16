#!/usr/bin/env bash
# 数据面就绪自检：XM_READINESS_RETRIES 必须统一生效，默认值覆盖慢机冷启动。
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
source "$ROOT/lib/service.sh"
NODES_FILE="$T/nodes.json"; : >"$NODES_FILE"
print_ok() { printf 'OK %s\n' "$*"; }
print_err() { printf 'ERR %s\n' "$*"; }
print_info() { printf 'INFO %s\n' "$*"; }
sleep() { printf '%s\n' "$1" >>"$T/sleeps"; }
node_meta_bulk() {
  printf 'reality\tvless-reality\t2083\t\nargo\tvless-xhttp-argo\t2084\ttemp\n'
}
tcp_probeable_node_count() { printf '2'; }
probe_tcp_port() {
  local host="$1" port="$2" timeout="$3" n=0
  [ ! -f "$T/count.$port" ] || n="$(cat "$T/count.$port")"
  n=$((n + 1))
  printf '%s' "$n" >"$T/count.$port"
  [ "$timeout" = 1 ] && [ "$host" = 127.0.0.1 ]
  [ "$n" -ge "${success_at:-1}" ]
}
calls() { cat "$T/count.$1" 2>/dev/null || printf '0'; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
reset() { rm -f "$T"/count.*; : >"$T/sleeps"; }

# 默认：10 次尝试（旧实现硬编码 3 次，慢机第 4-10 次才绑定就绪会被误判失败）。
reset; success_at=10; unset XM_READINESS_RETRIES
out="$(verify_data_plane_ready)" || fail default-should-pass-on-tenth-attempt
if [ "$(calls 2083)" != 10 ] || [ "$(calls 2084)" != 10 ]; then fail default-attempt-count; fi
[ "$(wc -l <"$T/sleeps" | tr -d ' ')" = 9 ] || fail default-sleep-count
printf '%s' "$out" | grep -qF '数据面就绪：2 个 TCP 入站端口可探测。' || fail default-ready-message
printf 'PASS default readiness waits up to 10 attempts for slow cold starts\n'

# 显式 XM_READINESS_RETRIES=2：第 3 次才就绪必须失败（旧硬编码 3 会误放行）。
reset; success_at=3; export XM_READINESS_RETRIES=2
if out="$(verify_data_plane_ready 2>&1)"; then fail env-limit-not-honored; fi
if [ "$(calls 2083)" != 2 ] || [ "$(calls 2084)" != 2 ]; then fail env-attempt-count; fi
[ "$(wc -l <"$T/sleeps" | tr -d ' ')" = 1 ] || fail env-sleep-count
printf '%s' "$out" | grep -qF '数据面就绪自检失败' || fail env-error-message
printf '%s' "$out" | grep -qF '端口：2083 2084' || fail env-error-ports
printf 'PASS XM_READINESS_RETRIES is honored by verify_data_plane_ready\n'

# 显式 XM_READINESS_RETRIES=1：失败后不会多等一秒。
reset; success_at=2; export XM_READINESS_RETRIES=1
if verify_data_plane_ready >/dev/null 2>&1; then fail single-attempt-should-fail; fi
if [ "$(calls 2083)" != 1 ] || [ "$(wc -l <"$T/sleeps" | tr -d ' ')" != 0 ]; then fail no-final-sleep; fi
printf 'PASS failed final attempt does not sleep an extra second\n'

# 非法值回退默认 10 次。
reset; success_at=10; export XM_READINESS_RETRIES=abc
verify_data_plane_ready >/dev/null 2>&1 || fail invalid-env-fallback
[ "$(calls 2083)" = 10 ] || fail invalid-env-attempts
printf 'PASS invalid XM_READINESS_RETRIES falls back to the 10-attempt default\n'

# 单节点走串行分支，重试次数一致。
reset; success_at=2; unset XM_READINESS_RETRIES
node_meta_bulk() { printf 'only\tvless-reality\t2083\t\n'; }
tcp_probeable_node_count() { printf '1'; }
verify_data_plane_ready >/dev/null 2>&1 || fail single-node-ready
if [ "$(calls 2083)" != 2 ] || [ "$(wc -l <"$T/sleeps" | tr -d ' ')" != 1 ]; then fail single-node-attempts; fi
printf 'PASS single-node sequential readiness uses the same retry budget\n'

echo "ALL PASS readiness-retry"
