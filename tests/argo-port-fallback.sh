#!/usr/bin/env bash
# 自动安装规格：Argo 本地端口的显式值语义与默认 8001 冲突回退。
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
source "$ROOT/lib/node-spec.sh"
env_var() { local k="$1"; printf '%s' "${!k:-}"; }
print_warn() { printf '%s\n' "$*" >&2; }
print_err() { printf '%s\n' "$*" >&2; }
OCCUPIED=","
port_available() { case "${OCCUPIED}" in *",$1,"*) return 1 ;; *) return 0 ;; esac; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
reset_env() { unset argo argo_pt argo_transport OCCUPIED; OCCUPIED=","; }

reset_env; export argo=1; OCCUPIED=",8001,"
out="$(auto_collect_specs 2>"$T/warn")" || fail default-fallback-rc
[ "$out" = 'vless-xhttp-argo 8002' ] || fail "default fallback got: $out"
grep -qF '默认 Argo 本地端口 8001 已被占用，改用 8002。' "$T/warn" || fail fallback-warning
printf 'PASS default 8001 conflict falls back to the first free port (8002)\n'

reset_env; export argo=1; OCCUPIED=",8001,8002,"
out="$(auto_collect_specs 2>/dev/null)" || fail fallback-chain-rc
[ "$out" = 'vless-xhttp-argo 8003' ] || fail "fallback chain got: $out"
printf 'PASS consecutive occupied ports advance the fallback candidate\n'

reset_env; export argo=18443; OCCUPIED=",8001,"
out="$(auto_collect_specs 2>"$T/warn")" || fail numeric-argo-rc
[ "$out" = 'vless-xhttp-argo 18443' ] || fail "numeric argo got: $out"
[ ! -s "$T/warn" ] || fail numeric-argo-warned
printf 'PASS argo=<2-65535> enables Argo and uses the numeric local port\n'

reset_env; export argo=2
out="$(auto_collect_specs 2>/dev/null)" || fail argo-2-rc
[ "$out" = 'vless-xhttp-argo 2' ] || fail "argo=2 got: $out"
printf 'PASS argo=2 is accepted as an explicit local port\n'

reset_env; export argo=1; OCCUPIED=",8001,"
out="$(auto_collect_specs 2>/dev/null)" || fail argo-1-rc
[ "$out" = 'vless-xhttp-argo 8002' ] || fail "argo=1 fallback got: $out"
printf 'PASS boolean argo=1 keeps the default port fallback\n'

reset_env; export argo=65536
out="$(auto_collect_specs 2>/dev/null)" || fail out-of-range-rc
[ -z "$out" ] || fail "argo=65536 should not enable Argo: $out"
printf 'PASS out-of-range argo value does not enable Argo\n'

reset_env; export argo=1 argo_pt=8001; OCCUPIED=",8001,"
out="$(auto_collect_specs 2>"$T/warn")" || fail explicit-occupied-rc
[ "$out" = 'vless-xhttp-argo 8001' ] || fail "explicit argo_pt must be respected: $out"
[ ! -s "$T/warn" ] || fail explicit-argo-pt-rewritten
printf 'PASS explicit argo_pt is respected even when occupied\n'

reset_env; export argo=1 argo_pt=99999
if auto_collect_specs >"$T/out" 2>"$T/warn"; then fail invalid-argo-pt-accepted; fi
grep -qF '环境变量 argo_pt=99999 不是有效端口。' "$T/warn" || fail invalid-argo-pt-message
printf 'PASS invalid explicit argo_pt still fails the spec collection\n'

reset_env; export argo=18443 argo_pt=99999
out="$(auto_collect_specs 2>/dev/null)" || fail numeric-precedence-rc
[ "$out" = 'vless-xhttp-argo 18443' ] || fail "numeric argo precedence got: $out"
printf 'PASS numeric argo takes precedence over argo_pt (same as sibling manager)\n'

reset_env
export argo=1
for p in {8001..8050}; do OCCUPIED="${OCCUPIED}${p},"; done
out="$(auto_collect_specs 2>"$T/warn")" || fail exhausted-rc
[ "$out" = 'vless-xhttp-argo 8001' ] || fail "exhausted fallback got: $out"
grep -qF '8002-8050 无空闲端口' "$T/warn" || fail exhausted-warning
printf 'PASS exhausted fallback range warns and leaves conflict detection to install\n'

reset_env; export argo=1 argo_transport=ws
out="$(auto_collect_specs 2>/dev/null)" || fail ws-transport-rc
[ "$out" = 'vless-ws-argo 8001' ] || fail "ws transport got: $out"
export argo_transport=grpc
out="$(auto_collect_specs 2>/dev/null)" || fail grpc-transport-rc
[ "$out" = 'vless-grpc-argo 8001' ] || fail "grpc transport got: $out"
printf 'PASS transport selection is preserved for the Argo spec\n'

echo "ALL PASS argo-port-fallback"
