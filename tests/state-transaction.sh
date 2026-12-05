#!/usr/bin/env bash
# Real Linux/Bash; native /tmp fixtures; service/core/Argo calls are mocked.
# shellcheck disable=SC2034,SC2317
set -Eeuo pipefail
export XM_CONFIRM_REPLACE=1
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SELF="$ROOT/tests/state-transaction.sh"
paths() {
  CASE_ROOT="$1"
  BASE_DIR="$CASE_ROOT/control"; LIB_DIR="$CASE_ROOT/lib"
  NODES_FILE="$BASE_DIR/nodes.json"; SECRETS_FILE="$BASE_DIR/secrets.json"
  CONFIG_FILE="$BASE_DIR/config.json"; SETTING_FILE="$BASE_DIR/settings.json"
  CERT_DIR="$BASE_DIR/certs"; LOG_DIR="$BASE_DIR/logs"; RUNTIME_DIR="$BASE_DIR/runtime"
  TUIC_CONFIG_FILE="$BASE_DIR/tuic.json"; HYSTERIA_CONFIG_FILE="$BASE_DIR/hysteria.yaml"
  DATA_PLANE_DIR="$CASE_ROOT/data-plane"; STATE_TRANSACTION_DIR="$BASE_DIR/.state-transaction"
  LOCK_FILE="$BASE_DIR/.lock"; LOCK_TIMEOUT=0
  XRAY_BIN="$CASE_ROOT/bin/xray"; TUIC_BIN="$CASE_ROOT/bin/tuic"
  HYSTERIA_BIN="$CASE_ROOT/bin/hysteria"; CLOUDFLARED_BIN="$CASE_ROOT/bin/cloudflared"
  INSTALL_BIN="$CASE_ROOT/bin/xm"; MTP_BIN="$CASE_ROOT/bin/mtp"
  WATCHDOG_TARGET="$CASE_ROOT/watchdog.sh"; UPSTREAM_ENV="$LIB_DIR/upstream.env"
  PID_FILE="$RUNTIME_DIR/xray.pid"; TUIC_PID_FILE="$RUNTIME_DIR/tuic.pid"; HYSTERIA_PID_FILE="$RUNTIME_DIR/hysteria.pid"
  XM_TEST_MODE=1
  TRACKED=("$NODES_FILE" "$SECRETS_FILE" "$CONFIG_FILE" "$SETTING_FILE" "$CERT_DIR"
    "$TUIC_CONFIG_FILE" "$HYSTERIA_CONFIG_FILE" "$DATA_PLANE_DIR" "$BASE_DIR/sub")
  local p
  for p in "$BASE_DIR" "$LIB_DIR" "$LOCK_FILE" "$STATE_TRANSACTION_DIR" "${TRACKED[@]}" \
    "$XRAY_BIN" "$TUIC_BIN" "$HYSTERIA_BIN" "$CLOUDFLARED_BIN" "$INSTALL_BIN" "$MTP_BIN"; do
    [[ "$p" == "$CASE_ROOT/"* ]] || { echo "unsafe fixture path: $p" >&2; exit 90; }
  done
}
seed() {
  mkdir -p "$BASE_DIR" "$LIB_DIR" "$CERT_DIR/nested empty" "$DATA_PLANE_DIR/certs" "$BASE_DIR/sub/nested"
  printf '%s\n' '{"old":{"protocol":"vless","port":23456,"name":"old node"}}' >"$NODES_FILE"
  printf '%s\n' '{"old":{"uuid":"old-private-value"}}' >"$SECRETS_FILE"
  printf '%s\n' '{"old_config":true}' >"$CONFIG_FILE"
  printf '%s\n' '{"sub_token":"CaseSensitive","direct_host":"old.example"}' >"$SETTING_FILE"
  printf '%s\n' '{"old_tuic":true}' >"$TUIC_CONFIG_FILE"
  printf 'old_hysteria: true\n' >"$HYSTERIA_CONFIG_FILE"
  printf 'old certificate\n' >"$CERT_DIR/server.crt"
  printf 'old key\000binary\377\n' >"$CERT_DIR/server.key"
  printf 'staged private key\n' >"$DATA_PLANE_DIR/certs/server.key"
  printf '{"old_data_plane":true}\n' >"$DATA_PLANE_DIR/config.json"
  printf 'stable-machine-identity\n' >"$BASE_DIR/sub/machine-id"
  printf '{"total":123456}\n' >"$BASE_DIR/sub/nested/usage.json"
  chmod 750 "$DATA_PLANE_DIR" "$DATA_PLANE_DIR/certs"
  chmod 640 "$DATA_PLANE_DIR/certs/server.key" "$DATA_PLANE_DIR/config.json"
  chmod 600 "$NODES_FILE" "$SECRETS_FILE" "$CONFIG_FILE" "$SETTING_FILE" "$TUIC_CONFIG_FILE" "$HYSTERIA_CONFIG_FILE" "$CERT_DIR/server.key"
  chmod 644 "$CERT_DIR/server.crt"
}
mutate() {
  local p
  for p in "${TRACKED[@]}"; do rm -rf -- "$p"; done
  mkdir -p "$CERT_DIR/new" "$DATA_PLANE_DIR/new" "$BASE_DIR/sub/new"
  for p in "$NODES_FILE" "$SECRETS_FILE" "$CONFIG_FILE" "$SETTING_FILE" "$TUIC_CONFIG_FILE" "$HYSTERIA_CONFIG_FILE"; do
    printf '{"new":true}\n' >"$p"; chmod 644 "$p"
  done
  printf new-cert >"$CERT_DIR/new/created.key"
  printf new-data >"$DATA_PLANE_DIR/new/config"
  printf new-machine >"$BASE_DIR/sub/new/id"
}
# Independent oracle: bytes, absent entries, types, ownership, permissions and
# recursive children (including dotfiles and empty directories), not backup code.
manifest() {
  python3 - "${TRACKED[@]}" <<'PY'
import hashlib, json, os, stat, sys

def item(path):
    if not os.path.lexists(path): return {'type': 'absent'}
    s = os.lstat(path)
    r = dict(mode=stat.S_IMODE(s.st_mode), uid=s.st_uid, gid=s.st_gid)
    if stat.S_ISLNK(s.st_mode): r.update(type='link', target=os.readlink(path))
    elif stat.S_ISDIR(s.st_mode):
        r.update(type='directory', children={n:item(os.path.join(path,n)) for n in sorted(os.listdir(path))})
    elif stat.S_ISREG(s.st_mode):
        with open(path,'rb') as f: r.update(type='file',sha256=hashlib.sha256(f.read()).hexdigest(),size=s.st_size)
    else: r.update(type='other')
    return r
print(json.dumps([item(p) for p in sys.argv[1:]],sort_keys=True,indent=2))
PY
}
worker() {
  paths "$1"
  local scenario="$2" backend="$3" definition p snapshot owner identity
  # shellcheck source=../lib/env.sh
  source "$ROOT/lib/env.sh"
  # shellcheck source=../lib/storage.sh
  source "$ROOT/lib/storage.sh"
  # shellcheck source=../lib/node-auto.sh
  source "$ROOT/lib/node-auto.sh"
  # shellcheck source=../lib/node-cmd.sh
  source "$ROOT/lib/node-cmd.sh"
  print_ok() { printf 'ok %s\n' "$*" >>"$CASE_ROOT/events"; }
  print_warn() { printf 'warn %s\n' "$*" >>"$CASE_ROOT/events"; }
  print_err() { printf 'error %s\n' "$*" >&2; }
  print_info() { :; }
  command_exists() {
    if [ "$1" = flock ] && [ "$backend" = mkdir ]; then return 1; fi
    command -v "$1" >/dev/null 2>&1
  }
  invalidate_port_caches() { :; }
  service_state() { printf '运行中\n'; }
  registered() {
    [ -f "$STATE_TRANSACTION_DIR/journal.json" ] &&
      [ "$(cat "$STATE_TRANSACTION_DIR/phase")" = mutating ] || exit 91
    snapshot="$(jq -er .snapshot "$STATE_TRANSACTION_DIR/journal.json")"
    [ "$(cat "$snapshot/format")" = 2 ] || exit 92
    printf 'registered-before-destroy\n' >>"$CASE_ROOT/events"
  }
  stop_argo_node() { [ -e "$CASE_ROOT/destructive" ] || registered; }
  stop_service() { [ -e "$CASE_ROOT/destructive" ] || registered; }
  start_service() {
    printf 'start-service\n' >>"$CASE_ROOT/events"
    [ ! -e "$CASE_ROOT/fail-service-restore" ]
  }
  restart_all_argo_nodes() { printf 'restart-argo\n' >>"$CASE_ROOT/events"; }
  auto_has_node_env() { return 0; }
  auto_collect_specs() { printf 'vless-reality 23457\n'; }
  ensure_singbox_ready() { :; }
  ensure_aux_cores_for_env() { :; }
  apply_network_tune() { :; }
  definition="$(declare -f state_transaction_rollback)"
  eval "${definition/state_transaction_rollback/real_rollback}"
  state_transaction_rollback() { printf 'rollback\n' >>"$CASE_ROOT/events"; real_rollback; }
  definition="$(declare -f wipe_records)"
  eval "${definition/wipe_records/real_wipe_records}"
  wipe_records() {
    registered
    real_wipe_records
    jq -e 'length == 0' "$NODES_FILE" >/dev/null
    jq -e 'length == 0' "$SECRETS_FILE" >/dev/null
    printf 'destructive-clear\n' >>"$CASE_ROOT/events"
    : >"$CASE_ROOT/destructive"
    mutate
    case "$scenario" in
      rep-failure) return 37 ;;
      rep-exit) exit 29 ;;
      rep-zero-exit) exit 0 ;;
      rep-term) kill -TERM "$BASHPID" ;;
      rep-int) kill -INT "$BASHPID" ;;
      rep-kill) kill -KILL "$BASHPID" ;;
      rep-restore-failure) : >"$CASE_ROOT/fail-service-restore"; return 43 ;;
      *) exit 93 ;;
    esac
    exit 94
  }
  case "$scenario" in
    rep-*) setup_common_traps; auto_install rep; exit 95 ;;
    recover) acquire_lock; release_lock ;;
    snapshot) snapshot="$(backup_state)"; mutate; restore_snapshot "$snapshot" ;;
    absent)
      for p in "${TRACKED[@]}"; do rm -rf -- "$p"; done
      snapshot="$(backup_state)"; mutate; restore_snapshot "$snapshot"
      for p in "${TRACKED[@]}"; do
        if [ -e "$p" ] || [ -L "$p" ]; then echo "absent path survived restore: $p" >&2; exit 96; fi
      done
      ;;
    lock-live)
      mkdir -p "$LOCK_DIR_FALLBACK"
      owner="$BASHPID"; identity="$(process_start_identity "$owner")"
      printf '%s %s\n' "$owner" "$identity" >"$LOCK_DIR_FALLBACK/owner"
      touch -d '3 days ago' "$LOCK_DIR_FALLBACK" "$LOCK_DIR_FALLBACK/owner"
      if acquire_lock; then echo 'old live lock stolen' >&2; exit 97; fi
      [ "$(cat "$LOCK_DIR_FALLBACK/owner")" = "$owner $identity" ]
      ;;
    lock-dead)
      mkdir -p "$LOCK_DIR_FALLBACK"
      sleep 1 & owner=$!
      identity="$(process_start_identity "$owner")"
      kill -TERM "$owner"; wait "$owner" || true
      [ ! -d "/proc/$owner" ]
      printf '%s %s\n' "$owner" "$identity" >"$LOCK_DIR_FALLBACK/owner"
      acquire_lock
      [ "$(cut -d ' ' -f1 "$LOCK_DIR_FALLBACK/owner")" = "$BASHPID" ]
      release_lock
      [ ! -e "$LOCK_DIR_FALLBACK" ]
      ;;
    lock-unknown)
      mkdir -p "$LOCK_DIR_FALLBACK"
      printf 'not-a-pid unknown-owner\n' >"$LOCK_DIR_FALLBACK/owner"
      touch -d '3 days ago' "$LOCK_DIR_FALLBACK" "$LOCK_DIR_FALLBACK/owner"
      if acquire_lock; then echo 'unknown owner lock stolen' >&2; exit 98; fi
      [ "$(cat "$LOCK_DIR_FALLBACK/owner")" = 'not-a-pid unknown-owner' ]
      ;;
    *) exit 99 ;;
  esac
}
if [ "${1:-}" = --worker ]; then worker "$2" "$3" "$4"; exit 0; fi
for cmd in bash jq python3 flock timeout; do
  command -v "$cmd" >/dev/null || { echo "FAIL: missing required tool: $cmd" >&2; exit 1; }
done
[[ "$(uname -s)" = Linux ]] || { echo 'FAIL: use Linux/WSL Bash' >&2; exit 1; }
# Do not inherit a Windows-mounted TMPDIR.
TEST_ROOT="$(mktemp -d /tmp/xm-state-transaction.XXXXXX)"
passed=0; failed=0
cleanup() {
  local exit_code=$?
  if [ "$exit_code" = 0 ] && [ "$failed" = 0 ] && [ "${XM_STATE_TEST_KEEP:-0}" != 1 ]; then rm -rf -- "$TEST_ROOT"
  else printf 'Evidence retained: %s\n' "$TEST_ROOT" >&2; fi
}
trap cleanup EXIT
pass() { passed=$((passed + 1)); printf 'PASS: %s\n' "$*"; }
fail() { failed=$((failed + 1)); printf 'FAIL: %s\n' "$*" >&2; }
run_worker() {
  local action="$1" backend="$2" expected="$3" rc=0
  # Async Bash may inherit SIGINT=ignored; Python launches a fresh synchronous
  # Bash with normal signal dispositions, making the INT check meaningful.
  python3 - "$SELF" "$CASE_ROOT" "$action" "$backend" >"$CASE_ROOT/$action.log" 2>&1 <<'PY' || rc=$?
import subprocess, sys
try:
    p=subprocess.run(['bash',sys.argv[1],'--worker',*sys.argv[2:]],timeout=20)
    sys.exit(128-p.returncode if p.returncode<0 else p.returncode)
except subprocess.TimeoutExpired:
    print('worker exceeded 20 seconds',file=sys.stderr)
    sys.exit(124)
PY
  if [ "$rc" != "$expected" ]; then
    cat "$CASE_ROOT/$action.log" >&2; fail "$action/$backend exit: expected $expected, got $rc"; return 1
  fi
}
new_case() { paths "$TEST_ROOT/$1"; mkdir -p "$CASE_ROOT"; seed; manifest >"$CASE_ROOT/before.json"; }
restored() {
  manifest >"$CASE_ROOT/after.json"
  if ! diff -u "$CASE_ROOT/before.json" "$CASE_ROOT/after.json" >"$CASE_ROOT/state.diff"; then
    cat "$CASE_ROOT/state.diff" >&2; fail "$1: nine state trees did not restore exactly"; return 1
  fi
}
count() { local n; n="$(grep -cx "$1" "$CASE_ROOT/events" || true)"; [ "$n" = "$2" ]; }
new_case snapshot
if run_worker snapshot flock 0 && restored snapshot; then pass 'snapshot restores all nine trees, binary bytes, nested entries and modes'; fi
new_case absent
if run_worker absent flock 0; then pass 'snapshot restores absence for all nine paths'; fi
for backend in flock mkdir; do
  for action in failure exit zero-exit term int; do
    new_case "$backend-$action"
    case "$action" in failure) expected=37 ;; exit) expected=29 ;; zero-exit) expected=1 ;; term) expected=143 ;; int) expected=130 ;; esac
    if run_worker "rep-$action" "$backend" "$expected" && restored "rep-$action/$backend"; then
      if [ ! -e "$STATE_TRANSACTION_DIR" ] && count rollback 1 && count destructive-clear 1 && count start-service 1 && count restart-argo 1; then
        pass "rep-$action/$backend: registered before clear; one rollback; exit $expected"
      else fail "rep-$action/$backend: missing cleanup or duplicate rollback/service calls"; fi
    fi
  done
  new_case "$backend-kill"
  if run_worker rep-kill "$backend" 137; then
    if [ -f "$STATE_TRANSACTION_DIR/journal.json" ] && [ -f "$CASE_ROOT/destructive" ] && count rollback 0; then
      if run_worker recover "$backend" 0 && restored "SIGKILL/$backend"; then
        if [ ! -e "$STATE_TRANSACTION_DIR" ] && count rollback 1; then pass "SIGKILL/$backend: next acquire_lock restores durable transaction"; else fail "SIGKILL/$backend recovery incomplete"; fi
      fi
    else fail "SIGKILL/$backend did not retain an unrolled-back journal"; fi
  fi
  new_case "$backend-restore-failure"
  if run_worker rep-restore-failure "$backend" 43; then
    snapshot="$(jq -er .snapshot "$STATE_TRANSACTION_DIR/journal.json")"
    if [ "$(cat "$STATE_TRANSACTION_DIR/phase")" = restore-failed ] && [ -f "$snapshot/format" ] && count rollback 1; then
      rm "$CASE_ROOT/fail-service-restore"
      if run_worker recover "$backend" 0 && restored "restore retry/$backend"; then
        if [ ! -e "$STATE_TRANSACTION_DIR" ] && count rollback 2; then pass "restore failure/$backend: exit 43 and materials retained; next acquire retries"; else fail "restore retry/$backend did not finish"; fi
      fi
    else fail "restore failure/$backend discarded evidence or repeatedly rolled back"; fi
  fi
done
for action in live dead unknown; do
  new_case "lock-$action"
  if run_worker "lock-$action" mkdir 0; then pass "mkdir $action owner: safe acquisition/reclamation"; fi
done
[ $((passed + failed)) = 19 ] || fail "scenario count: expected 19, got $((passed + failed))"
printf 'State transaction regression: %s passed, %s failed\n' "$passed" "$failed"
[ "$failed" = 0 ] && [ "$passed" = 19 ]
