#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
export XM_TEST_MODE=1 SOURCE_ROOT="$ROOT"
BASE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/xm-otter.XXXXXX")"
export BASE_DIR
trap 'rm -rf -- "$BASE_DIR" "${BASE_DIR}.otter-retired"' EXIT
export LIB_DIR="${BASE_DIR}/lib" XRAY_BIN=/bin/true DATA_PLANE_DIR="${BASE_DIR}/data-plane"
export LEGACY_OTTER_UNIT_DIR="${BASE_DIR}/systemd"
export LEGACY_OTTER_PROC_ROOT="${BASE_DIR}/proc"
SYSTEMCTL_LOG="${BASE_DIR}/systemctl.log"
mkdir -p "$LEGACY_OTTER_UNIT_DIR" "$LEGACY_OTTER_PROC_ROOT"
# shellcheck source=/dev/null
source "${ROOT}/xm.sh"
init_storage
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); printf 'ok   %s\n' "$*"; }
fail() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$*"; }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected [$3], actual [$2])"; fi; }
check_file() { if [ -f "$2" ]; then pass "$1"; else fail "$1"; fi; }
legacy_otter_systemd_available() { return 0; }
legacy_otter_systemctl() {
  local action="${1:-}" property="" arg unit_name tag
  printf '%s\n' "$*" >>"$SYSTEMCTL_LOG"
  case "$action" in
    show)
      for arg in "$@"; do case "$arg" in --property=*) property="${arg#--property=}" ;; esac; done
      unit_name="${4:-}"; tag="${unit_name#otter-}"; tag="${tag%.service}"
      case "$property" in
        LoadState) printf '%s\n' "${OTTER_MOCK_LOAD_STATE:-loaded}" ;;
        FragmentPath)
          if [ -n "${OTTER_MOCK_FRAGMENT_PATH:-}" ]; then printf '%s\n' "$OTTER_MOCK_FRAGMENT_PATH"; else printf '%s\n' "$(legacy_otter_unit_path "$tag")"; fi
          ;;
        DropInPaths) printf '%s\n' "${OTTER_MOCK_DROPIN_PATHS:-}" ;;
        ActiveState) printf '%s\n' "${OTTER_MOCK_ACTIVE_STATE:-active}" ;;
        *) return 1 ;;
      esac
      ;;
    stop)
      [ "${OTTER_FAIL_STOP:-}" != "${2:-}" ] || return 1
      OTTER_MOCK_ACTIVE_STATE="${OTTER_ACTIVE_AFTER_STOP:-inactive}"
      [ -z "${OTTER_FRAGMENT_AFTER_STOP:-}" ] || OTTER_MOCK_FRAGMENT_PATH="$OTTER_FRAGMENT_AFTER_STOP"
      [ -z "${OTTER_DROPINS_AFTER_STOP:-}" ] || OTTER_MOCK_DROPIN_PATHS="$OTTER_DROPINS_AFTER_STOP"
      ;;
    disable)
      [ "${OTTER_FAIL_DISABLE:-}" != "${2:-}" ] || return 1
      [ -z "${OTTER_ACTIVE_AFTER_DISABLE:-}" ] || OTTER_MOCK_ACTIVE_STATE="$OTTER_ACTIVE_AFTER_DISABLE"
      [ -z "${OTTER_FRAGMENT_AFTER_DISABLE:-}" ] || OTTER_MOCK_FRAGMENT_PATH="$OTTER_FRAGMENT_AFTER_DISABLE"
      [ -z "${OTTER_DROPINS_AFTER_DISABLE:-}" ] || OTTER_MOCK_DROPIN_PATHS="$OTTER_DROPINS_AFTER_DISABLE"
      if [ -n "${OTTER_MUTATE_UNIT_AFTER_DISABLE:-}" ]; then
        cat >>"$OTTER_MUTATE_UNIT_AFTER_DISABLE" <<'OTTER_BAD_UNIT'
ExecStartPost=/bin/evil
OTTER_BAD_UNIT
      fi
      ;;
    daemon-reload) ;;
    *) return 1 ;;
  esac
}

write_old_unit() {
  local unit="$1" tag="$2" preload="${3:-0}" otter_root node_dir
  otter_root="${BASE_DIR}/otter"; node_dir="${otter_root}/${tag}"
  cat >"$unit" <<EOF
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
    printf 'Environment=LD_PRELOAD=%s/bin/librescompat.so\n' "$otter_root" >>"$unit"
  elif [ "$preload" != 0 ]; then
    return 1
  fi
  cat >>"$unit" <<EOF
ExecStart=${otter_root}/bin/otter-server run --config ${node_dir}/server.toml
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
}

write_fake_stat() {
  local pid="$1" start="$2" stat_line i
  stat_line="$pid (otter ) worker) S"
  for ((i=0; i<18; i++)); do stat_line+=" 0"; done
  printf '%s %s\n' "$stat_line" "$start" >"${LEGACY_OTTER_PROC_ROOT}/${pid}/stat"
}
write_fake_process() {
  local pid="$1" exe="$2" argv0="$3" config="$4" start="$5"
  mkdir -p "${LEGACY_OTTER_PROC_ROOT}/${pid}"
  ln -s -- "$exe" "${LEGACY_OTTER_PROC_ROOT}/${pid}/exe"
  printf '%s\0run\0--config\0%s\0' "$argv0" "$config" >"${LEGACY_OTTER_PROC_ROOT}/${pid}/cmdline"
  write_fake_stat "$pid" "$start"
}

setup_otter_case() {
  local tag="$1" preload="${2:-0}" unit
  rm -rf -- "${BASE_DIR}/otter" "${BASE_DIR}.otter-retired" "$LEGACY_OTTER_UNIT_DIR" "${BASE_DIR}/.state-transaction" "${LEGACY_OTTER_PROC_ROOT}"
  mkdir -p "${BASE_DIR}/otter/bin" "${BASE_DIR}/otter/${tag}" "$LEGACY_OTTER_UNIT_DIR" "$LEGACY_OTTER_PROC_ROOT"
  printf 'stub old binary\n' >"${BASE_DIR}/otter/bin/otter-server"
  printf 'listen = 127.0.0.1:443\n' >"${BASE_DIR}/otter/${tag}/server.toml"
  printf '999999999\n' >"${BASE_DIR}/otter/${tag}/pid"
  jq -n --arg tag "$tag" '{($tag):{protocol:"otter",name:"legacy",port:443}}' >"$NODES_FILE"
  jq -n --arg tag "$tag" '{($tag):{private_key:"archive-secret"}}' >"$SECRETS_FILE"
  unit="$(legacy_otter_unit_path "$tag")"
  write_old_unit "$unit" "$tag" "$preload"
  : >"$SYSTEMCTL_LOG"
  OTTER_MOCK_LOAD_STATE=loaded
  OTTER_MOCK_FRAGMENT_PATH=
  OTTER_MOCK_DROPIN_PATHS=
  OTTER_MOCK_ACTIVE_STATE=active
  OTTER_ACTIVE_AFTER_STOP=
  OTTER_FRAGMENT_AFTER_STOP=
  OTTER_DROPINS_AFTER_STOP=
  OTTER_ACTIVE_AFTER_DISABLE=
  OTTER_FRAGMENT_AFTER_DISABLE=
  OTTER_DROPINS_AFTER_DISABLE=
  OTTER_MUTATE_UNIT_AFTER_DISABLE=
  OTTER_FAIL_STOP=
  OTTER_FAIL_DISABLE=
}

check_log_action() {
  local label="$1" action="$2" expected="$3" actual=no
  if grep -Eq "^${action}( |$)" "$SYSTEMCTL_LOG"; then actual=yes; fi
  check_eq "$label" "$actual" "$expected"
}

assert_otter_retained() {
  local tag="$1" unit
  unit="$(legacy_otter_unit_path "$tag")"
  if jq -e --arg tag "$tag" 'has($tag)' "$NODES_FILE" >/dev/null && jq -e --arg tag "$tag" 'has($tag)' "$SECRETS_FILE" >/dev/null; then
    pass "node and secret records retained: $tag"
  else
    fail "node and secret records retained: $tag"
  fi
  if [ -f "$unit" ] && [ -f "${BASE_DIR}/otter/${tag}/server.toml" ] && [ -f "${BASE_DIR}/otter/bin/otter-server" ]; then
    pass "unit and source data retained: $tag"
  else
    fail "unit and source data retained: $tag"
  fi
  if [ ! -d "${BASE_DIR}/.state-transaction" ]; then pass "state transaction rolled back: $tag"; else fail "state transaction rolled back: $tag"; fi
}

reject_otter_case() {
  local label="$1" tag="$2" stop_expected="$3" disable_expected="$4"
  if retire_legacy_otter_nodes; then fail "$label rejected"; else pass "$label rejected"; fi
  assert_otter_retained "$tag"
  check_log_action "$label stop action" stop "$stop_expected"
  check_log_action "$label disable action" disable "$disable_expected"
  check_log_action "$label reload action" daemon-reload no
}

mkdir -p "${BASE_DIR}/otter/bin" "${BASE_DIR}/otter/alpha"
printf 'stub old binary\n' >"${BASE_DIR}/otter/bin/otter-server"
printf 'listen = 127.0.0.1:443\n' >"${BASE_DIR}/otter/alpha/server.toml"
printf '999999999\n' >"${BASE_DIR}/otter/alpha/pid"
jq -n '{alpha:{protocol:"otter",name:"legacy-alpha",port:443}}' >"${NODES_FILE}"
jq -n '{alpha:{private_key:"archive-secret"}}' >"${SECRETS_FILE}"
unit="${LEGACY_OTTER_UNIT_DIR}/otter-alpha.service"
write_old_unit "$unit" alpha
if retire_legacy_otter_nodes; then pass "old Otter service and node retired"; else fail "old Otter service and node retired"; fi
if jq -e 'has("alpha")|not' "$NODES_FILE" >/dev/null && jq -e 'has("alpha")|not' "$SECRETS_FILE" >/dev/null; then pass "Otter node and secret records removed"; else fail "Otter node and secret records removed"; fi
check_file "node state archived" "${BASE_DIR}.otter-retired/state/alpha.json"
check_file "node data archived" "${BASE_DIR}.otter-retired/nodes/alpha/server.toml"
check_file "old binary archived" "${BASE_DIR}.otter-retired/tree/bin/otter-server"
if [ ! -e "$unit" ] && grep -Fqx 'daemon-reload' "$SYSTEMCTL_LOG"; then pass "systemd unit removed and reloaded"; else fail "systemd unit removed and reloaded"; fi
check_eq "private archive directory mode" "$(stat -c %a "${BASE_DIR}.otter-retired")" "700"
check_eq "private node state archive mode" "$(stat -c %a "${BASE_DIR}.otter-retired/state/alpha.json")" "600"
call_count="$(wc -l <"$SYSTEMCTL_LOG" | tr -d ' ')"
if retire_legacy_otter_nodes; then pass "repeated migration succeeds"; else fail "repeated migration succeeds"; fi
check_eq "repeated migration has no service side effects" "$(wc -l <"$SYSTEMCTL_LOG" | tr -d ' ')" "$call_count"
if render_config; then pass "render succeeds after migration"; else fail "render succeeds after migration"; fi

setup_otter_case nopid
rm -f "${BASE_DIR}/otter/nopid/pid"
write_fake_process 32001 "${BASE_DIR}/otter/bin/otter-server" "${BASE_DIR}/otter/bin/otter-server" "${BASE_DIR}/otter/nopid/server.toml" 1001
write_fake_process 32002 /bin/bash /bin/bash "${BASE_DIR}/otter/nopid/server.toml" 1002
SIGNAL_LOG="${BASE_DIR}/signals.log"
: >"$SIGNAL_LOG"
legacy_otter_pid_alive() { [ -d "${LEGACY_OTTER_PROC_ROOT}/$1" ]; }
legacy_otter_signal_pid() {
  printf '%s %s\n' "$1" "$2" >>"$SIGNAL_LOG"
  [ "$2" != TERM ] || rm -rf -- "${LEGACY_OTTER_PROC_ROOT:?}/$1"
}
if retire_legacy_otter_nodes; then pass "exact live process without pidfile is retired"; else fail "exact live process without pidfile is retired"; fi
if grep -Fqx '32001 TERM' "$SIGNAL_LOG" && ! grep -Fq '32002 ' "$SIGNAL_LOG"; then pass "unrelated process is never signaled"; else fail "unrelated process is never signaled"; fi
if [ -d "${LEGACY_OTTER_PROC_ROOT}/32002" ]; then pass "unrelated process remains present"; else fail "unrelated process remains present"; fi

setup_otter_case ambiguous
rm -f "${BASE_DIR}/otter/ambiguous/pid"
write_fake_process 32101 "${BASE_DIR}/otter/bin/otter-server" "${BASE_DIR}/otter/bin/otter-server" "${BASE_DIR}/otter/ambiguous/server.toml" 1101
write_fake_process 32102 "${BASE_DIR}/otter/bin/otter-server" "${BASE_DIR}/otter/bin/otter-server" "${BASE_DIR}/otter/ambiguous/server.toml" 1102
: >"$SIGNAL_LOG"
if retire_legacy_otter_nodes; then fail "duplicate process matches fail closed"; else pass "duplicate process matches fail closed"; fi
if [ -s "$SIGNAL_LOG" ] || [ ! -f "${BASE_DIR}/otter/ambiguous/server.toml" ] || ! jq -e 'has("ambiguous")' "$NODES_FILE" >/dev/null; then fail "ambiguous process keeps records and sends no signal"; else pass "ambiguous process keeps records and sends no signal"; fi

setup_otter_case pidreuse
rm -f "${BASE_DIR}/otter/pidreuse/pid"
write_fake_process 32201 "${BASE_DIR}/otter/bin/otter-server" "${BASE_DIR}/otter/bin/otter-server" "${BASE_DIR}/otter/pidreuse/server.toml" 1201
: >"$SIGNAL_LOG"
stop_service() { return 0; }
export LEGACY_OTTER_STOP_TIMEOUT=0
legacy_otter_signal_pid() {
  printf '%s %s\n' "$1" "$2" >>"$SIGNAL_LOG"
  [ "$2" != TERM ] || write_fake_stat "$1" 9999
}
if retire_legacy_otter_nodes; then fail "PID start-time change aborts retirement"; else pass "PID start-time change aborts retirement"; fi
if grep -Fqx '32201 TERM' "$SIGNAL_LOG" && ! grep -Fq '32201 KILL' "$SIGNAL_LOG"; then pass "start time is rechecked before KILL"; else fail "start time is rechecked before KILL"; fi
if [ -f "${BASE_DIR}/otter/pidreuse/server.toml" ] && jq -e 'has("pidreuse")' "$NODES_FILE" >/dev/null; then pass "identity race preserves source and records"; else fail "identity race preserves source and records"; fi
rm -rf -- "${LEGACY_OTTER_PROC_ROOT:?}"/*

setup_otter_case beta
printf '2468\n' >"${BASE_DIR}/otter/beta/pid"

mkdir -p "${BASE_DIR}/otter/beta"
printf '2468\n' >"${BASE_DIR}/otter/beta/pid"
jq -n '{beta:{protocol:"otter",name:"legacy-beta",port:444}}' >"${NODES_FILE}"
jq -n '{beta:{private_key:"keep-until-stop"}}' >"${SECRETS_FILE}"
legacy_otter_pid_alive() { [ "$1" = 2468 ]; }
legacy_otter_pid_matches() { return 1; }
stop_service() { return 0; }
if retire_legacy_otter_nodes; then fail "mismatched PID identity is rejected"; else pass "mismatched PID identity is rejected"; fi
if jq -e 'has("beta")' "$NODES_FILE" >/dev/null && jq -e 'has("beta")' "$SECRETS_FILE" >/dev/null && [ -f "${BASE_DIR}/otter/beta/pid" ]; then pass "failed stop preserves records and source data"; else fail "failed stop preserves records and source data"; fi
if [ ! -d "${BASE_DIR}/.state-transaction" ]; then pass "failed migration rolls back its state transaction"; else fail "failed migration rolls back its state transaction"; fi

setup_otter_case musl 1
printf 'compat library\n' >"${BASE_DIR}/otter/bin/librescompat.so"
unit="$(legacy_otter_unit_path musl)"
cp -- "$unit" "$BASE_DIR/expected-musl-unit"
if retire_legacy_otter_nodes; then pass "historical musl preload unit accepted"; else fail "historical musl preload unit accepted"; fi
if cmp -s "$BASE_DIR/expected-musl-unit" "${BASE_DIR}.otter-retired/units/otter-musl.service"; then pass "musl unit archived exactly"; else fail "musl unit archived exactly"; fi

setup_otter_case execstop
unit="$(legacy_otter_unit_path execstop)"
sed '/^Restart=/i ExecStop=/bin/true' "$unit" >"$unit.tmp" && mv -- "$unit.tmp" "$unit"
reject_otter_case "extra ExecStop directive" execstop no no

setup_otter_case execstartpost
unit="$(legacy_otter_unit_path execstartpost)"
sed '/^Restart=/i ExecStartPost=/bin/true' "$unit" >"$unit.tmp" && mv -- "$unit.tmp" "$unit"
reject_otter_case "extra ExecStartPost directive" execstartpost no no

setup_otter_case duplicate
unit="$(legacy_otter_unit_path duplicate)"
sed '/^ExecStart=/a ExecStart=/bin/evil' "$unit" >"$unit.tmp" && mv -- "$unit.tmp" "$unit"
reject_otter_case "duplicate ExecStart directive" duplicate no no

setup_otter_case environment
unit="$(legacy_otter_unit_path environment)"
sed '/^ExecStart=/i Environment=UNEXPECTED=1' "$unit" >"$unit.tmp" && mv -- "$unit.tmp" "$unit"
reject_otter_case "arbitrary Environment directive" environment no no

setup_otter_case dropin
unit="$(legacy_otter_unit_path dropin)"
mkdir -m 700 "${unit}.d"
printf 'ExecStartPost=/bin/evil\n' >"${unit}.d/override.conf"
reject_otter_case "service drop-in directory" dropin no no

setup_otter_case wrongpreload 1
printf 'compat library\n' >"${BASE_DIR}/otter/bin/librescompat.so"
unit="$(legacy_otter_unit_path wrongpreload)"
sed 's#LD_PRELOAD=.*#LD_PRELOAD=/tmp/foreign.so#' "$unit" >"$unit.tmp" && mv -- "$unit.tmp" "$unit"
reject_otter_case "non-historical preload path" wrongpreload no no

setup_otter_case badload
OTTER_MOCK_LOAD_STATE=not-found
reject_otter_case "forged LoadState" badload no no

setup_otter_case badfragment
OTTER_MOCK_FRAGMENT_PATH="${BASE_DIR}/systemd/untrusted.service"
reject_otter_case "forged FragmentPath" badfragment no no

setup_otter_case baddropins
OTTER_MOCK_DROPIN_PATHS="${BASE_DIR}/systemd/otter-baddropins.service.d/override.conf"
reject_otter_case "systemd reported drop-in" baddropins no no

setup_otter_case badactive
OTTER_MOCK_ACTIVE_STATE=activating
reject_otter_case "unstable initial ActiveState" badactive no no

setup_otter_case activeafterstop
OTTER_ACTIVE_AFTER_STOP=active
reject_otter_case "service still active after stop" activeafterstop yes no

setup_otter_case fragmentafterstop
OTTER_FRAGMENT_AFTER_STOP="${BASE_DIR}/systemd/changed-after-stop.service"
reject_otter_case "FragmentPath changed after stop" fragmentafterstop yes no

setup_otter_case dropinsafterstop
OTTER_DROPINS_AFTER_STOP="${BASE_DIR}/systemd/otter-dropinsafterstop.service.d/override.conf"
reject_otter_case "DropInPaths changed after stop" dropinsafterstop yes no

setup_otter_case activeafterdisable
OTTER_ACTIVE_AFTER_DISABLE=active
reject_otter_case "service active before unit removal" activeafterdisable yes yes

setup_otter_case fragmentafterdisable
OTTER_FRAGMENT_AFTER_DISABLE="${BASE_DIR}/systemd/changed-after-disable.service"
reject_otter_case "FragmentPath changed before removal" fragmentafterdisable yes yes

setup_otter_case unitchangedafterdisable
unit="$(legacy_otter_unit_path unitchangedafterdisable)"
OTTER_MUTATE_UNIT_AFTER_DISABLE="$unit"
reject_otter_case "unit template changed before removal" unitchangedafterdisable yes yes

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
