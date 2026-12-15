#!/usr/bin/env bash
# Run as root on Linux. All files, listeners and systemd units are disposable;
# no installed xray-manager configuration, account or service is changed.
# shellcheck disable=SC2034,SC2317
set -Eeuo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "$(id -u)" != 0 ]; then echo 'SKIP: root is required for real ownership tests'; exit 0; fi
for cmd in jq python3 stat getent ss; do
  command -v "$cmd" >/dev/null || { echo "SKIP: missing $cmd"; exit 0; }
done
DATA_PLANE_USER="${XM_TEST_DATA_USER:-nobody}"
DATA_PLANE_GROUP="${XM_TEST_DATA_GROUP:-$(id -gn "$DATA_PLANE_USER" 2>/dev/null || printf nogroup)}"
id -u "$DATA_PLANE_USER" >/dev/null 2>&1 && getent group "$DATA_PLANE_GROUP" >/dev/null || {
  echo 'SKIP: choose an existing unprivileged user/group with XM_TEST_DATA_USER/GROUP'; exit 0;
}
export XM_DATA_PLANE_USER="$DATA_PLANE_USER" XM_DATA_PLANE_GROUP="$DATA_PLANE_GROUP"
T="$(mktemp -d /var/lib/xm-service-security.XXXXXX)"
UNITS=()
PASS=0
cleanup() {
  local unit pf pid
  for unit in "${UNITS[@]}"; do systemctl stop "$unit" >/dev/null 2>&1 || true; done
  for pf in "$T/control/runtime/xray.pid" "$T/control/runtime/tuic.pid" "$T/control/runtime/hysteria.pid"; do
    [ -f "$pf" ] || continue
    pid="$(cat "$pf")"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && [ -r "/proc/$pid/cmdline" ] &&
       tr '\0' '\n' <"/proc/$pid/cmdline" | grep -Fxq -e "$T/udp-fixture.py" -e "$T/xray-fixture.py"; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  for unit in "${UNITS[@]}"; do
    rm -f -- "/run/systemd/system/$unit"
    systemctl reset-failed "$unit" >/dev/null 2>&1 || true
  done
  [ "${#UNITS[@]}" = 0 ] || systemctl daemon-reload >/dev/null 2>&1 || true
  case "$T" in /var/lib/xm-service-security.*) rm -rf -- "$T" ;; esac
}
trap cleanup EXIT
pass() { PASS=$((PASS + 1)); printf 'PASS: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
reject() { local label="$1"; shift; if "$@" >"$T/rejection.log" 2>&1; then fail "$label accepted"; fi; pass "$label rejected"; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
print_err() { printf '%s\n' "$*" >&2; }
print_warn() { printf '%s\n' "$*" >&2; }
print_ok() { printf '%s\n' "$*"; }
close_inherited_lock_fd() { :; }
# shellcheck source=../lib/service.sh
source "$ROOT/lib/service.sh"
# shellcheck source=../lib/core.sh
source "$ROOT/lib/core.sh"
ensure_data_plane_user
BASE_DIR="$T/control"
CERT_DIR="$BASE_DIR/certs"
RUNTIME_DIR="$BASE_DIR/runtime"
LOG_DIR="$BASE_DIR/logs"
CONFIG_FILE="$BASE_DIR/config.json"
LIB_DIR="$T/lib"
DATA_PLANE_DIR="$T/state/data"
TUIC_CONFIG_FILE="$BASE_DIR/tuic.json"
HYSTERIA_CONFIG_FILE="$BASE_DIR/hysteria.yaml"
TUIC_PID_FILE="$RUNTIME_DIR/tuic.pid"
HYSTERIA_PID_FILE="$RUNTIME_DIR/hysteria.pid"
mkdir -p "$CERT_DIR" "$RUNTIME_DIR" "$LOG_DIR" "$LIB_DIR" "$T/scripts" "$T/generated"
chmod 0755 "$T"
printf certificate >"$CERT_DIR/server.crt"
printf private-key >"$CERT_DIR/server.key"
printf untouched >"$T/marker"
marker_meta="$(stat -c '%u:%g:%a:%h' "$T/marker")"
marker_hash="$(sha256sum "$T/marker")"
new_configs() {
  jq -n --arg cert "$CERT_DIR/server.crt" --arg key "$CERT_DIR/server.key" \
    --arg server "127.0.0.1:$TUIC_PORT" '{server:$server,certificate:$cert,private_key:$key}' >"$TUIC_CONFIG_FILE"
  jq -n --arg cert "$CERT_DIR/server.crt" --arg key "$CERT_DIR/server.key" \
    --arg listen "127.0.0.1:$HY_PORT" '{listen:$listen,tls:{cert:$cert,key:$key}}' >"$HYSTERIA_CONFIG_FILE"
}
read -r TUIC_PORT HY_PORT < <(python3 - <<'PY'
import socket
sockets = [socket.socket(socket.AF_INET, socket.SOCK_DGRAM) for _ in range(2)]
for s in sockets: s.bind(('127.0.0.1', 0))
print(*(s.getsockname()[1] for s in sockets))
PY
)
new_configs
stage_all() {
  stage_data_plane_config "$TUIC_CONFIG_FILE" "$DATA_PLANE_DIR/tuic.json" json &&
    stage_data_plane_config "$HYSTERIA_CONFIG_FILE" "$DATA_PLANE_DIR/hysteria.yaml" yaml
}
check_modes() {
  local path
  for path in "$DATA_PLANE_DIR" "$DATA_PLANE_DIR/certs"; do
    [ "$(stat -c '%u:%g:%a' "$path")" = "0:$DATA_PLANE_GID:750" ] || fail "directory mode: $path"
  done
  for path in "$DATA_PLANE_DIR/tuic.json" "$DATA_PLANE_DIR/hysteria.yaml" \
    "$DATA_PLANE_DIR/certs/server.crt" "$DATA_PLANE_DIR/certs/server.key"; do
    [ "$(stat -c '%u:%g:%a:%h' "$path")" = "0:$DATA_PLANE_GID:640:1" ] || fail "file mode: $path"
  done
}
as_data() { (XM_BIND_LOW_PORT=0 run_data_plane "$@"); }
check_marker() {
  [ "$(stat -c '%u:%g:%a:%h' "$T/marker")" = "$marker_meta" ] &&
    [ "$(sha256sum "$T/marker")" = "$marker_hash" ] || fail 'link target was changed'
}
stage_all
check_modes
jq -e --arg c "$DATA_PLANE_DIR/certs/server.crt" --arg k "$DATA_PLANE_DIR/certs/server.key" \
  '.certificate==$c and .private_key==$k' "$DATA_PLANE_DIR/tuic.json" >/dev/null
as_data /bin/sh -c 'cat "$1" "$2" >/dev/null; test ! -w "$1"; test ! -w "$2"; test ! -w "$3"; test ! -w "$4"' \
  sh "$DATA_PLANE_DIR/tuic.json" "$DATA_PLANE_DIR/certs/server.key" "$DATA_PLANE_DIR" "$DATA_PLANE_DIR/certs"
pass 'JSON/YAML use root-owned 0750 directories and group-readable 0640 files; data user cannot write'

# Legacy migration: revoke directory ownership top-down before examining entries.
# A stale writable fd continues to refer only to the replaced old inode.
rm -rf -- "$DATA_PLANE_DIR"
mkdir -p "$DATA_PLANE_DIR/certs"
printf old >"$DATA_PLANE_DIR/tuic.json"
chown -R "$DATA_PLANE_UID:$DATA_PLANE_GID" "$DATA_PLANE_DIR"
chmod 0700 "$DATA_PLANE_DIR" "$DATA_PLANE_DIR/certs"
ln -s "$T/marker" "$DATA_PLANE_DIR/tuic.json.tmp"
ln "$T/marker" "$DATA_PLANE_DIR/unused-hardlink"
marker_meta="$(stat -c '%u:%g:%a:%h' "$T/marker")"
exec {legacy_fd}<>"$DATA_PLANE_DIR/tuic.json"
stage_all
printf poisoned >&"$legacy_fd"
exec {legacy_fd}>&-
jq -e '.certificate' "$DATA_PLANE_DIR/tuic.json" >/dev/null
check_modes
check_marker
as_data /bin/sh -c 'test ! -w "$1" && test ! -w "$2"' sh "$DATA_PLANE_DIR" "$DATA_PLANE_DIR/certs"
pass 'legacy sidecar-owned directories migrated without following stale .tmp links or changing hardlink targets'
rm -f -- "$DATA_PLANE_DIR/unused-hardlink"
marker_meta="$(stat -c '%u:%g:%a:%h' "$T/marker")"

for kind in symlink hardlink; do
  rm -f -- "$DATA_PLANE_DIR/tuic.json"
  if [ "$kind" = symlink ]; then ln -s "$T/marker" "$DATA_PLANE_DIR/tuic.json"; else ln "$T/marker" "$DATA_PLANE_DIR/tuic.json"; fi
  reject "destination config $kind" stage_all
  rm -f -- "$DATA_PLANE_DIR/tuic.json"
  rm -f -- "$DATA_PLANE_DIR/certs/server.key"
  if [ "$kind" = symlink ]; then ln -s "$T/marker" "$DATA_PLANE_DIR/certs/server.key"; else ln "$T/marker" "$DATA_PLANE_DIR/certs/server.key"; fi
  reject "destination key $kind" stage_all
  rm -f -- "$DATA_PLANE_DIR/certs/server.key"
  check_marker
  stage_all
done
for source in "$CERT_DIR/server.key" "$TUIC_CONFIG_FILE"; do
  mv -- "$source" "$source.saved"
  ln -s "$source.saved" "$source"
  reject "source symlink" stage_all
  rm -- "$source"
  ln "$source.saved" "$source"
  reject "source hardlink" stage_all
  rm -- "$source"
  mv -- "$source.saved" "$source"
done
mv -- "$DATA_PLANE_DIR/certs" "$DATA_PLANE_DIR/certs.saved"
ln -s "$CERT_DIR" "$DATA_PLANE_DIR/certs"
reject 'certificate directory symlink' stage_all
rm -- "$DATA_PLANE_DIR/certs"
mv -- "$DATA_PLANE_DIR/certs.saved" "$DATA_PLANE_DIR/certs"
mv -- "$DATA_PLANE_DIR" "$T/state/data.saved"
ln -s "$T/state/data.saved" "$DATA_PLANE_DIR"
reject 'data directory symlink' stage_all
rm -- "$DATA_PLANE_DIR"
mv -- "$T/state/data.saved" "$DATA_PLANE_DIR"
chmod 0770 "$T/state"
reject 'group-writable parent' stage_all
chmod 0750 "$T/state"
check_marker

before="$(sha256sum "$DATA_PLANE_DIR/tuic.json")"
(
  jq() {
    local arg
    for arg in "$@"; do [ "$arg" != '.certificate=$c | .private_key=$k' ] || return 42; done
    command jq "$@"
  }
  if stage_data_plane_config "$TUIC_CONFIG_FILE" "$DATA_PLANE_DIR/tuic.json" json; then exit 1; fi
)
[ "$(sha256sum "$DATA_PLANE_DIR/tuic.json")" = "$before" ] || fail 'failed render replaced good config'
[ -z "$(find "$DATA_PLANE_DIR" -name '.stage.*' -print -quit)" ] || fail 'temporary staging inode leaked'
pass 'injected render failure preserves the previous config and removes mktemp files'

snapshot='import json,os; d=dict(line.split(":",1) for line in open("/proc/self/status")); print(json.dumps({"uid":os.getuid(),"bnd":d["CapBnd"].strip(),"eff":d["CapEff"].strip(),"amb":d["CapAmb"].strip(),"nnp":d["NoNewPrivs"].strip()}))'
if data_plane_setpriv_supported; then
  high="$(as_data python3 -c "$snapshot")"
  jq -e --argjson uid "$DATA_PLANE_UID" '.uid==$uid and .bnd=="0000000000000000" and .eff=="0000000000000000" and .amb=="0000000000000000" and .nnp=="1"' <<<"$high" >/dev/null || fail 'high-port privileges'
  low="$(XM_BIND_LOW_PORT=1 run_data_plane python3 -c "$snapshot")"
  jq -e --argjson uid "$DATA_PLANE_UID" '.uid==$uid and .bnd=="0000000000000400" and .eff=="0000000000000400" and .amb=="0000000000000400" and .nnp=="1"' <<<"$low" >/dev/null || fail 'low-port privileges'
  pass 'actual setpriv UID/NoNewPrivs: high ports have zero capabilities; low ports only NET_BIND_SERVICE'
else
  echo 'SKIP: util-linux setpriv capability assertions unavailable'
fi
if command_exists su; then
  fallback="$( (data_plane_setpriv_supported() { return 1; }; as_data /usr/bin/id -u) )"
  [ "$fallback" = "$DATA_PLANE_UID" ] || fail 'su high-port fallback'
  tricky=$'space apostrophe\047 tab\t newline\n dollar$ semicolon;'
  quoted="$( (data_plane_setpriv_supported() { return 1; }; as_data /usr/bin/printf '%s' "$tricky") )"
  [ "$quoted" = "$tricky" ] || fail 'POSIX su argument quoting'
  legacy_root="$( (data_plane_setpriv_supported() { return 1; }; XM_BIND_LOW_PORT=1 run_data_plane /usr/bin/id -u) 2>"$T/fallback-warning" )"
  [ "$legacy_root" = 0 ] && grep -q NET_BIND_SERVICE "$T/fallback-warning" || fail 'explicit low-port compatibility fallback'
  pass 'BusyBox-compatible su path preserves arguments and explicit root low-port fallback'
fi

# Run the actual watchdog main with fixture-only dependencies. Its source,
# service and core implementations are copied unchanged; no real service APIs
# are called by the fixtures. Fake sidecars bind only ephemeral loopback UDP.
cp -- "$ROOT/lib/service.sh" "$ROOT/lib/core.sh" "$LIB_DIR/"
cp -- "$ROOT/scripts/watchdog.sh" "$T/scripts/watchdog.sh"
chmod 0755 "$T/scripts/watchdog.sh"
cat >"$T/udp-fixture.py" <<'PY'
import json, socket, sys
c = json.load(open(sys.argv[1]))
for p in (c.get('certificate', c.get('tls', {}).get('cert')), c.get('private_key', c.get('tls', {}).get('key'))):
    assert open(p).read()
port = int(c.get('server', c.get('listen')).rsplit(':', 1)[1])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(('127.0.0.1', port))
while True: s.recvfrom(1024)
PY
chmod 0644 "$T/udp-fixture.py"
printf 'TEST_ROOT=%q\n' "$T" >"$LIB_DIR/env.sh"
cat >>"$LIB_DIR/env.sh" <<'SH'
BASE_DIR="$TEST_ROOT/control"
LIB_DIR="$TEST_ROOT/lib"
CERT_DIR="$BASE_DIR/certs"
RUNTIME_DIR="$BASE_DIR/runtime"
LOG_DIR="$BASE_DIR/logs"
DATA_PLANE_DIR="$TEST_ROOT/state/data"
TUIC_CONFIG_FILE="$BASE_DIR/tuic.json"
HYSTERIA_CONFIG_FILE="$BASE_DIR/hysteria.yaml"
TUIC_PID_FILE="$RUNTIME_DIR/tuic.pid"
HYSTERIA_PID_FILE="$RUNTIME_DIR/hysteria.pid"
NODES_FILE="$BASE_DIR/no-real-nodes"
CONFIG_FILE="$BASE_DIR/config.json"
PID_FILE="$RUNTIME_DIR/xray.pid"
XRAY_BIN="$TEST_ROOT/no-real-xray"
if [ "${XM_TEST_MAIN_RESTART:-0}" = 1 ]; then XRAY_BIN="$TEST_ROOT/fake-xray"; fi
CLOUDFLARED_BIN="$TEST_ROOT/no-real-cloudflared"
TUIC_BIN="$(readlink -f "$(command -v python3)")"
HYSTERIA_BIN="$TUIC_BIN"
command_exists() { command -v "$1" >/dev/null 2>&1; }
sha256_file() { sha256sum "$1" | awk '{print $1}'; }
print_err() { printf '%s\n' "$*" >&2; }
print_warn() { printf '%s\n' "$*" >&2; }
print_ok() { printf '%s\n' "$*"; }
require_root() { [ "$(id -u)" = 0 ]; }
require_bash4() { :; }
setup_common_traps() { :; }
init_storage() { :; }
sanitize_permissions() {
  if [ -e "$TEST_ROOT/check-sandbox" ]; then
    if (printf broken >>"$TEST_ROOT/marker") 2>/dev/null; then print_err 'sandbox write escaped'; return 1; fi
    printf yes >"$RUNTIME_DIR/sandbox-enforced"
  fi
}
try_acquire_lock() { :; }
release_lock() { printf yes >"$RUNTIME_DIR/lock-released"; }
reconcile_state() { :; }
rotate_log_file() { :; }
close_inherited_lock_fd() { :; }
reapply_net_tune_qdisc() { :; }
ensure_sub() { :; }
singbox_probe_status() { return 2; }
xm_load_all() {
  # shellcheck source=/dev/null
  source "$LIB_DIR/service.sh"
  # shellcheck source=/dev/null
  source "$LIB_DIR/core.sh"
  go_mem_limit_value() { [ "${XM_TEST_MAIN_RESTART:-0}" != 1 ] || printf '96MiB'; }
  go_gc_value() { if [ "$1" = 96MiB ]; then printf '50'; else printf '100'; fi; }
  need_tuic() { [ -f "$TUIC_CONFIG_FILE" ]; }
  need_hysteria() { [ -f "$HYSTERIA_CONFIG_FILE" ]; }
  ensure_tuic_core() { :; }
  ensure_hysteria_core() { :; }
  start_tuic_service() {
    start_aux_one TUIC "$TUIC_BIN" "$TUIC_CONFIG_FILE" "$TUIC_PID_FILE" "$LOG_DIR/tuic.log" json "$TEST_ROOT/udp-fixture.py" __CONFIG__
  }
  start_hysteria_service() {
    start_aux_one Hysteria2 "$HYSTERIA_BIN" "$HYSTERIA_CONFIG_FILE" "$HYSTERIA_PID_FILE" "$LOG_DIR/hysteria.log" yaml "$TEST_ROOT/udp-fixture.py" __CONFIG__
  }
  if [ "${XM_TEST_MAIN_RESTART:-0}" = 1 ]; then
    systemd_available() { return 1; }
    openrc_available() { return 1; }
    ensure_aux_services() { :; }
  fi
}
SH
export XM_DATA_PLANE_USER="$DATA_PLANE_USER" XM_DATA_PLANE_GROUP="$DATA_PLANE_GROUP"
rm -f -- "$DATA_PLANE_DIR/tuic.json"
ln -s "$T/marker" "$DATA_PLANE_DIR/tuic.json"
if "$T/scripts/watchdog.sh" >"$T/watchdog-failure.log" 2>&1; then fail 'watchdog swallowed sidecar failure'; fi
[ -f "$RUNTIME_DIR/lock-released" ] || fail 'watchdog did not complete remaining checks'
tail -n 1 "$RUNTIME_DIR/metrics.jsonl" | jq -e '.aux_ok==0' >/dev/null || fail 'watchdog failure metric'
grep -q 'watchdog: sidecar' "$T/watchdog-failure.log" || { cat "$T/watchdog-failure.log"; fail 'missing watchdog diagnostic'; }
check_marker
rm -- "$DATA_PLANE_DIR/tuic.json"
pass 'actual watchdog reports sidecar failure with nonzero exit, aux_ok=0 and completed cleanup'

if data_plane_setpriv_supported; then
  cat >"$T/fake-xray" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do [ "$arg" != -test ] || exit 0; done
exec python3 "$(dirname "$0")/xray-fixture.py" "$@"
SH
  cat >"$T/xray-fixture.py" <<'PY'
import json, os, pathlib, signal, sys, time
config = sys.argv[sys.argv.index('-c') + 1]
certs = []
def inspect(value):
    if isinstance(value, dict):
        for key, item in value.items():
            if key in ('certificateFile', 'keyFile'):
                assert open(item).read()
                assert not os.access(item, os.W_OK)
                certs.append(item)
            else:
                inspect(item)
    elif isinstance(value, list):
        for item in value: inspect(item)
inspect(json.load(open(config)))
control = pathlib.Path(__file__).parent / 'control' / 'config.json'
print(json.dumps(dict(pid=os.getpid(), uid=os.getuid(), cwd=os.getcwd(), config=config,
    certs=certs, writable=os.access(config, os.W_OK), control_readable=os.access(control, os.R_OK),
    mem=os.getenv('GOMEMLIMIT'), gogc=os.getenv('GOGC'), hup_ignored=signal.getsignal(signal.SIGHUP)==signal.SIG_IGN)), flush=True)
while True: time.sleep(1)
PY
  chmod 0755 "$T/fake-xray"
  chmod 0644 "$T/xray-fixture.py"
  jq -n --arg cert "$CERT_DIR/server.crt" --arg key "$CERT_DIR/server.key" \
    '{inbounds:[{streamSettings:{tlsSettings:{certificates:[{certificateFile:$cert,keyFile:$key}]}}}]}' >"$BASE_DIR/config.json"
  chmod 0600 "$BASE_DIR/config.json"
  await_xray_fixture() {
    local attempt pid
    for ((attempt=0; attempt<50; attempt++)); do
      pid="$(cat "$RUNTIME_DIR/xray.pid" 2>/dev/null || true)"
      if [[ "$pid" =~ ^[1-9][0-9]*$ ]] &&
         tail -n 1 "$LOG_DIR/xray.log" 2>/dev/null | jq -e --argjson pid "$pid" '.pid==$pid' >/dev/null 2>&1; then return 0; fi
      sleep 0.1
    done
    cat "$LOG_DIR/xray.log" >&2
    return 1
  }
  for cycle in 1 2; do
    XM_TEST_MAIN_RESTART=1 "$T/scripts/watchdog.sh" >"$T/watchdog-main-$cycle.log" 2>&1 || {
      cat "$T/watchdog-main-$cycle.log"; fail 'standalone main restart failed';
    }
    await_xray_fixture || fail 'standalone Xray fixture did not start'
    tail -n 1 "$LOG_DIR/xray.log" | jq -e --argjson uid "$DATA_PLANE_UID" --arg dir "$DATA_PLANE_DIR" \
      '.uid==$uid and .cwd==$dir and .config==($dir+"/xray.json") and (.certs|length)==2 and
       all(.certs[]; startswith($dir+"/certs/")) and .writable==false and .control_readable==false and
       .mem=="96MiB" and .gogc=="50" and .hup_ignored==true' >/dev/null || fail 'standalone privilege or runtime environment mismatch'
    [ "$(stat -c '%u:%g:%a' "$DATA_PLANE_DIR/xray.json")" = "0:$DATA_PLANE_GID:640" ] || fail 'standalone staged config permissions'
    pid="$(cat "$RUNTIME_DIR/xray.pid")"
    [ "${first_main_pid:-}" != "$pid" ] || fail 'watchdog did not replace killed main process'
    first_main_pid="$pid"
    kill -KILL "$pid"
  done
  rm -- "$RUNTIME_DIR/xray.pid"
  pass 'actual standalone watchdog replaces killed Xray under the data UID using staged config, read-only certificates and Go memory settings'
else
  echo 'SKIP: standalone Xray UID assertion requires util-linux setpriv'
fi

if command_exists systemctl && [ -d /run/systemd/system ] && systemctl show-environment >/dev/null 2>&1; then
  SERVICE_NAME="xm-security-main-${T##*.}"
  WATCHDOG_SERVICE_NAME="xm-security-watchdog-${T##*.}"
  WATCHDOG_TIMER_NAME="$WATCHDOG_SERVICE_NAME.timer"
  WATCHDOG_TARGET="$T/scripts/watchdog.sh"
  SYSTEMD_SERVICE_FILE="$T/generated/$SERVICE_NAME.service"
  SYSTEMD_WATCHDOG_SERVICE_FILE="$T/generated/$WATCHDOG_SERVICE_NAME.service"
  SYSTEMD_WATCHDOG_TIMER_FILE="$T/generated/$WATCHDOG_TIMER_NAME"
  [ "$(service_state)" = 未安装 ] || fail 'real absent systemd unit not recognized'
  service_definition_absent || fail 'real LoadState=not-found not accepted'
  pass 'real systemd missing unit is positively identified for fresh deployment'
  XRAY_BIN=/usr/bin/true
  CONFIG_FILE="$BASE_DIR/no-main-config"
  printf '{"inbounds":[]}\n' >"$CONFIG_FILE"
  (
    systemctl() { :; }
    go_mem_limit_value() { :; }
    go_gc_requested() { return 1; }
    go_gc_value() { printf '100'; }
    manager_env_or_setting() { :; }
    TUIC_CONFIG_FILE="$BASE_DIR/absent-tuic.json"
    HYSTERIA_CONFIG_FILE="$BASE_DIR/absent-hysteria.yaml"
    DATA_PLANE_DIR="$T/absent-state/data"
    create_systemd_units
    [ -f "$DATA_PLANE_DIR/xray.json" ] || fail 'main core configuration was not staged'
    grep -Fxq "User=$DATA_PLANE_USER" "$SYSTEMD_SERVICE_FILE" || fail 'main core user missing'
    [ "$(stat -c '%U:%G:%a' "$DATA_PLANE_DIR/xray.json")" = "root:$DATA_PLANE_GROUP:640" ] || fail 'main staged permissions'
  )
  pass 'Xray-only unit generation stages root-owned main config and drops to the data user'
  (
    systemctl() { :; } # Generation only: never enable a real service/timer.
    go_mem_limit_value() { :; }
    go_gc_requested() { return 1; }
    go_gc_value() { printf '100'; }
    manager_env_or_setting() { :; }
    create_systemd_units
  )
  unit="$WATCHDOG_SERVICE_NAME.service"
  denied="$WATCHDOG_SERVICE_NAME-denied.service"
  UNITS+=("$unit" "$denied")
  cp -- "$SYSTEMD_WATCHDOG_SERVICE_FILE" "/run/systemd/system/$unit"
  sed "/^ReadWritePaths=/c\\ReadWritePaths=\"$BASE_DIR\" \"$LIB_DIR\"" "$SYSTEMD_WATCHDOG_SERVICE_FILE" >"/run/systemd/system/$denied"
  touch "$T/check-sandbox"
  systemctl daemon-reload
  if systemctl start "$denied" >"$T/systemd-denied.log" 2>&1; then fail 'control sandbox unexpectedly staged in read-only data directory'; fi
  [ "$(systemctl show -p ExecMainStatus --value "$denied")" = 1 ] || {
    journalctl -u "$denied" --no-pager -n 25; fail 'control service did not reach watchdog main';
  }
  journalctl -u "$denied" --no-pager -o cat >"$T/systemd-denied-journal.log"
  grep -q 'Read-only file system' "$T/systemd-denied-journal.log" &&
    grep -q 'watchdog: sidecar' "$T/systemd-denied-journal.log" || {
      cat "$T/systemd-denied-journal.log"; fail 'control service did not reproduce read-only staging failure';
    }
  pass 'negative control reproduces sidecar staging failure under strict sandbox without data write path'
  if ! systemctl start "$unit" >"$T/systemd-start.log" 2>&1; then
    journalctl -u "$unit" --no-pager -n 35; fail 'generated strict watchdog failed';
  fi
  binary="$(readlink -f "$(command -v python3)")"
  aux_listener_ready "$TUIC_PID_FILE" "$binary" "$TUIC_PORT" &&
    aux_listener_ready "$HYSTERIA_PID_FILE" "$binary" "$HY_PORT" || fail 'systemd sidecar listeners missing'
  first="$(cat "$TUIC_PID_FILE")"
  [ "$(awk '/^Uid:/ {print $2}' "/proc/$first/status")" = "$DATA_PLANE_UID" ] || fail 'systemd child ran as root'
  kill -KILL "$first"
  if ! systemctl start "$unit" >"$T/systemd-recover.log" 2>&1; then
    journalctl -u "$unit" --no-pager -n 35; fail 'kill-and-recover failed';
  fi
  second="$(cat "$TUIC_PID_FILE")"
  [ "$first" != "$second" ] && aux_listener_ready "$TUIC_PID_FILE" "$binary" "$TUIC_PORT" || fail 'sidecar was not replaced'
  [ "$(systemctl show -p ProtectSystem --value "$unit")" = strict ] || fail 'ProtectSystem was weakened'
  [ -s "$RUNTIME_DIR/sandbox-enforced" ] || fail 'sandbox boundary probe missing'
  check_marker
  check_modes
  tail -n 1 "$RUNTIME_DIR/metrics.jsonl" | jq -e '.aux_ok==1' >/dev/null || fail 'success metric'
  pass 'generated ProtectSystem=strict unit recovers killed UDP sidecar with real UID, ownership and readonly-boundary checks'
else
  echo 'SKIP: live systemd unavailable; permission, process and watchdog behavior tests completed'
fi
printf '\n%d security checks passed\n' "$PASS"
