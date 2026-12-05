#!/usr/bin/env bash
# Exercise exact process ownership with native fixtures, never a real Otter.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
children=()
cleanup() {
  local pid
  for pid in "${children[@]}"; do kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; done
  rm -rf -- "$T"
}
trap cleanup EXIT
if ! command -v cc >/dev/null; then printf 'SKIP native compiler missing\n'; exit 0; fi
source "$ROOT/lib/process.sh"
source "$ROOT/lib/otter.sh"
BASE_DIR="$T/control"
mkdir -p "$(otter_bin_dir)" "$(otter_node_dir historical)" "$T/foreign"
cat >"$T/fixture.c" <<'C'
#include <unistd.h>
int main(void) { sleep(180); return 0; }
C
cc "$T/fixture.c" -o "$(otter_server_bin)"
cp "$(otter_server_bin)" "$T/other-binary"
owned_config="$(otter_node_file historical server.toml)"
printf fixture >"$owned_config"
"$(otter_server_bin)" run --config "$owned_config" & owned=$!; children+=("$owned")
"$(otter_server_bin)" run --config "$T/foreign/server.toml" & foreign=$!; children+=("$foreign")
"$(otter_server_bin)" run --config "$owned_config" --foreign & extra=$!; children+=("$extra")
"$T/other-binary" run --config "$owned_config" & unrelated=$!; children+=("$unrelated")
sleep .1
# Reproduce a legacy orphan: no metadata/PID file, removed config, replaced executable.
rm "$owned_config"
cp /bin/true "$(otter_server_bin).new"
mv "$(otter_server_bin).new" "$(otter_server_bin)"
[ "$(otter_proc_owned_tag "$owned")" = historical ]
if otter_proc_owned_tag "$foreign" || otter_proc_owned_tag "$extra" || otter_proc_owned_tag "$unrelated"; then
  printf 'FAIL foreign process recognized as owned\n' >&2; exit 1
fi
printf 'PASS exact executable, four argv fields and manager config ownership\n'
systemd_available() { return 1; }
otter_service_unit() { printf '%s/no-service' "$T"; }
iter_node_tags() { :; }
otter_stop_all
if managed_proc_birth "$owned" >/dev/null; then printf 'FAIL orphan survived cleanup\n' >&2; exit 1; fi
kill -0 "$foreign" && kill -0 "$extra" && kill -0 "$unrelated"
printf 'PASS missing-metadata deleted-executable orphan stopped while foreign processes survive\n'
