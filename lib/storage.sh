#!/usr/bin/env bash
set -eEuo pipefail

umask 077

ensure_dir_mode() {
  local dir="$1"
  local mode="$2"
  if install -d -m "$mode" "$dir" 2>/dev/null; then
    return 0
  fi
  mkdir -p "$dir" || return 1
  chmod "$mode" "$dir"
}

ensure_file_mode() {
  local file="$1"
  local mode="$2"
  local default_content="${3:-}"
  if [ ! -f "$file" ]; then
    printf '%s' "$default_content" >"$file" || return 1
  fi
  chmod "$mode" "$file"
}

storage_prepare_dirs() {
  if [ "$LOCK_FILE" = /run/xray-manager/control.lock ]; then
    [ ! -L /run/xray-manager ] || return 1
    ensure_dir_mode /run/xray-manager 700 || return 1
    [ "$(stat -c %u /run/xray-manager)" = 0 ] || return 1
  fi
  ensure_dir_mode "${BASE_DIR}" 700 || return 1
  ensure_dir_mode "${LIB_DIR}" 700 || return 1
  ensure_dir_mode "${LOG_DIR}" 700 || return 1
  ensure_dir_mode "${RUNTIME_DIR}" 700 || return 1
}

storage_create_defaults() {
  ensure_dir_mode "${CERT_DIR}" 700 || return 1
  ensure_file_mode "${NODES_FILE}" 600 "{}"$'\n' || return 1
  ensure_file_mode "${SECRETS_FILE}" 600 "{}"$'\n' || return 1
  ensure_file_mode "${CONFIG_FILE}" 600 "{}"$'\n' || return 1
  ensure_file_mode "${SETTING_FILE}" 600 "{}"$'\n' || return 1
}

init_storage() {
  storage_prepare_dirs || return 1
  # 在默认文件补建、读取或新写入前恢复上次未完成的事务。
  if [ -d "${STATE_TRANSACTION_DIR:-${BASE_DIR}/.state-transaction}" ] && ! lock_owned_by_self; then
    acquire_lock || return 1
    release_lock || return 1
  fi
  storage_create_defaults
}

sanitize_permissions() {
  ensure_dir_mode "${BASE_DIR}" 700
  ensure_dir_mode "${LIB_DIR}" 700
  ensure_dir_mode "${CERT_DIR}" 700
  ensure_dir_mode "${LOG_DIR}" 700
  ensure_dir_mode "${RUNTIME_DIR}" 700

  [ -f "${NODES_FILE}" ] && chmod 600 "${NODES_FILE}"
  [ -f "${SECRETS_FILE}" ] && chmod 600 "${SECRETS_FILE}"
  [ -f "${CONFIG_FILE}" ] && chmod 600 "${CONFIG_FILE}"
  [ -f "${SETTING_FILE}" ] && chmod 600 "${SETTING_FILE}"

  find "${CERT_DIR}" -type f -name '*.key' -exec chmod 600 {} \; 2>/dev/null || true
  find "${CERT_DIR}" -type f -name '*.crt' -exec chmod 600 {} \; 2>/dev/null || true
  find "${RUNTIME_DIR}" -type f -exec chmod 600 {} \; 2>/dev/null || true
}

# boot_id + /proc starttime 区分 PID 复用；不可确认时保持锁，不按年龄判断。
process_start_identity() {
  local pid="$1" stat_line boot rest
  local -a fields=()
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  IFS= read -r boot </proc/sys/kernel/random/boot_id || return 1
  IFS= read -r stat_line <"/proc/${pid}/stat" 2>/dev/null || return 1
  rest="${stat_line##*) }"
  read -r -a fields <<<"$rest"
  [ "${#fields[@]}" -ge 20 ] && [ -n "$boot" ] || return 1
  printf '%s:%s' "$boot" "${fields[19]}"
}

mkdir_lock_owner_dead() {
  local pid identity extra current
  [ -f "${LOCK_DIR_FALLBACK}/owner" ] && [ ! -L "${LOCK_DIR_FALLBACK}/owner" ] || return 1
  read -r pid identity extra <"${LOCK_DIR_FALLBACK}/owner" || return 1
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && [ -n "$identity" ] && [ -z "$extra" ] || return 1
  if current="$(process_start_identity "$pid")"; then
    [ "$current" != "$identity" ]
  else
    # kill -0 的权限错误不等于死亡；/proc 自身不可读时也不推断。
    [ -r /proc/self/stat ] && [ ! -d "/proc/${pid}" ] && ! kill -0 "$pid" 2>/dev/null
  fi
}

reap_dead_mkdir_lock() {
  mkdir_lock_owner_dead || return 1
  # 目录内排他回收标记防止两个竞争者删掉对方刚获取的新锁。
  mkdir "${LOCK_DIR_FALLBACK}/.reap" 2>/dev/null || return 1
  if ! mkdir_lock_owner_dead; then
    rmdir "${LOCK_DIR_FALLBACK}/.reap" 2>/dev/null || true
    return 1
  fi
  if ! rm -f "${LOCK_DIR_FALLBACK}/owner"; then
    rmdir "${LOCK_DIR_FALLBACK}/.reap" 2>/dev/null || true
    return 1
  fi
  rmdir "${LOCK_DIR_FALLBACK}/.reap" || return 1
  rmdir "${LOCK_DIR_FALLBACK}" || return 1
  print_warn "已回收确认死亡的进程锁：${LOCK_DIR_FALLBACK}"
}

try_lock_once() {
  local owner_pid="${BASHPID}" identity
  if [ -n "${LOCK_FD:-}" ]; then
    flock -n "${LOCK_FD}" 2>/dev/null || return 1
    LOCK_BACKEND=flock
  else
    if ! mkdir "${LOCK_DIR_FALLBACK}" 2>/dev/null; then
      reap_dead_mkdir_lock || return 1
      mkdir "${LOCK_DIR_FALLBACK}" 2>/dev/null || return 1
    fi
    if ! identity="$(process_start_identity "$owner_pid")" ||
       ! printf '%s %s\n' "$owner_pid" "$identity" >"${LOCK_DIR_FALLBACK}/owner"; then
      rm -f "${LOCK_DIR_FALLBACK}/owner"
      rmdir "${LOCK_DIR_FALLBACK}" 2>/dev/null || true
      return 1
    fi
    LOCK_OWNER_IDENTITY="$identity"
    LOCK_BACKEND="mkdir"
  fi
  LOCK_OWNER_PID="$owner_pid"
  LOCK_HELD=true
}

acquire_lock() {
  local start_time now
  if [ "${LOCK_HELD:-false}" = true ]; then
    lock_owned_by_self
    return $?
  fi
  storage_prepare_dirs || return 1
  start_time="$(date +%s)" || return 1
  if command_exists flock; then
    exec {LOCK_FD}>"${LOCK_FILE}" || return 1
  fi
  until try_lock_once; do
    now="$(date +%s)" || return 1
    if [ $((now - start_time)) -ge "${LOCK_TIMEOUT}" ]; then
      close_inherited_lock_fd
      print_err "在 ${LOCK_TIMEOUT} 秒内无法获取锁（不删除身份未知或仍存活的锁）。"
      return 1
    fi
    sleep 1
  done
  if ! state_transaction_recover_pending || ! storage_create_defaults; then
    release_lock
    return 1
  fi
  if declare -F core_transaction_restore >/dev/null && [ -d "$BASE_DIR/.core-transaction" ]; then
    core_transaction_restore || { release_lock; return 1; }
  fi
}

try_acquire_lock() {
  if [ "${LOCK_HELD:-false}" = true ]; then
    lock_owned_by_self
    return $?
  fi
  storage_prepare_dirs || return 1
  if command_exists flock; then
    exec {LOCK_FD}>"${LOCK_FILE}" || return 1
  fi
  if ! try_lock_once; then
    close_inherited_lock_fd
    return 1
  fi
  if ! state_transaction_recover_pending || ! storage_create_defaults; then
    release_lock
    return 1
  fi
  if declare -F core_transaction_restore >/dev/null && [ -d "$BASE_DIR/.core-transaction" ]; then
    core_transaction_restore || { release_lock; return 1; }
  fi
}

lock_owned_by_self() {
  [ "${LOCK_HELD:-false}" = true ] && [ "${LOCK_OWNER_PID:-}" = "${BASHPID}" ]
}

# 子进程 exec 前关闭继承的 flock fd，不得释放父进程持有的锁。
close_inherited_lock_fd() {
  if [ -n "${LOCK_FD:-}" ]; then
    eval "exec ${LOCK_FD}>&-" 2>/dev/null || return 1
    LOCK_FD=""
  fi
}

release_lock() {
  lock_owned_by_self || return 0
  if [ "${LOCK_BACKEND:-}" = flock ]; then
    flock -u "${LOCK_FD}" || return 1
    close_inherited_lock_fd || return 1
  else
    local owner
    owner="$(cat "${LOCK_DIR_FALLBACK}/owner" 2>/dev/null)" || return 1
    [ "$owner" = "${LOCK_OWNER_PID} ${LOCK_OWNER_IDENTITY}" ] || return 1
    rm -f "${LOCK_DIR_FALLBACK}/owner" || return 1
    rmdir "${LOCK_DIR_FALLBACK}" || return 1
  fi
  LOCK_HELD=false
  LOCK_OWNER_PID=""
  LOCK_OWNER_IDENTITY=""
  LOCK_BACKEND=""
}

json_update() {
  local file="$1"
  shift
  local tmp
  tmp="$(mktemp "${BASE_DIR}/.json.XXXXXX")" || return 1
  if ! jq "$@" "$file" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  if ! chmod 600 "${tmp}" || ! mv "${tmp}" "$file"; then
    rm -f "${tmp}"
    return 1
  fi
}

json_set_record() {
  local file="$1"
  local tag="$2"
  local json="$3"
  # shellcheck disable=SC2016
  json_update "$file" --arg tag "$tag" --argjson value "$json" '.[$tag] = $value' || return 1
  invalidate_port_caches_if_defined
}

json_delete_record() {
  local file="$1"
  local tag="$2"
  # shellcheck disable=SC2016
  json_update "$file" --arg tag "$tag" 'del(.[$tag])' || return 1
  invalidate_port_caches_if_defined
}

json_set_field() {
  local file="$1"
  local tag="$2"
  local field="$3"
  local value="$4"
  # shellcheck disable=SC2016
  json_update "$file" --arg tag "$tag" --arg field "$field" --arg value "$value" '.[$tag][$field] = $value' || return 1
  invalidate_port_caches_if_defined
}

invalidate_port_caches_if_defined() {
  if declare -F invalidate_port_caches >/dev/null 2>&1; then
    invalidate_port_caches
  fi
}

record_value() {
  local file="$1"
  local tag="$2"
  local field="$3"
  # tr -d '\r'：防御个别平台 jq 输出 CRLF 导致取值带 \r 无法匹配
  jq -r --arg tag "$tag" --arg field "$field" '.[$tag][$field] // empty' "$file" | tr -d '\r'
}

node_value() {
  record_value "${NODES_FILE}" "$1" "$2"
}

secret_value() {
  record_value "${SECRETS_FILE}" "$1" "$2"
}

iter_node_tags() {
  jq -r 'keys[]' "${NODES_FILE}" 2>/dev/null | tr -d '\r'
}

# 9.3：jq 批量化——一次启动输出全部节点 protocol/port/argo_mode（TSV，@tsv 转义 tab/换行）。
# 由调用方定读法（read -r tag protocol port mode），供 watchdog/argo 替代逐节点 node_value 多次 jq。
# 字段顺序与 node_value 语义一致：protocol / port / argo_mode。
node_meta_bulk() {
  if [ ! -f "${NODES_FILE}" ]; then
    return 0
  fi
  jq -r 'to_entries[] | [.key,
       (.value.protocol // ""),
       ((.value.port // "") | tostring),
       (.value.argo_mode // "")] | @tsv' "${NODES_FILE}" 2>/dev/null | tr -d '\r'
}

delete_node_records() {
  local tag="$1"
  json_delete_record "${NODES_FILE}" "$tag" || return 1
  json_delete_record "${SECRETS_FILE}" "$tag" || return 1
}

# A06：对账只在"能确定记录不存在"时删除。jq -e 在结果 false 与解析失败时都返回非 0，
# 旧实现把"状态文件损坏/读失败"当成"记录不存在"，会连带删掉有效节点或密钥。
# 这里显式分开三态：has=true 保留、has=false 删除、读失败只告警不删。
json_has_record() {
  local file="$1" tag="$2" out
  [ -f "${file}" ] || return 2
  out="$(jq -r --arg tag "${tag}" 'if type == "object" then (has($tag) | tostring) else "null" end' "${file}" 2>/dev/null)" || return 2
  case "${out}" in
  true) return 0 ;;
  false) return 1 ;;
  *) return 2 ;;
  esac
}

reconcile_state() {
  local tag rc
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    rc=0
    json_has_record "${SECRETS_FILE}" "${tag}" || rc=$?
    case "${rc}" in
    0) ;;
    1)
      print_warn "对账：节点 ${tag} 缺少密钥记录，已移除。"
      json_delete_record "${NODES_FILE}" "${tag}" || print_err "对账：移除 ${tag} 失败。"
      ;;
    *)
      print_warn "对账：密钥文件不可读或格式异常，已跳过本轮删除（避免误删节点 ${tag}）。"
      return 1
      ;;
    esac
  done < <(iter_node_tags)
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    rc=0
    json_has_record "${NODES_FILE}" "${tag}" || rc=$?
    case "${rc}" in
    0) ;;
    1)
      print_warn "对账：孤儿密钥 ${tag}，已移除。"
      json_delete_record "${SECRETS_FILE}" "${tag}" || print_err "对账：移除密钥 ${tag} 失败。"
      ;;
    *)
      print_warn "对账：节点文件不可读或格式异常，已跳过本轮删除（避免误删密钥 ${tag}）。"
      return 1
      ;;
    esac
  done < <(jq -r 'if type == "object" then keys[] else empty end' "${SECRETS_FILE}" 2>/dev/null | tr -d '\r')
  return 0
}

state_snapshot_keys() {
  printf '%s\n' nodes secrets config settings tuic hysteria certs data_plane sub_state receipts
}

state_snapshot_path() {
  case "$1" in
  nodes) printf '%s' "${NODES_FILE}" ;;
  secrets) printf '%s' "${SECRETS_FILE}" ;;
  config) printf '%s' "${CONFIG_FILE}" ;;
  settings) printf '%s' "${SETTING_FILE}" ;;
  tuic) printf '%s' "${TUIC_CONFIG_FILE}" ;;
  hysteria) printf '%s' "${HYSTERIA_CONFIG_FILE}" ;;
  certs) printf '%s' "${CERT_DIR}" ;;
  data_plane) printf '%s' "${DATA_PLANE_DIR:-/var/lib/xray-manager/data}" ;;
  sub_state) printf '%s' "${BASE_DIR}/sub" ;;
  receipts) printf '%s' "${BASE_DIR}/receipts" ;;
  *) return 1 ;;
  esac
}

backup_state() {
  local backup_dir tmpdir key path present kind old_backups f
  backup_dir="${BASE_DIR}/backups/$(date +%Y%m%d-%H%M%S)-$(printf '%04d' $((RANDOM % 10000)))-${BASHPID}"
  ensure_dir_mode "${BASE_DIR}/backups" 700 || return 1
  tmpdir="$(mktemp -d "${BASE_DIR}/backups/.staging.XXXXXX")" || return 1
  # 所有源成功复制后才发布完整标志；失败保留暂存材料供诊断。
  for key in $(state_snapshot_keys); do
    path="$(state_snapshot_path "$key")" || return 1
    present=false; kind="file"
    case "$key" in certs|data_plane|sub_state|receipts) kind=directory ;; esac
    if [ -e "$path" ] || [ -L "$path" ]; then
      if [ -L "$path" ] || { [ "$kind" = file ] && [ ! -f "$path" ]; } ||
         { [ "$kind" = directory ] && [ ! -d "$path" ]; }; then
        print_err "快照拒绝非预期路径类型：${path}（材料：${tmpdir}）"
        return 1
      fi
      cp -a "$path" "${tmpdir}/${key}" || { print_err "快照复制失败，保留材料：${tmpdir}"; return 1; }
      if [ "$key" = sub_state ]; then
        rm -rf "${tmpdir}/${key}/.sub-report.lock" "${tmpdir}/${key}/.sub-report.lock.d" || return 1
      fi
      present=true
    fi
    jq -n --arg path "$path" --arg kind "$kind" --argjson present "$present" \
      '{path:$path,kind:$kind,present:$present}' >"${tmpdir}/${key}.json" || return 1
  done
  printf '2\n' >"${tmpdir}/format" || return 1
  mv "${tmpdir}" "${backup_dir}" || return 1
  # 未完成事务引用的快照不可被普通备份轮转删除。
  if [ ! -d "${STATE_TRANSACTION_DIR:-${BASE_DIR}/.state-transaction}" ]; then
    old_backups="$(find "${BASE_DIR}/backups" -mindepth 1 -maxdepth 1 ! -name '.*' -type d | sort -r | tail -n +11)" || return 1
    while IFS= read -r f; do
      [ -z "$f" ] || rm -rf "$f" || return 1
    done <<<"$old_backups"
  fi
  printf '%s' "${backup_dir}"
}

restore_snapshot() {
  local snapshot="$1" key path present kind stage displaced idx
  local -a paths=() stages=() presents=()
  [ -d "$snapshot" ] && [ -f "${snapshot}/format" ] &&
    [ "$(cat "${snapshot}/format")" = 2 ] || {
      print_err "不是完整的 v2 状态快照：${snapshot}；未修改现有状态。"
      return 1
    }
  # 校验并暂存全集后才替换目标；暂存与目标同盘。失败材料留作重试。
  for key in $(state_snapshot_keys); do
    path="$(state_snapshot_path "$key")" || return 1
    kind="file"; case "$key" in certs|data_plane|sub_state|receipts) kind=directory ;; esac
    if [ "$key" = receipts ] && [ ! -e "$snapshot/receipts.json" ]; then
      present=false
    else
      jq -e --arg path "$path" --arg kind "$kind" \
      '.path == $path and .kind == $kind and (.present | type == "boolean")' \
      "${snapshot}/${key}.json" >/dev/null || return 1
      present="$(jq -r '.present' "${snapshot}/${key}.json")" || return 1
    fi
    if [ "$present" = true ]; then
      [ ! -L "${snapshot}/${key}" ] || return 1
      if [ "$kind" = directory ]; then [ -d "${snapshot}/${key}" ] || return 1
      else [ -f "${snapshot}/${key}" ] || return 1; fi
    fi
    case "$path" in /*) ;; *) return 1 ;; esac
    [ "$path" != / ] && [ "$path" != "${BASE_DIR}" ] || return 1
    mkdir -p "$(dirname "$path")" || return 1
    stage="$(mktemp -d "$(dirname "$path")/.xm-restore.XXXXXX")" || return 1
    if [ "$present" = true ]; then
      cp -a "${snapshot}/${key}" "${stage}/item" || return 1
    fi
    paths+=("$path"); stages+=("$stage"); presents+=("$present")
  done
  for ((idx=0; idx<${#paths[@]}; idx++)); do
    path="${paths[$idx]}"; stage="${stages[$idx]}"; displaced="${stage}/displaced"
    if [ "$path" = "${BASE_DIR}/sub" ] && [ -d "$path" ] && [ ! -L "$path" ]; then
      local entry
      while IFS= read -r -d '' entry; do
        rm -rf "$entry" || return 1
      done < <(find "$path" -mindepth 1 -maxdepth 1 ! -name '.sub-report.lock' ! -name '.sub-report.lock.d' -print0)
      if [ "${presents[$idx]}" = true ]; then
        cp -a "${stage}/item/." "$path/" || return 1
      elif [ ! -e "$path/.sub-report.lock" ] && [ ! -L "$path/.sub-report.lock" ] &&
           [ ! -e "$path/.sub-report.lock.d" ] && [ ! -L "$path/.sub-report.lock.d" ]; then
        rmdir "$path" || return 1
      fi
      rm -rf "$stage" || return 1
      continue
    fi
    if [ -e "$path" ] || [ -L "$path" ]; then
      mv "$path" "$displaced" || return 1
    fi
    if [ "${presents[$idx]}" = true ] && ! mv "${stage}/item" "$path"; then
      if [ -e "$displaced" ] || [ -L "$displaced" ]; then
        mv "$displaced" "$path" || print_err "恢复目标撤回失败：${path}（保留 ${stage}）"
      fi
      return 1
    fi
    rm -rf "$stage" || return 1
  done
  if declare -F invalidate_port_caches_if_defined >/dev/null; then invalidate_port_caches_if_defined; fi
  print_ok "已从完整快照恢复：${snapshot}"
}

restore_latest_backup() {
  local latest
  latest="$(find "${BASE_DIR}/backups" -mindepth 1 -maxdepth 1 ! -name '.*' -type d | sort | tail -n 1)" || return 1
  [ -n "$latest" ] || { print_err "没有可用的状态备份。"; return 1; }
  restore_snapshot "$latest"
}

state_transaction_phase() {
  local dir="${STATE_TRANSACTION_DIR:-${BASE_DIR}/.state-transaction}" tmp
  tmp="$(mktemp "${dir}/.phase.XXXXXX")" || return 1
  printf '%s\n' "$1" >"$tmp" && mv "$tmp" "${dir}/phase"
}

state_transaction_begin() {
  local action="$1" dir="${STATE_TRANSACTION_DIR:-${BASE_DIR}/.state-transaction}" snapshot stage running=false
  lock_owned_by_self || { print_err "状态事务必须持锁启动。"; return 1; }
  [ ! -e "$dir" ] || { print_err "存在尚未恢复的状态事务：${dir}"; return 1; }
  snapshot="$(backup_state)" || return 1
  stage="$(mktemp -d "${BASE_DIR}/.state-preparing.XXXXXX")" || return 1
  if declare -F service_state >/dev/null && [ "$(service_state)" = 运行中 ]; then running=true; fi
  jq -n --arg snapshot "$snapshot" --arg action "$action" --argjson running "$running" \
    '{snapshot:$snapshot,action:$action,service_running:$running}' >"${stage}/journal.json" || return 1
  printf 'prepared\n' >"${stage}/phase" || return 1
  # 原子发布日志先于任何 stop/wipe/settings/cert 写入。
  mv "$stage" "$dir" || return 1
  STATE_TRANSACTION_SNAPSHOT="$snapshot"
}

state_transaction_rollback() {
  local dir="${STATE_TRANSACTION_DIR:-${BASE_DIR}/.state-transaction}" snapshot running phase rc=0
  lock_owned_by_self || return 1
  [ -d "$dir" ] || return 0
  phase="$(cat "${dir}/phase" 2>/dev/null)" || phase=unknown
  if [ "$phase" = committed ]; then rm -rf "$dir"; return $?; fi
  state_transaction_phase restoring || rc=1
  if ! snapshot="$(jq -er '.snapshot | select(type == "string" and length > 0)' "${dir}/journal.json")" ||
     ! running="$(jq -er '.service_running | select(type == "boolean") | tostring' "${dir}/journal.json")"; then
    print_err "事务日志损坏，保留恢复材料：${dir}"
    return 1
  fi
  print_warn "恢复未提交状态事务（阶段 ${phase}）：${snapshot}"
  # 不用 reconcile/render 改写原始快照；恢复服务失败必须保留日志。
  if declare -F stop_argo_node >/dev/null && declare -F iter_node_tags >/dev/null; then
    local tags tag
    if tags="$(iter_node_tags)"; then
      while IFS= read -r tag; do
        [ -z "$tag" ] || stop_argo_node "$tag" || rc=1
      done <<<"$tags"
    else rc=1; fi
  fi
  if declare -F stop_service >/dev/null; then stop_service || rc=1; fi
  if ! restore_snapshot "$snapshot"; then
    rc=1
  elif [ "$running" = true ]; then
    if ! declare -F start_service >/dev/null || ! start_service; then rc=1; fi
    if declare -F restart_all_argo_nodes >/dev/null; then restart_all_argo_nodes || rc=1; fi
  fi
  if [ "$rc" -ne 0 ]; then
    state_transaction_phase restore-failed || true
    print_err "状态恢复未完成；未宣称成功，快照及日志保留：${dir}"
    return 1
  fi
  state_transaction_phase rolled-back || return 1
  rm -rf "$dir" || return 1
  print_ok "状态事务已恢复。"
}

state_transaction_recover_pending() {
  [ -d "${STATE_TRANSACTION_DIR:-${BASE_DIR}/.state-transaction}" ] || return 0
  state_transaction_rollback
}

state_transaction_commit() {
  local dir="${STATE_TRANSACTION_DIR:-${BASE_DIR}/.state-transaction}"
  lock_owned_by_self || return 1
  [ -d "$dir" ] || return 1
  state_transaction_phase committed || return 1
  rm -rf "$dir"
}

rotate_log_file() {
  local file="$1"
  local size max_bytes idx

  [ -f "$file" ] || return 1
  size="$(wc -c <"$file" 2>/dev/null | tr -d '[:space:]')"
  [ -n "$size" ] || return 1

  max_bytes=$((LOG_ROTATE_SIZE_MB * 1024 * 1024))
  if [ "$size" -lt "$max_bytes" ]; then
    return 1
  fi

  if [ "${LOG_ROTATE_BACKUPS}" -le 0 ]; then
    : >"$file" || return 1
    chmod 600 "$file" || return 1
    return 0
  fi

  rm -f "${file}.${LOG_ROTATE_BACKUPS}"

  if [ "${LOG_ROTATE_BACKUPS}" -gt 1 ]; then
    idx=$((LOG_ROTATE_BACKUPS - 1))
    while [ "$idx" -ge 1 ]; do
      if [ -f "${file}.${idx}" ]; then
        mv "${file}.${idx}" "${file}.$((idx + 1))" || return 1
      fi
      idx=$((idx - 1))
    done
  fi

  cp "$file" "${file}.1" || return 1
  : >"$file" || return 1
  chmod 600 "$file" "${file}.1" || return 1
  return 0
}
