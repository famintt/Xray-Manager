#!/usr/bin/env bash
# Persistent core deployment journal. Plain JSON/TSV state is never sourced.
core_transaction_begin() {
  local journal="$BASE_DIR/.core-transaction" stage path id=0 present snapshot state
  lock_owned_by_self || return 1
  [ ! -e "$journal" ] && [ ! -L "$journal" ] || return 1
  state="$(service_state)"
  case "$state" in 运行中|已停止|未安装) ;; *) print_err '核心升级前服务状态未知。'; return 1 ;; esac
  snapshot="$(backup_state)" || return 1
  stage="$(mktemp -d "$BASE_DIR/.core-preparing.XXXXXX")" || return 1
  mkdir "$stage/files" && chmod 700 "$stage" || return 1
  printf '%s\n' "$snapshot" >"$stage/snapshot"
  printf '%s\n' "$state" >"$stage/service-state"
  : >"$stage/files.tsv"
  # cloudflared is shared with other managers. Its verified publication must
  # survive an unrelated core rollback, including concurrent sibling updates.
  for path in "$XRAY_BIN" "$TUIC_BIN" "$HYSTERIA_BIN" \
      "$SYSTEMD_SERVICE_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" "$SYSTEMD_WATCHDOG_TIMER_FILE" "$OPENRC_SERVICE_FILE"; do
    release_regular_path "$path" || return 1
    present=0
    if [ -f "$path" ]; then present=1; cp -p -- "$path" "$stage/files/$id" || return 1; fi
    printf '%s\t%s\t%s\n' "$id" "$present" "$path" >>"$stage/files.tsv" || return 1
    id=$((id + 1))
  done
  printf 'prepared\n' >"$stage/phase"
  mv -- "$stage" "$journal"
}

core_transaction_restore() {
  local journal="$BASE_DIR/.core-transaction" snapshot state id present path mode tags tag rc=0
  lock_owned_by_self || return 1
  [ -d "$journal" ] && [ ! -L "$journal" ] || return 0
  if [ "$(cat "$journal/phase")" = committed ]; then rm -rf -- "$journal"; return $?; fi
  snapshot="$(cat "$journal/snapshot")" && state="$(cat "$journal/service-state")" || return 1
  case "$snapshot" in "$BASE_DIR"/backups/*) ;; *) return 1 ;; esac
  printf 'restoring\n' >"$journal/phase" || return 1
  tags="$(iter_node_tags)" || rc=1
  while IFS= read -r tag; do [ -z "$tag" ] || stop_argo_node "$tag" || rc=1; done <<<"$tags"
  stop_service || rc=1
  while IFS=$'\t' read -r id present path; do
    # Preserve shared bytes even when recovering a journal made by an older
    # candidate that included cloudflared in its owned-file inventory.
    [ "$path" != "$CLOUDFLARED_BIN" ] || continue
    case "$path" in "$XRAY_BIN"|"$TUIC_BIN"|"$HYSTERIA_BIN"|"$CLOUDFLARED_BIN"|"$SYSTEMD_SERVICE_FILE"|"$SYSTEMD_WATCHDOG_SERVICE_FILE"|"$SYSTEMD_WATCHDOG_TIMER_FILE"|"$OPENRC_SERVICE_FILE") ;; *) rc=1; continue ;; esac
    if [ "$present" = 1 ]; then
      mode="$(stat -c %a "$journal/files/$id")" || { rc=1; continue; }
      install_atomic "$journal/files/$id" "$path" "$mode" || rc=1
    elif [ "$present" = 0 ]; then rm -f -- "$path" || rc=1
    else rc=1; fi
  done <"$journal/files.tsv"
  restore_snapshot "$snapshot" || rc=1
  if systemd_available; then systemctl daemon-reload || rc=1; fi
  if [ "$state" = 运行中 ]; then start_service && restart_all_argo_nodes || rc=1; fi
  if [ "$rc" = 0 ]; then rm -rf -- "$journal"
  else printf 'restore-failed\n' >"$journal/phase"; print_err "核心恢复未完成，保留材料：$journal"; return 1; fi
}

core_transaction_commit() {
  local journal="$BASE_DIR/.core-transaction" tmp
  lock_owned_by_self && [ -d "$journal" ] || return 1
  mkdir -p "$BASE_DIR/receipts" && chmod 700 "$BASE_DIR/receipts" || return 1
  tmp="$(mktemp "$BASE_DIR/receipts/.core-stage.XXXXXX")" || return 1
  jq -n --arg code "$SCRIPT_VERSION" --arg core "$XRAY_VERSION_PLAIN" --arg at "$(date -u +%FT%TZ)" \
    '{schema:1,stage:"core",code_version:$code,target_core:$core,status:"committed",verified_at:$at}' >"$tmp" && \
    install_atomic "$tmp" "$BASE_DIR/receipts/core-stage.json" 0600 || { rm -f -- "$tmp"; return 1; }
  rm -f -- "$tmp"
  printf 'committed\n' >"$journal/phase" && rm -rf -- "$journal"
}
