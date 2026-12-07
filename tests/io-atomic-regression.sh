#!/usr/bin/env bash
# Parallel callers share $$ in Bash subshells; each publication needs its own inode.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
source "$ROOT/lib/io.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
printf 'previous contents\n' >"$T/destination"
for ((i=0; i<16; i++)); do printf '%s\n' "candidate-$i" >"$T/source-$i"; done
install() {
  local candidate="${@: -1}"
  printf '%s\n' "$candidate" >>"$T/staging-paths"
  command install "$@" || return 1
  sleep .02
}
jobs=()
for ((i=0; i<16; i++)); do install_atomic "$T/source-$i" "$T/destination" 0644 & jobs+=("$!"); done
for job in "${jobs[@]}"; do wait "$job" || fail 'concurrent publication'; done
[ "$(sort -u "$T/staging-paths" | wc -l)" -eq 16 ] || fail 'shared temporary inode'
grep -Eq '^candidate-([0-9]|1[0-5])$' "$T/destination" || fail 'partial final contents'
[ "$(stat -c %a "$T/destination")" = 644 ] || fail 'incorrect mode'
mkdir "$T/directory"
if install_atomic "$T/source-0" "$T/directory" 0644 2>/dev/null; then fail 'directory destination accepted'; fi
[ -z "$(find "$T/directory" -mindepth 1 -print -quit)" ] || fail 'candidate moved inside directory'
if install_atomic "$T/missing-source" "$T/destination" 0644; then fail 'missing source accepted'; fi
grep -Eq '^candidate-([0-9]|1[0-5])$' "$T/destination" || fail 'failed install damaged destination'
[ -z "$(find "$T" -name '*.tmp.*' -print -quit)" ] || fail 'temporary files leaked'
printf 'PASS concurrent atomic installs, modes, failure cleanup and directory rejection\n'
