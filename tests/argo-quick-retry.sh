#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
source "$ROOT/lib/argo.sh"
print_warn() { printf '%s\n' "$*" >&2; }
argo_clock_seconds() { cat "$T/clock"; }
sleep() { printf '%s' "$(($(cat "$T/clock") + $1))" >"$T/clock"; }
write_pid_file() { printf '%s' "$2" >"$1"; }
cleanup_argo_pid() { rm -f -- "$1"; }
launch_cloudflared() {
  local attempt
  attempt="$(($(cat "$T/attempt") + 1))"; printf '%s' "$attempt" >"$T/attempt"
  CLOUDFLARED_LAST_PID=$((1000 + attempt))
  if [ "$attempt" -lt "${success_attempt:-2}" ]; then
    printf '%s\n' "${failure:-failed to parse quick Tunnel ID: invalid UUID length: 0}" >"$1"
  else printf 'fixture.trycloudflare.com\nRegistered tunnel connection\n' >"$1"; fi
}
wait_for_trycloudflare_domain_verified() {
  printf '%s\n' "$2" >>"$T/budgets"
  sleep 2
  grep -qF 'Registered tunnel connection' "$1" || return 1
  printf fixture.trycloudflare.com
}
reset() { printf 0 >"$T/clock"; printf 0 >"$T/attempt"; : >"$T/budgets"; }
reset
result="$(start_quick_argo_verified "$T/log" "$T/pid" 1234 8)"
[ "$result" = fixture.trycloudflare.com ] && [ "$(cat "$T/attempt")" = 2 ]
[ "$(tr '\n' , <"$T/budgets")" = 8,4, ]
[ -s "$T/log.attempt-1" ]
printf 'PASS invalid Quick Tunnel response retries with backoff within the original deadline\n'

reset; success_attempt=3
failure='failed to request quick Tunnel: Post "https://api.trycloudflare.com/tunnel": 429 Too Many Requests'
result="$(start_quick_argo_verified "$T/log" "$T/pid" 1234 30 2>"$T/warnings")"
[ "$result" = fixture.trycloudflare.com ] && [ "$(cat "$T/attempt")" = 3 ]
[ "$(tr '\n' , <"$T/budgets")" = 30,26,20, ]
[ -s "$T/log.attempt-1" ] && [ -s "$T/log.attempt-2" ]
grep -qF '第 1/5 次' "$T/warnings" && grep -qF '第 2/5 次' "$T/warnings"
printf 'PASS Cloudflare 429 / request failure retries with exponential backoff\n'

reset; success_attempt=9
if start_quick_argo_verified "$T/log" "$T/pid" 1234 60; then exit 1; fi
[ "$(cat "$T/attempt")" = 5 ] && [ ! -e "$T/pid" ]
[ "$(tr '\n' , <"$T/budgets")" = 60,56,50,40,22, ]
printf 'PASS Quick Tunnel retry count is bounded at 5 attempts and failed pid is removed\n'

reset; success_attempt=9
if start_quick_argo_verified "$T/log" "$T/pid" 1234 8; then exit 1; fi
[ "$(cat "$T/attempt")" = 3 ]
[ "$(tr '\n' , <"$T/budgets")" = 8,4,1, ]
[ ! -e "$T/pid" ]
printf 'PASS retry backoff is clamped to the remaining readiness deadline\n'

reset; failure='unrelated authentication failure'
if start_quick_argo_verified "$T/log" "$T/pid" 1234 20; then exit 1; fi
[ "$(cat "$T/attempt")" = 1 ]
printf 'PASS unrelated cloudflared failure is returned without retry\n'
