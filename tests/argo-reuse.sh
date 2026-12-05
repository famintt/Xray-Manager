#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; child=''
trap 'if [ -n "$child" ]; then kill "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; fi; rm -rf -- "$T"' EXIT
source "$ROOT/lib/process.sh"
source "$ROOT/lib/argo.sh"
CLOUDFLARED_BIN="$T/cloudflared"
cp /bin/sleep "$CLOUDFLARED_BIN"
read_pid_file() { cat "$1"; }
pid_matches_binary_or_alive() { kill -0 "$1" 2>/dev/null && [ "$(readlink "/proc/$1/exe")" = "$2" ]; }
sha256_file() { sha256sum "$1" | awk '{print $1}'; }
printf 'fixture.trycloudflare.com\nRegistered tunnel connection\n' >"$T/log"
# bash exec -a provides a real owned executable with exact target arguments;
# sleep ignores argv[0], while the additional NUL arguments are supplied by a
# tiny native fixture that waits without changing its /proc identity.
cat >"$T/fixture.c" <<'C'
#include <unistd.h>
int main(void) { sleep(30); return 0; }
C
if ! command -v cc >/dev/null; then printf 'SKIP native compiler missing\n'; exit 0; fi
cc "$T/fixture.c" -o "$CLOUDFLARED_BIN"
"$CLOUDFLARED_BIN" tunnel --url http://127.0.0.1:1234 >>"$T/log" 2>&1 & child=$!
printf '%s' "$child" >"$T/pid"
sleep .1
argo_quick_current "$T/pid" "$T/log" 1234 fixture.trycloudflare.com
printf 'PASS exact live Quick Tunnel is reused across core restarts\n'
if argo_quick_current "$T/pid" "$T/log" 4321 fixture.trycloudflare.com; then exit 1; fi
if argo_quick_current "$T/pid" "$T/log" 1234 stale.trycloudflare.com; then exit 1; fi
printf 'PASS target or endpoint changes invalidate reuse\n'
cp "$T/log" "$T/unrelated-log"
if argo_quick_current "$T/pid" "$T/unrelated-log" 1234 fixture.trycloudflare.com; then
  printf 'FAIL stale log from another process accepted\n' >&2; exit 1
fi
printf 'PASS stale logs cannot authorize another process endpoint\n' 
cp /bin/true "$T/replacement"; mv "$T/replacement" "$CLOUDFLARED_BIN"
if argo_quick_current "$T/pid" "$T/log" 1234 fixture.trycloudflare.com; then exit 1; fi
printf 'PASS a different published executable invalidates reuse\n'
