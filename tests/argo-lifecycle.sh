#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
export XM_TEST_MODE=1 NO_COLOR=1 BASE_DIR="$T/base" LIB_DIR="$T/lib" LOCK_FILE="$T/control.lock"
source "$ROOT/xm.sh"
child=''
fixture=''
trap 'for cleanup_pid in "$child" "$fixture"; do if [ -n "$cleanup_pid" ]; then kill "$cleanup_pid" 2>/dev/null || true; wait "$cleanup_pid" 2>/dev/null || true; fi; done; rm -rf -- "$T"' EXIT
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
sleep 30 &
fixture=$!
write_pid_file "$(sub_http_pid_file)" "$fixture"
sub_http_start
child="$(read_pid_file "$(sub_http_pid_file)")"
[ "$child" != "$fixture" ] || fail subscription-reused-pid-kept
kill -0 "$fixture" || fail subscription-reused-pid-killed-on-start
sub_http_stop
wait "$child" 2>/dev/null || true; child=''
write_pid_file "$(sub_http_pid_file)" "$fixture"
sub_http_stop
kill -0 "$fixture" || fail subscription-reused-pid-killed-on-stop
[ ! -f "$(sub_http_pid_file)" ] || fail subscription-reused-pid-metadata
kill "$fixture"; wait "$fixture" 2>/dev/null || true; fixture=''
printf 'PASS reused subscription HTTP PID is never signalled\n'

printf 'private credentials\n' >"$(sub_dir)/private-marker"
start_legacy_http() {
  python3 -m http.server "$sub_test_port" --bind 127.0.0.1 --directory "$(sub_dir)" >"$T/legacy-http.log" 2>&1 &
  fixture=$!
  for i in {1..40}; do
    curl -fsS --max-time 1 "http://127.0.0.1:$sub_test_port/private-marker" >"$T/legacy-response" 2>/dev/null && break
    sleep 0.05
  done
  [ "$(cat "$T/legacy-response")" = 'private credentials' ] || fail legacy-http-not-started
  write_pid_file "$(sub_http_pid_file)" "$fixture"
}
start_legacy_http
[ "$(sub_http_process_kind "$fixture" "$sub_test_port")" = legacy ] || fail legacy-http-not-recognized
if sub_http_process_ok "$fixture" "$sub_test_port"; then fail legacy-http-accepted-as-public; fi
sub_http_start
child="$(read_pid_file "$(sub_http_pid_file)")"
[ "$child" != "$fixture" ] || fail legacy-http-pid-kept
if kill -0 "$fixture" 2>/dev/null; then fail legacy-http-not-retired; fi
wait "$fixture" 2>/dev/null || true; fixture=''
[ "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$sub_test_port/private-marker")" = 404 ] || fail legacy-private-root-still-served
[ "$(curl -fsS --max-time 3 "http://127.0.0.1:$sub_test_port/")" = 'not found' ] || fail migrated-http-public-root
sub_http_stop
wait "$child" 2>/dev/null || true; child=''
start_legacy_http
sub_stop
if kill -0 "$fixture" 2>/dev/null; then fail legacy-http-not-explicitly-stopped; fi
wait "$fixture" 2>/dev/null || true; fixture=''
printf 'PASS legacy private subscription root is retired on start and stop\n'

# A valid interpreter and partial command-line match cannot authorize a stop.
mkdir "$T/other-root"
python3 -m http.server "$sub_test_port" --bind 127.0.0.1 --directory "$T/other-root" >"$T/other-http.log" 2>&1 &
fixture=$!
sleep 0.2
write_pid_file "$(sub_http_pid_file)" "$fixture"
sub_http_stop
kill -0 "$fixture" || fail subscription-other-root-killed
[ ! -f "$(sub_http_pid_file)" ] || fail subscription-other-root-metadata
kill "$fixture"; wait "$fixture" 2>/dev/null || true; fixture=''
start_legacy_http
sub_test_port=$((sub_test_port == 65535 ? sub_test_port - 1 : sub_test_port + 1))
sub_http_stop
kill -0 "$fixture" || fail subscription-other-port-killed
[ ! -f "$(sub_http_pid_file)" ] || fail subscription-other-port-metadata
kill "$fixture"; wait "$fixture" 2>/dev/null || true; fixture=''
cp "$(readlink -f "$(command -v python3)")" "$T/other-python3"
chmod 700 "$T/other-python3"
bash -c 'exec -a python3 "$@"' _ "$T/other-python3" -m http.server "$sub_test_port" --bind 127.0.0.1 --directory "$(sub_dir)" >"$T/other-python.log" 2>&1 &
fixture=$!
sleep 0.2
write_pid_file "$(sub_http_pid_file)" "$fixture"
sub_http_stop
kill -0 "$fixture" || fail subscription-other-executable-killed
[ ! -f "$(sub_http_pid_file)" ] || fail subscription-other-executable-metadata
kill "$fixture"; wait "$fixture" 2>/dev/null || true; fixture=''
python3 -c 'import time; time.sleep(30)' -m http.server "$sub_test_port" --bind 127.0.0.1 --directory "$(sub_dir)" >"$T/other-role.log" 2>&1 &
fixture=$!
sleep 0.2
write_pid_file "$(sub_http_pid_file)" "$fixture"
sub_http_stop
kill -0 "$fixture" || fail subscription-other-role-killed
[ ! -f "$(sub_http_pid_file)" ] || fail subscription-other-role-metadata
kill "$fixture"; wait "$fixture" 2>/dev/null || true; fixture=''
printf 'PASS subscription HTTP executable, role, root and port must match before signalling\n'
rm -f "$T/ready"
if ! command -v cc >/dev/null; then printf 'SKIP native subscription tunnel fixture compiler missing\n'; exit 0; fi
cat >"$T/cloudflared.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
int main(void) {
  FILE *ready = fopen(getenv("ARGO_TEST_READY"), "w");
  if (ready) { fputs("ready", ready); fclose(ready); }
  puts("fixture.trycloudflare.com\nRegistered tunnel connection");
  fflush(stdout);
  sleep(30);
  return 0;
}
C
cc "$T/cloudflared.c" -o "$CLOUDFLARED_BIN"
wait_for_trycloudflare_domain_verified() {
  for i in {1..20}; do if [ -f "$T/ready" ]; then printf fixture.trycloudflare.com; return 0; fi; sleep 0.05; done
  return 1
}
sub_token() { printf test-token; }
go_mem_limit_value() { printf 48MiB; }
acquire_lock
sub_tunnel_start >"$T/sub-tunnel-result"
child="$(read_pid_file "$(sub_tunnel_pid_file)")"
close_inherited_lock_fd; LOCK_HELD=false
flock -n "$LOCK_FILE" true || fail subscription-tunnel-inherited-lock
kill -0 "$child" || fail subscription-tunnel-exited
environment="$(tr '\0' '\n' <"/proc/$child/environ")"
grep -Fxq GOMEMLIMIT=48MiB <<<"$environment" || fail subscription-tunnel-memory-budget
grep -Fxq GOGC=50 <<<"$environment" || fail subscription-tunnel-gc-budget
printf 'PASS live subscription tunnel does not retain manager flock\n'
printf 'PASS subscription tunnel receives the bounded Go runtime budget\n'
sub_tunnel_start >"$T/sub-tunnel-result"
[ "$(read_pid_file "$(sub_tunnel_pid_file)")" = "$child" ] || fail verified-subscription-tunnel-not-reused
[ "$(sub_url)" = 'https://fixture.trycloudflare.com/test-token.txt' ] || fail verified-subscription-url
printf 'PASS exact subscription tunnel and its registered URL are reused\n'
printf 'https://stale.trycloudflare.com/test-token.txt\n' >"$(sub_url_file)"
rm -f "$T/ready"
old_child="$child"
sub_tunnel_start >"$T/sub-tunnel-result"
child="$(read_pid_file "$(sub_tunnel_pid_file)")"
[ "$child" != "$old_child" ] || fail stale-subscription-domain-kept
if managed_proc_birth "$old_child" >/dev/null; then fail stale-subscription-domain-process-kept; fi
wait "$old_child" 2>/dev/null || true
[ "$(sub_url)" = 'https://fixture.trycloudflare.com/test-token.txt' ] || fail stale-subscription-domain-url
sub_tunnel_stop
wait "$child" 2>/dev/null || true; child=''
printf 'PASS stale subscription URL retires only its verified tunnel\n'

# Missing or malformed metadata must never become kill -0 0 (our process group).
for invalid_pid in missing garbage 0 1; do
  if [ "$invalid_pid" = missing ]; then rm -f "$(sub_tunnel_pid_file)"
  else printf '%s\n' "$invalid_pid" >"$(sub_tunnel_pid_file)"; fi
  printf 'https://fixture.trycloudflare.com/test-token.txt\n' >"$(sub_url_file)"
  rm -f "$T/restart"
  if (sub_start() { printf attempted >"$T/restart"; return 23; }; sub_url >"$T/url-result" 2>/dev/null); then
    fail invalid-subscription-pid-cached-url
  fi
  [ -f "$T/restart" ] || fail invalid-subscription-pid-did-not-restart
done
printf 'PASS missing, malformed and special subscription PIDs cannot validate a cached URL\n'

cp "$CLOUDFLARED_BIN" "$T/other-cloudflared"
start_foreign_tunnel() {
  local binary="$1" output="$2"
  shift 2
  "$binary" "$@" >>"$output" 2>&1 &
  fixture=$!
  for i in {1..20}; do [ ! -f "$T/ready" ] || break; sleep 0.05; done
  [ -f "$T/ready" ] || fail foreign-subscription-tunnel-not-started
  write_pid_file "$(sub_tunnel_pid_file)" "$fixture"
  printf 'https://fixture.trycloudflare.com/test-token.txt\n' >"$(sub_url_file)"
}
for mismatch in executable role target extra-argument log; do
  rm -f "$T/ready"
  binary="$CLOUDFLARED_BIN"; output="$(sub_tunnel_log)"
  args=(tunnel --no-autoupdate --protocol http2 --url "http://127.0.0.1:$sub_test_port")
  case "$mismatch" in
    executable) binary="$T/other-cloudflared" ;;
    role) args=(tunnel --no-autoupdate --protocol http2 run) ;;
    target) args=(tunnel --no-autoupdate --protocol http2 --url http://127.0.0.1:1) ;;
    extra-argument) args+=(--foreign) ;;
    log) output="$T/other-tunnel.log" ;;
  esac
  start_foreign_tunnel "$binary" "$output" "${args[@]}"
  rm -f "$T/ready"
  sub_tunnel_start >"$T/sub-tunnel-result"
  child="$(read_pid_file "$(sub_tunnel_pid_file)")"
  [ "$child" != "$fixture" ] || fail "foreign-subscription-$mismatch-reused"
  kill -0 "$fixture" || fail "foreign-subscription-$mismatch-killed-on-start"
  sub_tunnel_stop
  wait "$child" 2>/dev/null || true; child=''
  write_pid_file "$(sub_tunnel_pid_file)" "$fixture"
  sub_stop
  kill -0 "$fixture" || fail "foreign-subscription-$mismatch-killed-on-stop"
  [ ! -f "$(sub_tunnel_pid_file)" ] || fail "foreign-subscription-$mismatch-metadata"
  kill "$fixture"; wait "$fixture" 2>/dev/null || true; fixture=''
done
printf 'PASS subscription tunnel executable, exact role, target and log must match before reuse or signalling\n'
