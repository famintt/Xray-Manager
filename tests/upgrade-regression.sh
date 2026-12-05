#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
export XM_TEST_MODE=1 NO_COLOR=1
export BASE_DIR="$T/base" LIB_DIR="$T/lib" LOCK_FILE="$T/lock" DATA_PLANE_DIR="$T/data"
source "$ROOT/xm.sh"
trap 'rm -rf -- "$T"' EXIT
mkdir -p "$BASE_DIR/receipts" "$DATA_PLANE_DIR" "$T/bin"
TUIC_BIN="$T/bin/tuic"; HYSTERIA_BIN="$T/bin/hysteria"; XRAY_BIN="$T/bin/xray"; CLOUDFLARED_BIN="$T/bin/cloudflared"
SYSTEMD_SERVICE_FILE="$T/main.service"; SYSTEMD_WATCHDOG_SERVICE_FILE="$T/watchdog.service"; SYSTEMD_WATCHDOG_TIMER_FILE="$T/watchdog.timer"; OPENRC_SERVICE_FILE="$T/init"
P=0
pass() { P=$((P+1)); printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
init_storage
[ -z "$COLOR_RESET" ] || fail NO_COLOR
pass 'NO_COLOR suppresses escape sequences'
cat >"$T/old" <<'BIN'
#!/bin/sh
echo 'tuic-server 1.0.0 old'
BIN
cat >"$T/new" <<'BIN'
#!/bin/sh
echo 'tuic-server 1.0.1 new'
BIN
chmod 700 "$T/old" "$T/new"
cp "$T/old" "$TUIC_BIN"
old="$(sha256_file "$T/old")"; new="$(sha256_file "$T/new")"
download_file_multi() { cp "$TEST_ASSET" "$1"; }
aux_pid_alive() { [ "${TEST_ACTIVE:-0}" = 1 ]; }
kill_pid_file() { :; }
start_tuic_service() { [ "${TEST_FAIL_HEALTH:-0}" = 0 ] || grep -q old "$TUIC_BIN"; }
TEST_ASSET="$T/new"
converge_aux_core tuic "$TUIC_BIN" tuic-server-1.0.0 amd64 asset "$old" mock
jq -e --arg h "$old" '.binary_sha256==$h and .installed_version=="tuic-server-1.0.0"' "$BASE_DIR/receipts/tuic.json" >/dev/null
pass 'legacy binary migrates only with digest and exact version proof'
converge_aux_core tuic "$TUIC_BIN" tuic-server-1.0.1 amd64 asset "$new" mock
sha256_matches "$TUIC_BIN" "$new" || fail convergence
pass 'changed metadata converges binary and JSON receipt'
cp "$T/old" "$T/wrong"; printf '#other\n' >>"$T/wrong"
TEST_ASSET="$T/wrong"
wrong="$(sha256_file "$T/wrong")"
if converge_aux_core tuic "$TUIC_BIN" tuic-server-9.9.9 amd64 asset "$wrong" mock; then fail wrong-version; fi
sha256_matches "$TUIC_BIN" "$new" || fail wrong-version-changed-binary
pass 'correct digest with wrong runtime version is rejected before publication'
TEST_ASSET="$T/old"; TEST_ACTIVE=1; TEST_FAIL_HEALTH=1
# New candidate is old bytes, so health requires the previous new bytes on restore.
start_tuic_service() { grep -q new "$TUIC_BIN"; }
if converge_aux_core tuic "$TUIC_BIN" tuic-server-1.0.0 amd64 asset "$old" mock; then fail health; fi
sha256_matches "$TUIC_BIN" "$new" || fail health-rollback
aux_receipt_matches "$BASE_DIR/receipts/tuic.json" tuic tuic-server-1.0.1 amd64 "$new" "$TUIC_BIN" || fail receipt-rollback
pass 'listener failure restores previous binary and receipt'
cat >"$XRAY_BIN" <<'BIN'
#!/bin/sh
echo 'Xray 25.12.8 (Xray, Penetrates Everything.) test'
BIN
chmod 700 "$XRAY_BIN"
XRAY_VERSION_PLAIN=25.12.8
arch="$(detect_arch)"
aux_write_receipt "$BASE_DIR/receipts/xray.json" xray "$XRAY_VERSION_PLAIN" "$arch" "${XRAY_SHA256[$arch]}" "$(sha256_file "$XRAY_BIN")" runtime
xray_core_version_matches_pin || fail xray-calendar-version
sed -i 's/25.12.8 /25.12.8.1 /' "$XRAY_BIN"
aux_write_receipt "$BASE_DIR/receipts/xray.json" xray "$XRAY_VERSION_PLAIN" "$arch" "${XRAY_SHA256[$arch]}" "$(sha256_file "$XRAY_BIN")" runtime
if xray_core_version_matches_pin; then fail xray-substring-version; fi
pass 'Xray two-digit calendar version accepted and longer token rejected'
TEST_ACTIVE=0
service_state() { printf '已停止'; }
stop_service() { :; }; stop_argo_node() { :; }
printf shared-before >"$CLOUDFLARED_BIN"
acquire_lock
core_transaction_begin
printf sibling-published >"$CLOUDFLARED_BIN"
printf broken >"$TUIC_BIN"
printf '{"bad":true}' >"$NODES_FILE"
printf '{}' >"$BASE_DIR/receipts/tuic.json"
core_transaction_restore
[ "$(cat "$CLOUDFLARED_BIN")" = sibling-published ] || fail shared-cloudflared-rollback
cleanup_unused_cloudflared
[ "$(cat "$CLOUDFLARED_BIN")" = sibling-published ] || fail shared-cloudflared-cleanup
sha256_matches "$TUIC_BIN" "$new" || fail core-rollback-binary
jq -e 'length==0' "$NODES_FILE" >/dev/null || fail core-rollback-state
aux_receipt_matches "$BASE_DIR/receipts/tuic.json" tuic tuic-server-1.0.1 amd64 "$new" "$TUIC_BIN" || fail core-rollback-receipt
lock_owned_by_self || fail core-rollback-lock
release_lock
pass 'persistent core journal restores owned state and lock while preserving sibling cloudflared publication'
component_status_text >"$T/components"
grep -Fq 'tuic | tuic-server-1.0.0 | tuic-server-1.0.1 | previous-receipt | stopped' "$T/components" || fail component-version-inventory
printf '#tampered\n' >>"$TUIC_BIN"
component_status_text >"$T/components"
grep -Fq 'tuic | tuic-server-1.0.0 | unknown | unknown | stopped' "$T/components" || fail component-tamper-inventory
pass 'component inventory distinguishes previous version and invalidated receipt'
core_before="$(find "$T" -type f | sort | xargs sha256sum | sha256sum)"
if cli_doctor >/dev/null 2>&1; then fail doctor-with-missing-core; fi
core_after="$(find "$T" -type f | sort | xargs sha256sum | sha256sum)"
[ "$core_before" = "$core_after" ] || fail doctor-writes
pass 'doctor diagnoses missing core without modifying files'
printf 'PASS %s upgrade regression groups\n' "$P"
