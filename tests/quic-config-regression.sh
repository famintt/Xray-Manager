#!/usr/bin/env bash
# Config-only checks with no network, services, installed state or real sockets.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
source "$ROOT/lib/core.sh"
source "$ROOT/lib/settings.sh"
SETTING_FILE="$T/settings.json"
printf '{}\n' >"$SETTING_FILE"
print_err() { printf '%s\n' "$*" >&2; }
fail() { print_err "FAIL $*"; exit 1; }
effective_memory_kb() { printf '%s' "$MEMORY"; }
node_meta_array() {
  NODE_META=()
  NODE_META[2]=24444 NODE_META[3]=11111111-1111-4111-8111-111111111111
  NODE_META[4]="quoted'password" NODE_META[17]="$T/a cert.pem" NODE_META[18]="$T/a key.pem"
}
valid_node_uuid() { [[ "$1" == 11111111-1111-4111-8111-111111111111 ]]; }
validate_certificate_pair() { :; }
MEMORY=131072
render_tuic_config fixture "$T/tuic.json"
jq -e '.receive_window == 4194304 and .send_window == 8388608 and .zero_rtt_handshake == false and .congestion_control == "bbr" and .log_level == "warn"' "$T/tuic.json" >/dev/null || fail low-memory-tuic
printf '{"tuic_zero_rtt":"1"}\n' >"$SETTING_FILE"
render_tuic_config fixture "$T/tuic.json"
jq -e '.zero_rtt_handshake == true' "$T/tuic.json" >/dev/null || fail saved-early-data
tuic_zero_rtt=0 render_tuic_config fixture "$T/tuic.json"
jq -e '.zero_rtt_handshake == false' "$T/tuic.json" >/dev/null || fail explicit-zero-overrides-saved-opt-in
printf '{}\n' >"$SETTING_FILE"
MEMORY=524288 tuic_zero_rtt=1 render_tuic_config fixture "$T/tuic.json"
jq -e --arg password "quoted'password" '.receive_window == 16777216 and .send_window == 33554432 and .zero_rtt_handshake == true and .users["11111111-1111-4111-8111-111111111111"] == $password' "$T/tuic.json" >/dev/null || fail high-memory-tuic
if tuic_zero_rtt=maybe render_tuic_config fixture "$T/rejected.json"; then fail invalid-early-data-accepted; fi
[ ! -e "$T/rejected.json" ] || fail invalid-early-data-truncated-config
MEMORY=131072 render_hysteria_config fixture "$T/hysteria.json"
jq -e '.quic.initStreamReceiveWindow == 2097152 and .quic.maxStreamReceiveWindow == 4194304 and .quic.maxConnReceiveWindow == 8388608 and (has("bandwidth")|not)' "$T/hysteria.json" >/dev/null || fail low-memory-hysteria
MEMORY=524288 render_hysteria_config fixture "$T/hysteria.json"
jq -e '.quic.initStreamReceiveWindow == 8388608 and .quic.maxStreamReceiveWindow == 16777216 and .quic.initConnReceiveWindow == 33554432 and .quic.maxConnReceiveWindow == 67108864' "$T/hysteria.json" >/dev/null || fail high-memory-hysteria
MEMORY=262144
[ "$(aux_quic_windows)" = '8388608 33554432 16777216' ] || fail medium-memory-windows
printf 'PASS QUIC flow-control profiles, TUIC early-data opt-in, safe JSON credentials and unthrottled HY2 defaults\n'
