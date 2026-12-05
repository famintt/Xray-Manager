#!/usr/bin/env bash
# Per-file atomic release transaction. This file also runs independently from its journal.
release_phase() {
  local tmp
  tmp="$(mktemp "$RELEASE_JOURNAL/.phase.XXXXXX")" || return 1
  printf '%s\n' "$1" >"$tmp" && mv "$tmp" "$RELEASE_JOURNAL/phase"
}
release_regular_path() {
  local path="$1" parent
  [[ "$path" == /* && "$path" != / && "$path" != *$'\t'* && "$path" != *$'\n'* ]] || return 1
  [ ! -L "$path" ] || return 1
  parent="$(dirname "$path")"
  while [ "$parent" != / ]; do
    [ ! -L "$parent" ] || return 1
    parent="$(dirname "$parent")"
  done
  [ ! -e "$path" ] || [ -f "$path" ]
}
release_atomic_copy() {
  local source="$1" target="$2" mode="$3" tmp
  release_regular_path "$target" || return 1
  mkdir -p "$(dirname "$target")" || return 1
  tmp="$(mktemp "$(dirname "$target")/.xm-release.XXXXXX")" || return 1
  if ! cp -p "$source" "$tmp" || ! chmod "$mode" "$tmp" || ! mv -f "$tmp" "$target"; then
    rm -f "$tmp"; return 1
  fi
}
release_validate_tree() {
  local root="$1" f modules m entry version
  [ -d "$root/lib" ] && [ -f "$root/VERSION" ] && [ -f "$root/metadata/upstream.env" ] || return 1
  [ -z "$(find "$root" -type l -print -quit)" ] || return 1
  version="$(tr -d '\r\n' <"$root/VERSION")"
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[a-z]+\.[0-9]+)?$ ]] || return 1
  for entry in xm.sh mtp.sh scripts/watchdog.sh; do
    [ -f "$root/$entry" ] && bash -n "$root/$entry" || return 1
  done
  for entry in xm.sh mtp.sh; do
    [ "$(sed -n 's/^SCRIPT_VERSION="\([^"]*\)".*/v\1/p' "$root/$entry" | head -n1)" = "$version" ] || return 1
  done
  modules="$(sed -n 's/^XM_MODULES=(\([^)]*\)).*/\1/p' "$root/lib/env.sh")"
  [ -n "$modules" ] || return 1
  local -A seen=()
  for m in $modules; do
    [[ "$m" =~ ^[a-z][a-z-]*$ ]] && [ -z "${seen[$m]:-}" ] || return 1
    seen[$m]=1
    [ -f "$root/lib/$m.sh" ] || return 1
  done
  for f in "$root"/lib/*.sh; do
    m="$(basename "$f" .sh)"
    [ "${seen[$m]:-}" = 1 ] && bash -n "$f" || return 1
  done
  bash -n "$root/metadata/upstream.env"
}
release_paths() {
  local f
  for f in "$LIB_DIR"/*.sh "$1"/lib/*.sh; do
    [ -f "$f" ] || continue
    printf '%s\n' "$LIB_DIR/$(basename "$f")"
  done
  printf '%s\n' "$UPSTREAM_ENV" "$WATCHDOG_TARGET" "$INSTALL_BIN" "${MTP_BIN:-/usr/local/bin/mtp}"
  for f in XRAY_BIN TUIC_BIN HYSTERIA_BIN CLOUDFLARED_BIN; do
    [ -z "${!f:-}" ] || printf '%s\n' "${!f}"
  done
  for f in SYSTEMD_SERVICE_FILE SYSTEMD_WATCHDOG_SERVICE_FILE SYSTEMD_WATCHDOG_TIMER_FILE OPENRC_SERVICE_FILE; do
    [ -z "${!f:-}" ] || printf '%s\n' "${!f}"
  done
}
release_runtime() (
  # Always source the selected complete version in a fresh process, never the updater's old functions.
  local code="$1" mode="$2" snapshot="${3:-}" inherited_release_lock_fd="${LOCK_FD:-}"
  export XM_RELEASE_RECOVERING=1
  SOURCE_ROOT="$code"
  . "$code/lib/env.sh" || exit 1
  . "$code/metadata/upstream.env" || exit 1
  xm_load_all || exit 1
  LOCK_HELD=true; LOCK_OWNER_PID="$BASHPID"
  LOCK_FD="$inherited_release_lock_fd"; export LOCK_FD
  if [ "$mode" = restore ]; then
    stop_service || return 1
    # The previous release may not understand the new snapshot format.
    . "$RELEASE_JOURNAL/snapshot-engine.sh" || return 1
    restore_snapshot "$snapshot" || return 1
    if [ "$(cat "$RELEASE_JOURNAL/was-running")" = 1 ]; then
      start_service && restart_all_argo_nodes || return 1
    fi
    return 0
  fi
  if [ -x "$XRAY_BIN" ] && [ -s "$CONFIG_FILE" ]; then
    "$XRAY_BIN" run -test -config "$CONFIG_FILE" >/dev/null 2>&1 || return 1
    render_config || return 1
    if systemd_available; then create_systemd_units || return 1
    elif openrc_available; then create_openrc_units || return 1; fi
    start_service && restart_all_argo_nodes || return 1
  fi
  ensure_sub || return 1
)
release_restore() {
  local id path present mode rc=0
  release_phase restoring || return 1
  while IFS=$'\t' read -r id present mode path; do
    # Another manager may have published a verified shared dependency since
    # this journal began. An older backup (or an absence marker) is not proof
    # that this transaction still owns the current bytes.
    case "$path" in "${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}"|"${MTP_BIN:-/usr/local/bin/mtp}") continue ;; esac
    release_regular_path "$path" || { rc=1; continue; }
    if [ "$present" = 1 ]; then
      release_atomic_copy "$RELEASE_JOURNAL/files/$id" "$path" "$mode" || rc=1
    else
      rm -f -- "$path" || rc=1
    fi
  done <"$RELEASE_JOURNAL/manifest"
  if [ "$rc" = 0 ] && [ -f "$RELEASE_JOURNAL/snapshot" ]; then
    release_runtime "$RELEASE_JOURNAL/old-code" restore "$(cat "$RELEASE_JOURNAL/snapshot")" || rc=1
  fi
  if [ "$rc" != 0 ]; then
    release_phase restore-failed || true
    echo "Release recovery failed; journal retained: $RELEASE_JOURNAL" >&2
    return 1
  fi
  release_phase rolled-back || return 1
}
release_engine_exit() {
  local status="$1" phase
  trap - EXIT ERR INT TERM
  phase="$(cat "$RELEASE_JOURNAL/phase" 2>/dev/null)"
  if [ "$phase" != committed ] && [ "$phase" != rolled-back ]; then
    [ "$status" != 0 ] || status=1
    if release_restore; then rm -rf -- "$RELEASE_JOURNAL"
    else echo "Original exit=$status; restore incomplete." >&2; fi
  fi
  exit "$status"
}
release_install_recovery_launcher() {
  local tmp
  tmp="$(mktemp "$(dirname "$INSTALL_BIN")/.xm-entry.XXXXXX")" || return 1
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    printf 'journal=%q\nentry=%q\n' "$RELEASE_JOURNAL" "$INSTALL_BIN"
    cat <<'RECOVERY_ENTRY'
[ -d "$journal" ] && [ ! -L "$journal" ] && [ -f "$journal/engine.sh" ] && [ ! -L "$journal/engine.sh" ] || exit 1
for target in "$journal/engine.sh" "$journal/context.sh"; do
  path="$target"
  while :; do
    [ ! -L "$path" ] || exit 1
    owner="$(stat -c %u "$path")"; mode="$(stat -c %a "$path")"
    [ "$owner" = 0 ] || exit 1
    if (( (8#$mode & 0022) != 0 )); then
      [ -d "$path" ] && (( (8#$mode & 01000) != 0 )) || exit 1
    fi
    [ "$path" != / ] || break
    path="$(dirname "$path")"
  done
done
bash "$journal/engine.sh" --recover
exec bash "$entry" "$@"
RECOVERY_ENTRY
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0755 "$tmp" && mv -f "$tmp" "$INSTALL_BIN" || { rm -f "$tmp"; return 1; }
}
release_engine_apply() {
  local root="$1" f target count=0
  trap 'release_engine_exit "$?"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  release_phase replacing || return 1
  # First replace the public entry with an independent recovery launcher. This
  # also protects an old installed env.sh which has no preload recovery yet.
  release_install_recovery_launcher || return 1
  for f in "$root"/lib/*.sh; do
    release_atomic_copy "$f" "$LIB_DIR/$(basename "$f")" 0644 || return 1
    count=$((count + 1))
    if [ "${XM_TEST_MODE:-0}" = 1 ] && [ "${XM_RELEASE_FAIL_AFTER:-0}" = "$count" ]; then return 73; fi
  done
  for f in "$LIB_DIR"/*.sh; do
    [ -f "$root/lib/$(basename "$f")" ] || rm -f -- "$f" || return 1
  done
  release_atomic_copy "$root/metadata/upstream.env" "$UPSTREAM_ENV" 0644 &&
    release_atomic_copy "$root/scripts/watchdog.sh" "$WATCHDOG_TARGET" 0755 &&
    release_atomic_copy "$root/mtp.sh" "${MTP_BIN:-/usr/local/bin/mtp}" 0755 &&
    release_atomic_copy "$root/xm.sh" "$INSTALL_BIN" 0755 || return 1
  release_phase validating || return 1
  if [ -f "$RELEASE_JOURNAL/snapshot" ]; then release_runtime "$root" check || return 1; fi
  local code_receipt version
  mkdir -p "$BASE_DIR/receipts" && chmod 700 "$BASE_DIR/receipts" || return 1
  code_receipt="$(mktemp "$BASE_DIR/receipts/.code-stage.XXXXXX")" || return 1
  version="$(tr -d '\r\n' <"$root/VERSION")"
  jq -n --arg version "$version" --arg at "$(date -u +%FT%TZ)" \
    '{schema:1,stage:"code",version:$version,status:"committed",verified_at:$at}' >"$code_receipt" && \
    release_atomic_copy "$code_receipt" "$BASE_DIR/receipts/code-stage.json" 0600 || return 1
  rm -f -- "$code_receipt"
  release_phase committed || return 1
  trap - EXIT INT TERM
  rm -rf -- "$RELEASE_JOURNAL"
}
release_apply_tree() {
  local root="$1" stage path id=0 present mode key snapshot='' running=0 status=0
  command -v flock >/dev/null || { echo "Release transactions require flock (util-linux)." >&2; return 1; }
  if declare -F lock_owned_by_self >/dev/null; then lock_owned_by_self || return 1; fi
  release_validate_tree "$root" || { echo 'Release candidate is incomplete or invalid.' >&2; return 1; }
  RELEASE_JOURNAL="$BASE_DIR/.release-transaction"
  [ ! -e "$RELEASE_JOURNAL" ] && [ ! -L "$RELEASE_JOURNAL" ] || return 1
  mkdir -p "$BASE_DIR" "$LIB_DIR" || return 1
  stage="$(mktemp -d "$BASE_DIR/.release-preparing.XXXXXX")" || return 1
  chmod 0700 "$stage" || return 1
  mkdir "$stage/files" "$stage/old-code" "$stage/old-code/lib" "$stage/old-code/metadata" || return 1
  if declare -F backup_state >/dev/null && [ -f "$LIB_DIR/env.sh" ]; then
    snapshot="$(backup_state)" || return 1
    declare -f state_snapshot_keys state_snapshot_path restore_snapshot >"$stage/snapshot-engine.sh" || return 1
    chmod 0600 "$stage/snapshot-engine.sh" || return 1
    printf '%s\n' "$snapshot" >"$stage/snapshot" || return 1
    [ "$(service_state)" != 运行中 ] || running=1
    # Prefer the actual installed old implementation; first installation has no rollback service.
    cp -a "$LIB_DIR"/*.sh "$stage/old-code/lib/" || return 1
    cp -p "$UPSTREAM_ENV" "$stage/old-code/metadata/upstream.env" || return 1
  fi
  printf '%s\n' "$running" >"$stage/was-running" || return 1
  release_paths "$root" | sort -u >"$stage/paths" || return 1
  : >"$stage/manifest"
  while IFS= read -r path; do
    release_regular_path "$path" || return 1
    present=0; mode=0644
    if [ -f "$path" ]; then
      present=1; mode="$(stat -c %a "$path")" || return 1
      cp -p "$path" "$stage/files/$id" || return 1
    fi
    printf '%s\t%s\t%s\t%s\n' "$id" "$present" "$mode" "$path" >>"$stage/manifest" || return 1
    id=$((id + 1))
  done <"$stage/paths"
  : >"$stage/context.sh"
  for key in BASE_DIR LIB_DIR INSTALL_BIN MTP_BIN UPSTREAM_ENV WATCHDOG_TARGET XRAY_BIN TUIC_BIN HYSTERIA_BIN CLOUDFLARED_BIN CONFIG_FILE TUIC_CONFIG_FILE HYSTERIA_CONFIG_FILE NODES_FILE SECRETS_FILE SETTING_FILE CERT_DIR LOG_DIR RUNTIME_DIR DATA_PLANE_DIR LOCK_FILE LOCK_FD SYSTEMD_SERVICE_FILE SYSTEMD_WATCHDOG_SERVICE_FILE SYSTEMD_WATCHDOG_TIMER_FILE OPENRC_SERVICE_FILE; do
    if [ -n "${!key:-}" ]; then printf 'export %s=%q\n' "$key" "${!key}" >>"$stage/context.sh" || return 1; fi
  done
  # A frozen, root-private independent engine survives deletion of any live lib file.
  cp "${BASH_SOURCE[0]}" "$stage/engine.sh" || return 1
  chmod 0600 "$stage/engine.sh" "$stage/context.sh" || return 1
  printf 'prepared\n' >"$stage/phase" || return 1
  mv "$stage" "$RELEASE_JOURNAL" || return 1
  export RELEASE_JOURNAL
  bash "$RELEASE_JOURNAL/engine.sh" --apply "$root" &
  RELEASE_CHILD_PID=$!
  wait "$RELEASE_CHILD_PID" || status=$?
  RELEASE_CHILD_PID=""
  return "$status"
}
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -eEuo pipefail
  umask 077
  RELEASE_JOURNAL="$(cd "$(dirname "$0")" && pwd)"
  . "$RELEASE_JOURNAL/context.sh"
  case "${1:-}" in
    --apply) release_engine_apply "$2" ;;
    --recover)
      # Preload calls this before any replaceable module is sourced.
      if [ "$LOCK_FILE" = /run/xray-manager/control.lock ]; then
        [ ! -L /run/xray-manager ] && install -d -m 0700 /run/xray-manager || exit 1
        [ "$(stat -c %u /run/xray-manager)" = 0 ] || exit 1
      fi
      exec {recovery_fd}>"$LOCK_FILE"
      flock -w "${LOCK_TIMEOUT:-30}" "$recovery_fd" || exit 1
      # Old service launchers may inherit descriptors; unlock the shared open
      # description explicitly even when a restored daemon keeps it open.
      trap 'flock -u "$recovery_fd" || true; exec {recovery_fd}>&-' EXIT
      LOCK_FD="$recovery_fd"; export LOCK_FD
      case "$(cat "$RELEASE_JOURNAL/phase")" in
        committed|rolled-back) ;;
        *) release_restore || exit 1 ;;
      esac
      rm -rf -- "$RELEASE_JOURNAL"
      ;;
    *) exit 2 ;;
  esac
fi
