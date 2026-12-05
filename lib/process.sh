#!/usr/bin/env bash
# Linux /proc birth time rejects stale PID records, including zombies. The comm
# field may contain spaces and parentheses, so remove it before counting fields.
managed_proc_birth() {
  local pid="$1" stat
  local -a fields
  [[ "${pid}" =~ ^[1-9][0-9]{0,9}$ ]] && [ "${pid}" -gt 1 ] || return 1
  IFS= read -r stat 2>/dev/null <"/proc/${pid}/stat" || return 1
  read -r -a fields <<<"${stat##*) }"
  case "${fields[0]:-}" in '' | Z | X | x) return 1 ;; esac
  [[ "${fields[19]:-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${fields[19]}"
}

managed_proc_exe() {
  local pid="$1" binary="$2" actual canonical
  actual="$(readlink "/proc/${pid}/exe" 2>/dev/null)" || return 1
  actual="${actual% (deleted)}"
  canonical="$(readlink -f -- "${binary}" 2>/dev/null)" || canonical="${binary}"
  [ "${actual}" = "${canonical}" ] || [ "${actual}" = "${binary}" ]
}

managed_proc_binary_name() {
  local pid="$1" actual
  actual="$(readlink "/proc/${pid}/exe" 2>/dev/null)" || return 1
  actual="${actual% (deleted)}"
  printf '%s' "${actual##*/}"
}

# Dynamically scoped output array. Preserve each NUL-separated argument.
managed_proc_argv() {
  local pid="$1" arg
  proc_argv=()
  while IFS= read -r -d '' arg; do proc_argv+=("${arg}"); done 2>/dev/null <"/proc/${pid}/cmdline"
  [ "${#proc_argv[@]}" -gt 0 ]
}

managed_proc_log() {
  local pid="$1" log="$2" output canonical
  output="$(readlink "/proc/${pid}/fd/1" 2>/dev/null)" || return 1
  canonical="$(readlink -f -- "${log}" 2>/dev/null)" || canonical="${log}"
  [ "${output% (deleted)}" = "${canonical}" ] || [[ "${output% (deleted)}" == "${canonical}".[0-9]* ]]
}

# Current records include the birth time. A v1.2.7 numeric-only record is
# accepted only if its binary and role-specific argv also match.
managed_pid_read() {
  local file="$1" verify="$2" pid recorded extra birth
  shift 2
  [ -f "${file}" ] && [ ! -L "${file}" ] || return 1
  read -r pid recorded extra <"${file}" || return 1
  [ -z "${extra}" ] || return 1
  birth="$(managed_proc_birth "${pid}")" || return 1
  [ -z "${recorded}" ] || [ "${recorded}" = "${birth}" ] || return 1
  "${verify}" "${pid}" "$@" && [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 1
  printf '%s %s\n' "${pid}" "${birth}"
}

managed_pid_stop() {
  local pid="$1" birth="$2" i
  [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 0
  kill -TERM "${pid}" 2>/dev/null || [ "$(managed_proc_birth "${pid}")" != "${birth}" ] || return 1
  for ((i = 0; i < 20; i++)); do
    [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 0
    sleep 0.1
  done
  kill -KILL "${pid}" 2>/dev/null || [ "$(managed_proc_birth "${pid}")" != "${birth}" ] || return 1
  for ((i = 0; i < 20; i++)); do
    [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 0
    sleep 0.1
  done
  return 1
}

managed_pid_stop_file() {
  local file="$1" pid birth identity
  if identity="$(managed_pid_read "$@")"; then
    read -r pid birth <<<"${identity}"
    managed_pid_stop "${pid}" "${birth}" || return 1
  fi
  rm -f -- "${file}"
}

# Launch without inheriting the manager flock or the caller's stdout pipe.
# Record the child as PID + birth before waiting for exec/readiness.
managed_spawn() {
  local file="$1" log="$2" pid birth tmp
  shift 2
  tmp="$(mktemp "${file}.XXXXXX")" || return 1
  (
    local_lock_fd="${LOCK_FD:-}"
    if [[ "${local_lock_fd}" =~ ^[0-9]+$ ]]; then exec {local_lock_fd}>&-; fi
    trap '' HUP
    exec "$@"
  ) </dev/null >>"${log}" 2>&1 &
  pid=$!
  if ! birth="$(managed_proc_birth "${pid}")"; then
    rm -f -- "${tmp}"
    return 1
  fi
  if ! printf '%s %s\n' "${pid}" "${birth}" >"${tmp}" || ! mv -fT -- "${tmp}" "${file}"; then
    managed_pid_stop "${pid}" "${birth}" || true
    rm -f -- "${tmp}"
    return 1
  fi
}

managed_wait_exec() {
  local file="$1" i pid birth
  read -r pid birth <"${file}" || return 1
  for ((i = 0; i < 20; i++)); do
    [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 1
    managed_pid_read "$@" >/dev/null && return 0
    sleep 0.1
  done
  managed_pid_stop "${pid}" "${birth}" || true
  return 1
}

