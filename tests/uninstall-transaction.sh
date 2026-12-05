#!/usr/bin/env bash
# Failure injection uses only a disposable tree and mocked service commands.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
scenario() (
  local mode="$1" case_dir="$T/$1"
  export XM_TEST_MODE=1 NO_COLOR=1
  export BASE_DIR="$case_dir/base" LIB_DIR="$case_dir/lib" LOCK_FILE="$case_dir/control.lock" DATA_PLANE_DIR="$case_dir/state/data"
  mkdir -p "$case_dir/bin" "$DATA_PLANE_DIR"
  source "$ROOT/xm.sh"
  trap - EXIT ERR INT TERM
  XRAY_BIN="$case_dir/bin/xray"; TUIC_BIN="$case_dir/bin/tuic"; HYSTERIA_BIN="$case_dir/bin/hysteria"
  INSTALL_BIN="$case_dir/bin/xm"; MTP_BIN="$case_dir/bin/mtp"; CLOUDFLARED_BIN="$case_dir/bin/cloudflared"
  SYSTEMD_SERVICE_FILE="$case_dir/main.service"; SYSTEMD_WATCHDOG_SERVICE_FILE="$case_dir/watchdog.service"; SYSTEMD_WATCHDOG_TIMER_FILE="$case_dir/watchdog.timer"
  OPENRC_SERVICE_FILE="$case_dir/openrc"
  init_storage
  for path in "$XRAY_BIN" "$TUIC_BIN" "$HYSTERIA_BIN" "$INSTALL_BIN" "$MTP_BIN" "$CLOUDFLARED_BIN"; do printf 'fixture\n' >"$path"; done
  printf 'library\n' >"$LIB_DIR/proof"
  printf 'private-data\n' >"$DATA_PLANE_DIR/proof"
  uninstall_preflight() { :; }
  uninstall_path_guard() { :; }
  uninstall_no_mounts() { :; }
  systemd_available() { return 1; }; openrc_available() { return 1; }
  service_state() { if [ "$mode" = unknown ]; then printf '未知'; else printf '运行中'; fi; }
  aux_pid_alive() { return 1; }
  sub_http_pid_file() { printf '%s/sub.pid' "$case_dir"; }
  sub_tunnel_pid_file() { printf '%s/sub-tunnel.pid' "$case_dir"; }
  command_exists() { [ "$1" != crontab ] && command -v "$1" >/dev/null 2>&1; }
  otter_stop_all() { printf 'otter-stop\n' >>"$case_dir/activity"; }
  stop_service() { printf 'main-stop\n' >>"$case_dir/activity"; }
  sub_stop() { printf 'sub-stop\n' >>"$case_dir/activity"; }
  restore_network_tune() { :; }
  net_tune_state_file() { printf '%s/no-tune-state' "$case_dir"; }
  start_service() { [ "${XM_MAIN_ONLY:-}" = 1 ] && printf 'main-restore\n' >>"$case_dir/activity"; }
  mv() {
    if [ "$mode" = move-failure ] && [ "${1:-}" = -- ] && [ "${2:-}" = "$LIB_DIR" ] && [ ! -f "$case_dir/injected" ]; then
      touch "$case_dir/injected"; return 71
    fi
    command mv "$@"
  }
  if [ "$mode" = success ]; then
    uninstall_transaction || fail success-return
    for path in "$BASE_DIR" "$LIB_DIR" "$DATA_PLANE_DIR" "$XRAY_BIN" "$TUIC_BIN" "$HYSTERIA_BIN" "$INSTALL_BIN"; do [ ! -e "$path" ] || fail "not-removed:$path"; done
    [ -f "$MTP_BIN" ] && [ -f "$CLOUDFLARED_BIN" ] || fail shared-tool-removed
  else
    if uninstall_transaction; then fail "$mode accepted"; fi
    [ -f "$BASE_DIR/nodes.json" ] && [ -f "$LIB_DIR/proof" ] && [ -f "$DATA_PLANE_DIR/proof" ] && [ -f "$XRAY_BIN" ] || fail "$mode lost-files"
    if [ "$mode" = move-failure ]; then grep -Fxq main-restore "$case_dir/activity" || fail activity-not-restored
    else [ ! -e "$case_dir/activity" ] || fail unknown-state-was-stopped; fi
  fi
  [ -z "$(find "$case_dir" -type d \( -name '.uninstall.*' -o -name '.xm-quarantine.*' \) -print -quit)" ] || fail retained-unexpected-material
  printf 'PASS uninstall %s\n' "$mode"
)
scenario move-failure
scenario unknown
scenario success
