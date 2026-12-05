#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
export XM_TEST_MODE=1 NO_COLOR=1 BASE_DIR="$T/base" LIB_DIR="$T/lib" LOCK_FILE="$T/control.lock"
source "$ROOT/xm.sh"
child=''
trap 'if [ -n "$child" ]; then kill "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; fi; rm -rf -- "$T"' EXIT
trap - ERR INT TERM
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
init_storage
export argo=vlpt
unset tupt hypt
install_cloudflared_bin() { printf attempted >"$T/dependency"; return 29; }
if ensure_aux_cores_for_env; then fail dependency-failure-swallowed; fi
[ -f "$T/dependency" ] || fail argo-dependency-skipped
printf 'PASS Argo dependency failure propagates before node mutation\n'
cat >"$T/cloudflared" <<'BIN'
#!/bin/sh
printf ready >"$ARGO_TEST_READY"
exec sleep 20
BIN
chmod 700 "$T/cloudflared"
export ARGO_TEST_READY="$T/ready"
CLOUDFLARED_BIN="$T/cloudflared"
go_mem_limit_value() { :; }
argo_edge_ip_version() { printf 4; }
acquire_lock
launch_cloudflared "$T/argo.log" '' --url http://127.0.0.1:12345
child="$CLOUDFLARED_LAST_PID"
for i in {1..20}; do [ ! -f "$T/ready" ] || break; sleep 0.05; done
[ -f "$T/ready" ] || fail child-not-started
# Close without flock -u to model an abruptly exiting manager.
close_inherited_lock_fd
LOCK_HELD=false
flock -n "$LOCK_FILE" true || fail child-inherited-control-lock
kill -0 "$child" || fail child-exited
printf 'PASS live Argo child does not retain manager flock after manager exit\n'
kill "$child"; wait "$child" 2>/dev/null || true; child=''
sub_test_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
sub_local_port() { printf '%s' "$sub_test_port"; }
command_exists() { case "$1" in darkhttpd|apk) return 1 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
acquire_lock
sub_http_start
child="$(read_pid_file "$(sub_http_pid_file)")"
[ "$(curl -fsS --max-time 3 "http://127.0.0.1:$sub_test_port/")" = 'not found' ] || fail subscription-http
close_inherited_lock_fd; LOCK_HELD=false
flock -n "$LOCK_FILE" true || fail subscription-http-inherited-lock
printf 'PASS actual subscription HTTP server does not retain manager flock\n'
kill "$child"; wait "$child" 2>/dev/null || true; child=''
rm -f "$T/ready"
wait_for_trycloudflare_domain_verified() {
  for i in {1..20}; do if [ -f "$T/ready" ]; then printf fixture.example; return 0; fi; sleep 0.05; done
  return 1
}
sub_token() { printf test-token; }
acquire_lock
sub_tunnel_start >"$T/sub-tunnel-result"
child="$(read_pid_file "$(sub_tunnel_pid_file)")"
close_inherited_lock_fd; LOCK_HELD=false
flock -n "$LOCK_FILE" true || fail subscription-tunnel-inherited-lock
kill -0 "$child" || fail subscription-tunnel-exited
printf 'PASS live subscription tunnel does not retain manager flock\n'
