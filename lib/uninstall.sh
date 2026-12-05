#!/usr/bin/env bash
# Stop, quarantine, commit. Recovery material lives outside the removed trees.
# LOCK_* globals are consumed by the recovery engine's sourced storage module.
# shellcheck disable=SC2034
uninstall_restore_files() {
  local journal="$1" path quarantine rc=0
  while IFS=$'\t' read -r path quarantine; do
    [ -n "$path" ] || continue
    if [ -e "$quarantine/item" ] || [ -L "$quarantine/item" ]; then
      if [ -e "$path" ] || [ -L "$path" ]; then
        print_err "恢复目标已被占用：$path"; rc=1
      else mv -- "$quarantine/item" "$path" || rc=1; fi
    fi
  done <"$journal/paths.tsv"
  return "$rc"
}

uninstall_restore_activity() {
  local journal="$1" kind name active enabled rc=0
  if [ -f "$journal/cron" ]; then crontab "$journal/cron" || rc=1; fi
  if systemd_available; then systemctl daemon-reload || rc=1; fi
  # Files and units are restored before any previous activity is resumed.
  while IFS='|' read -r kind name active enabled; do
    case "$kind" in
      systemd)
        case "$enabled" in enabled) systemctl enable "$name" >/dev/null 2>&1 || rc=1 ;; enabled-runtime) systemctl enable --runtime "$name" >/dev/null 2>&1 || rc=1 ;; disabled) systemctl disable "$name" >/dev/null 2>&1 || rc=1 ;; esac
        if [ "$active" = active ]; then systemctl start "$name" || rc=1; fi ;;
      openrc)
        if [ "$enabled" = enabled ]; then rc-update add "$name" default || rc=1; fi
        if [ "$active" = 1 ]; then rc-service "$name" start || rc=1; fi ;;
      main) [ "$active" != 1 ] || XM_MAIN_ONLY=1 start_service || rc=1 ;;
      tuic) [ "$active" != 1 ] || start_tuic_service || rc=1 ;;
      hysteria) [ "$active" != 1 ] || start_hysteria_service || rc=1 ;;
      argo) [ "$active" != 1 ] || start_argo_node "$name" || rc=1 ;;
      otter) [ "$active" != 1 ] || otter_start_node "$name" || rc=1 ;;
      sub) [ "$active" != 1 ] || sub_start || rc=1 ;;
    esac
  done <"$journal/activity"
  if [ -f "$journal/tune.tsv" ]; then
    while IFS=$'\t' read -r kind name active; do
      [ -n "$kind" ] || continue
      net_tune_write "$kind" "$name" "$active" || rc=1
    done <"$journal/tune.tsv"
    if [ -f "$journal/tune-state.json" ]; then
      install_atomic "$journal/tune-state.json" "$(net_tune_state_file)" 0600 || rc=1
    fi
  fi
  return "$rc"
}

uninstall_capture_unit() {
  local name="$1" journal="$2" active enabled rc=0
  active="$(systemctl is-active "$name" 2>/dev/null)" || rc=$?
  case "$active:$rc" in active:0|inactive:3|failed:3) ;; *) return 1 ;; esac
  enabled="$(systemctl is-enabled "$name" 2>/dev/null)" || rc=$?
  case "$enabled" in enabled|enabled-runtime|disabled|static|indirect) ;; *) return 1 ;; esac
  printf 'systemd|%s|%s|%s\n' "$name" "$active" "$enabled" >>"$journal/activity"
}

uninstall_transaction() (
  local journal='' tags tag path quarantine kind state active unit keep=0 committed=0 changed=0 rc=0 cron_rc=0 journal_root
  local -a paths=("$BASE_DIR" "$LIB_DIR" "$DATA_PLANE_DIR" "$INSTALL_BIN" "$XRAY_BIN" "$TUIC_BIN" "$HYSTERIA_BIN")
  acquire_lock || return 1
  # Preflight is deliberately inside the same exclusion as file removal.
  uninstall_preflight || { release_lock; print_err '卸载路径/挂载/服务单元校验失败，保留文件。'; return 1; }
  tags="$(iter_node_tags)" || { release_lock; return 1; }
  state="$(service_state)"
  case "$state" in 运行中|已停止) ;; *) release_lock; print_err '服务状态未知，取消卸载。'; return 1 ;; esac
  journal_root="$(dirname "$DATA_PLANE_DIR")" || { release_lock; return 1; }
  if [ ! -e "$journal_root" ]; then install -d -m 0700 "$journal_root" || { release_lock; return 1; }; fi
  uninstall_path_guard "$journal_root" "$journal_root" root || { release_lock; return 1; }
  journal="$(mktemp -d "$journal_root/.uninstall.XXXXXX")" || { release_lock; return 1; }
  chmod 700 "$journal" || return 1
  : >"$journal/paths.tsv"; : >"$journal/activity"
  cp -- "$(xm_module_path uninstall)" "$journal/engine.sh" || return 1
  trap 'rc=$?; trap - EXIT INT TERM; if [ "$committed" = 0 ] && [ "$changed" = 1 ]; then uninstall_restore_files "$journal" && uninstall_restore_activity "$journal" || keep=1; fi; if [ "$keep" = 0 ]; then while IFS=$'"'"'\t'"'"' read -r path quarantine; do [ -z "$quarantine" ] || rmdir -- "$quarantine" 2>/dev/null || true; done <"$journal/paths.tsv"; rm -rf -- "$journal"; else print_err "卸载恢复未完成，运行：bash $journal/engine.sh --recover"; fi; release_lock || rc=1; exit "$rc"' EXIT
  trap 'exit 130' INT; trap 'exit 143' TERM
  if systemd_available; then
    for path in "$SYSTEMD_SERVICE_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" "$SYSTEMD_WATCHDOG_TIMER_FILE"; do
      [ ! -e "$path" ] || { uninstall_capture_unit "${path##*/}" "$journal" || return 1; paths+=("$path"); }
    done
  elif openrc_available; then
    active=0; [ "$state" != 运行中 ] || active=1
    kind=disabled
    [ ! -e "/etc/runlevels/default/$SERVICE_NAME" ] || kind=enabled
    printf 'openrc|%s|%s|%s\n' "$SERVICE_NAME" "$active" "$kind" >>"$journal/activity"
    paths+=("$OPENRC_SERVICE_FILE")
  else
    active=0; [ "$state" != 运行中 ] || active=1
    printf 'main||%s|\n' "$active" >>"$journal/activity"
  fi
  for kind in tuic hysteria; do
    active=0
    if [ "$kind" = tuic ]; then aux_pid_alive "$TUIC_PID_FILE" "$TUIC_BIN" && active=1
    else aux_pid_alive "$HYSTERIA_PID_FILE" "$HYSTERIA_BIN" && active=1; fi
    printf '%s||%s|\n' "$kind" "$active" >>"$journal/activity"
  done
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    active=0
    aux_pid_alive "$RUNTIME_DIR/$tag.pid" "$CLOUDFLARED_BIN" && active=1
    printf 'argo|%s|%s|\n' "$tag" "$active" >>"$journal/activity"
    if [ "$(node_value "$tag" protocol)" = otter ]; then
      active=0; otter_node_running "$tag" && active=1
      unit="$(otter_service_unit "$tag")"
      if [ -e "$unit" ]; then uninstall_unit_drift "$unit" && uninstall_capture_unit "${unit##*/}" "$journal" || return 1; paths+=("$unit"); fi
      printf 'otter|%s|%s|\n' "$tag" "$active" >>"$journal/activity"
    fi
  done <<<"$tags"
  active=0
  if aux_pid_alive "$(sub_http_pid_file)" "$(command -v darkhttpd || command -v python3 || true)" || aux_pid_alive "$(sub_tunnel_pid_file)" "$CLOUDFLARED_BIN"; then active=1; fi
  printf 'sub||%s|\n' "$active" >>"$journal/activity"
  if command_exists crontab; then
    LC_ALL=C crontab -l >"$journal/cron" 2>"$journal/cron.error" || cron_rc=$?
    if [ "$cron_rc" != 0 ]; then
      grep -qi 'no crontab' "$journal/cron.error" || return 1
      rm -f "$journal/cron"
    fi
  fi
  if [ -f "$(net_tune_state_file)" ]; then
    restore_network_tune --dry-run >/dev/null || return 1
    cp -p -- "$(net_tune_state_file)" "$journal/tune-state.json" || return 1
    : >"$journal/tune.tsv"
    while IFS=$'\t' read -r kind path; do
      state="$(net_tune_current "$kind" "$path")" || return 1
      printf '%s\t%s\t%s\n' "$kind" "$path" "$state" >>"$journal/tune.tsv" || return 1
    done < <(jq -r '.items[]|[.kind,.key]|@tsv' "$journal/tune-state.json")
  fi
  changed=1
  # Stop schedulers first so none can restart a process while it is removed.
  if systemd_available; then
    while IFS='|' read -r kind unit active state; do
      [ "$kind" != systemd ] || systemctl stop "$unit" || return 1
    done <"$journal/activity"
  fi
  if [ -f "$journal/cron" ]; then awk -v p="$WATCHDOG_TARGET" 'index($0,p)==0' "$journal/cron" >"$journal/cron.new" && crontab "$journal/cron.new" || return 1; fi
  while IFS= read -r tag; do [ -z "$tag" ] || stop_argo_node "$tag" || return 1; done <<<"$tags"
  otter_stop_all && stop_service && sub_stop || return 1
  restore_network_tune || return 1
  if systemd_available; then
    while IFS='|' read -r kind unit active state; do
      [ "$kind" != systemd ] || { case "$state" in enabled|enabled-runtime) systemctl disable "$unit" || return 1 ;; esac; }
    done <"$journal/activity"
  elif openrc_available; then rc-update del "$SERVICE_NAME" default || return 1; fi
  for path in "${paths[@]}"; do
    [ -e "$path" ] || continue
    uninstall_no_mounts "$path" || return 1
    quarantine="$(mktemp -d "$(dirname "$path")/.xm-quarantine.XXXXXX")" || return 1
    printf '%s\t%s\n' "$path" "$quarantine" >>"$journal/paths.tsv" || return 1
    mv -- "$path" "$quarantine/item" || return 1
  done
  if systemd_available; then systemctl daemon-reload || return 1; fi
  # Quarantine is the committed removal. Cleanup failure retains the private
  # material and is reported, rather than trying to restore a partially erased tree.
  printf 'committed\n' >"$journal/phase" || return 1
  committed=1
  while IFS=$'\t' read -r path quarantine; do
    rm -rf -- "$quarantine" || { keep=1; rc=1; }
  done <"$journal/paths.tsv"
  if [ "$rc" != 0 ]; then print_err "卸载已提交，隔离材料清理失败：$journal"; return 1; fi
  print_ok '项目已卸载；共用 cloudflared 与 mtp 入口保留。'
)

if [ "${BASH_SOURCE[0]}" = "$0" ] && [ "${1:-}" = --recover ]; then
  set -Eeuo pipefail
  journal="$(cd "$(dirname "$0")" && pwd)"
  [ "$(id -u)" = 0 ] && [ "$(stat -c %u "$journal")" = 0 ] && [ "$(stat -c %a "$journal")" = 700 ] || exit 1
  [ ! -f "$journal/phase" ] || { echo '卸载已经提交，不自动恢复部分清理材料。' >&2; exit 1; }
  [ ! -L /run/xray-manager ] && install -d -m 0700 /run/xray-manager || exit 1
  [ "$(stat -c %u /run/xray-manager)" = 0 ] || exit 1
  exec {recovery_fd}>/run/xray-manager/control.lock
  flock -w 30 "$recovery_fd" || exit 1
  trap 'flock -u "$recovery_fd" || true; exec {recovery_fd}>&-' EXIT
  print_err() { echo "$*" >&2; }
  uninstall_restore_files "$journal" || exit 1
  LIB_DIR=/usr/local/lib/xray-manager
  . "$LIB_DIR/env.sh"
  . "$LIB_DIR/upstream.env"
  xm_load_all
  LOCK_FD="$recovery_fd"; LOCK_BACKEND=flock; LOCK_HELD=true; LOCK_OWNER_PID="$BASHPID"
  uninstall_restore_activity "$journal"
  release_lock
  echo '文件与原活动已恢复；核对后可删除本恢复目录。'
fi
