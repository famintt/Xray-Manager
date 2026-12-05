#!/usr/bin/env bash
# Linux/root integration tests. Every release target and mock service is under /tmp.
# No network, installed service, or real /usr target is used.
# shellcheck disable=SC2034,SC2317
set -Eeuo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SELF="$ROOT/tests/release-transaction.sh"

fail() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "$3 (actual=$1 expected=$2)"; }
assert_absent() { [ ! -e "$1" ] && [ ! -L "$1" ] || fail "unexpected path: $1"; }

configure() {
  CASE="$1"
  LIVE="$CASE/live"
  export BASE_DIR="$LIVE/control" LIB_DIR="$LIVE/lib"
  export INSTALL_BIN="$LIVE/bin/xm" MTP_BIN="$LIVE/bin/mtp"
  export UPSTREAM_ENV="$LIVE/metadata/upstream.env" WATCHDOG_TARGET="$BASE_DIR/watchdog.sh"
  export XRAY_BIN="$LIVE/bin/xray" TUIC_BIN="$LIVE/bin/tuic"
  export HYSTERIA_BIN="$LIVE/bin/hysteria" CLOUDFLARED_BIN="$LIVE/bin/cloudflared"
  export CONFIG_FILE="$BASE_DIR/state/config.json" NODES_FILE="$BASE_DIR/state/nodes.json"
  export SECRETS_FILE="$BASE_DIR/state/secrets.json" SETTING_FILE="$BASE_DIR/state/settings.json"
  export CERT_DIR="$BASE_DIR/certs" LOG_DIR="$BASE_DIR/logs" RUNTIME_DIR="$BASE_DIR/runtime"
  export DATA_PLANE_DIR="$BASE_DIR/data-plane" LOCK_FILE="$BASE_DIR/.lock" LOCK_TIMEOUT=2
  export SYSTEMD_SERVICE_FILE="$LIVE/units/xray.service"
  export SYSTEMD_WATCHDOG_SERVICE_FILE="$LIVE/units/watchdog.service"
  export SYSTEMD_WATCHDOG_TIMER_FILE="$LIVE/units/watchdog.timer"
  export OPENRC_SERVICE_FILE="$LIVE/units/openrc"
  unset SOURCE_ROOT XM_RELEASE_RECOVERING
}

# Workers run in a new Bash so expected failures retain the actual engine status.
worker() {
  local mode="$1" suite="$2"
  configure "$3"
  if [ "$mode" = preload ]; then
    # Deliberately do not load live modules: recovery must precede that operation.
    # shellcheck source=/dev/null
    source "$suite/implementation/lib/env.sh"
    printf 'preload returned\n'
    return
  fi
  # shellcheck source=/dev/null
  source "$suite/implementation/lib/release.sh"
  exec {fixture_lock_fd}>"$LOCK_FILE"
  flock -x "$fixture_lock_fd"
  export LOCK_FD="$fixture_lock_fd"
  LOCK_OWNER_PID="$BASHPID"
  lock_owned_by_self() { [ "$LOCK_OWNER_PID" = "$BASHPID" ]; }
  if [ "${4:-files}" = runtime ]; then
    # The updater understands new snapshots; the installed old version does not.
    # shellcheck source=/dev/null
    source "$CASE/candidate/lib/service.sh"
    backup_state() {
      local snapshot key path
      snapshot="$(mktemp -d "$CASE/snapshot.XXXXXX")" || return 1
      printf '2\n' >"$snapshot/format" || return 1
      for key in $(state_snapshot_keys); do
        path="$(state_snapshot_path "$key")" || return 1
        if [ -f "$path" ]; then
          cp -p "$path" "$snapshot/$key" || return 1
          printf 'true\n' >"$snapshot/$key.present" || return 1
        else
          printf 'false\n' >"$snapshot/$key.present" || return 1
        fi
      done
      printf '%s\n' "$snapshot"
    }
  fi
  local apply_status=0
  release_apply_tree "$CASE/candidate" || apply_status=$?
  flock -u "$fixture_lock_fd" || return 1
  exec {fixture_lock_fd}>&-
  return "$apply_status"
}

make_tree() {
  local tree="$1" version="$2" label="$3" extra="$4" entry
  mkdir -p "$tree/lib" "$tree/metadata" "$tree/scripts"
  printf 'v%s\n' "$version" >"$tree/VERSION"
  printf 'UPSTREAM_FIXTURE=%q\n' "$label" >"$tree/metadata/upstream.env"
  for entry in xm.sh mtp.sh; do
    printf '#!/usr/bin/env bash\nSCRIPT_VERSION="%s"\nprintf "%%s\\n" %q\n' \
      "$version" "$label-$entry" >"$tree/$entry"
  done
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" %q\n' "$label-watchdog" >"$tree/scripts/watchdog.sh"
  {
    printf '#!/usr/bin/env bash\nXM_MODULES=(env service release %s)\n' "$extra"
    cat <<'ENV'
xm_load_all() {
  local module
  for module in "${XM_MODULES[@]}"; do
    [ "$module" = env ] && continue
    source "$SOURCE_ROOT/lib/$module.sh" || return 1
  done
}
ENV
  } >"$tree/lib/env.sh"
  {
    printf '#!/usr/bin/env bash\nSTUB_VERSION=%q\n' "$label"
    cat <<'SERVICE'
event() { printf '%s:%s\n' "$STUB_VERSION" "$1" >>"$BASE_DIR/events.log"; }
service_state() { cat "$BASE_DIR/service-status"; }
state_snapshot_keys() { printf '%s\n' config nodes secrets settings; }
state_snapshot_path() {
  case "$1" in
    config) printf '%s\n' "$CONFIG_FILE" ;;
    nodes) printf '%s\n' "$NODES_FILE" ;;
    secrets) printf '%s\n' "$SECRETS_FILE" ;;
    settings) printf '%s\n' "$SETTING_FILE" ;;
    *) return 1 ;;
  esac
}
stop_service() { event stop; printf '已停止\n' >"$BASE_DIR/service-status"; }
restore_snapshot() {
  local key path present
  event restore
  [ -d "$1" ] && [ "$(cat "$1/format")" = 2 ] || return 1
  for key in $(state_snapshot_keys); do
    path="$(state_snapshot_path "$key")" || return 1
    present="$(cat "$1/$key.present")" || return 1
    if [ "$present" = true ]; then
      cp -p "$1/$key" "$path" || return 1
    else
      rm -f -- "$path" || return 1
    fi
  done
}
start_service() {
  event start
  if [ "$STUB_VERSION" = new ] && [ -f "$BASE_DIR/reject-new-start" ]; then return 47; fi
  if [ "$STUB_VERSION" = old ] && [ -f "$BASE_DIR/reject-old-start" ]; then return 79; fi
  printf '运行中\n' >"$BASE_DIR/service-status"
  if [ -e "$BASE_DIR/spawn-daemon" ]; then
    sleep 60 &
    printf '%s\n' "$!" >"$BASE_DIR/daemon.pid"
  fi
}
restart_all_argo_nodes() { event argo; }
systemd_available() { return 0; }
openrc_available() { return 1; }
create_systemd_units() {
  local path
  event units
  for path in "$SYSTEMD_SERVICE_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" \
    "$SYSTEMD_WATCHDOG_TIMER_FILE" "$OPENRC_SERVICE_FILE"; do
    printf 'new-unit\n' >"$path"
  done
}
render_config() {
  local path
  event render
  for path in "$CONFIG_FILE" "$NODES_FILE" "$SECRETS_FILE" "$SETTING_FILE"; do
    printf 'new-state\n' >"$path"
  done
  for path in "$XRAY_BIN" "$TUIC_BIN" "$HYSTERIA_BIN" "$CLOUDFLARED_BIN"; do
    printf '#!/usr/bin/env bash\n# new-core\nexit 0\n' >"$path"
    chmod 0755 "$path"
  done
}
ensure_sub() { event ensure-sub; }
SERVICE
  } >"$tree/lib/service.sh"
  if [ "$label" = old ]; then
    printf 'unset -f state_snapshot_keys state_snapshot_path restore_snapshot\n' >>"$tree/lib/service.sh"
  fi
  cp "$SUITE/implementation/lib/release.sh" "$tree/lib/release.sh"
  printf '#!/usr/bin/env bash\n# %s-%s\n' "$label" "$extra" >"$tree/lib/$extra.sh"
}

prepare() {
  local initial="${1:-运行中}" path
  configure "$SUITE/$NAME"
  mkdir -p "$CASE" "$LIB_DIR" "$LIVE/bin" "$LIVE/metadata" "$LIVE/units" \
    "$BASE_DIR/state" "$CERT_DIR" "$LOG_DIR" "$RUNTIME_DIR" "$DATA_PLANE_DIR"
  chmod 0700 "$CASE" "$LIVE" "$BASE_DIR" "$LIB_DIR"
  make_tree "$CASE/old" 1.0.0 old obsolete
  make_tree "$CASE/candidate" 2.0.0 new added
  cp "$CASE/old/lib/"*.sh "$LIB_DIR/"
  chmod 0600 "$LIB_DIR/env.sh"
  cp "$CASE/old/xm.sh" "$INSTALL_BIN"
  cp "$CASE/old/mtp.sh" "$MTP_BIN"
  cp "$CASE/old/scripts/watchdog.sh" "$WATCHDOG_TARGET"
  chmod 0700 "$INSTALL_BIN" "$MTP_BIN" "$WATCHDOG_TARGET"
  cp "$CASE/old/metadata/upstream.env" "$UPSTREAM_ENV"
  for path in "$CONFIG_FILE" "$NODES_FILE" "$SECRETS_FILE" "$SETTING_FILE"; do
    printf 'old-state:%s\n' "$(basename "$path")" >"$path"
  done
  for path in "$XRAY_BIN" "$TUIC_BIN" "$HYSTERIA_BIN" "$CLOUDFLARED_BIN"; do
    printf '#!/usr/bin/env bash\n# old-core\nexit 0\n' >"$path"
    chmod 0700 "$path"
  done
  for path in "$SYSTEMD_SERVICE_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" \
    "$SYSTEMD_WATCHDOG_TIMER_FILE" "$OPENRC_SERVICE_FILE"; do
    printf 'old-unit:%s\n' "$(basename "$path")" >"$path"
  done
  printf '%s\n' "$initial" >"$BASE_DIR/service-status"
  printf 'unrelated sentinel\n' >"$BASE_DIR/keep-me"
  : >"$LOCK_FILE"
}

# Include owned contents, modes, ownership and missing/new paths in rollback comparisons.
# Shared dependencies are independently published; dedicated interleaving tests
# prove rollback preserves them rather than rewinding another manager's bytes.
# Journal material and the append-only mock call log are checked separately.
fingerprint() {
  python3 - "$LIVE" <<'PY'
import hashlib, json, os, stat, sys
root = sys.argv[1]
rows = []
for current, dirs, files in os.walk(root):
    dirs[:] = sorted(d for d in dirs if not d.startswith(('.release-transaction', '.release-preparing.')))
    for name in sorted(dirs + files):
        path = os.path.join(current, name)
        rel = os.path.relpath(path, root)
        if rel in ('control/events.log', 'bin/mtp', 'bin/cloudflared'):
            continue
        st = os.lstat(path)
        body = hashlib.sha256(open(path, 'rb').read()).hexdigest() if stat.S_ISREG(st.st_mode) else None
        rows.append((rel, stat.S_IFMT(st.st_mode), stat.S_IMODE(st.st_mode), st.st_uid, st.st_gid, body))
print(json.dumps(sorted(rows), ensure_ascii=False))
PY
}

capture() {
  local label="$1"
  shift
  set +e
  "$@" >"$CASE/$label.log" 2>&1
  STATUS=$?
  set -e
  printf 'STATUS %s=%s\n' "$label" "$STATUS"
}
apply() { bash "$SELF" --worker apply "$SUITE" "$CASE" "${1:-files}"; }
preload() { bash "$SELF" --worker preload "$SUITE" "$CASE"; }
assert_clean() {
  assert_absent "$BASE_DIR/.release-transaction"
  [ -z "$(find "$BASE_DIR" -maxdepth 1 -name '.release-preparing.*' -print -quit)" ] || fail 'preparing directory leaked'
}
assert_synced() {
  local path
  for path in "$CASE/candidate/lib/"*.sh; do
    cmp -s "$path" "$LIB_DIR/$(basename "$path")" || fail "module not synced: $path"
    assert_eq "$(stat -c %a "$LIB_DIR/$(basename "$path")")" 644 'module mode'
  done
  cmp -s "$CASE/candidate/xm.sh" "$INSTALL_BIN" || fail 'xm mismatch'
  cmp -s "$CASE/candidate/mtp.sh" "$MTP_BIN" || fail 'mtp mismatch'
  cmp -s "$CASE/candidate/scripts/watchdog.sh" "$WATCHDOG_TARGET" || fail 'watchdog mismatch'
  cmp -s "$CASE/candidate/metadata/upstream.env" "$UPSTREAM_ENV" || fail 'metadata mismatch'
  for path in "$INSTALL_BIN" "$MTP_BIN" "$WATCHDOG_TARGET"; do
    assert_eq "$(stat -c %a "$path")" 755 'executable mode'
  done
  assert_eq "$(stat -c %a "$UPSTREAM_ENV")" 644 'metadata mode'
  assert_absent "$LIB_DIR/obsolete.sh"
  assert_eq "$(cat "$BASE_DIR/keep-me")" 'unrelated sentinel' 'unrelated file'
  assert_clean
}

case_success() {
  prepare
  capture apply apply
  assert_eq "$STATUS" 0 'successful apply status'
  assert_synced
}
case_missing_module() {
  local before
  prepare
  rm "$CASE/candidate/lib/service.sh"
  before="$(fingerprint)"
  capture missing-module apply
  assert_eq "$STATUS" 1 'missing module rejection status'
  assert_eq "$(fingerprint)" "$before" 'missing module must not change installed tree'
  assert_clean
}
case_invalid_scripts() {
  local before path
  prepare
  before="$(fingerprint)"
  for path in xm.sh mtp.sh scripts/watchdog.sh lib/service.sh metadata/upstream.env; do
    cp "$CASE/candidate/$path" "$CASE/saved-script"
    printf '\nif then\n' >>"$CASE/candidate/$path"
    capture "invalid-${path////-}" apply
    assert_eq "$STATUS" 1 "invalid $path rejection status"
    assert_eq "$(fingerprint)" "$before" "invalid $path must not change installed tree"
    assert_clean
    cp "$CASE/saved-script" "$CASE/candidate/$path"
  done
}
case_injected_rollback() {
  local before
  prepare
  before="$(fingerprint)"
  capture injected env XM_TEST_MODE=1 XM_RELEASE_FAIL_AFTER=2 \
    bash "$SELF" --worker apply "$SUITE" "$CASE" files
  assert_eq "$STATUS" 73 'injected failure must retain original exit code'
  assert_eq "$(fingerprint)" "$before" 'injected failure must restore all files and modes'
  assert_absent "$LIB_DIR/added.sh"
  assert_clean
}
case_injection_guard() {
  prepare
  capture test-mode-off env XM_TEST_MODE=0 XM_RELEASE_FAIL_AFTER=2 \
    bash "$SELF" --worker apply "$SUITE" "$CASE" files
  assert_eq "$STATUS" 0 'failure injection must require explicit test mode'
  assert_synced
}

# Pause after the real atomic rename, then kill the frozen engine. The wrapper
# writes PIDs before blocking on a FIFO, so no sleeps race against replacement.
crash_cleanup() {
  local pid
  for pid in "${CRASH_ENGINE:-}" "${CRASH_WRAPPER:-}" "${CRASH_WORKER:-}"; do
    [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null || true
  done
}
crash_apply() {
  local target="$1" i journal
  mkdir "$CASE/shims" "$CASE/pause"
  mkfifo "$CASE/pause/resume"
  cat >"$CASE/shims/mv" <<'MV'
#!/usr/bin/env bash
set -eu
"$XM_REAL_MV" "$@"
last="${!#}"
if [ "$last" = "$XM_PAUSE_TARGET" ] && [ ! -e "$XM_PAUSE_DIR/ready" ]; then
  printf '%s %s\n' "$PPID" "$BASHPID" >"$XM_PAUSE_DIR/pids"
  : >"$XM_PAUSE_DIR/ready"
  IFS= read -r _ <"$XM_PAUSE_DIR/resume"
fi
MV
  chmod 0700 "$CASE/shims/mv"
  trap crash_cleanup EXIT
  XM_REAL_MV="$(command -v mv)" XM_PAUSE_TARGET="$target" XM_PAUSE_DIR="$CASE/pause" \
    PATH="$CASE/shims:$PATH" bash "$SELF" --worker apply "$SUITE" "$CASE" files \
    >"$CASE/killed-apply.log" 2>&1 &
  CRASH_WORKER=$!
  for ((i=0; i<500; i++)); do
    [ ! -f "$CASE/pause/ready" ] || break
    kill -0 "$CRASH_WORKER" 2>/dev/null || fail 'worker exited before controlled crash'
    sleep 0.02
  done
  [ -f "$CASE/pause/ready" ] || fail 'controlled crash pause timed out'
  read -r CRASH_ENGINE CRASH_WRAPPER <"$CASE/pause/pids"
  journal="$BASE_DIR/.release-transaction"
  assert_eq "$(cat "$journal/phase")" replacing 'crash point phase'
  assert_eq "$(stat -c %a "$journal")" 700 'private journal directory'
  assert_eq "$(stat -c %a "$journal/engine.sh")" 600 'private journal engine'
  assert_eq "$(stat -c %a "$journal/context.sh")" 600 'private journal context'
  cmp -s "$SUITE/implementation/lib/release.sh" "$journal/engine.sh" || fail 'journal engine is not frozen source'
  kill -KILL "$CRASH_ENGINE"
  CRASH_ENGINE=''
  kill -KILL "$CRASH_WRAPPER" 2>/dev/null || true
  CRASH_WRAPPER=''
  set +e
  wait "$CRASH_WORKER"
  STATUS=$?
  set -e
  CRASH_WORKER=''
  trap - EXIT
  printf 'STATUS sigkill-apply=%s\n' "$STATUS"
  assert_eq "$STATUS" 137 'SIGKILL original status'
  [ -f "$journal/manifest" ] && [ -f "$journal/engine.sh" ] || fail 'SIGKILL lost recovery journal'
}
case_sigkill_recovery() {
  local before
  prepare
  before="$(fingerprint)"
  crash_apply "$MTP_BIN"
  assert_eq "$(cat "$BASE_DIR/.release-transaction/phase")" replacing 'durable interrupted phase'
  assert_absent "$LIB_DIR/obsolete.sh"
  cmp -s "$CASE/candidate/mtp.sh" "$MTP_BIN" || fail 'crash did not replace mtp'
  # Even wholesale loss of live modules must not prevent preload recovery.
  rm -f "$LIB_DIR/"*.sh
  capture preload preload
  assert_eq "$STATUS" 0 'preload recovery status with missing live modules'
  assert_eq "$(fingerprint)" "$before" 'SIGKILL recovery must restore complete installed tree'
  cmp -s "$CASE/candidate/mtp.sh" "$MTP_BIN" || fail 'recovery rewound independently published shared mtp'
  assert_clean
}
case_entry_sigkill_recovery() {
  local before
  prepare
  before="$(fingerprint)"
  # The old installed env has no recovery preload. Kill after the first module,
  # before env.sh changes, then use the public xm entry with no helper loading.
  crash_apply "$LIB_DIR/added.sh"
  cmp -s "$CASE/old/lib/env.sh" "$LIB_DIR/env.sh" || fail 'old env unexpectedly changed'
  cmp -s "$CASE/candidate/lib/added.sh" "$LIB_DIR/added.sh" || fail 'first module did not change'
  capture public-entry bash "$INSTALL_BIN"
  assert_eq "$STATUS" 0 'public entry recovery status'
  assert_eq "$(cat "$CASE/public-entry.log")" old-xm.sh 'restored old xm must execute'
  assert_eq "$(fingerprint)" "$before" 'public entry must restore pre-upgrade tree'
  assert_clean
}
case_recovery_daemon_lock() {
  local before daemon
  prepare
  before="$(fingerprint)"
  # Force rollback failure once, then recover with an old launcher that starts
  # a real child without closing any inherited file descriptor.
  : >"$BASE_DIR/reject-old-start"
  capture prepare-failed-restore env XM_TEST_MODE=1 XM_RELEASE_FAIL_AFTER=2 \
    bash "$SELF" --worker apply "$SUITE" "$CASE" runtime
  assert_eq "$STATUS" 73 'original failure status'
  rm "$BASE_DIR/reject-old-start"
  : >"$BASE_DIR/spawn-daemon"
  capture recover-with-daemon preload
  assert_eq "$STATUS" 0 'recovery with old background launcher'
  daemon="$(cat "$BASE_DIR/daemon.pid")"
  trap 'kill "$daemon" 2>/dev/null || true' EXIT
  kill -0 "$daemon" || fail 'restored daemon is not alive'
  # This must succeed while the restored daemon is still running.
  flock -n "$LOCK_FILE" true || fail 'restored daemon leaked the recovery lock'
  kill "$daemon"
  trap - EXIT
  rm "$BASE_DIR/daemon.pid" "$BASE_DIR/spawn-daemon"
  assert_eq "$(fingerprint)" "$before" 'recovery lock test restores exact original files'
  assert_clean
}
case_runtime_success() {
  prepare
  capture runtime-success apply runtime
  assert_eq "$STATUS" 0 'mock runtime acceptance status'
  assert_synced
  assert_eq "$(cat "$CONFIG_FILE")" new-state 'accepted new state'
  assert_eq "$(cat "$BASE_DIR/events.log")" $'new:render\nnew:units\nnew:start\nnew:argo\nnew:ensure-sub' 'fresh candidate runtime functions'
}
case_service_rollback() {
  local initial before expected
  for initial in 运行中 已停止; do
    NAME="service-rollback-$initial"
    prepare "$initial"
    : >"$BASE_DIR/reject-new-start"
    before="$(fingerprint)"
    capture service-rejection apply runtime
    assert_eq "$STATUS" 1 'runtime rejection engine status'
    assert_eq "$(fingerprint)" "$before" 'runtime rejection must restore files, core binaries, units and state'
    expected=$'new:render\nnew:units\nnew:start\nold:stop\nold:restore'
    if [ "$initial" = 运行中 ]; then expected+=$'\nold:start\nold:argo'; fi
    assert_eq "$(cat "$BASE_DIR/events.log")" "$expected" 'restore old runtime and preserve prior service state'
    assert_clean
  done
}
case_restore_failure_retention() {
  local before journal
  prepare
  : >"$BASE_DIR/reject-old-start"
  before="$(fingerprint)"
  capture restore-fails env XM_TEST_MODE=1 XM_RELEASE_FAIL_AFTER=2 \
    bash "$SELF" --worker apply "$SUITE" "$CASE" runtime
  assert_eq "$STATUS" 73 'restore failure must preserve injected original status'
  journal="$BASE_DIR/.release-transaction"
  assert_eq "$(cat "$journal/phase")" restore-failed 'failed restore journal phase'
  [ -s "$journal/manifest" ] && [ -f "$journal/snapshot" ] || fail 'failed restore discarded recovery data'
  capture retry-still-fails preload
  assert_eq "$STATUS" 1 'failed preload recovery status'
  assert_eq "$(cat "$journal/phase")" restore-failed 'retry failure must retain journal'
  rm "$BASE_DIR/reject-old-start"
  capture retry-fixed preload
  assert_eq "$STATUS" 0 'fixed preload recovery status'
  # Remove the deliberately injected marker from the expected fingerprint too.
  : >"$BASE_DIR/reject-old-start"
  assert_eq "$(fingerprint)" "$before" 'successful retry must restore original state and service'
  rm "$BASE_DIR/reject-old-start"
  assert_clean
}

if [ "${1:-}" = --worker ]; then shift; worker "$@"; exit; fi
if [ "${1:-}" = --case ]; then
  SUITE="$2"
  NAME="$3"
  "case_$NAME"
  exit
fi

[ "$(uname -s)" = Linux ] || { echo 'SKIP: Linux is required'; exit 0; }
[ "$(id -u)" = 0 ] || { echo 'SKIP: run as root for trusted preload recovery'; exit 0; }
for dependency in bash python3 flock sha256sum stat cmp timeout; do
  command -v "$dependency" >/dev/null || { echo "SKIP: missing $dependency"; exit 0; }
done
SUITE="$(mktemp -d /tmp/xm-release-transaction.XXXXXX)"
chmod 0700 "$SUITE"
mkdir -p "$SUITE/implementation/lib"
cp "$ROOT/lib/release.sh" "$ROOT/lib/env.sh" "$SUITE/implementation/lib/"
cleanup() {
  if [ "${XM_RELEASE_TEST_KEEP:-0}" = 1 ]; then
    printf 'ARTIFACTS: %s\n' "$SUITE"
  else
    case "$SUITE" in /tmp/xm-release-transaction.*) rm -rf -- "$SUITE" ;; esac
  fi
}
trap cleanup EXIT
printf 'RELEASE_SOURCE_SHA256 %s\n' "$(sha256sum "$SUITE/implementation/lib/release.sh" | cut -d' ' -f1)"
printf 'ENV_SOURCE_SHA256 %s\n' "$(sha256sum "$SUITE/implementation/lib/env.sh" | cut -d' ' -f1)"
PASS=0
FAIL=0
for NAME in success missing_module invalid_scripts injected_rollback injection_guard \
  sigkill_recovery entry_sigkill_recovery runtime_success service_rollback restore_failure_retention recovery_daemon_lock; do
  set +e
  timeout --kill-after=3s 45s bash "$SELF" --case "$SUITE" "$NAME" >"$SUITE/$NAME.log" 2>&1
  CASE_STATUS=$?
  set -e
  if [ "$CASE_STATUS" = 0 ]; then
    PASS=$((PASS + 1))
    printf 'PASS: %s\n' "$NAME"
    sed -n '/^STATUS /p' "$SUITE/$NAME.log"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s (case exit=%s)\n' "$NAME" "$CASE_STATUS"
    cat "$SUITE/$NAME.log"
    while IFS= read -r log; do
      printf 'DETAIL %s\n' "$log"
      tail -n 25 "$log"
    done < <(find "$SUITE/$NAME" -maxdepth 1 -name '*.log' -type f -print 2>/dev/null || true)
  fi
done
printf 'RESULT pass=%s fail=%s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
