#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
export XM_TEST_MODE=1 NO_COLOR=1 BASE_DIR="$T/base" LIB_DIR="$T/lib" LOCK_FILE="$T/lock" DATA_PLANE_DIR="$T/data"
source "$ROOT/xm.sh"
trap 'rm -rf -- "$T"' EXIT
trap - ERR INT TERM
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
init_storage
CLOUDFLARED_BIN="$T/cloudflared"; MTP_BIN="$T/mtp"
stop_service() { :; }; stop_argo_node() { :; }
for present in 0 1; do
  RELEASE_JOURNAL="$T/release-$present"
  mkdir -p "$RELEASE_JOURNAL/files"
  printf old-cf >"$RELEASE_JOURNAL/files/0"; printf old-mtp >"$RELEASE_JOURNAL/files/1"
  printf '0\t%s\t0700\t%s\n1\t%s\t0700\t%s\n' "$present" "$CLOUDFLARED_BIN" "$present" "$MTP_BIN" >"$RELEASE_JOURNAL/manifest"
  printf sibling-cf >"$CLOUDFLARED_BIN"; printf sibling-mtp >"$MTP_BIN"
  release_restore
  [ "$(cat "$CLOUDFLARED_BIN")" = sibling-cf ] && [ "$(cat "$MTP_BIN")" = sibling-mtp ] || fail release-shared-interleaving
  printf 'PASS release rollback preserves sibling publications (previous_present=%s)\n' "$present"
  acquire_lock
  journal="$BASE_DIR/.core-transaction"
  mkdir -p "$journal/files"
  snapshot="$(backup_state)"
  printf '%s\n' "$snapshot" >"$journal/snapshot"; printf '已停止\n' >"$journal/service-state"; printf 'prepared\n' >"$journal/phase"
  printf old-cf >"$journal/files/0"
  printf '0\t%s\t%s\n' "$present" "$CLOUDFLARED_BIN" >"$journal/files.tsv"
  printf later-sibling-cf >"$CLOUDFLARED_BIN"
  core_transaction_restore
  release_lock
  [ "$(cat "$CLOUDFLARED_BIN")" = later-sibling-cf ] || fail old-core-journal-shared-interleaving
  printf 'PASS legacy core rollback preserves sibling publication (previous_present=%s)\n' "$present"
done
cleanup_unused_cloudflared
[ "$(cat "$CLOUDFLARED_BIN")" = later-sibling-cf ] || fail shared-cleanup
printf 'PASS unused local Argo does not delete shared dependency\n'
