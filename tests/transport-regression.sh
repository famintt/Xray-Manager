#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_DIR="$(mktemp -d)"
export BASE_DIR XM_TEST_MODE=1 NO_COLOR=1 LIB_DIR="$BASE_DIR/lib" LOCK_FILE="$BASE_DIR/control.lock"
source "$ROOT/xm.sh"
trap 'rm -rf -- "$BASE_DIR"' EXIT
trap - ERR INT TERM
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
init_storage
XRAY_BIN="$BASE_DIR/absent"
sysctl() {
  case "$2" in
    net.ipv4.tcp_allowed_congestion_control) printf '%s\n' "${ALLOWED:-reno cubic}" ;;
    net.ipv4.tcp_fastopen) printf '%s\n' "${TFO:-1}" ;;
    *) return 1 ;;
  esac
}
ss() {
  printf '%s\n' 'tcp LISTEN 0 2048 [::]:34101 [::]:*' 'udp UNCONN 0 0 *:34102 *:*'
}
system_has_port 34101 || fail tcp-port-not-detected
system_has_port 34102 || fail udp-port-not-detected
if system_has_port 2048; then fail send-queue-misidentified-as-port; fi
[ "$(vlrt=08080 env_port vlrt)" = 8080 ] || fail decimal-port
if vlrt=999999999999999999999999 env_port vlrt 2>/dev/null; then fail oversized-env-port; fi
if XRAY_TOPOLOGY_ROWS=$'bad\tvless-invalid\t24500' xray_validate_topology 2>/dev/null; then fail bad-protocol; fi
if XRAY_TOPOLOGY_ROWS=$'bad\tvless-reality\t999999999999999999999999' xray_validate_topology 2>/dev/null; then fail oversized-port; fi
if XRAY_TOPOLOGY_ROWS=$'first\tvless-reality\t24500\nsecond\tvless-reality\t024500' xray_validate_topology 2>/dev/null; then fail alias-port; fi
(
  command_exists() { [[ "$1" != "$MISSING" && "$1" != python3 && "$1" != bsdtar ]]; }
  systemd_available() { return 1; }
  openrc_available() { return 1; }
  if MISSING=ss deps_present; then fail netstat-only; fi
  if MISSING=unzip deps_present; then fail missing-unpacker; fi
  command_exists() { [ "$1" != unzip ]; }
  deps_present || fail zip-fallback
)
printf 'PASS topology, combined ss output and minimal-host prerequisites\n'

sni_candidates() { printf '%s\n' failed.test zero.test http1.test good.test slow.test; }
curl() {
  [[ " $* " == *' --head '* ]] || return 1
  case "${!#}" in
    https://failed.test) printf '0.001\t2'; return 22 ;;
    https://zero.test) printf '0.000\t2' ;;
    https://http1.test) printf '0.002\t1.1' ;;
    https://good.test) printf '0.015\t2' ;;
    https://slow.test) printf '0.055\t2' ;;
    *) return 1 ;;
  esac
}
[ "$(detect_sni_best)" = good.test ] || fail sni-ranking
[ "$(vl_sni=auto tls_sni_auto vl_sni default.test 2>/dev/null)" = good.test ] || fail sni-initial
curl() { return 7; }
[ "$(vl_sni=auto tls_sni_auto vl_sni default.test 2>/dev/null)" = good.test ] || fail sni-cached
touch -t 202001010000 "$RUNTIME_DIR/tls_sni_auto.cache"
[ "$(vl_sni=auto tls_sni_auto vl_sni default.test 2>/dev/null)" = default.test ] || fail sni-expired
printf 'PASS TLS 1.3 HTTP/2 candidate filtering and cache expiration\n'

[ "$(resolve_short_ids 'ABCD,1234567890abcdef')" = 'abcd,1234567890abcdef' ] || fail short-ids
for invalid in 112233445566778899 'abcd,bead,' abcd,z0 1234,123; do
  if short_ids="$invalid" auto_reality_keys 2>/dev/null; then fail malformed-short-id; fi
done
printf '%s\n' '{"node":{"protocol":"vless-xhttp-reality","name":"test","port":23456,"short_id":"abcd,1234567890abcdef","reality_server":"test.example","public_key":"test","ws_path":"/test"}}' >"$NODES_FILE"
printf '%s\n' '{"node":{"uuid":"11111111-1111-4111-8111-111111111111","private_key":"test"}}' >"$SECRETS_FILE"
XM_XHTTP_MODE=packet-up XM_XHTTP_SC_MIN_POSTS_INTERVAL_MS=0 XM_XHTTP_SC_MAX_BUFFERED_POSTS=41 render_config
jq -e '.inbounds[0].streamSettings | .realitySettings.shortIds == ["abcd","1234567890abcdef"] and (.sockopt | has("tcpFastOpen") | not) and (.sockopt | has("tcpCongestion") | not)' "$CONFIG_FILE" >/dev/null || fail reality-settings
link="$(direct_host=direct.example build_share_link node 192.0.2.4)"
[[ "$link" == *'@direct.example:23456?'*'&sid=abcd&type=xhttp&'* ]] || fail share-sid
[[ "$link" == *'&mode=packet-up&extra='* ]] || fail share-mode
[ "$(xhttp_link_params node)" = $'packet-up\t{"scMinPostsIntervalMs":0,"scMaxBufferedPosts":41}' ] || fail share-extra
printf 'PASS multi-ID Reality links and XHTTP options\n'

jq -n 'reduce range(0;320) as $number ({}; .["test-\($number)"]={protocol:"vless-ws-cdn",port:($number+24000),name:"节点",ws_path:"/test",cdn_sni:"test.example",certificate_path:"test.crt",key_path:"test.key"})' >"$NODES_FILE"
jq 'map_values({uuid:"11111111-1111-4111-8111-111111111111"})' "$NODES_FILE" >"$SECRETS_FILE"
TFO=3 ALLOWED='reno cubic bbr' render_config
[ "$(wc -c <"$CONFIG_FILE")" -gt 131072 ] || fail undersized-regression-test
jq -e '(.inbounds | length) == 320 and .outbounds[0].streamSettings.sockopt.tcpFastOpen and all(.inbounds[].streamSettings; .sockopt.tcpFastOpen and .sockopt.tcpCongestion == "bbr" and .tlsSettings.enableSessionResumption and .tlsSettings.alpn == ["http/1.1"])' "$CONFIG_FILE" >/dev/null || fail large-config
cp "$CONFIG_FILE" "$BASE_DIR/before.json"
printf '{}\n' >"$SECRETS_FILE"
if render_config 2>/dev/null; then fail missing-uuid-accepted; fi
cmp "$CONFIG_FILE" "$BASE_DIR/before.json" || fail invalid-state-replaced-config
printf 'PASS bulk config beyond Linux argv limits, WS ALPN, session tickets and TCP capabilities\n'
