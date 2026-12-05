#!/usr/bin/env bash
# Version convergence for raw, hash-pinned official sidecar assets.
set -Eeuo pipefail

# Read-only inventory: receipts are data, and installed bytes must still match.
component_status_text() {
  local component binary target expected receipt installed integrity health actual arch port tags tag
  arch="$(detect_arch 2>/dev/null || true)"
  [ -n "$arch" ] || arch=unknown
  printf '组件 | 目标 | 实装 | 摘要来源 | 当前状态\n'
  for component in xray tuic hysteria cloudflared; do
    case "$component" in
      xray) binary="$XRAY_BIN"; target="$XRAY_VERSION_PLAIN"; expected="${XRAY_SHA256[$arch]:-}" ;;
      tuic) binary="$TUIC_BIN"; target="$TUIC_VERSION"; expected="${TUIC_SHA256[$arch]:-}" ;;
      hysteria) binary="$HYSTERIA_BIN"; target="$HYSTERIA_VERSION"; expected="${HYSTERIA_SHA256[$arch]:-}" ;;
      cloudflared) binary="$CLOUDFLARED_BIN"; target="$CLOUDFLARED_FALLBACK_VERSION"; expected="${CLOUDFLARED_SHA256[$arch]:-}" ;;
    esac
    installed=unknown; integrity=unknown; health=absent
    receipt="$BASE_DIR/receipts/$component.json"
    if [ -f "$binary" ] && [ ! -L "$binary" ]; then
      health=stopped
      actual="$(sha256_file "$binary" 2>/dev/null || true)"
      if [ -f "$receipt" ] && [ ! -L "$receipt" ] && jq -e --arg c "$component" --arg h "$actual" \
        '.schema==1 and .component==$c and .binary_sha256==$h and (.installed_version|type=="string")' "$receipt" >/dev/null 2>&1; then
        installed="$(jq -r '.installed_version' "$receipt")"
        integrity=previous-receipt
        if jq -e --arg h "$expected" '.asset_sha256==$h' "$receipt" >/dev/null 2>&1; then integrity=fixed-sha256; fi
      elif [ "$component" = cloudflared ] && [ -n "$expected" ] && [ "$actual" = "$expected" ]; then
        installed="$target"; integrity=fixed-sha256
      fi
      case "$component" in
        xray) health="$(service_state)" ;;
        tuic) if [ -f "$TUIC_CONFIG_FILE" ]; then health=not-ready; if port="$(aux_config_port "$TUIC_CONFIG_FILE" 2>/dev/null)" && aux_listener_ready "$TUIC_PID_FILE" "$binary" "$port"; then health=ready; fi; fi ;;
        hysteria) if [ -f "$HYSTERIA_CONFIG_FILE" ]; then health=not-ready; if port="$(aux_config_port "$HYSTERIA_CONFIG_FILE" 2>/dev/null)" && aux_listener_ready "$HYSTERIA_PID_FILE" "$binary" "$port"; then health=ready; fi; fi ;;
        cloudflared)
          if argo_required; then
            health=running
            tags="$(iter_node_tags)" || health=unknown
            while IFS= read -r tag; do
              [ -n "$tag" ] || continue
              case "$(node_value "$tag" protocol)" in *-argo) aux_pid_alive "$RUNTIME_DIR/$tag.pid" "$binary" || health=not-ready ;; esac
            done <<<"$tags"
          fi ;;
      esac
    fi
    printf '%s | %s | %s | %s | %s\n' "$component" "$target" "$installed" "$integrity" "$health"
  done
}

aux_runtime_version() {
  local component="$1" binary="$2" target="$3" output wanted
  command_exists timeout || { print_err 'sidecar 校验需要 timeout。'; return 1; }
  case "$component" in
    tuic) wanted="${target#tuic-server-}"; output="$(timeout -k 1 10 "$binary" --version 2>&1)" || return 1 ;;
    hysteria) wanted="${target#app/v}"; output="$(timeout -k 1 10 "$binary" version 2>&1)" || return 1 ;;
    *) return 1 ;;
  esac
  # Match a complete numeric version token, never a substring such as 1.0.0.1.
  printf '%s\n' "$output" | awk -v want="$wanted" '
    {for(i=1;i<=NF;i++){v=$i; sub(/^v/,"",v); if(v==want) found=1}}
    END{exit !found}'
}

aux_write_receipt() {
  local out="$1" component="$2" version="$3" arch="$4" asset="$5" binary_hash="$6" health="$7"
  jq -n --arg component "$component" --arg version "$version" --arg arch "$arch" \
    --arg asset "$asset" --arg binary "$binary_hash" --arg health "$health" \
    --arg at "$(date -u +%FT%TZ)" \
    '{schema:1,component:$component,target_version:$version,installed_version:$version,version:$version,arch:$arch,asset_sha256:$asset,binary_sha256:$binary,verified_at:$at,health:$health}' >"$out" && chmod 600 "$out"
}

aux_receipt_matches() {
  local receipt="$1" component="$2" version="$3" arch="$4" expected="$5" binary="$6" actual
  [ -x "$binary" ] && [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 1
  actual="$(sha256_file "$binary")" || return 1
  jq -e --arg c "$component" --arg v "$version" --arg a "$arch" --arg h "$expected" --arg b "$actual" \
    '.schema==1 and .component==$c and .target_version==$v and .installed_version==$v and .arch==$a and .asset_sha256==$h and .binary_sha256==$b and $h==$b' "$receipt" >/dev/null
}

aux_update_restore() {
  local tx="$1" binary="$2" receipt="$3" config="$4" component="$5" was_active="$6" rc=0
  case "$component" in
    tuic) kill_pid_file "$TUIC_PID_FILE" "$binary" || rc=1 ;;
    hysteria) kill_pid_file "$HYSTERIA_PID_FILE" "$binary" || rc=1 ;;
  esac
  if [ -f "$tx/old-binary" ]; then install_atomic "$tx/old-binary" "$binary" || rc=1
  else rm -f -- "$binary" || rc=1; fi
  if [ -f "$tx/old-receipt" ]; then install_atomic "$tx/old-receipt" "$receipt" 0600 || rc=1
  else rm -f -- "$receipt" || rc=1; fi
  if [ -f "$tx/old-config" ]; then install_atomic "$tx/old-config" "$config" 0600 || rc=1; fi
  if [ "$was_active" = 1 ]; then
    case "$component" in tuic) start_tuic_service || rc=1 ;; hysteria) start_hysteria_service || rc=1 ;; esac
  fi
  return "$rc"
}

converge_aux_core() (
  local component="$1" binary="$2" version="$3" arch="$4" asset="$5" expected="$6" url="$7" mirror="${8:-}"
  local receipt="${BASE_DIR}/receipts/${component}.json" config pidfile tx actual was_active=0 health=runtime migrated=0
  local -a urls=("$url")
  [ -n "$mirror" ] && urls+=("$mirror/$asset")
  [[ "$expected" =~ ^[a-f0-9]{64}$ ]] && [ -n "$asset" ] || return 1
  [ ! -L "$binary" ] && [ ! -L "${BASE_DIR}/receipts" ] || return 1
  mkdir -p "${BASE_DIR}/receipts" && chmod 700 "${BASE_DIR}/receipts" || return 1
  if aux_receipt_matches "$receipt" "$component" "$version" "$arch" "$expected" "$binary"; then return 0; fi
  case "$component" in
    tuic) config="$TUIC_CONFIG_FILE"; pidfile="$TUIC_PID_FILE" ;;
    hysteria) config="$HYSTERIA_CONFIG_FILE"; pidfile="$HYSTERIA_PID_FILE" ;;
    *) return 1 ;;
  esac
  tx="$(mktemp -d "${BASE_DIR}/.aux-update-${component}.XXXXXX")" || return 1
  local keep=0 published=0 committed=0
  # Signals also restore the previous bytes and activity; leave material if recovery fails.
  trap 'rc=$?; trap - EXIT INT TERM; if [ "$published" = 1 ] && [ "$committed" = 0 ]; then aux_update_restore "$tx" "$binary" "$receipt" "$config" "$component" "$was_active" || keep=1; fi; if [ "$keep" = 0 ]; then rm -rf -- "$tx"; else print_err "sidecar 恢复未完成，材料：$tx"; fi; exit "$rc"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  [ ! -e "$binary" ] || cp -p -- "$binary" "$tx/old-binary" || return 1
  [ ! -e "$receipt" ] || cp -p -- "$receipt" "$tx/old-receipt" || return 1
  [ ! -e "$config" ] || cp -p -- "$config" "$tx/old-config" || return 1
  if aux_pid_alive "$pidfile" "$binary"; then was_active=1; fi
  # Migrate unknown legacy installations only after digest AND version proof.
  if [ -x "$binary" ] && sha256_matches "$binary" "$expected" && aux_runtime_version "$component" "$binary" "$version"; then
    cp -p -- "$binary" "$tx/candidate" || return 1
    migrated=1
  else
    print_info "准备 ${component} ${version} (${arch})"
    download_file_multi "$tx/candidate" "${urls[@]}" || return 1
    sha256_matches "$tx/candidate" "$expected" || { print_err "${component} 摘要不匹配。"; return 1; }
    chmod 700 "$tx/candidate" && aux_runtime_version "$component" "$tx/candidate" "$version" || return 1
  fi
  actual="$(sha256_file "$tx/candidate")" || return 1
  # JSON config validation includes certificates; the actual candidate is then
  # checked by its real listener when replacing an already active service.
  if [ -f "$config" ]; then
    jq -e 'type=="object"' "$config" >/dev/null && aux_config_port "$config" >/dev/null || return 1
  fi
  aux_write_receipt "$tx/receipt" "$component" "$version" "$arch" "$expected" "$actual" "$health" || return 1
  if [ "$was_active" = 1 ] && [ "$migrated" = 0 ]; then kill_pid_file "$pidfile" "$binary" || return 1; fi
  published=1
  install_atomic "$tx/candidate" "$binary" || return 1
  if [ "$was_active" = 1 ]; then
    case "$component" in tuic) start_tuic_service || return 1 ;; hysteria) start_hysteria_service || return 1 ;; esac
    health=listener
    aux_write_receipt "$tx/receipt" "$component" "$version" "$arch" "$expected" "$actual" "$health" || return 1
  fi
  install_atomic "$tx/receipt" "$receipt" 0600 || return 1
  committed=1
  print_ok "${component} 已收敛到 ${version}；回执：${receipt}"
)
