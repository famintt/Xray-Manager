#!/usr/bin/env bash
# Mock-only regression: no installed state, real services, listeners or network.
# Every subject runs under both if and ||: Bash suppresses errexit in their
# function bodies, so an unguarded failed command must not become success.
# Sourced modules consume the defaults and mocks indirectly.
# shellcheck disable=SC2034,SC2317
set -Eeuo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/xm-lifecycle-test.XXXXXX")"
trap 'rm -rf -- "${TEST_ROOT}"' EXIT

# Do not source env.sh: its release-recovery bootstrap is outside these tests.
# Supply the normal service defaults, with every mutable path in this temp tree.
BASE_DIR="${TEST_ROOT}/base"
CONFIG_FILE="${BASE_DIR}/config.json"
NODES_FILE="${BASE_DIR}/nodes.json"
RUNTIME_DIR="${BASE_DIR}/runtime"
PID_FILE="${RUNTIME_DIR}/xray.pid"
DATA_PLANE_DIR="${TEST_ROOT}/data"
SERVICE_NAME=xray-manager
WATCHDOG_TIMER_NAME="${SERVICE_NAME}-watchdog.timer"
XRAY_BIN="${TEST_ROOT}/xray-mock"
XM_TEST_MODE=0
export MOCK_TRACE="${TEST_ROOT}/trace" MOCK_FAILURE='' CONFIG_FILE
mkdir -p "${BASE_DIR}/logs" "${RUNTIME_DIR}"
printf '{}\n' >"${CONFIG_FILE}"
cat >"${XRAY_BIN}" <<'MOCK'
#!/usr/bin/env bash
set -Eeuo pipefail
printf 'config\n' >>"${MOCK_TRACE}"
if [ "$#" -ne 4 ] || [ "$1" != run ] || [ "$2" != -test ] ||
   [ "$3" != -c ] || [ "$4" != "${CONFIG_FILE}" ]; then
  printf 'unexpected xray command: %s\n' "$*" >&2
  exit 99
fi
[ "${MOCK_FAILURE}" != config ] || exit 41
MOCK
chmod 0700 "${XRAY_BIN}"
# shellcheck source=/dev/null
. "${ROOT}/lib/service.sh"
# shellcheck source=/dev/null
. "${ROOT}/lib/argo.sh"

checks=0
scenarios=0
CASE_LABEL=bootstrap
fail() { printf 'FAIL: %s: %s\n' "${CASE_LABEL}" "$*" >&2; exit 1; }
trap 'fail "unexpected error at line ${LINENO} (status $?)"' ERR
record() { printf '%s\n' "$*" >>"${MOCK_TRACE}"; }
reject() { record "UNEXPECTED $*"; printf 'unexpected mock call: %s\n' "$*" >&2; return 99; }
fail_at() { [ "${MOCK_FAILURE}" != "$1" ]; }
print_err() { printf '%s\n' "$*" >>"${TEST_ROOT}/messages"; }
print_warn() { print_err "$@"; }
print_info() { :; }
print_ok() { record success; }
fatal() { reject "fatal $*"; }
rotate_log_file() { record rotate; }
warn_if_bindv6only() { record bindv6; }
stage_xray_data_plane_config() { :; }
otter_stop_all() { :; }
otter_sync_all() { :; }
go_mem_limit_value() { record memory; printf 64MiB; }
systemd_available() { [ "${BACKEND}" = systemd ]; }
openrc_available() { [ "${BACKEND}" = openrc ]; }
service_definition_absent() { return 1; } # Existing-service lifecycle; fresh install has a separate fixture.
service_state() { record state; printf mock-running; }
running_singbox_pid() { record running; printf 4242; }
start_aux_services() { record sidecars.start; fail_at sidecar; }
stop_aux_services() {
  record sidecars.stop
  case "${MOCK_FAILURE}" in auxstop|allstop) return 42 ;; esac
  return 0
}
kill_pid_file() {
  if [ "$#" -ne 2 ] || [ "$1" != "${PID_FILE}" ] || [ "$2" != "${XRAY_BIN}" ]; then
    reject "kill_pid_file $*"
    return 99
  fi
  record pid.kill
  case "${MOCK_FAILURE}" in kill|allstop) return 43 ;; esac
  return 0
}
verify_data_plane_ready() {
  record ready
  local count=0
  [ ! -f "${TEST_ROOT}/ready-count" ] || read -r count <"${TEST_ROOT}/ready-count"
  count=$((count + 1))
  printf '%s\n' "${count}" >"${TEST_ROOT}/ready-count"
  case "${MOCK_FAILURE}:${count}" in readiness:*|late-readiness:2) return 44 ;; esac
  return 0
}
systemctl() {
  case "$*" in
    daemon-reload) record sd.reload; fail_at daemon ;;
    "restart ${SERVICE_NAME}")
      record sd.restart
      case "${MOCK_FAILURE}" in restart|restart-start) return 45 ;; esac ;;
    "start ${SERVICE_NAME}") record sd.start; fail_at restart-start ;;
    "enable --now ${WATCHDOG_TIMER_NAME}") record sd.timer; fail_at timer ;;
    "stop ${SERVICE_NAME}")
      record sd.stop
      case "${MOCK_FAILURE}" in stop|allstop) return 46 ;; esac ;;
    *) reject "systemctl $*"; return 99 ;;
  esac
}
rc-service() {
  case "$*" in
    "${SERVICE_NAME} restart")
      record rc.restart
      case "${MOCK_FAILURE}" in restart|restart-start) return 47 ;; esac ;;
    "${SERVICE_NAME} start") record rc.start; fail_at restart-start ;;
    "${SERVICE_NAME} stop")
      record rc.stop
      case "${MOCK_FAILURE}" in stop|allstop) return 48 ;; esac ;;
    *) reject "rc-service $*"; return 99 ;;
  esac
}
# An accidental fallback must never launch a process or reach the network.
nohup() { reject "nohup $*"; }
kill() { reject "kill $*"; }
curl() { reject "curl $*"; }
wget() { reject "wget $*"; }
node_meta_bulk() {
  record metadata
  [ "${MOCK_FAILURE}" != empty ] || return 0
  printf '%s\n' \
    $'argo-first\tvless-ws-argo\t10001\ttemporary' \
    $'plain\tvless-reality\t10002\toff' \
    $'\tvless-ws-argo\t10003\ttemporary' \
    '' \
    $'argo-middle\tvless-xhttp-argo\t10004\tfixed' \
    $'udp\thy2\t10005\toff' \
    $'argo-last\tvless-grpc-argo\t10006\ttemporary'
  fail_at metadata
}
start_argo_node() {
  [ "$#" -eq 1 ] || { reject "start_argo_node $*"; return 99; }
  record "argo $1"
  case "${MOCK_FAILURE}" in "$1"|argo-all) return 49 ;; esac
  return 0
}

assert_status() {
  local expected="$1"
  if [ "${expected}" = fail ]; then
    [ "${CALL_RC}" -ne 0 ] || fail 'failure was masked as success'
  else
    [ "${CALL_RC}" -eq 0 ] || fail "expected success, got ${CALL_RC}"
  fi
  checks=$((checks + 1))
}
assert_trace() {
  local expected="${1//|/$'\n'}" actual
  actual="$(<"${MOCK_TRACE}")"
  if [ "${actual}" != "${expected}" ]; then
    printf 'expected trace:\n%s\nactual trace:\n%s\n' "${expected}" "${actual}" >&2
    fail 'unexpected call order or missing/extra work'
  fi
  checks=$((checks + 1))
}
run_case() {
  local context="$1" subject="$2" expected_status="$5" expected_trace="$6"
  BACKEND="$3"
  MOCK_FAILURE="$4"
  CASE_LABEL="${context}/${subject}/${BACKEND}/${MOCK_FAILURE:-success}"
  : >"${MOCK_TRACE}"
  : >"${TEST_ROOT}/messages"
  rm -f "${TEST_ROOT}/ready-count"
  CALL_RC=0
  [[ $- == *e* ]] || fail 'errexit must be enabled before invoking subject'
  # Invoke the actual functions, not a subprocess that could hide a shell exit.
  case "${context}" in
    if) if "${subject}"; then CALL_RC=0; else CALL_RC=$?; fi ;;
    or) "${subject}" || CALL_RC=$? ;;
    *) fail 'unknown calling context' ;;
  esac
  assert_status "${expected_status}"
  assert_trace "${expected_trace}"
  scenarios=$((scenarios + 1))
}

for context in if or; do
  for subject in start_service reload_service; do
    for backend in systemd openrc; do
      prefix=''
      stop_trace='sidecars.stop|sd.stop'
      if [ "${backend}" = openrc ]; then stop_trace='sidecars.stop|rc.stop|pid.kill'; fi
      if [ "${subject}" = reload_service ]; then prefix="config|running|${stop_trace}|"; fi
      config_trace='rotate|config'
      if [ "${subject}" = reload_service ]; then config_trace=config; fi
      run_case "${context}" "${subject}" "${backend}" config fail "${config_trace}"
      begin="${prefix}rotate|config|bindv6|memory"
      if [ "${backend}" = systemd ]; then
        run_case "${context}" "${subject}" systemd daemon fail "${begin}|sd.reload"
        run_case "${context}" "${subject}" systemd restart-start fail "${begin}|sd.reload|sd.restart|sd.start"
        run_case "${context}" "${subject}" systemd timer fail "${begin}|sd.reload|sd.restart|sd.timer"
        launched="${begin}|sd.reload|sd.restart|sd.timer"
        fallback="${begin}|sd.reload|sd.restart|sd.start|sd.timer"
      else
        run_case "${context}" "${subject}" openrc restart-start fail "${begin}|${stop_trace}|rc.restart|rc.start"
        launched="${begin}|${stop_trace}|rc.restart"
        fallback="${begin}|${stop_trace}|rc.restart|rc.start"
      fi
      ready_tail='|sidecars.start|ready|state|success'
      if [ "${subject}" = reload_service ]; then ready_tail+='|ready'; fi
      run_case "${context}" "${subject}" "${backend}" restart ok "${fallback}${ready_tail}"
      run_case "${context}" "${subject}" "${backend}" sidecar fail "${launched}|sidecars.start"
      run_case "${context}" "${subject}" "${backend}" readiness fail "${launched}|sidecars.start|ready"
      run_case "${context}" "${subject}" "${backend}" '' ok "${launched}${ready_tail}"
      # Reload must stop before starting; OpenRC start also propagates stop errors.
      if [ "${subject}" = reload_service ] || [ "${backend}" = openrc ]; then
        failed_stop="${stop_trace}"
        if [ "${subject}" = reload_service ]; then failed_stop="config|running|${failed_stop}"
        else failed_stop="${begin}|${failed_stop}"; fi
        for failure in stop auxstop; do
          run_case "${context}" "${subject}" "${backend}" "${failure}" fail "${failed_stop}"
        done
        if [ "${backend}" = openrc ]; then
          run_case "${context}" "${subject}" openrc kill fail "${failed_stop}"
        fi
      fi
      if [ "${subject}" = reload_service ]; then
        run_case "${context}" reload_service "${backend}" late-readiness fail "${launched}${ready_tail}"
      fi
    done
  done
  for backend in systemd openrc plain; do
    stop_trace='sidecars.stop|pid.kill'
    failures=(auxstop kill allstop)
    case "${backend}" in
      systemd) stop_trace='sidecars.stop|sd.stop'; failures=(auxstop stop allstop) ;;
      openrc) stop_trace='sidecars.stop|rc.stop|pid.kill'; failures=(auxstop stop kill allstop) ;;
    esac
    for failure in "${failures[@]}"; do
      run_case "${context}" stop_service "${backend}" "${failure}" fail "${stop_trace}"
    done
    run_case "${context}" stop_service "${backend}" '' ok "${stop_trace}"
  done
  argo_trace='metadata|argo argo-first|argo argo-middle|argo argo-last'
  for failure in argo-first argo-middle argo-last argo-all; do
    run_case "${context}" restart_all_argo_nodes plain "${failure}" fail "${argo_trace}"
  done
  run_case "${context}" restart_all_argo_nodes plain metadata fail metadata
  run_case "${context}" restart_all_argo_nodes plain empty ok metadata
  run_case "${context}" restart_all_argo_nodes plain '' ok "${argo_trace}"
done
printf 'PASS: lifecycle regression (%s scenarios, %s assertions; contexts: if and ||)\n' "${scenarios}" "${checks}"

# Keep actual storage locking/transactions and install_core/_locked. Only the
# install dependencies and service/download actions below are mocked.
(
  # The outer test owns temporary-directory cleanup; this scope owns its lock.
  trap - EXIT
  # shellcheck source=/dev/null
  . "${ROOT}/lib/storage.sh"
  # shellcheck source=/dev/null
  . "${ROOT}/lib/install.sh"
  trap 'release_lock' EXIT
  command_exists() { command -v "$1" >/dev/null 2>&1; }
  for tool in flock jq; do command_exists "${tool}" || fail "missing required tool: ${tool}"; done
  lock_scenarios=0
  initial_checks="${checks}"

  assert_lock_busy() {
    local contender_status=0
    # -E distinguishes contention from an unrelated flock error. Opening the
    # path afresh tests the kernel lock, not just LOCK_HELD/owner bookkeeping.
    command flock -n -E 73 "${LOCK_FILE}" true || contender_status=$?
    [ "${contender_status}" -eq 73 ] || fail "lock contender returned ${contender_status}, expected 73"
    checks=$((checks + 1))
  }
  assert_lock_held() {
    lock_owned_by_self || fail 'current shell lost lock ownership'
    if [ "${LOCK_BACKEND}" != flock ] || [ -z "${LOCK_FD}" ]; then
      fail 'expected a real flock descriptor'
    fi
    assert_lock_busy
  }
  assert_lock_free() {
    if lock_owned_by_self; then fail 'installer retained its autonomous lock'; fi
    [ -z "${LOCK_FD}" ] || fail 'lock descriptor leaked'
    command flock -n -E 73 "${LOCK_FILE}" true || fail 'released lock is still held in the kernel'
    checks=$((checks + 1))
  }
  install_step() {
    record "$1"
    assert_lock_held
    [ "${INSTALL_FAILURE}" != "$1" ]
  }
  # Preserve the real initializer, including its storage/recovery behavior.
  eval "$(declare -f init_storage | sed '1s/init_storage/lifecycle_real_init_storage/')"
  init_storage() { install_step storage || return 51; lifecycle_real_init_storage; }
  ensure_dependencies() { install_step dependencies; }
  sync_project_assets_from_source() { install_step sync; }
  install_xray_core() {
    install_step xray || return 52
    mkdir -p "$(dirname "${XRAY_BIN}")" || return 1
    cp "${TEST_ROOT}/xray-mock" "${XRAY_BIN}" || return 1
  }
  ensure_aux_cores_for_nodes() { install_step aux; }
  argo_required() { [ "${INSTALL_ARGO}" = 1 ]; }
  install_cloudflared_bin() { install_step cloudflared; }
  cleanup_unused_cloudflared() { install_step cleanup; }
  ensure_low_memory_guard() { install_step low-memory; }
  render_config() { install_step render; }
  apply_network_tune() { install_step tune; }
  create_systemd_units() {
    install_step systemd-units || return 53
    printf 'mock unit\n' >"${SYSTEMD_SERVICE_FILE}"
  }
  create_openrc_units() {
    install_step openrc-units || return 54
    printf 'mock init\n' >"${OPENRC_SERVICE_FILE}"
  }
  create_cron_watchdog() { install_step cron; }
  start_service() { install_step service.start; }
  restart_all_argo_nodes() { install_step argo.restart; }
  sanitize_permissions() { install_step permissions; }

  configure_install_case() {
    local case_dir="${TEST_ROOT}/install-${lock_scenarios}"
    BASE_DIR="${case_dir}/base"
    LIB_DIR="${case_dir}/lib"
    LOG_DIR="${BASE_DIR}/logs"
    CERT_DIR="${BASE_DIR}/certs"
    RUNTIME_DIR="${BASE_DIR}/runtime"
    DATA_PLANE_DIR="${case_dir}/data"
    CONFIG_FILE="${BASE_DIR}/config.json"
    NODES_FILE="${BASE_DIR}/nodes.json"
    SECRETS_FILE="${BASE_DIR}/secrets.json"
    SETTING_FILE="${BASE_DIR}/settings.json"
    TUIC_CONFIG_FILE="${BASE_DIR}/tuic.json"
    HYSTERIA_CONFIG_FILE="${BASE_DIR}/hysteria.yaml"
    XRAY_BIN="${case_dir}/bin/xray"
    SYSTEMD_SERVICE_FILE="${BASE_DIR}/mock.service"
    OPENRC_SERVICE_FILE="${BASE_DIR}/mock.init"
    LOCK_FILE="${BASE_DIR}/.lock"
    LOCK_DIR_FALLBACK="${LOCK_FILE}.d"
    STATE_TRANSACTION_DIR="${BASE_DIR}/.state-transaction"
    LOCK_TIMEOUT=0
    LOCK_HELD=false
    LOCK_FD=''
    LOCK_BACKEND=''
    LOCK_OWNER_PID=''
    mkdir -p "${BASE_DIR}"
    : >"${MOCK_TRACE}"
    INSTALL_STEPS=(dependencies storage sync xray aux)
    if [ "${INSTALL_ARGO}" = 1 ]; then INSTALL_STEPS+=(cloudflared)
    else INSTALL_STEPS+=(cleanup); fi
    INSTALL_STEPS+=(low-memory render tune)
    case "${BACKEND}" in
      systemd) INSTALL_STEPS+=(systemd-units) ;;
      openrc) INSTALL_STEPS+=(openrc-units cron) ;;
      plain) INSTALL_STEPS+=(cron) ;;
    esac
    INSTALL_STEPS+=(service.start argo.restart permissions)
  }
  invoke_install_subject() {
    local context="$1"
    shift
    CALL_RC=0
    [[ $- == *e* ]] || fail 'install test requires errexit enabled'
    case "${context}" in
      if) if "$@"; then CALL_RC=0; else CALL_RC=$?; fi ;;
      or) "$@" || CALL_RC=$? ;;
      *) fail 'unknown install calling context' ;;
    esac
  }
  run_install_case() {
    local context="$1" ownership="$2" expected='' step caller_fd=''
    BACKEND="$3"
    INSTALL_ARGO="$4"
    INSTALL_FAILURE="$5"
    CASE_LABEL="${context}/install_core/${ownership}/${BACKEND}/argo=${INSTALL_ARGO}/${INSTALL_FAILURE:-success}"
    configure_install_case
    assert_lock_free
    if [ "${ownership}" = nested ]; then
      acquire_lock || fail 'caller could not acquire real lock'
      assert_lock_held
      caller_fd="${LOCK_FD}"
    fi
    invoke_install_subject "${context}" install_core
    if [ -n "${INSTALL_FAILURE}" ] && [ "${INSTALL_FAILURE}" != tune ]; then assert_status fail; else assert_status ok; fi
    for step in "${INSTALL_STEPS[@]}"; do
      expected+="${expected:+|}${step}"
      [ "${step}" != "${INSTALL_FAILURE}" ] || [ "${step}" = tune ] || break
    done
    assert_trace "${expected}"
    if [ "${ownership}" = nested ]; then
      assert_lock_held
      [ "${LOCK_FD}" = "${caller_fd}" ] || fail 'nested installer replaced caller lock descriptor'
      checks=$((checks + 1))
      release_lock || fail 'caller could not release its retained lock'
    fi
    assert_lock_free
    lock_scenarios=$((lock_scenarios + 1))
  }
  run_cold_readiness_case() {
    local context="$1" caller_fd expected
    BACKEND="$2"
    INSTALL_ARGO=0
    INSTALL_FAILURE=''
    CASE_LABEL="${context}/ensure_singbox_ready/cold/${BACKEND}/transaction"
    configure_install_case
    [ ! -e "${XRAY_BIN}" ] || fail 'cold path already has an xray binary'
    acquire_lock || fail 'cold-path caller could not acquire lock'
    caller_fd="${LOCK_FD}"
    invoke_install_subject "${context}" ensure_singbox_ready
    assert_status ok
    [ -x "${XRAY_BIN}" ] || fail 'cold install did not create mock xray'
    assert_lock_held
    [ "${LOCK_FD}" = "${caller_fd}" ] || fail 'cold install changed the outer lock descriptor'
    expected="storage|$(IFS='|'; printf '%s' "${INSTALL_STEPS[*]}")|aux"
    assert_trace "${expected}"
    # The next actual transaction must still accept this same caller lock.
    invoke_install_subject "${context}" state_transaction_begin cold-first-install
    assert_status ok
    assert_lock_held
    [ "${LOCK_FD}" = "${caller_fd}" ] || fail 'transaction changed outer lock descriptor'
    [ "$(<"${STATE_TRANSACTION_DIR}/phase")" = prepared ] || fail 'transaction was not prepared'
    jq -e --arg action cold-first-install --arg root "${BASE_DIR}/backups/" \
      '.action == $action and (.snapshot | startswith($root))' \
      "${STATE_TRANSACTION_DIR}/journal.json" >/dev/null || fail 'invalid actual transaction journal'
    [ -f "${STATE_TRANSACTION_SNAPSHOT}/format" ] || fail 'actual transaction snapshot is missing'
    checks=$((checks + 5))
    state_transaction_commit || fail 'could not commit disposable test transaction'
    release_lock || fail 'cold-path caller could not release lock'
    assert_lock_free
    lock_scenarios=$((lock_scenarios + 1))
  }

  for context in if or; do
    for ownership in nested autonomous; do
      # Every install_core_locked step fails once, proving early return under
      # the same ignored-errexit contexts as the lifecycle cases above.
      for failure in '' dependencies storage sync xray aux cleanup low-memory \
        render tune systemd-units service.start argo.restart permissions; do
        run_install_case "${context}" "${ownership}" systemd 0 "${failure}"
      done
      run_install_case "${context}" "${ownership}" systemd 1 ''
      run_install_case "${context}" "${ownership}" systemd 1 cloudflared
      for failure in '' openrc-units cron; do
        run_install_case "${context}" "${ownership}" openrc 0 "${failure}"
      done
      for failure in '' cron; do
        run_install_case "${context}" "${ownership}" plain 0 "${failure}"
      done
    done
    for backend in systemd openrc plain; do run_cold_readiness_case "${context}" "${backend}"; done
  done
  printf 'PASS: install lock regression (%s scenarios, %s assertions; real flock; contexts: if and ||)\n' \
    "${lock_scenarios}" "$((checks - initial_checks))"
)

