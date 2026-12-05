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
XRAY_BIN="$T/xray"; TUIC_BIN="$T/tuic"; HYSTERIA_BIN="$T/hysteria"; CLOUDFLARED_BIN="$T/shared"
SYSTEMD_SERVICE_FILE="$T/main.service"; SYSTEMD_WATCHDOG_SERVICE_FILE="$T/watch.service"; SYSTEMD_WATCHDOG_TIMER_FILE="$T/watch.timer"; OPENRC_SERVICE_FILE="$T/openrc"
systemd_available() { [ "$manager" = systemd ]; }
openrc_available() { [ "$manager" = openrc ]; }
systemctl() {
  case "$1" in
  show) [ "$query_failed" = 0 ] || return 1; if [ -e "$SYSTEMD_SERVICE_FILE" ]; then printf loaded; else printf not-found; fi ;;
  is-active) printf inactive; [ "$query_failed" = 0 ] && return 3; return 4 ;;
  stop) printf stopped >>"$T/stops" ;;
  daemon-reload) : ;;
  *) return 1 ;;
  esac
}
rc-service() { return "$openrc_rc"; }
stop_aux_services() { :; }
stop_argo_node() { :; }
manager=systemd; query_failed=0; openrc_rc=3
[ "$(service_state)" = 未安装 ] || fail systemd-absent
acquire_lock
core_transaction_begin
core_transaction_restore
[ ! -e "$T/stops" ] || fail absent-main-stop-attempt
[ ! -d "$BASE_DIR/.core-transaction" ] || fail fresh-rollback-journal
printf 'PASS fresh systemd transaction restores before any service definition exists\n'
core_transaction_begin
printf candidate >"$XRAY_BIN"
printf candidate-unit >"$SYSTEMD_SERVICE_FILE"
core_transaction_restore
[ "$(cat "$T/stops")" = stopped ] || fail candidate-not-stopped
[ ! -e "$XRAY_BIN" ] && [ ! -e "$SYSTEMD_SERVICE_FILE" ] || fail candidate-not-removed
printf 'PASS failed fresh deployment stops candidate and removes only new owned files\n'
query_failed=1
case "$(service_state)" in 未知*) ;; *) fail failed-query-must-not-mean-absent ;; esac
if core_transaction_begin; then fail unknown-status-accepted; fi
release_lock
printf 'PASS unavailable systemd bus remains unknown and blocks deployment\n'
manager=openrc
[ "$(service_state)" = 未安装 ] || fail openrc-absent
stop_service
printf unit >"$OPENRC_SERVICE_FILE"
[ "$(service_state)" = 已停止 ] || fail openrc-stopped
openrc_rc=1
case "$(service_state)" in 未知*) ;; *) fail openrc-failed-query ;; esac
printf 'PASS OpenRC missing definition and failed status are distinct\n'
