#!/usr/bin/env bash
# shellcheck disable=SC2015
set -eEuo pipefail
umask 077

legacy_otter_safe_tag() {
  [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ && "${1}" != . && "${1}" != .. ]]
}
legacy_otter_root() { printf '%s' "${BASE_DIR}/otter"; }
legacy_otter_archive_root() { printf '%s' "${BASE_DIR}.otter-retired"; }
legacy_otter_unit_dir() {
  [ -n "${LEGACY_OTTER_UNIT_DIR:-}" ] && { printf '%s' "${LEGACY_OTTER_UNIT_DIR}"; return; }
  dirname -- "${SYSTEMD_SERVICE_FILE:-/etc/systemd/system/xray-manager.service}"
}
legacy_otter_unit_path() { printf '%s/otter-%s.service' "$(legacy_otter_unit_dir)" "$1"; }
legacy_otter_systemd_available() { systemd_available; }
legacy_otter_systemctl() { systemctl "$@"; }
legacy_otter_pid_alive() { builtin kill -0 "$1" 2>/dev/null; }
legacy_otter_signal_pid() { builtin kill -s "$2" "$1" 2>/dev/null; }

legacy_otter_process_start_time() {
  local pid="$1" proc_root="${LEGACY_OTTER_PROC_ROOT:-/proc}" stat_line rest
  local -a stat_fields=()
  [[ "$pid" =~ ^[1-9][0-9]{0,8}$ ]] || return 1
  [ -r "${proc_root}/${pid}/stat" ] || return 1
  IFS= read -r stat_line <"${proc_root}/${pid}/stat" || return 1
  case "$stat_line" in *") "*) rest="${stat_line##*) }" ;; *) return 1 ;; esac
  read -r -a stat_fields <<<"$rest"
  [ "${#stat_fields[@]}" -ge 20 ] || return 1
  [[ "${stat_fields[19]}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${stat_fields[19]}"
}

legacy_otter_prepare_archive() {
  local archive owner expected=0
  archive="$(legacy_otter_archive_root)"
  if [ -e "$archive" ] || [ -L "$archive" ]; then
    [ -d "$archive" ] && [ ! -L "$archive" ] || { print_err "旧 Otter 归档路径不是可信目录：$archive"; return 1; }
  else
    mkdir -m 700 -- "$archive" || return 1
  fi
  [ "${XM_TEST_MODE:-0}" != 1 ] || expected="$(id -u)"
  owner="$(stat -c %u -- "$archive")" || return 1
  [ "$owner" = "$expected" ] || { print_err "旧 Otter 归档目录所有者不符：$archive"; return 1; }
  chmod 700 -- "$archive"
}
legacy_otter_archive_subdir() {
  local sub="$1" archive dir
  legacy_otter_prepare_archive || return 1
  archive="$(legacy_otter_archive_root)"; dir="${archive}/${sub}"
  if [ -e "$dir" ] || [ -L "$dir" ]; then
    [ -d "$dir" ] && [ ! -L "$dir" ] || { print_err "旧 Otter 归档子目录不安全：$dir"; return 1; }
  else mkdir -m 700 -- "$dir" || return 1; fi
  chmod 700 -- "$dir"
}

legacy_otter_unit_dropin_path() { printf '%s.d' "$1"; }

legacy_otter_expected_unit() {
  local tag="$1" preload="${2:-0}" root node_dir
  legacy_otter_safe_tag "$tag" || return 1
  root="$(legacy_otter_root)"; node_dir="${root}/${tag}"
  cat <<EOF
[Unit]
Description=Otter Proxy Server (${tag})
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
ReadWritePaths=${node_dir}
WorkingDirectory=${node_dir}
EOF
  if [ "$preload" = 1 ]; then
    printf 'Environment=LD_PRELOAD=%s/bin/librescompat.so\n' "$root"
  elif [ "$preload" != 0 ]; then
    return 1
  fi
  cat <<EOF
ExecStart=${root}/bin/otter-server run --config ${node_dir}/server.toml
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
}

legacy_otter_unit_matches_template() {
  local unit="$1" expected="$2" actual actual_bytes expected_bytes
  actual_bytes="$(wc -c <"$unit" | tr -d '[:space:]')" || return 1
  [[ "$actual_bytes" =~ ^[0-9]+$ ]] && [ "$actual_bytes" -le 8192 ] || return 1
  actual="$(cat -- "$unit")" || return 1
  [ "$actual" = "$expected" ] || return 1
  expected_bytes="$(printf '%s' "$expected" | wc -c | tr -d '[:space:]')" || return 1
  [ "$actual_bytes" -eq "$((expected_bytes + 1))" ]
}

legacy_otter_unit_is_owned() {
  local unit="$1" tag="$2" unit_dir root preload expected dropin
  legacy_otter_safe_tag "$tag" || return 1
  unit_dir="$(legacy_otter_unit_dir)"; root="$(legacy_otter_root)"
  dropin="$(legacy_otter_unit_dropin_path "$unit")"
  [ "$unit" = "$(legacy_otter_unit_path "$tag")" ] &&
    [ -d "$unit_dir" ] && [ ! -L "$unit_dir" ] &&
    [ -d "$root" ] && [ ! -L "$root" ] &&
    [ -f "$unit" ] && [ ! -L "$unit" ] || return 1
  [ ! -e "$dropin" ] && [ ! -L "$dropin" ] || return 1
  expected="$(legacy_otter_expected_unit "$tag" 0)" || return 1
  legacy_otter_unit_matches_template "$unit" "$expected" && return 0
  preload="${root}/bin/librescompat.so"
  [ -f "$preload" ] && [ ! -L "$preload" ] || return 1
  expected="$(legacy_otter_expected_unit "$tag" 1)" || return 1
  legacy_otter_unit_matches_template "$unit" "$expected"
}

legacy_otter_systemd_property() {
  local tag="$1" property="$2"
  legacy_otter_systemctl show "--property=${property}" --value "otter-${tag}.service"
}

legacy_otter_systemd_verify() {
  local tag="$1" active_expected="$2" unit_path load_state fragment_path dropin_paths active_state
  unit_path="$(legacy_otter_unit_path "$tag")"
  load_state="$(legacy_otter_systemd_property "$tag" LoadState)" || return 1
  fragment_path="$(legacy_otter_systemd_property "$tag" FragmentPath)" || return 1
  dropin_paths="$(legacy_otter_systemd_property "$tag" DropInPaths)" || return 1
  active_state="$(legacy_otter_systemd_property "$tag" ActiveState)" || return 1
  [ "$load_state" = loaded ] && [ "$fragment_path" = "$unit_path" ] && [ -z "$dropin_paths" ] || return 1
  case "$active_expected" in
    stable) [[ "$active_state" = active || "$active_state" = inactive ]] ;;
    *) [ "$active_state" = "$active_expected" ] ;;
  esac
}
legacy_otter_add_tag() { legacy_otter_safe_tag "$1" && LEGACY_OTTER_SEEN["$1"]=1; }

legacy_otter_process_tag() {
  local pid="$1" proc_root="${LEGACY_OTTER_PROC_ROOT:-/proc}" root bin exe arg config tag
  local -a argv=()
  [[ "$pid" =~ ^[1-9][0-9]{0,8}$ ]] || return 1
  root="$(legacy_otter_root)"; bin="${root}/bin/otter-server"
  if [ ! -r "${proc_root}/${pid}/cmdline" ]; then
    exe="$(readlink "${proc_root}/${pid}/exe" 2>/dev/null || true)"
    [ "$exe" = "$bin" ] || [ "$exe" = "$bin (deleted)" ] && return 2
    return 1
  fi
  while IFS= read -r -d '' arg; do argv+=("$arg"); done <"${proc_root}/${pid}/cmdline"
  if [ ! -L "${proc_root}/${pid}/exe" ]; then
    [ "${argv[0]:-}" = "$bin" ] && return 2
    return 1
  fi
  exe="$(readlink "${proc_root}/${pid}/exe" 2>/dev/null)" || { [ "${argv[0]:-}" = "$bin" ] && return 2; return 1; }
  if [ "$exe" != "$bin" ] && [ "$exe" != "$bin (deleted)" ]; then
    [ "${argv[0]:-}" = "$bin" ] && return 2
    return 1
  fi
  [ "${#argv[@]}" -eq 4 ] && [ "${argv[0]}" = "$bin" ] && [ "${argv[1]}" = run ] && [ "${argv[2]}" = --config ] || return 2
  config="${argv[3]}"
  case "$config" in "${root}/"*/server.toml) ;; *) return 2 ;; esac
  tag="${config#"${root}/"}"; tag="${tag%/server.toml}"
  [[ "$tag" != */* ]] && legacy_otter_safe_tag "$tag" || return 2
  legacy_otter_process_start_time "$pid" >/dev/null || return 2
  printf '%s' "$tag"
}

legacy_otter_collect_tags() {
  local records tag root child unit_dir unit name unit_tag proc_root entry pid process_tag process_rc
  local -A LEGACY_OTTER_SEEN=() LEGACY_OTTER_PROCESS_SEEN=()
  if [ -e "${NODES_FILE}" ] || [ -L "${NODES_FILE}" ]; then
    [ -f "${NODES_FILE}" ] && [ ! -L "${NODES_FILE}" ] || { print_err "节点数据库不是普通文件，未迁移旧 Otter。"; return 1; }
    jq -e 'type == "object"' "${NODES_FILE}" >/dev/null || { print_err "节点数据库损坏，未迁移旧 Otter。"; return 1; }
    records="$(jq -r 'to_entries[] | select(.value.protocol == "otter") | .key' "${NODES_FILE}")" || return 1
    while IFS= read -r tag; do
      [ -n "$tag" ] || continue
      legacy_otter_add_tag "$tag" || { print_err "旧 Otter 节点标签不安全，未迁移：$tag"; return 1; }
    done <<<"$records"
  fi
  root="$(legacy_otter_root)"
  if [ -L "$root" ]; then print_err "旧 Otter 根目录是符号链接，拒绝迁移。"; return 1; fi
  if [ -d "$root" ]; then
    for child in "$root"/*; do
      [ -d "$child" ] || [ -L "$child" ] || continue
      tag="${child##*/}"; [ "$tag" = bin ] && continue
      legacy_otter_safe_tag "$tag" || { print_err "旧 Otter 目录标签不安全，保留根目录：$tag"; return 1; }
      [ ! -L "$child" ] || { print_err "旧 Otter 节点目录是符号链接，保留：$child"; return 1; }
      legacy_otter_add_tag "$tag" || return 1
    done
  fi
  unit_dir="$(legacy_otter_unit_dir)"
  if [ -L "$unit_dir" ] || { [ -e "$unit_dir" ] && [ ! -d "$unit_dir" ]; }; then
    print_err "旧 Otter systemd 单元目录不安全：$unit_dir"; return 1
  fi
  if [ -d "$unit_dir" ]; then
    for unit in "$unit_dir"/otter-*.service; do
      [ -e "$unit" ] || [ -L "$unit" ] || continue
      [ -f "$unit" ] && [ ! -L "$unit" ] || { print_err "旧 Otter 服务单元路径不安全：$unit"; return 1; }
      name="${unit##*/otter-}"; unit_tag="${name%.service}"
      legacy_otter_safe_tag "$unit_tag" || { print_err "旧 Otter 服务标签不安全，拒绝迁移：$unit"; return 1; }
      legacy_otter_unit_is_owned "$unit" "$unit_tag" || { print_err "旧 Otter 服务单元与历史完整模板不符，保留：$unit"; return 1; }; legacy_otter_add_tag "$unit_tag" || return 1
    done
  fi
  proc_root="${LEGACY_OTTER_PROC_ROOT:-/proc}"
  if [ -d "$proc_root" ] && [ -r "$proc_root" ] && [ -x "$proc_root" ]; then
    for entry in "$proc_root"/[0-9]*/cmdline; do
      [ -e "$entry" ] || continue
      pid="${entry%/cmdline}"; pid="${pid##*/}"
      if process_tag="$(legacy_otter_process_tag "$pid" 2>/dev/null)"; then
        if [ -n "${LEGACY_OTTER_PROCESS_SEEN[$process_tag]+x}" ]; then
          print_err "多个旧 Otter 进程匹配同一配置，拒绝迁移：$process_tag"; return 1
        fi
        LEGACY_OTTER_PROCESS_SEEN["$process_tag"]="$pid"
        legacy_otter_add_tag "$process_tag" || return 1
      else
        process_rc=$?
        [ "$process_rc" = 1 ] || { print_err "无法确认候选旧 Otter PID $pid 身份，拒绝迁移。"; return 1; }
      fi
    done
  fi
  if [ "${#LEGACY_OTTER_SEEN[@]}" -gt 0 ]; then
    printf '%s\n' "${!LEGACY_OTTER_SEEN[@]}" | sort -u
  fi
  return 0
}

legacy_otter_archive_record() {
  local tag="$1" archive_dir="$2" file tmp
  [ -f "${NODES_FILE}" ] && [ ! -L "${NODES_FILE}" ] || return 1
  [ -f "${SECRETS_FILE}" ] && [ ! -L "${SECRETS_FILE}" ] || return 1
  legacy_otter_archive_subdir state || return 1
  file="${archive_dir}/state/${tag}.json"
  if [ -e "$file" ] || [ -L "$file" ]; then
    [ -f "$file" ] && [ ! -L "$file" ] || return 1
    jq -e --arg tag "$tag" --slurpfile nodes "${NODES_FILE}" --slurpfile secrets "${SECRETS_FILE}" \
      '.tag == $tag and .node == $nodes[0][$tag] and .secret == $secrets[0][$tag]' "$file" >/dev/null || { print_err "旧 Otter 归档与活动记录不一致，保留：$tag"; return 1; }
    return 0
  fi
  tmp="$(mktemp "${archive_dir}/state/.${tag}.XXXXXX")" || return 1
  jq -n --arg tag "$tag" --slurpfile nodes "${NODES_FILE}" --slurpfile secrets "${SECRETS_FILE}" \
    '{tag:$tag,node:$nodes[0][$tag],secret:$secrets[0][$tag]}' >"$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 -- "$tmp" && mv -- "$tmp" "$file"
}
legacy_otter_archive_node_dir() {
  local tag="$1" root node_dir archive_dir dest
  root="$(legacy_otter_root)"; node_dir="${root}/${tag}"; archive_dir="$(legacy_otter_archive_root)"
  if [ ! -e "$node_dir" ] && [ ! -L "$node_dir" ]; then return 0; fi
  [ -d "$node_dir" ] && [ ! -L "$node_dir" ] || { print_err "旧 Otter 节点目录不安全：$node_dir"; return 1; }
  legacy_otter_archive_subdir nodes || return 1
  dest="${archive_dir}/nodes/${tag}"
  [ ! -e "$dest" ] && [ ! -L "$dest" ] || { print_err "旧 Otter 节点归档已存在，保留源数据：$tag"; return 1; }
  chmod -R go-rwx -- "$node_dir" && mv -- "$node_dir" "$dest"
}
legacy_otter_archive_tree() {
  local root archive_dir bin dest remaining
  root="$(legacy_otter_root)"
  [ -e "$root" ] || [ -L "$root" ] || return 0
  [ -d "$root" ] && [ ! -L "$root" ] || return 1
  bin="${root}/bin"; archive_dir="$(legacy_otter_archive_root)"
  if [ -e "$bin" ] || [ -L "$bin" ]; then
    [ -d "$bin" ] && [ ! -L "$bin" ] || { print_err "旧 Otter binary 目录不安全：$bin"; return 1; }
    legacy_otter_archive_subdir tree || return 1
    dest="${archive_dir}/tree/bin"
    [ ! -e "$dest" ] && [ ! -L "$dest" ] || { print_err "旧 Otter binary 归档冲突，保留源数据。"; return 1; }
    chmod -R go-rwx -- "$bin" && mv -- "$bin" "$dest" || return 1
  fi
  remaining="$(find "$root" -mindepth 1 -maxdepth 1 -print -quit)" || return 1
  [ -z "$remaining" ] || { print_err "旧 Otter 根目录含未识别内容，保留目录：$root"; return 1; }
  rmdir -- "$root"
}
legacy_otter_archive_unit() {
  local unit="$1" tag="$2" archive_dir="$3" dest tmp
  legacy_otter_archive_subdir units || return 1
  dest="${archive_dir}/units/otter-${tag}.service"
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    [ -f "$dest" ] && [ ! -L "$dest" ] && cmp -s -- "$unit" "$dest" || { print_err "旧 Otter 单元归档冲突，保留：$tag"; return 1; }
    return 0
  fi
  tmp="$(mktemp "${archive_dir}/units/.otter-${tag}.XXXXXX")" || return 1
  cp -- "$unit" "$tmp" && chmod 600 -- "$tmp" && mv -- "$tmp" "$dest" || { rm -f -- "$tmp"; return 1; }
}

legacy_otter_pid_matches() {
  local pid="$1" tag="$2" proc_root="${LEGACY_OTTER_PROC_ROOT:-/proc}" root bin config exe arg expected_start="${3:-}" start_time
  local -a argv=()
  [[ "$pid" =~ ^[1-9][0-9]{0,8}$ ]] || return 1
  root="$(legacy_otter_root)"; bin="${root}/bin/otter-server"; config="${root}/${tag}/server.toml"
  [ -r "${proc_root}/${pid}/cmdline" ] && [ -L "${proc_root}/${pid}/exe" ] || return 1
  start_time="$(legacy_otter_process_start_time "$pid")" || return 1
  [ -z "$expected_start" ] || [ "$start_time" = "$expected_start" ] || return 1
  exe="$(readlink "${proc_root}/${pid}/exe" 2>/dev/null)" || return 1
  [ "$exe" = "$bin" ] || [ "$exe" = "$bin (deleted)" ] || return 1
  while IFS= read -r -d '' arg; do argv+=("$arg"); done <"${proc_root}/${pid}/cmdline"
  [ "${#argv[@]}" -eq 4 ] && [ "${argv[0]}" = "$bin" ] && [ "${argv[1]}" = run ] && [ "${argv[2]}" = --config ] && [ "${argv[3]}" = "$config" ]
}
legacy_otter_pid_recheck() {
  local pid="$1" tag="$2" expected_start="$3" actual_start
  actual_start="$(legacy_otter_process_start_time "$pid" 2>/dev/null)" || {
    legacy_otter_pid_alive "$pid" && return 2
    return 1
  }
  [ "$actual_start" = "$expected_start" ] || return 2
  legacy_otter_pid_matches "$pid" "$tag" "$expected_start" || return 2
  return 0
}
legacy_otter_stop_pid() {
  local pid="$1" tag="$2" timeout="${LEGACY_OTTER_STOP_TIMEOUT:-5}" i start_time rc
  start_time="$(legacy_otter_process_start_time "$pid")" || {
    legacy_otter_pid_alive "$pid" && { print_err "无法读取旧 Otter PID $pid 的启动时间，保留活动记录。"; return 1; }
    return 0
  }
  legacy_otter_pid_matches "$pid" "$tag" "$start_time" || { print_err "旧 Otter PID $pid 身份不匹配，保留活动记录。"; return 1; }
  rc=0; legacy_otter_pid_recheck "$pid" "$tag" "$start_time" || rc=$?
  case "$rc" in 0) ;; 1) return 0 ;; *) print_err "旧 Otter PID $pid 身份在 TERM 前发生变化，保留活动记录。"; return 1 ;; esac
  [[ "$timeout" =~ ^[0-9]{1,2}$ ]] || timeout=5
  if ! legacy_otter_signal_pid "$pid" TERM; then
    rc=0; legacy_otter_pid_recheck "$pid" "$tag" "$start_time" || rc=$?
    case "$rc" in 1) return 0 ;; 2) print_err "旧 Otter PID $pid 身份不确定，保留活动记录。"; return 1 ;; *) print_err "发送 TERM 到旧 Otter PID $pid 失败。"; return 1 ;; esac
  fi
  for ((i=0; i<timeout; i++)); do
    rc=0; legacy_otter_pid_recheck "$pid" "$tag" "$start_time" || rc=$?
    case "$rc" in 0) sleep 1 ;; 1) return 0 ;; *) print_err "旧 Otter PID $pid 身份等待时发生变化，保留活动记录。"; return 1 ;; esac
  done
  rc=0; legacy_otter_pid_recheck "$pid" "$tag" "$start_time" || rc=$?
  case "$rc" in
    0) if ! legacy_otter_signal_pid "$pid" KILL; then
         rc=0; legacy_otter_pid_recheck "$pid" "$tag" "$start_time" || rc=$?
         case "$rc" in 1) return 0 ;; 2) print_err "旧 Otter PID $pid 身份不确定，保留活动记录。"; return 1 ;; *) print_err "发送 KILL 到旧 Otter PID $pid 失败。"; return 1 ;; esac
       fi ;;
    1) return 0 ;;
    *) print_err "旧 Otter PID $pid 身份在 KILL 前发生变化，保留活动记录。"; return 1 ;;
  esac
  for i in 1 2 3 4 5; do
    rc=0; legacy_otter_pid_recheck "$pid" "$tag" "$start_time" || rc=$?
    case "$rc" in 0) sleep 1 ;; 1) return 0 ;; *) print_err "旧 Otter PID $pid 身份等待时发生变化，保留活动记录。"; return 1 ;; esac
  done
  rc=0; legacy_otter_pid_recheck "$pid" "$tag" "$start_time" || rc=$?
  case "$rc" in 1) return 0 ;; 2) print_err "旧 Otter PID $pid 身份不确定，保留活动记录。"; return 1 ;; esac
  print_err "旧 Otter 进程仍未退出：PID $pid"; return 1
}
legacy_otter_stop_processes() {
  local tag="$1" proc_root="${LEGACY_OTTER_PROC_ROOT:-/proc}" pid_file recorded="" entry pid process_tag process_rc process_count=0 process_pid="" recorded_alive=no
  pid_file="$(legacy_otter_root)/${tag}/pid"
  if [ -L "$pid_file" ]; then print_err "旧 Otter PID 文件是符号链接，拒绝读取。"; return 1; fi
  if [ -e "$pid_file" ]; then
    [ -f "$pid_file" ] || { print_err "旧 Otter PID 路径不是普通文件。"; return 1; }
    recorded="$(tr -d ' \r\n' <"$pid_file")" || return 1
    [ -z "$recorded" ] || [[ "$recorded" =~ ^[1-9][0-9]{0,8}$ ]] || { print_err "旧 Otter PID 文件格式无效。"; return 1; }
    if [ -n "$recorded" ] && legacy_otter_pid_alive "$recorded"; then
      legacy_otter_pid_matches "$recorded" "$tag" || { print_err "旧 Otter PID $recorded 身份不匹配，保留活动记录。"; return 1; }
      recorded_alive=yes
    fi
  fi
  [ -d "$proc_root" ] && [ -r "$proc_root" ] && [ -x "$proc_root" ] || {
    print_err "无法检查旧 Otter 进程目录，保留活动记录。"; return 1;
  }
  for entry in "$proc_root"/[0-9]*/cmdline; do
    [ -e "$entry" ] || continue
    pid="${entry%/cmdline}"; pid="${pid##*/}"
    if process_tag="$(legacy_otter_process_tag "$pid" 2>/dev/null)"; then
      if [ "$process_tag" = "$tag" ]; then process_count=$((process_count+1)); process_pid="$pid"; fi
    else
      process_rc=$?
      [ "$process_rc" = 1 ] || { print_err "无法确认候选旧 Otter PID $pid 身份，保留活动记录。"; return 1; }
    fi
  done
  [ "$process_count" -le 1 ] || { print_err "多个旧 Otter 进程匹配同一配置，保留活动记录：$tag"; return 1; }
  if [ "$recorded_alive" = yes ] && [ "$process_pid" != "$recorded" ]; then
    print_err "旧 Otter PID $recorded 无法在进程扫描中确认，保留活动记录。"; return 1
  fi
  [ -z "$process_pid" ] || legacy_otter_stop_pid "$process_pid" "$tag"
}
legacy_otter_apply_pending_reload() {
  local marker
  marker="$(legacy_otter_archive_root)/.systemd-reload-required"
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  legacy_otter_systemd_available || { print_err "旧 Otter systemd 重载待处理，但 systemd 不可用。"; return 1; }
  legacy_otter_systemctl daemon-reload || { print_err "旧 Otter daemon-reload 失败，保留重试标记。"; return 1; }
  rm -f -- "$marker"
}

legacy_otter_stop_tag() {
  local tag="$1" unit service_name
  unit="$(legacy_otter_unit_path "$tag")"; service_name="otter-${tag}.service"
  if [ -e "$unit" ] || [ -L "$unit" ]; then
    legacy_otter_unit_is_owned "$unit" "$tag" || { print_err "旧 Otter 服务单元身份不匹配，保留数据：$tag"; return 1; }
    legacy_otter_systemd_available || { print_err "旧 Otter 服务单元存在，但 systemd 不可用：$tag"; return 1; }
    legacy_otter_systemd_verify "$tag" stable || { print_err "旧 Otter systemd unit 状态或来源不匹配，保留数据：$tag"; return 1; }
    legacy_otter_archive_unit "$unit" "$tag" "$(legacy_otter_archive_root)" || return 1
    legacy_otter_unit_is_owned "$unit" "$tag" && legacy_otter_systemd_verify "$tag" stable || { print_err "停止前旧 Otter unit 身份发生变化，保留数据：$tag"; return 1; }
    legacy_otter_systemctl stop "$service_name" >/dev/null 2>&1 || { print_err "停止旧 Otter 服务失败，保留活动记录：$tag"; return 1; }
    legacy_otter_unit_is_owned "$unit" "$tag" && legacy_otter_systemd_verify "$tag" inactive || { print_err "停止后旧 Otter unit 仍活动或身份变化，保留数据：$tag"; return 1; }
    legacy_otter_systemctl disable "$service_name" >/dev/null 2>&1 || { print_err "禁用旧 Otter 服务失败，保留活动记录：$tag"; return 1; }
    legacy_otter_unit_is_owned "$unit" "$tag" && legacy_otter_systemd_verify "$tag" inactive || { print_err "禁用后旧 Otter unit 状态或来源变化，保留数据：$tag"; return 1; }
  fi
  legacy_otter_stop_processes "$tag"
}
legacy_otter_remove_unit() {
  local tag="$1" unit marker archive
  unit="$(legacy_otter_unit_path "$tag")"
  [ -e "$unit" ] || [ -L "$unit" ] || return 0
  legacy_otter_unit_is_owned "$unit" "$tag" || { print_err "拒绝删除身份不匹配的 Otter 单元：$unit"; return 1; }
  legacy_otter_systemd_verify "$tag" inactive || { print_err "删除前旧 Otter unit 未确认 inactive 或来源发生变化：$unit"; return 1; }
  archive="$(legacy_otter_archive_root)"; legacy_otter_prepare_archive || return 1
  legacy_otter_archive_unit "$unit" "$tag" "$archive" || return 1
  marker="${archive}/.systemd-reload-required"
  : >"$marker" && chmod 600 -- "$marker" || return 1
  legacy_otter_unit_is_owned "$unit" "$tag" && legacy_otter_systemd_verify "$tag" inactive &&
    legacy_otter_archive_unit "$unit" "$tag" "$archive" || { print_err "删除前旧 Otter unit 身份变化，保留：$unit"; return 1; }
  rm -f -- "$unit" || return 1
  legacy_otter_apply_pending_reload
}

retire_legacy_otter_nodes() {
  local tags="" tag record_count=0 own_lock=0 own_tx=0 rc=0 root txn_dir
  # Bash 动态作用域供 stop_service 在状态回滚时避免重复迁移。
  # shellcheck disable=SC2034
  local XM_OTTER_MIGRATING=1
  tags="$(legacy_otter_collect_tags)" || return 1
  root="$(legacy_otter_root)"
  if [ -z "$tags" ] && [ ! -d "$root" ] && [ ! -e "$(legacy_otter_archive_root)/.systemd-reload-required" ]; then return 0; fi
  if ! lock_owned_by_self; then acquire_lock || return 1; own_lock=1; fi
  tags="$(legacy_otter_collect_tags)" || rc=1
  [ "$rc" != 0 ] || legacy_otter_apply_pending_reload || rc=1
  if [ "$rc" = 0 ] && [ -f "${NODES_FILE}" ]; then
    record_count="$(jq '[to_entries[] | select(.value.protocol == "otter")] | length' "${NODES_FILE}")" || rc=1
  fi
  txn_dir="${STATE_TRANSACTION_DIR:-${BASE_DIR}/.state-transaction}"
  if [ "$rc" = 0 ] && [ "$record_count" -gt 0 ] && [ ! -d "$txn_dir" ]; then
    if state_transaction_begin retire-otter; then
      own_tx=1
      state_transaction_phase mutating || rc=1
    else rc=1; fi
  fi
  if [ "$rc" = 0 ]; then
    while IFS= read -r tag; do
      [ -n "$tag" ] || continue
      if [ "$(node_value "$tag" protocol 2>/dev/null || true)" = otter ]; then legacy_otter_archive_record "$tag" "$(legacy_otter_archive_root)" || { rc=1; break; }; fi
      legacy_otter_stop_tag "$tag" || { rc=1; break; }
    done <<<"$tags"
  fi
  if [ "$rc" = 0 ]; then
    while IFS= read -r tag; do [ -n "$tag" ] || continue; legacy_otter_remove_unit "$tag" || { rc=1; break; }; done <<<"$tags"
  fi
  if [ "$rc" = 0 ]; then
    while IFS= read -r tag; do [ -n "$tag" ] || continue; legacy_otter_archive_node_dir "$tag" || { rc=1; break; }; done <<<"$tags"
  fi
  if [ "$rc" = 0 ]; then legacy_otter_archive_tree || rc=1; fi
  if [ "$rc" = 0 ]; then
    while IFS= read -r tag; do
      [ -n "$tag" ] || continue
      if [ "$(node_value "$tag" protocol 2>/dev/null || true)" = otter ]; then
        delete_node_records "$tag" || { rc=1; break; }
      fi
    done <<<"$tags"
  fi
  if [ "$own_tx" = 1 ]; then
    if [ "$rc" = 0 ]; then state_transaction_commit || { rc=1; state_transaction_rollback || true; }; else state_transaction_rollback || rc=1; fi
  fi
  if [ "$own_lock" = 1 ]; then release_lock || rc=1; fi
  [ "$rc" = 0 ] || return 1
  return 0
}
