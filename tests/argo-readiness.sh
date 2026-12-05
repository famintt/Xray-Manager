#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
BASE_DIR="$T"
command_exists() { command -v "$1" >/dev/null 2>&1; }
print_warn() { printf '%s\n' "$*" >&2; }
source "$ROOT/lib/argo.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
argo_clock_seconds() { cat "$T/clock"; }
sleep() {
  local now
  now=$(($(cat "$T/clock") + $1)); printf '%s' "$now" >"$T/clock"
  if [ "${publish_at:-99}" -le "$now" ]; then printf 'Registered tunnel connection\n' >>"$T/log"; fi
}
argo_domain_resolvable() {
  local count
  count=$(($(cat "$T/probes") + 1)); printf '%s' "$count" >"$T/probes"
  [ "$count" -ge "${success_probe:-4}" ]
}
printf 0 >"$T/clock"; printf 0 >"$T/probes"
printf 'fixture.trycloudflare.com\nRegistered tunnel connection\n' >"$T/log"
result="$(wait_for_trycloudflare_domain_verified "$T/log" 10 1 "$$" 2>"$T/warnings")"
[ "$result" = fixture.trycloudflare.com ] && [ "$(cat "$T/probes")" = 4 ] || fail delayed-dns
[ "$(cat "$T/clock")" = 6 ] || fail two-probes-premature-return
printf 'PASS DNS publication succeeds on fourth probe within one total deadline\n'
printf 0 >"$T/clock"; printf 0 >"$T/probes"
printf 'fixture.trycloudflare.com\n' >"$T/log"
if XM_ARGO_SKIP_DNS_VERIFY=1 wait_for_trycloudflare_domain_verified "$T/log" 5 1 "$$" >"$T/out" 2>"$T/warnings"; then fail domain-without-registration; fi
[ "$(cat "$T/probes")" = 0 ] && grep -q '边缘连接注册' "$T/warnings" || fail registration-diagnostic
printf 'PASS domain alone cannot bypass edge registration, including DNS-skip mode\n'
printf 0 >"$T/clock"; printf 0 >"$T/probes"
publish_at=4; success_probe=99
if wait_for_trycloudflare_domain_verified "$T/log" 6 1 "$$" >"$T/out" 2>"$T/warnings"; then fail deadline-reset; fi
[ "$(cat "$T/clock")" = 6 ] && [ "$(cat "$T/probes")" = 1 ] || fail shared-deadline
grep -q 'DNS 发布' "$T/warnings" || fail dns-phase-diagnostic
printf 'PASS edge registration consumes the same deadline as later DNS probes\n'
printf 0 >"$T/clock"
if wait_for_trycloudflare_domain_verified "$T/log" 6 1 99999999 >"$T/out" 2>"$T/warnings"; then fail dead-child; fi
[ "$(cat "$T/clock")" = 0 ] && grep -q '进程已退出' "$T/warnings" || fail dead-child-delay
printf 'PASS exited cloudflared fails without spending remaining deadline\n'
unset -f sleep argo_clock_seconds argo_domain_resolvable
source "$ROOT/lib/argo.sh"
mkdir "$T/bin"
printf '#!/bin/sh\nexec sleep 20\n' >"$T/bin/getent"
chmod 700 "$T/bin/getent"
PATH="$T/bin:$PATH"
start="$(argo_clock_seconds)"
if argo_local_resolution_real fixture.trycloudflare.com 1; then fail blocked-resolver-accepted; fi
elapsed=$(($(argo_clock_seconds) - start))
[ "$elapsed" -le 2 ] || fail unbounded-local-resolver
printf 'PASS real blocking local resolver is bounded by an outer timeout\n'
