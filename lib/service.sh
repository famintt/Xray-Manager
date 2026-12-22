#!/usr/bin/env bash
# openrc 模板内的 PID_FILE 为模板变量（定义于 xm.sh），按要求豁免 SC2153。
# shellcheck disable=SC2153
set -eEuo pipefail

umask 077

# Shared unprivileged data plane; control metadata stays root-only.
DATA_PLANE_USER="${XM_DATA_PLANE_USER:-xray-manager}"
DATA_PLANE_GROUP="${XM_DATA_PLANE_GROUP:-xray-manager}"
DATA_PLANE_DIR="${DATA_PLANE_DIR:-/var/lib/xray-manager/data}"

ensure_data_plane_user() {
  [[ "${DATA_PLANE_USER}" =~ ^[a-z_][a-z0-9_-]*$ ]] || return 1
  [[ "${DATA_PLANE_GROUP}" =~ ^[a-z_][a-z0-9_-]*$ ]] || return 1
  if ! getent group "${DATA_PLANE_GROUP}" >/dev/null 2>&1; then
    if command_exists groupadd; then groupadd --system "${DATA_PLANE_GROUP}" || return 1
    elif command_exists addgroup; then addgroup -S "${DATA_PLANE_GROUP}" || return 1
    else print_err "缺少系统用户组管理工具。"; return 1; fi
  fi
  if ! id -u "${DATA_PLANE_USER}" >/dev/null 2>&1; then
    if command_exists useradd; then
      useradd --system --gid "${DATA_PLANE_GROUP}" --home-dir /nonexistent --no-create-home --shell /usr/sbin/nologin "${DATA_PLANE_USER}" || return 1
    elif command_exists adduser; then
      adduser -S -D -H -h /nonexistent -s /sbin/nologin -G "${DATA_PLANE_GROUP}" "${DATA_PLANE_USER}" || return 1
    else print_err "缺少系统用户管理工具。"; return 1; fi
  fi
  DATA_PLANE_UID="$(id -u "${DATA_PLANE_USER}")" || return 1
  DATA_PLANE_GID="$(getent group "${DATA_PLANE_GROUP}" | cut -d: -f3)" || return 1
  [[ "${DATA_PLANE_UID}" =~ ^[1-9][0-9]*$ ]] && [[ "${DATA_PLANE_GID}" =~ ^[1-9][0-9]*$ ]] || return 1
  [ "$(id -g "${DATA_PLANE_USER}")" = "${DATA_PLANE_GID}" ] || {
    print_err "数据面用户已有不同主组，拒绝复用。"; return 1;
  }
}

# Only managed configuration/data paths use this helper. Release current is
# intentionally outside this tree and must not be chmod/chowned here.
data_plane_plain_path() {
  local path="$1" part="/" item
  [[ "${path}" = /* ]] || return 1
  case "${path}" in *$'\n'*|*$'\r'*) return 1 ;; esac
  local -a pieces=()
  IFS=/ read -r -a pieces <<<"${path#/}"
  for item in "${pieces[@]}"; do
    case "${item}" in ''|.|..) return 1 ;; esac
    part="${part%/}/${item}"
    [ ! -L "${part}" ] || { print_err "拒绝符号链接路径：${part}"; return 1; }
  done
}

# Validate each ancestor before creating anything below it. A root-owned sticky
# ancestor (e.g. /tmp) is safe for an already root-owned child; the immediate
# managed parent must never be writable by the data plane.
data_plane_prepare_parent() {
  local path="$1" part="/" item owner mode
  data_plane_plain_path "${path}" || return 1
  local -a pieces=()
  IFS=/ read -r -a pieces <<<"${path#/}"
  for item in "${pieces[@]}"; do
    part="${part%/}/${item}"
    if [ ! -e "${part}" ]; then
      mkdir -m 0750 -- "${part}" && chown "0:${DATA_PLANE_GROUP}" "${part}" || return 1
    fi
    [ -d "${part}" ] && [ ! -L "${part}" ] || return 1
    owner="$(stat -c %u "${part}")" && mode="$(stat -c %a "${part}")" || return 1
    if [ "${owner}" != 0 ] || { (( (8#${mode} & 0022) != 0 )) &&
       { [ "${part}" = "${path}" ] || (( (8#${mode} & 01000) == 0 )); }; }; then
      print_err "拒绝非受信数据面父目录：${part}"
      return 1
    fi
  done
}

# Parent ownership is already trusted. Transfer the directory itself first,
# without following links; only after revoking the legacy owner's directory
# write permission may we inspect children. Never recursively chown old files:
# a legacy sidecar may have planted links or kept writable file descriptors.
data_plane_read_dir() {
  local path="$1" owner
  [ ! -L "${path}" ] || { print_err "拒绝符号链接目录：${path}"; return 1; }
  if [ -e "${path}" ]; then
    [ -d "${path}" ] || return 1
    owner="$(stat -c %u "${path}")" || return 1
    [ "${owner}" = 0 ] || [ "${owner}" = "${DATA_PLANE_UID}" ] || return 1
  else
    mkdir -m 0750 -- "${path}" || return 1
  fi
  chown -h "0:${DATA_PLANE_GROUP}" "${path}" && chmod 0750 "${path}"
}

data_plane_regular_file() {
  local path="$1"
  data_plane_plain_path "${path}" || return 1
  [ -f "${path}" ] && [ "$(stat -c %h "${path}")" = 1 ] || {
    print_err "拒绝非普通文件或硬链接：${path}"; return 1;
  }
}

data_plane_source_file() {
  local path="$1" mode
  data_plane_regular_file "${path}" || return 1
  data_plane_prepare_parent "$(dirname "${path}")" || return 1
  [ "$(stat -c %u "${path}")" = 0 ] || return 1
  mode="$(stat -c %a "${path}")" || return 1
  (( (8#${mode} & 0022) == 0 ))
}

prepare_data_plane_permissions() {
  ensure_data_plane_user || { print_err "无法准备数据面用户 ${DATA_PLANE_USER}:${DATA_PLANE_GROUP}"; return 1; }
  local data_plane_root mode gid
  data_plane_plain_path "${DATA_PLANE_DIR}" || return 1
  data_plane_root="$(dirname "${DATA_PLANE_DIR}")"
  [ "${data_plane_root}" != / ] || return 1
  data_plane_prepare_parent "${data_plane_root}" || return 1
  mode="$(stat -c %a "${data_plane_root}")" && gid="$(stat -c %g "${data_plane_root}")" || return 1
  # Preserve public system ancestors (e.g. /var/lib). Dedicated private parents
  # need group traversal; do not rewrite correct metadata in a strict sandbox.
  if (( (8#${mode} & 0001) == 0 )) &&
     { [ "${gid}" != "${DATA_PLANE_GID}" ] || (( (8#${mode} & 0010) == 0 )); }; then
    chown "0:${DATA_PLANE_GROUP}" "${data_plane_root}" && chmod 0750 "${data_plane_root}" || return 1
  fi
  data_plane_read_dir "${DATA_PLANE_DIR}" || return 1
  data_plane_read_dir "${DATA_PLANE_DIR}/certs"
}

# Both destinations and temporary files are in root-owned directories. A
# hostile legacy file is replaced, never opened for writing or chmod/chowned.
data_plane_destination() {
  local path="$1"
  data_plane_plain_path "${path}" || return 1
  if [ -e "${path}" ]; then data_plane_regular_file "${path}" || return 1; fi
}

data_plane_commit_file() {
  local tmp="$1" dst="$2"
  data_plane_destination "${dst}" || return 1
  data_plane_regular_file "${tmp}" || return 1
  chown "0:${DATA_PLANE_GROUP}" "${tmp}" && chmod 0640 "${tmp}" &&
    mv -fT -- "${tmp}" "${dst}"
}

stage_data_plane_config() (
  local src="$1" dst="$2" format="$3" cert key stage_cert stage_key pair path tmp=""
  # The subshell owns only its fresh temporary inode; caller traps stay intact.
  trap '[ -z "${tmp}" ] || rm -f -- "${tmp}"' EXIT
  case "${src}" in "${BASE_DIR}"/*) ;; *) return 1 ;; esac
  data_plane_source_file "${src}" || return 1
  prepare_data_plane_permissions || return 1
  [ "$(dirname "${dst}")" = "${DATA_PLANE_DIR}" ] || return 1
  data_plane_destination "${dst}" || return 1
  case "${format}" in
  json)
    cert="$(jq -er '.certificate | strings | select(length > 0)' "${src}")" || return 1
    key="$(jq -er '.private_key | strings | select(length > 0)' "${src}")" || return 1 ;;
  yaml)
    cert="$(jq -er '.tls.cert | strings | select(length > 0)' "${src}")" || return 1
    key="$(jq -er '.tls.key | strings | select(length > 0)' "${src}")" || return 1 ;;
  *) print_err "未知配置格式：${format}"; return 1 ;;
  esac
  for pair in "cert:${cert}" "key:${key}"; do
    path="${pair#*:}"
    case "${path}" in "${CERT_DIR}"/*) ;; *) print_err "拒绝暂存外部路径：${path}"; return 1 ;; esac
    data_plane_source_file "${path}" || return 1
  done
  stage_cert="${DATA_PLANE_DIR}/certs/$(basename "${cert}")"
  stage_key="${DATA_PLANE_DIR}/certs/$(basename "${key}")"
  [ "${stage_cert}" != "${stage_key}" ] || return 1
  # Validate the complete set before replacing the first file.
  data_plane_destination "${stage_cert}" && data_plane_destination "${stage_key}" || return 1
  for pair in "${cert}" "${key}"; do
    path="${DATA_PLANE_DIR}/certs/$(basename "${pair}")"
    tmp="$(mktemp "${DATA_PLANE_DIR}/certs/.stage.XXXXXX")" || return 1
    cat -- "${pair}" >"${tmp}" && data_plane_commit_file "${tmp}" "${path}" || return 1
    tmp=""
  done
  tmp="$(mktemp "${DATA_PLANE_DIR}/.stage.XXXXXX")" || return 1
  case "${format}" in
  json) jq --arg c "${stage_cert}" --arg k "${stage_key}" '.certificate=$c | .private_key=$k' "${src}" >"${tmp}" || return 1 ;;
  yaml) jq --arg c "${stage_cert}" --arg k "${stage_key}" '.tls.cert=$c | .tls.key=$k' "${src}" >"${tmp}" || return 1 ;;
  esac
  data_plane_commit_file "${tmp}" "${dst}"
)

stage_xray_data_plane_config() (
  local tmp='' path target mapping='{}' sources field
  trap '[ -z "$tmp" ] || rm -f -- "$tmp"' EXIT
  data_plane_source_file "$CONFIG_FILE" && prepare_data_plane_permissions || return 1
  sources="$(jq -r '[..|objects|(.certificateFile?,.keyFile?)|strings]|unique[]' "$CONFIG_FILE")" || return 1
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "$path" in "$CERT_DIR"/*) ;; *) print_err "核心证书不在受管目录：$path"; return 1 ;; esac
    data_plane_source_file "$path" || return 1
    target="$DATA_PLANE_DIR/certs/$(sha256_file "$path")" || return 1
    tmp="$(mktemp "$DATA_PLANE_DIR/certs/.stage.XXXXXX")" || return 1
    cat -- "$path" >"$tmp" && data_plane_commit_file "$tmp" "$target" || return 1
    tmp=''
    mapping="$(jq --arg p "$path" --arg t "$target" '.+{($p):$t}' <<<"$mapping")" || return 1
  done <<<"$sources"
  tmp="$(mktemp "$DATA_PLANE_DIR/.stage.XXXXXX")" || return 1
  jq --argjson paths "$mapping" 'walk(if type=="object" then
    (if .certificateFile? then .certificateFile=$paths[.certificateFile] else . end) |
    (if .keyFile? then .keyFile=$paths[.keyFile] else . end) else . end)' "$CONFIG_FILE" >"$tmp" || return 1
  data_plane_commit_file "$tmp" "$DATA_PLANE_DIR/xray.json"
)

# util-linux setpriv; BusyBox setpriv has no --reuid. Probe all flags we use.
data_plane_setpriv_supported() {
  command_exists setpriv || return 1
  setpriv --reuid=0 --regid=0 --clear-groups --bounding-set=-all \
    --inh-caps=-all --ambient-caps=-all --no-new-privs -- true >/dev/null 2>&1
}

# Call in a child/subshell: exec preserves the PID stored by its root parent.
run_data_plane() {
  ensure_data_plane_user || return 1
  if declare -F close_inherited_lock_fd >/dev/null; then close_inherited_lock_fd; fi
  if data_plane_setpriv_supported; then
    local caps=-all
    [ "${XM_BIND_LOW_PORT:-0}" != 1 ] || caps=-all,+net_bind_service
    exec setpriv --reuid="${DATA_PLANE_UID}" --regid="${DATA_PLANE_GID}" --clear-groups \
      --bounding-set="${caps}" --inh-caps="${caps}" --ambient-caps="${caps}" --no-new-privs -- "$@"
  fi
  if [ "${XM_BIND_LOW_PORT:-0}" != "1" ]; then
    # POSIX sh quoting is shared by BusyBox su; bash %q can emit unsupported $'…'.
    local quoted="" arg
    for arg in "$@"; do quoted+=" '${arg//\'/\'\\\'\'}'"; done
    if command_exists su; then
      exec su -s /bin/sh -c "exec ${quoted}" "${DATA_PLANE_USER}"
    fi
    if command_exists runuser; then
      exec runuser -u "${DATA_PLANE_USER}" -- "$@"
    fi
  else
    print_warn "本机 setpriv 无法降权并保留 NET_BIND_SERVICE；为兼容低端口，以 root 运行（高端口可避免此例外）。"
    exec "$@"
  fi
  print_err "缺少可用的降权工具（setpriv/su/runuser），无法以 ${DATA_PLANE_USER} 运行数据面。"
  return 1
}

# Combined ss output has netid/state columns: local address is column 5.
data_plane_listener_ready() {
  local pid="$1" transport="$2" port="$3" snapshot
  [[ "${pid}" =~ ^[1-9][0-9]*$ ]] && [ "${pid}" -gt 1 ] || return 1
  [[ "${port}" =~ ^[0-9]+$ ]] && [ "${port}" -gt 0 ] && [ "${port}" -le 65535 ] || return 1
  case "${transport}" in tcp|udp) ;; *) return 1 ;; esac
  command_exists ss || { print_err "就绪验证需要 ss。"; return 1; }
  snapshot="$(ss -H -lnptu 2>/dev/null)" || return 1
  awk -v p="${pid}" -v t="${transport}" -v n="${port}" '
    $1 == t && $5 ~ (":" n "$") && index($0, "pid=" p ",") {found=1}
    END {exit !found}' <<<"${snapshot}"
}

await_data_plane_listener() {
  local pid="$1" transport="$2" port="$3" tries="${4:-${XM_READINESS_RETRIES:-10}}" attempt
  [[ "${tries}" =~ ^[1-9][0-9]*$ ]] || tries=10
  for ((attempt=1; attempt<=tries; attempt++)); do
    kill -0 "${pid}" 2>/dev/null || return 1
    data_plane_listener_ready "${pid}" "${transport}" "${port}" && return 0
    [ "${attempt}" -eq "${tries}" ] || sleep 1
  done
  return 1
}

read_restart_count() {
  local tag="$1"
  local file="${RUNTIME_DIR}/${tag}.restart_count"
  [ -f "${file}" ] || {
    printf '0'
    return 0
  }
  tr -dc '0-9' <"${file}" 2>/dev/null | grep -E '^[0-9]+$' || printf '0'
}

bump_restart_count() {
  local tag="$1"
  local file="${RUNTIME_DIR}/${tag}.restart_count"
  local current
  current="$(read_restart_count "$tag")"
  printf '%s' "$((current + 1))" >"${file}.tmp" && chmod 600 "${file}.tmp" && mv "${file}.tmp" "${file}"
}

reset_restart_count() {
  local tag="$1"
  rm -f "${RUNTIME_DIR}/${tag}.restart_count"
}

write_pid_file() {
  local pid_file="$1"
  local pid="$2"
  printf '%s\n' "$pid" >"$pid_file"
  chmod 600 "$pid_file"
}

read_pid_file() {
  local pid_file="$1"
  local content
  [ -f "$pid_file" ] || return 1
  content="$(tr -d ' \r\n' <"$pid_file")"
  # PID 文件只接受纯数字，拒绝负数、特殊值与被污染的内容
  [[ "${content}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${content}"
}

pid_matches_binary() {
  local pid="$1"
  local binary="$2"
  [ -n "${pid}" ] && [ -n "${binary}" ] || return 1
  local exe="" arg
  local -a argv=()
  exe="$(readlink -f "/proc/${pid}/exe" 2>/dev/null || true)"
  [ -n "${exe}" ] || return 1
  if [ "${exe}" = "${binary}" ] || [ "${exe}" = "${binary} (deleted)" ]; then
    return 0
  fi
  # Alpine gcompat 等 ELF 解释器场景：内核记录的 /proc/PID/exe 是加载器
  # （ld-linux*/ld-musl*），真实程序路径只在 argv 里。只在 exe 确为加载器、
  # 且 argv 中精确出现预期二进制时才认，避免把无关进程当成本实例。
  case "${exe##*/}" in
  ld-linux*.so* | ld-musl*.so*)
    mapfile -d '' -t argv <"/proc/${pid}/cmdline" 2>/dev/null || return 1
    for arg in "${argv[@]}"; do
      [ "${arg}" = "${binary}" ] && return 0
    done
    ;;
  esac
  return 1
}

pid_matches_binary_or_alive() {
  local pid="$1"
  local binary="$2"
  [ -n "${pid}" ] || return 1
  kill -0 "${pid}" 2>/dev/null || return 1
  if [ ! -d /proc ]; then
    return 0
  fi
  pid_matches_binary "${pid}" "${binary}"
}

kill_pid_file() {
  local pid_file="$1"
  local expect="${2:-}"
  local pid
  pid="$(read_pid_file "${pid_file}" 2>/dev/null || true)"
  rm -f "${pid_file}"
  [ -n "${pid}" ] || return 0

  # 提供预期二进制时先做身份校验（需 /proc，root 下可用）
  if [ -n "${expect}" ] && [ -d /proc ] && ! pid_matches_binary "${pid}" "${expect}"; then
    if kill -0 "${pid}" 2>/dev/null; then
      print_warn "PID ${pid} 已不属于 ${expect}（疑似 PID 复用），跳过终止。"
    fi
    return 0
  fi

  kill "${pid}" >/dev/null 2>&1 || return 0
  # TERM 后等待退出，最多 5 秒，仍存活则 KILL
  for _ in 1 2 3 4 5; do
    kill -0 "${pid}" 2>/dev/null || return 0
    sleep 1
  done
  kill -9 "${pid}" >/dev/null 2>&1 || true
  return 0
}

# Divide one managed-process pool; floors must never multiply a host limit.
resource_budget_snapshot() {
  local RESOURCE_POOL_PCT="${XM_GOMEM_LIMIT_PCT:-60}"
  resource_budget || return 1
  printf 'effective_kb=%s
managed_pool_mb=%s
reserve_mb=%s
weight=%s
core_mb=%s
sidecar_mb=%s
core_count=%s
argo_count=%s
aux_count=%s
'     "$((RESOURCE_CAPACITY_MB * 1024))" "$((RESOURCE_CORE_MB * RESOURCE_CORE_COUNT + RESOURCE_WORKER_MB * (RESOURCE_ARGO_COUNT + RESOURCE_AUX_COUNT)))"     "$RESOURCE_RESERVE_MB" "$((4 * RESOURCE_CORE_COUNT + RESOURCE_ARGO_COUNT + RESOURCE_AUX_COUNT + 1))"     "$RESOURCE_CORE_MB" "$RESOURCE_WORKER_MB" "$RESOURCE_CORE_COUNT" "$RESOURCE_ARGO_COUNT" "$RESOURCE_AUX_COUNT"
}

compute_go_mem_limit_mb() {
  local role="${1:-core}" key
  case "$role" in core) key=core_mb ;; argo|hysteria|tuic|subscription) key=sidecar_mb ;; *) return 2 ;; esac
  resource_budget_snapshot | awk -F= -v k="$key" '$1==k && $2>0 {print $2}'
}

go_mem_limit_value() {
  local mb
  mb="$(compute_go_mem_limit_mb "${1:-core}")" || return 1
  [ -n "$mb" ] || return 0
  printf '%sMiB' "$mb"
}

systemd_available() {
  [ "${XM_TEST_MODE:-0}" = "1" ] && return 1
  command_exists systemctl && [ -d /run/systemd/system ]
}

openrc_available() {
  [ "${XM_TEST_MODE:-0}" = "1" ] && return 1
  command_exists rc-service && [ -x /sbin/openrc-run ]
}

systemd_timer_active() {
  local line
  line="$(systemctl list-timers --all --no-legend "${WATCHDOG_TIMER_NAME}" 2>/dev/null | head -n 1 || true)"
  [ -n "${line}" ] || return 1
  [[ "${line}" == n/a* ]] && return 1
  return 0
}

systemd_quote_value() {
  local value="$1"
  case "${value}" in *$'\n'*|*$'\r'*) return 1 ;; esac
  value="${value//\\/\\\\}"; value="${value//\"/\\\"}"; value="${value//%/%%}"
  printf '"%s"' "${value}"
}

create_systemd_units() {
  stage_xray_data_plane_config || return 1
  # Active sidecar paths must exist before systemd builds its mount namespace.
  # Xray-only installs keep sidecar accounts and storage lazy.
  if [ -f "${TUIC_CONFIG_FILE}" ] || [ -f "${HYSTERIA_CONFIG_FILE}" ]; then
    prepare_data_plane_permissions || return 1
  fi
  local watchdog_paths="" watchdog_environment="" value
  for value in "${BASE_DIR}" "${LIB_DIR}" "-${DATA_PLANE_DIR}"; do
    watchdog_paths+="$(systemd_quote_value "${value}") " || return 1
  done
  for value in "BASE_DIR=${BASE_DIR}" "LIB_DIR=${LIB_DIR}" "DATA_PLANE_DIR=${DATA_PLANE_DIR}" \
    "RUNTIME_DIR=${RUNTIME_DIR}" "LOG_DIR=${LOG_DIR}" "CONFIG_FILE=${CONFIG_FILE}" \
    "XM_DATA_PLANE_USER=${DATA_PLANE_USER}" "XM_DATA_PLANE_GROUP=${DATA_PLANE_GROUP}"; do
    watchdog_environment+="$(systemd_quote_value "${value}") " || return 1
  done
  local mem_line=""
  local mem_limit gogc_line memory_high_line memory_max_line nofile_line
  local mem_high mem_max
  mem_limit="$(go_mem_limit_value)"
  if [ -n "${mem_limit}" ]; then
    mem_line="Environment=GOMEMLIMIT=${mem_limit}"
  fi
  # Match collection pressure to the role's finite memory budget.
  gogc_line="Environment=GOGC=$(go_gc_value "${mem_limit}")"
  mem_high="$(manager_env_or_setting "mem_high_mb")"
  mem_max="$(manager_env_or_setting "mem_max_mb")"
  memory_high_line=""
  memory_max_line=""
  if [ -n "${mem_high}" ] && [[ "${mem_high}" =~ ^[0-9]+$ ]] && [ "${mem_high}" -gt 0 ]; then
    memory_high_line="MemoryHigh=${mem_high}M"
  fi
  if [ -n "${mem_max}" ] && [[ "${mem_max}" =~ ^[0-9]+$ ]] && [ "${mem_max}" -gt 0 ]; then
    memory_max_line="MemoryMax=${mem_max}M"
  fi
  # P2：放宽文件描述符上限，适配高连接数
  nofile_line="LimitNOFILE=1048576"

  cat >"${SYSTEMD_SERVICE_FILE}" <<EOF
[Unit]
Description=Xray Manager
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${DATA_PLANE_USER}
Group=${DATA_PLANE_GROUP}
WorkingDirectory=${DATA_PLANE_DIR}
ExecStartPre=${XRAY_BIN} run -test -c ${DATA_PLANE_DIR}/xray.json
${mem_line}
${gogc_line}
${memory_high_line}
${memory_max_line}
${nofile_line}
ExecStart=${XRAY_BIN} run -c ${DATA_PLANE_DIR}/xray.json
Restart=on-failure
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectControlGroups=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectProc=invisible
ProcSubset=pid
LockPersonality=yes
MemoryDenyWriteExecute=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
# 5.1：纵深加固——系统调用白名单裁剪 + EPERM 静默 + 能力边界只留网络授权；
#   地址族收窄（AF_NETLINK 为 auto_detect_interface 路由探测所需保留）
SystemCallFilter=@system-service
SystemCallFilter=~@chown
SystemCallFilter=~@privileged
SystemCallErrorNumber=EPERM
# SEC-03：只需要绑定特权端口；CAP_NET_RAW 对代理进程非必需，收窄以降低被利用面。
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
OOMPolicy=kill
OOMScoreAdjust=-100
RestartSteps=10
RestartSec=3
MemorySwapMax=0
# SEC-03：ProtectSystem=strict 下只有显式列出的路径可写。旧值 ReadWritePaths=${BASE_DIR}
# 让节点/密钥/证书整个数据目录都可写；运行期其实只需要日志与 runtime。
# ReadOnlyPaths 显式声明配置与证书仍需可读（strict 已只读，这里固定语义，避免以后放宽）。
ReadOnlyPaths=${DATA_PLANE_DIR}

[Install]
WantedBy=multi-user.target
EOF

  cat >"${SYSTEMD_WATCHDOG_SERVICE_FILE}" <<EOF
[Unit]
Description=Xray Manager Watchdog
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${WATCHDOG_TARGET}
Environment=${watchdog_environment}
KillMode=process
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectControlGroups=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectProc=invisible
ProcSubset=pid
# Config/certificate staging needs this application data directory; keep the
# rest of /var/lib read-only. Source modules and control state stay explicit.
ReadWritePaths=${watchdog_paths}
EOF

  cat >"${SYSTEMD_WATCHDOG_TIMER_FILE}" <<EOF
[Unit]
Description=Run Xray Manager Watchdog Every Minute

# C1：开机首检 90s→30s（端口探活并行后单轮足够快，提前拉起可缩短故障窗口）
[Timer]
OnBootSec=30
OnUnitActiveSec=60
Unit=${WATCHDOG_SERVICE_NAME}.service

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload || return 1
  systemctl enable --now "${SERVICE_NAME}" >/dev/null 2>&1 || return 1
  systemctl enable --now "${WATCHDOG_TIMER_NAME}" >/dev/null 2>&1 || return 1
}

create_openrc_units() {
  stage_xray_data_plane_config || return 1
  local mem_line gogc_line
  local mem_limit
  mem_line=""
  mem_limit="$(go_mem_limit_value)"
  if [ -n "${mem_limit}" ]; then
    mem_line="export GOMEMLIMIT=${mem_limit}"
  fi
  gogc_line="export GOGC=$(go_gc_value "${mem_limit}")"

  cat >"${OPENRC_SERVICE_FILE}" <<EOF
#!/sbin/openrc-run

name="${SERVICE_NAME}"
description="Xray Manager"
command="${INSTALL_BIN}"
command_args="_run-core"
command_background=true
pidfile="${PID_FILE}"

depend() {
  need net
}

start_pre() {
  mkdir -p ${BASE_DIR}/logs ${RUNTIME_DIR}
  ${XRAY_BIN} run -test -c ${CONFIG_FILE} >/dev/null
  ${mem_line}
  ${gogc_line}
}
EOF

  chmod 0755 "${OPENRC_SERVICE_FILE}" || return 1
  rc-update add "${SERVICE_NAME}" default >/dev/null 2>&1 || return 1

  if command_exists rc-service && [ -x /etc/init.d/crond ]; then
    rc-update add crond default >/dev/null 2>&1 || true
    rc-service crond start >/dev/null 2>&1 || true
  fi
}

create_cron_watchdog() {
  if ! command_exists crontab; then
    print_warn "未找到 crontab，已跳过 watchdog 的 cron 创建。"
    return 0
  fi

  (
    crontab -l 2>/dev/null | grep -Fv "${WATCHDOG_TARGET}" | grep -Fv "no crontab for" || true
    echo "* * * * * ${WATCHDOG_TARGET} >/dev/null 2>&1"
  ) | crontab -
}

# Absence is a positive result, not a failed status query. In particular an
# unavailable systemd bus must never be interpreted as a fresh installation.
service_definition_absent() {
  if systemd_available; then
    local load_state
    load_state="$(systemctl show --property=LoadState --value "${SERVICE_NAME}" 2>/dev/null)" || return 1
    [ "$load_state" = not-found ]
  elif openrc_available; then
    [ ! -e "$OPENRC_SERVICE_FILE" ] && [ ! -L "$OPENRC_SERVICE_FILE" ]
  else
    return 1
  fi
}

service_state() {
  if service_definition_absent; then printf '未安装'; return 0; fi
  if systemd_available; then
    local state rc=0
    state="$(systemctl is-active "${SERVICE_NAME}" 2>/dev/null)" || rc=$?
    case "$state:$rc" in
      active:0) printf '运行中' ;;
      inactive:3|failed:3) printf '已停止' ;;
      *) printf '未知（%s）' "${state:-查询失败}" ;;
    esac
    return 0
  fi

  if openrc_available; then
    local rc=0
    rc-service "${SERVICE_NAME}" status >/dev/null 2>&1 || rc=$?
    case "$rc" in 0) printf '运行中' ;; 3) printf '已停止' ;; *) printf '未知（查询失败 %s）' "$rc" ;; esac
    return 0
  fi

  local pid
  pid="$(read_pid_file "${PID_FILE}" 2>/dev/null || true)"
  # 存活且确为 xray 实例才显示运行中，防止 PID 复用导致误报
  if [ -n "${pid}" ] && pid_matches_binary_or_alive "${pid}" "${XRAY_BIN}"; then
    printf '运行中'
  else
    printf '已停止'
  fi
}

stop_service() {
  local log_file="${BASE_DIR}/logs/xray.log" reason_file="${BASE_DIR}/logs/stop_reason.log" prev_file="${BASE_DIR}/logs/stop_reason.prev.log" status=0
  if [ "${XM_OTTER_MIGRATING:-0}" != 1 ] && declare -F retire_legacy_otter_nodes >/dev/null; then
    retire_legacy_otter_nodes || status=1
  fi
  stop_aux_services || status=1

  if [ -s "${log_file}" ]; then
    if [ -s "${reason_file}" ] && [ ! -L "${reason_file}" ]; then
      cp -p -- "${reason_file}" "${prev_file}" 2>/dev/null || true
      chmod 600 "${prev_file}" 2>/dev/null || true
    fi
    tail -n 50 "${log_file}" >"${reason_file}" 2>/dev/null || true
    chmod 600 "${reason_file}" 2>/dev/null || true
  fi
  if systemd_available; then
    if service_definition_absent; then
      : # A failed fresh-install transaction may not have created a unit yet.
    elif ! systemctl stop "${SERVICE_NAME}" >/dev/null 2>&1; then
      # 停止失败即失败；is-active 查询失败不能当作“已停止”。
      print_warn "停止 ${SERVICE_NAME} 失败（systemctl stop 返回非零）。"
      status=1
    fi
  elif openrc_available; then
    if ! service_definition_absent; then rc-service "${SERVICE_NAME}" stop >/dev/null 2>&1 || status=1; fi
    kill_pid_file "${PID_FILE}" "${XRAY_BIN}" || status=1
  else
    kill_pid_file "${PID_FILE}" "${XRAY_BIN}" || status=1
  fi
  return "$status"
}

ensure_low_memory_guard() {
  local total_kb avail_mb low_mb
  low_mb="${XM_LOW_MEM_MB:-200}"
  total_kb="$(effective_memory_kb 2>/dev/null || true)"
  [ -n "${total_kb}" ] || return 0
  avail_mb=$((total_kb / 1024))
  if [ "${avail_mb}" -lt "${low_mb}" ]; then
    print_warn "检测到低内存环境（约 ${avail_mb}MB < ${low_mb}MB）：已为 xray/cloudflared 设置 GOMEMLIMIT 软上限并强制 cloudflared http2 模式。"
    print_warn "建议少开协议节点、避免同时开启多个 Argo 节点；隧道进程内存尖峰靠 Go 软上限抑制。"
  fi
}

# P1：返回正在运行的 xray 实例 PID（systemd 取 MainPID，其余读 PID_FILE），
# 未运行或 PID 非法时返回 1。不做二进制身份校验，交由调用方决定是否可信。
running_singbox_pid() {
  local pid
  if systemd_available; then
    pid="$(systemctl show -p MainPID --value "${SERVICE_NAME}" 2>/dev/null || true)"
    [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s' "${pid}"
    return 0
  fi
  pid="$(read_pid_file "${PID_FILE}" 2>/dev/null || true)"
  [ -n "${pid}" ] || return 1
  printf '%s' "${pid}"
  return 0
}

# P1：配置重载。xray 官方不支持 SIGHUP 热重载（Issue #284，2022-12 至今未实现），
# 仅注册 SIGINT/SIGTERM；未忽略的 SIGHUP 默认直接终止进程，nohup 启动时又会被置为
# SIG_IGN 而静默无效。因此统一为"校验通过 → stop + start（systemd 即 restart，秒级）"：
#   - 配置校验失败 → fail-closed，拒绝重载并返回 1（保留运行中的旧配置）；
#   - 服务未运行 → 直接完整启动。
#   就绪自检（P3）在非测试环境于重启后执行，端口未监听时给出明确报错。
reload_service() {
  if ! "${XRAY_BIN}" run -test -c "${CONFIG_FILE}" >/dev/null 2>&1; then
    print_err "配置校验失败，已拒绝重载（保留现有运行配置）。"
    return 1
  fi
  if [ -n "$(running_singbox_pid 2>/dev/null || true)" ]; then
    print_info "配置校验通过，重启 xray 以应用新配置（不支持 SIGHUP 热重载，走 stop+start）。"
  else
    print_info "服务未运行，直接启动。"
  fi
  stop_service || return 1
  start_service || return 1

  # A07/XR-06：就绪自检失败说明新配置的端口没起来（被占用/绑定失败），
  # 旧实现吞掉结果继续返回 0，调用方会当成部署成功并上报订阅。
  if [ "${XM_TEST_MODE:-0}" != "1" ]; then
    verify_data_plane_ready || return 1
  fi
  return 0
}

# P3：等待一组 TCP 端口可探活（就绪自检核心，XM_READINESS_RETRIES 次尝试，
# 默认 10 次以覆盖慢机冷启动；每次探活 1s 超时、间隔 1s）。
# UDP 节点不在此列（见 verify_data_plane_ready）。
await_tcp_ports() {
  local host="$1" ports="$2" tries="${3:-${XM_READINESS_RETRIES:-10}}"
  local attempt port all_ok job
  local -a port_list=() jobs=()
  [ -n "${ports}" ] || return 0
  [[ "${tries}" =~ ^[1-9][0-9]*$ ]] || tries=10
  for port in ${ports}; do
    [[ "${port}" =~ ^[0-9]+$ ]] && port_list+=("${port}")
  done
  [ "${#port_list[@]}" -gt 0 ] || return 0
  for ((attempt = 1; attempt <= tries; attempt++)); do
    all_ok=1
    if [ "${#port_list[@]}" -gt 1 ] && [ "${#port_list[@]}" -le 16 ]; then
      jobs=()
      for port in "${port_list[@]}"; do
        (probe_tcp_port "${host}" "${port}" 1 >/dev/null 2>&1) &
        jobs+=("$!")
      done
      for job in "${jobs[@]}"; do
        if ! wait "${job}" 2>/dev/null; then
          all_ok=0
        fi
      done
    else
      for port in "${port_list[@]}"; do
        if ! probe_tcp_port "${host}" "${port}" 1; then
          all_ok=0
          break
        fi
      done
    fi
    [ "${all_ok}" = 1 ] && return 0
    # 最后一次失败后不再白等 1 秒，尽快把失败交给调用方/用户。
    [ "${attempt}" -lt "${tries}" ] || break
    sleep 1
  done
  return 1
}

# P3：数据面就绪自检——render/start/reload 后逐个探活 TCP 类入站端口，
# 未监听时明确报出端口（端口冲突/绑定失败定位）；纯 UDP（tuic-v5/hy2）节点
# 与全 UDP 部署跳过（TCP 探活不适用，进程存活由 watchdog 保证）。
verify_data_plane_ready() {
  # 全节点仅需 protocol/port 两字段：用 node_meta_bulk 一次 jq 拿到（9.3 jq 批量化）
  # 字段顺序同 node_value：protocol / port；node_meta_bulk 输出 4 列，argo_mode 用占位列吸收（F-09）
  local tag protocol port _argo ports="" tcp_count
  [ -f "${NODES_FILE}" ] || return 0
  while IFS=$'\t' read -r tag protocol port _argo; do
    [ -n "${tag}" ] || continue
    case "${protocol}" in
    vless-reality | vless-xhttp-reality | vless-grpc-reality | vless-ws-cdn | vless-xhttp-cdn | vless-grpc-cdn | vless-ws-argo | vless-xhttp-argo | vless-grpc-argo)
      ports="${ports} ${port}"
      ;;
    esac
  done < <(node_meta_bulk)
  tcp_count="$(tcp_probeable_node_count)"
  if [ "${tcp_count}" -eq 0 ]; then
    print_info "当前无 TCP 类入站节点（均为 UDP 或空），跳过端口就绪探活。"
    return 0
  fi
  ports="${ports# }"
  # 重试次数统一由 XM_READINESS_RETRIES 决定（曾在此硬编码 3，环境变量失效，
  # 慢机冷启动刚过 3 秒就被判"数据面就绪自检失败"并回滚）。
  if await_tcp_ports "127.0.0.1" "${ports}"; then
    print_ok "数据面就绪：${tcp_count} 个 TCP 入站端口可探测。"
    return 0
  fi
  print_err "数据面就绪自检失败：TCP 入站端口未监听或存在冲突。端口：${ports}"
  print_err "可用 ss -ltnup 检查占用情况；确认冲突后调整节点端口并重新应用。"
  return 1
}

start_service() {
  if [ "${XM_OTTER_MIGRATING:-0}" != 1 ] && declare -F retire_legacy_otter_nodes >/dev/null; then
    retire_legacy_otter_nodes || return 1
  fi
  [ -x "${XRAY_BIN}" ] || fatal "尚未安装 xray。"
  rotate_log_file "${BASE_DIR}/logs/xray.log" || true
  "${XRAY_BIN}" run -test -c "${CONFIG_FILE}" >/dev/null || return 1
  if [ "${XM_TEST_MODE:-0}" != 1 ]; then stage_xray_data_plane_config || return 1; fi
  warn_if_bindv6only

  local mem_limit
  mem_limit="$(go_mem_limit_value)"

  if systemd_available; then
    systemctl daemon-reload || return 1
    systemctl restart "${SERVICE_NAME}" >/dev/null 2>&1 || systemctl start "${SERVICE_NAME}" >/dev/null 2>&1 || return 1
    systemctl enable --now "${WATCHDOG_TIMER_NAME}" >/dev/null 2>&1 || return 1
  elif openrc_available; then
    stop_service || return 1
    rc-service "${SERVICE_NAME}" restart >/dev/null 2>&1 || rc-service "${SERVICE_NAME}" start >/dev/null 2>&1 || return 1
  else
    stop_service || return 1
    local env_prefix=()
    if [ -n "${mem_limit}" ]; then
      env_prefix+=(GOMEMLIMIT="${mem_limit}")
    fi
    env_prefix+=(GOGC="$(go_gc_value "${mem_limit}")")
    (
      trap '' HUP
      close_inherited_lock_fd
      [ "${#env_prefix[@]}" -eq 0 ] || export "${env_prefix[@]}"
      cd "$DATA_PLANE_DIR" || exit 1
      XM_BIND_LOW_PORT=1 run_data_plane "$XRAY_BIN" run -c "$DATA_PLANE_DIR/xray.json"
    ) >>"${BASE_DIR}/logs/xray.log" 2>&1 </dev/null &
    write_pid_file "${PID_FILE}" "$!" || return 1
  fi

  [ "${XM_MAIN_ONLY:-0}" != 1 ] || return 0
  start_aux_services || { print_err "官方 sidecar 核心启动失败。"; return 1; }
  if [ "${XM_TEST_MODE:-0}" != 1 ]; then verify_data_plane_ready || return 1; fi
  print_ok "服务状态：$(service_state)"

}

ensure_singbox_ready() {
  init_storage
  if [ ! -x "${XRAY_BIN}" ]; then
    print_info "检测到 xray 尚未安装，开始自动安装。"
    install_core
  fi
  ensure_aux_cores_for_nodes || return 1
  # F-05：systemd unit 缺失时补建（历史上 install 若中途失败/被清理会留下无 unit 状态，
  # rep/restart/update 等后续流程单独 start 即失败；这里幂等重建，存在则覆盖为同内容）。
  if systemd_available && [ ! -f "${SYSTEMD_SERVICE_FILE}" ]; then
    print_info "systemd unit 缺失，重建服务单元。"
    create_systemd_units
  fi
  # F-06：OpenRC init 脚本缺失时同样补建。与 F-05 对称：当 xray/cloudflared
  # 已预置（如二进制旁路安装/install_core 未走）时，ensure_singbox_ready 不会触发
  # install_core，而 create_openrc_units 只在 install_core 里调用——缺失的
  # /etc/init.d/xray-manager 会让 start_service 的 rc-service restart 报
  # "service does not exist" 令 rep/ins 整体回滚（Alpine/OpenRC 实测阻断）。
  if openrc_available && [ ! -f "${OPENRC_SERVICE_FILE}" ]; then
    print_info "OpenRC init 脚本缺失，重建服务单元。"
    create_openrc_units
    create_cron_watchdog
  fi
}
