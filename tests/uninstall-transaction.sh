#!/usr/bin/env bash
# Failure injection uses only a disposable tree and mocked service commands.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
write_old_otter_unit() {
  local unit="$1" tag="$2" root="$BASE_DIR/otter" node_dir="$BASE_DIR/otter/$2"
  cat >"$unit" <<EOF
[Unit]
Description=Otter Proxy Server ($tag)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
ReadWritePaths=$node_dir
WorkingDirectory=$node_dir
ExecStart=$root/bin/otter-server run --config $node_dir/server.toml
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
}
write_uninstall_fake_process() {
  local pid="$1" bin="$2" config="$3" stat_line i
  mkdir -p "$LEGACY_OTTER_PROC_ROOT/$pid"
  ln -s -- "$bin" "$LEGACY_OTTER_PROC_ROOT/$pid/exe"
  printf '%s\0run\0--config\0%s\0' "$bin" "$config" >"$LEGACY_OTTER_PROC_ROOT/$pid/cmdline"
  stat_line="$pid (otter ) worker) S"
  for ((i=0; i<18; i++)); do stat_line+=" 0"; done
  printf '%s %s\n' "$stat_line" 17201 >"$LEGACY_OTTER_PROC_ROOT/$pid/stat"
}

scenario() (
  local mode="$1" case_dir="$T/$1"
  export XM_TEST_MODE=1 NO_COLOR=1
  export BASE_DIR="$case_dir/base" LIB_DIR="$case_dir/lib" LOCK_FILE="$case_dir/control.lock" DATA_PLANE_DIR="$case_dir/state/data" LEGACY_OTTER_PROC_ROOT="$case_dir/proc"
  export LEGACY_OTTER_UNIT_DIR="$case_dir/otter-units" LEGACY_OTTER_STOP_TIMEOUT=0
  SIGNAL_LOG="$case_dir/signals.log"
  OTTER_ACTIVE_STATE=active
  mkdir -p "$case_dir/bin" "$DATA_PLANE_DIR" "$LEGACY_OTTER_PROC_ROOT" "$LEGACY_OTTER_UNIT_DIR"
  source "$ROOT/xm.sh"
  trap - EXIT ERR INT TERM
  XRAY_BIN="$case_dir/bin/xray"; TUIC_BIN="$case_dir/bin/tuic"; HYSTERIA_BIN="$case_dir/bin/hysteria"
  INSTALL_BIN="$case_dir/bin/xm"; MTP_BIN="$case_dir/bin/mtp"; CLOUDFLARED_BIN="$case_dir/bin/cloudflared"
  SYSTEMD_SERVICE_FILE="$case_dir/main.service"; SYSTEMD_WATCHDOG_SERVICE_FILE="$case_dir/watchdog.service"; SYSTEMD_WATCHDOG_TIMER_FILE="$case_dir/watchdog.timer"
  OPENRC_SERVICE_FILE="$case_dir/openrc"
  init_storage
  if [ "$mode" = legacy-move-failure ] || [ "$mode" = retire-failure ]; then
    mkdir -p "$BASE_DIR/otter/alpha" "$BASE_DIR/otter/bin"
    printf 'legacy node data\n' >"$BASE_DIR/otter/alpha/server.toml"
    printf '999999999\n' >"$BASE_DIR/otter/alpha/pid"
    printf 'legacy binary\n' >"$BASE_DIR/otter/bin/otter-server"
    jq -n '{alpha:{protocol:"otter",name:"legacy-alpha",port:443}}' >"$NODES_FILE"
    jq -n '{alpha:{password:"legacy-secret"}}' >"$SECRETS_FILE"
    if [ "$mode" = legacy-move-failure ]; then
      local unit="$LEGACY_OTTER_UNIT_DIR/otter-alpha.service"
      write_old_otter_unit "$unit" alpha
      rm -f -- "$BASE_DIR/otter/alpha/pid"
      write_uninstall_fake_process 7201 "$BASE_DIR/otter/bin/otter-server" "$BASE_DIR/otter/alpha/server.toml"
    fi
  fi
  if [ "$mode" = retire-failure ]; then
    printf '424242\n' >"$BASE_DIR/otter/alpha/pid"
    legacy_otter_pid_alive() { [ "$1" = 424242 ]; }
    legacy_otter_pid_matches() { return 1; }
  fi
  for path in "$XRAY_BIN" "$TUIC_BIN" "$HYSTERIA_BIN" "$INSTALL_BIN" "$MTP_BIN" "$CLOUDFLARED_BIN"; do printf 'fixture\n' >"$path"; done
  printf 'library\n' >"$LIB_DIR/proof"
  printf 'private-data\n' >"$DATA_PLANE_DIR/proof"
  uninstall_preflight() { :; }
  uninstall_path_guard() { :; }
  uninstall_no_mounts() { :; }
  systemd_available() { return 1; }; openrc_available() { return 1; }
  legacy_otter_systemd_available() { [ "$mode" = legacy-move-failure ]; }
  legacy_otter_systemctl() {
    local action="$1" property="" arg
    printf '%s\n' "$action $*" >>"$case_dir/otter-systemctl.log"
    case "$action" in
      show)
        for arg in "$@"; do case "$arg" in --property=*) property="$(printf '%s' "$arg" | sed 's/^--property=//')" ;; esac; done
        case "$property" in
          LoadState) printf 'loaded\n' ;;
          FragmentPath) printf '%s\n' "$(legacy_otter_unit_path alpha)" ;;
          DropInPaths) printf '\n' ;;
          ActiveState) printf '%s\n' "$OTTER_ACTIVE_STATE" ;;
          *) return 1 ;;
        esac
        ;;
      stop) OTTER_ACTIVE_STATE=inactive ;;
      disable|daemon-reload) : ;;
      *) return 1 ;;
    esac
  }
  legacy_otter_pid_alive() {
    if [ "$mode" = retire-failure ]; then [ "$1" = 424242 ]; else [ -d "$LEGACY_OTTER_PROC_ROOT/$1" ]; fi
  }
  legacy_otter_signal_pid() {
    printf '%s %s\n' "$1" "$2" >>"$SIGNAL_LOG"
    case "$2" in TERM|KILL) rm -rf -- "$LEGACY_OTTER_PROC_ROOT/$1" ;; *) return 1 ;; esac
  }
  service_state() { if [ "$mode" = unknown ]; then printf '未知'; else printf '运行中'; fi; }
  aux_pid_alive() { return 1; }
  sub_http_pid_file() { printf '%s/sub.pid' "$case_dir"; }
  sub_tunnel_pid_file() { printf '%s/sub-tunnel.pid' "$case_dir"; }
  command_exists() { [ "$1" != crontab ] && command -v "$1" >/dev/null 2>&1; }
  stop_argo_node() { :; }
  stop_service() { printf 'main-stop\n' >>"$case_dir/activity"; }
  sub_stop() { printf 'sub-stop\n' >>"$case_dir/activity"; }
  restore_network_tune() { :; }
  net_tune_state_file() { printf '%s/no-tune-state' "$case_dir"; }
  start_service() { if [ "${XM_MAIN_ONLY:-}" = 1 ]; then printf 'main-restore\n' >>"$case_dir/activity"; fi; return 0; }
  mv() {
    if { [ "$mode" = move-failure ] || [ "$mode" = legacy-move-failure ]; } && [ "${1:-}" = -- ] && [ "${2:-}" = "$LIB_DIR" ] && [ ! -f "$case_dir/injected" ]; then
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
    case "$mode" in
      move-failure) grep -Fxq main-restore "$case_dir/activity" || fail activity-not-restored ;;
      legacy-move-failure)
        grep -Fxq main-restore "$case_dir/activity" || fail activity-not-restored-after-retirement
        jq -e 'has("alpha")|not' "$NODES_FILE" >/dev/null || fail retired-node-restored
        [ ! -e "$LEGACY_OTTER_UNIT_DIR/otter-alpha.service" ] && [ ! -L "$LEGACY_OTTER_UNIT_DIR/otter-alpha.service" ] || fail retired-unit-revived
        [ ! -e "$LEGACY_OTTER_PROC_ROOT/7201" ] || fail retired-process-revived
        [ ! -e "$BASE_DIR/otter" ] && [ ! -L "$BASE_DIR/otter" ] || fail retired-source-revived
        ! grep -Eq '^(start|enable) ' "$case_dir/otter-systemctl.log" || fail retired-unit-activated
        grep -Fxq '7201 TERM' "$SIGNAL_LOG" || fail retired-process-not-signalled
        jq -e 'has("alpha")|not' "$SECRETS_FILE" >/dev/null || fail retired-secret-restored
        [ -f "${BASE_DIR}.otter-retired/state/alpha.json" ] || fail retired-node-not-archived
        [ -f "${BASE_DIR}.otter-retired/units/otter-alpha.service" ] || fail retired-unit-not-archived ;;
      retire-failure)
        jq -e 'has("alpha")' "$NODES_FILE" >/dev/null || fail migration-failure-lost-record
        [ -f "$BASE_DIR/otter/alpha/server.toml" ] || fail migration-failure-lost-source ;;
      *) [ ! -e "$case_dir/activity" ] || fail unknown-state-was-stopped ;;
    esac
  fi
  [ -z "$(find "$case_dir" -type d \( -name '.uninstall.*' -o -name '.xm-quarantine.*' \) -print -quit)" ] || fail retained-unexpected-material
  printf 'PASS uninstall %s\n' "$mode"
)
scenario move-failure
scenario retire-failure
scenario legacy-move-failure
scenario unknown
scenario success
