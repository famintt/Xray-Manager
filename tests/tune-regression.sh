#!/usr/bin/env bash
# Run with: bash tests/tune-regression.sh
# All values and writes are file-backed mocks. No real sysctl, ip, tc, or
# modprobe invocation is permitted. Temporary I/O stays on native Linux storage.
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LIB_SOURCE="${NET_TUNE_TEST_LIB:-$SCRIPT_DIR/../lib/tune.sh}"
for dependency in bash jq sha256sum mktemp stat find sort xargs timeout; do
  command -v "$dependency" >/dev/null || { printf 'Missing dependency: %s\n' "$dependency" >&2; exit 2; }
done
[[ -f "$LIB_SOURCE" ]] || { printf 'Missing library: %s\n' "$LIB_SOURCE" >&2; exit 2; }
TMP_PARENT="$(cd -- "${NET_TUNE_TEST_TMPDIR:-/tmp}" && pwd -P)"
case "$TMP_PARENT" in /mnt | /mnt/*) printf 'Use native Linux temporary storage, not /mnt.\n' >&2; exit 2 ;; esac
RUN_DIR="$(mktemp -d "$TMP_PARENT/net-tune-regression.XXXXXX")"
cleanup() {
  if [[ "${NET_TUNE_TEST_KEEP_TMP:-0}" == 1 ]]; then
    printf 'Retained test fixtures: %s\n' "$RUN_DIR"
  else
    rm -rf -- "$RUN_DIR"
  fi
}
trap cleanup EXIT
cp -- "$LIB_SOURCE" "$RUN_DIR/tune-under-test.sh"
chmod 0400 "$RUN_DIR/tune-under-test.sh"
LIB_HASH="$(sha256sum "$RUN_DIR/tune-under-test.sh" | cut -d ' ' -f 1)"
unset XM_TEST_MODE

fail() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-values differ}: expected=[$1] actual=[$2]"; }
assert_contains() { grep -Fq -- "$2" "$1" || fail "missing text [$2] in $1"; }
assert_json() { jq -e "$1" "$EXPECTED_STATE" >/dev/null || fail "state assertion: $1"; }
assert_no_writes() { [[ ! -s "$WRITES_FILE" ]] || fail 'unexpected mocked kernel write'; }
write_count() { wc -l <"$WRITES_FILE" | tr -d ' '; }
expect_failure() {
  if "$@" >"$CASE_DIR/output/expected-failure.log" 2>&1; then fail "expected nonzero status: $*"; fi
}
manager_env_or_setting() {
  case "$1" in
    go_gc) printf '%s' "${MOCK_GO_GC_SETTING:-}" ;;
    net_tune) printf '%s' "${MOCK_TUNE_SETTING:-}" ;;
    net_tune_buffer_mb) printf '%s' "${MOCK_BUFFER_SETTING:-}" ;;
    net_tune_mtu) printf '%s' "${MOCK_MTU_SETTING:-}" ;;
    *) printf '%s' "${2:-}" ;;
  esac
}
command_exists() { command -v "$1" >/dev/null 2>&1; }
print_info() { :; }
print_ok() { :; }
print_warn() { printf 'warning: %s\n' "$*" >&2; }
print_err() { printf 'error: %s\n' "$*" >&2; }

# Bypass the root-only API gate without elevating the OS process. Only ownership
# queries are paired with the fake uid; mode, link count, and inode checks are real.
id() {
  if [[ "$*" == '-u' ]]; then printf '0\n'; else command id "$@"; fi
}
stat() {
  if [[ "${1:-}" == -c && "${2:-}" == %u ]]; then
    printf '%s\n' "${MOCK_STATE_OWNER:-0}"
  else
    command stat "$@"
  fi
}
lock_owned_by_self() { [[ "${MOCK_LOCK_OWNED:-0}" == 1 ]]; }
acquire_lock() {
  [[ "${MOCK_LOCK_FAILURE:-0}" != 1 ]] || return 1
  printf 'acquire\n' >>"$LOCK_EVENTS"
  MOCK_LOCK_OWNED=1
}
release_lock() {
  printf 'release\n' >>"$LOCK_EVENTS"
  MOCK_LOCK_OWNED=0
}
forbidden() { printf '%s\n' "$*" >>"$VIOLATIONS"; return 90; }
sysctl() {
  if [[ "${1:-}" == -n && "$#" == 2 ]]; then
    if [[ "$2" == net.ipv4.tcp_available_congestion_control ]]; then
      printf '%s\n' "${MOCK_AVAILABLE_CC:-cubic reno bbr}"
    else
      mock_current sysctl "$2"
    fi
  else
    forbidden "real sysctl mutation attempted: $*"
  fi
}
ip() {
  case "$*" in
    'route show default' | '-6 route show default') printf 'default via 192.0.2.1 dev mock0\n' ;;
    '-o link show dev mock0') printf '2: mock0: <UP> mtu %s qdisc cake state UP\n' "$(mock_current mtu mock0)" ;;
    *) forbidden "real ip mutation attempted: $*" ;;
  esac
}
tc() {
  if [[ "$*" == 'qdisc show dev mock0' ]]; then printf '%s\n' "$MOCK_QDISC";
  else forbidden "qdisc mutation attempted: $*"; fi
}
modprobe() { forbidden "module load attempted: $*"; }
# Fault injection targets the atomic commit only; normal tests use real mv.
mv() {
  if [[ "${MOCK_STATE_RENAME_FAIL:-0}" == 1 && "${!#}" == "$EXPECTED_STATE" ]]; then return 73; fi
  command mv "$@"
}
mock_current() {
  local path="$VALUES_DIR/$1:$2"
  [[ -f "$path" ]] || return 1
  cat -- "$path"
}
mock_write() {
  local kind="$1" key="$2" value="$3" item="$1:$2" before after
  before="$(cat -- "$ORIGINAL_DIR/$item")"
  after="$(cat -- "$DESIRED_DIR/$item")"
  if [[ ! -f "$EXPECTED_STATE" ]] || ! jq -e --arg id "$item" --arg kind "$kind" --arg key "$key" \
      --arg before "$before" --arg after "$after" \
      '.format == 1 and (.items|type == "object") and
       .items[$id] == {kind:$kind,key:$key,before:$before,after:$after}' \
      "$EXPECTED_STATE" >/dev/null; then
    forbidden "write before complete original/desired journal: $item=$value"; return 91
  fi
  if [[ "$(command stat -c %a "$EXPECTED_STATE")" != 600 ||
        "$(command stat -c %a "$(dirname -- "$EXPECTED_STATE")")" != 700 ]]; then
    forbidden 'journal permissions were not private before write'; return 92
  fi
  case "$MOCK_PHASE" in
    apply) [[ "$value" == "$after" ]] || { forbidden "wrong apply value: $item=$value"; return 93; } ;;
    restore) [[ "$value" == "$before" ]] || { forbidden "wrong restore value: $item=$value"; return 94; } ;;
    *) forbidden "unknown mock phase: $MOCK_PHASE"; return 95 ;;
  esac
  printf '%s\t%s\t%s\t%s\n' "$MOCK_PHASE" "$kind" "$key" "$value" >>"$WRITES_FILE"
  [[ "${MOCK_WRITE_FAILURE:-}" != "$item" ]] || return 42
  [[ "${MOCK_WRITE_NO_EFFECT:-}" != "$item" ]] || return 0
  printf '%s\n' "$value" >"$VALUES_DIR/$item"
}
add_entry() {
  local kind="$1" key="$2" before="$3" after="$4"
  printf '%s\n' "$before" >"$VALUES_DIR/$kind:$key"
  printf '%s\n' "$before" >"$ORIGINAL_DIR/$kind:$key"
  printf '%s\n' "$after" >"$DESIRED_DIR/$kind:$key"
  printf '%s\t%s\t%s\n' "$kind" "$key" "$after" >>"$PLAN_FILE"
}
legacy_fingerprint() {
  (cd -- "$CASE_DIR/etc"; find . -type f -print0 | sort -z | xargs -0 sha256sum)
}
case_fingerprint() {
  (
    cd -- "$CASE_DIR"
    find . -path ./output -prune -o -type f -print0 | sort -z | xargs -0 sha256sum
    find . -path ./output -prune -o -type d -printf '%P %m\n' | sort
  )
}
fixture() {
  CASE_DIR="$RUN_DIR/$1"
  BASE_DIR="$CASE_DIR/base"
  VALUES_DIR="$CASE_DIR/values"; ORIGINAL_DIR="$CASE_DIR/original"; DESIRED_DIR="$CASE_DIR/desired"
  PLAN_FILE="$CASE_DIR/plan.tsv"; WRITES_FILE="$CASE_DIR/writes.tsv"
  LOCK_EVENTS="$CASE_DIR/locks.log"; VIOLATIONS="$CASE_DIR/violations.log"
  mkdir -p -- "$BASE_DIR" "$VALUES_DIR" "$ORIGINAL_DIR" "$DESIRED_DIR" "$CASE_DIR/output" \
    "$CASE_DIR/etc/sysctl.d" "$CASE_DIR/etc/modules-load.d"
  : >"$PLAN_FILE"; : >"$WRITES_FILE"; : >"$LOCK_EVENTS"; : >"$VIOLATIONS"
  printf 'legacy settings and administrator comments\nnet.core.somaxconn=77\n' \
    >"$CASE_DIR/etc/sysctl.d/98-xray-manager-net-tune-extra.conf"
  printf 'legacy boot settings\nnet.ipv4.tcp_congestion_control=cubic\n' \
    >"$CASE_DIR/etc/sysctl.d/99-xray-manager-net-tune.conf"
  printf 'tcp_bbr\n# retained legacy module request\n' >"$CASE_DIR/etc/modules-load.d/tcp_bbr.conf"
  printf 'sch_fq\n# preserve administrator context\n' >"$CASE_DIR/etc/modules-load.d/sch_fq.conf"
  LEGACY_BEFORE="$(legacy_fingerprint)"
  export NET_TUNE_SYSCTL_FILE="$CASE_DIR/etc/sysctl.d/99-xray-manager-net-tune.conf"
  export NET_TUNE_MEM_KB=131072
  unset NET_TUNE_STATE_DIR XM_TEST_MODE _NET_TUNE_APPLIED
  MOCK_TUNE_SETTING=on; MOCK_MTU_SETTING=''; MOCK_PHASE=apply; MOCK_LOCK_OWNED=0
  MOCK_STATE_OWNER=0; MOCK_STATE_RENAME_FAIL=0; MOCK_LOCK_FAILURE=0
  MOCK_WRITE_FAILURE=''; MOCK_WRITE_NO_EFFECT=''; MOCK_AVAILABLE_CC='cubic reno bbr'
  MOCK_QDISC=$'qdisc cake 8001: root refcnt 2 bandwidth 57Mbit diffserv4 dual-srchost nat nowash ingress split-gso rtt 95ms raw overhead 38 mpu 84\nqdisc ingress ffff: parent ffff:fff1 ----------------'
  # shellcheck source=../lib/tune.sh
  source "$RUN_DIR/tune-under-test.sh"
  eval "$(declare -f net_tune_plan_entries | sed '1s/net_tune_plan_entries/net_tune_original_plan_entries/')"
  net_tune_current() { mock_current "$@"; }
  net_tune_write() { mock_write "$@"; }
  net_tune_plan_entries() { cat -- "$PLAN_FILE"; }
  EXPECTED_STATE="$BASE_DIR/network-tune/state.json"
  add_entry sysctl net.core.somaxconn 128 4096
  add_entry sysctl net.ipv4.tcp_rmem '4096 131072 6291456' '4096 262144 16777216'
  add_entry mtu mock0 1480 1420
}
assert_integrity() {
  [[ ! -s "$VIOLATIONS" ]] || { cat "$VIOLATIONS" >&2; fail 'forbidden call or invalid write ordering'; }
  assert_eq "$LEGACY_BEFORE" "$(legacy_fingerprint)" 'legacy boot files must remain byte-identical'
  assert_eq 0 "$MOCK_LOCK_OWNED" 'lock must be released'
  assert_eq "$(grep -c '^acquire$' "$LOCK_EVENTS" || true)" "$(grep -c '^release$' "$LOCK_EVENTS" || true)" 'balanced locks'
}
assert_all_original() {
  local path
  for path in "$ORIGINAL_DIR"/*; do assert_eq "$(cat "$path")" "$(cat "$VALUES_DIR/${path##*/}")" 'original value restored'; done
}
assert_all_desired() {
  local path
  for path in "$DESIRED_DIR"/*; do assert_eq "$(cat "$path")" "$(cat "$VALUES_DIR/${path##*/}")" 'desired value applied'; done
}

test_dry_runs_without_state() {
  local before
  add_entry sysctl net.test.unsupported ignored 7
  rm -- "$VALUES_DIR/sysctl:net.test.unsupported"
  before="$(case_fingerprint)"
  plan_network_tune >"$CASE_DIR/output/plan.txt"
  assert_eq "$before" "$(case_fingerprint)" 'plan must not create files, journal, or locks'
  assert_contains "$CASE_DIR/output/plan.txt" 'sysctl net.core.somaxconn: 128 -> 4096'
  assert_contains "$CASE_DIR/output/plan.txt" 'sysctl net.test.unsupported: unsupported -> 7'
  apply_network_tune --dry-run >"$CASE_DIR/output/apply-dry.txt"
  apply_network_tune --plan >"$CASE_DIR/output/apply-plan.txt"
  restore_network_tune --dry-run >"$CASE_DIR/output/restore-dry.txt"
  assert_eq "$before" "$(case_fingerprint)" 'all previews must leave the entire fixture unchanged'
  [[ ! -e "$BASE_DIR/network-tune" ]] || fail 'preview created state directory'
}
test_disabled_values() {
  local value before
  before="$(case_fingerprint)"
  for value in '' 0 off no false auto 2 ON YES TRUE 'true ' unsupported; do
    MOCK_TUNE_SETTING="$value"
    if net_tune_requested; then fail "unexpected opt-in: [$value]"; fi
    apply_network_tune
    assert_eq "$before" "$(case_fingerprint)" "disabled value [$value] mutated fixture"
  done
}
test_explicit_opt_in_values() {
  local value
  for value in 1 on yes true; do
    (
      fixture "opt-in-$value"
      MOCK_TUNE_SETTING="$value"
      net_tune_requested || fail "explicit opt-in rejected: $value"
      apply_network_tune
      assert_eq 3 "$(write_count)" 'every explicit opt-in performs changes'
      assert_all_desired
      assert_integrity
    )
  done
}
test_numeric_inputs_are_bounded_and_decimal() {
  NET_TUNE_MEM_KB=000131072
  assert_eq 131072 "$(net_tune_mem_kb)" 'memory override strips leading zeroes'
  assert_eq '2048 4096 8192' "$(net_tune_tcp_mem_pages)" 'memory page values preserve decimal semantics'
  NET_TUNE_MEM_KB=999999999999999999999999999999
  assert_eq '8192 16384 32768' "$(net_tune_tcp_mem_pages)" 'extreme memory override saturates at the documented cap'
  MOCK_BUFFER_SETTING=0000000000002048
  assert_eq 2047 "$(net_tune_buffer_mb)" 'TCP buffer override remains within signed-int sysctl range'
  MOCK_BUFFER_SETTING=0000000000000000
  NET_TUNE_MEM_KB=131072
  assert_eq 16 "$(net_tune_buffer_mb)" 'zero buffer override uses memory-based default'
  unset NET_TUNE_MEM_KB
  effective_memory_kb() { printf '000131072'; }
  assert_eq 131072 "$(net_tune_mem_kb)" 'shared cgroup capacity is preferred to host memory'
  assert_eq 16 "$(net_tune_buffer_mb)" 'cgroup capacity selects small buffer tier'
}
test_relative_state_path_fails_without_hanging() {
  local rc=0
  (
    cd "$CASE_DIR"
    timeout 2 bash -c '
      set -eu
      . "$1"
      BASE_DIR="$2"
      NET_TUNE_STATE_DIR=relative-state
      net_tune_state_prepare
    ' _ "$RUN_DIR/tune-under-test.sh" "$BASE_DIR"
  ) >"$CASE_DIR/output/relative-path.log" 2>&1 || rc=$?
  [[ "$rc" != 0 && "$rc" != 124 && "$rc" != 137 ]] || fail "relative state path must fail promptly (status $rc)"
  [[ ! -e "$CASE_DIR/relative-state" ]] || fail 'relative state path created a directory'
}
test_gc_policy_tracks_the_finite_role_budget() {
  assert_eq 50 "$(go_gc_value 24MiB)" 'small workers collect earlier'
  assert_eq 100 "$(go_gc_value 128MiB)" 'large role keeps default collection target'
  MOCK_GO_GC_SETTING=off
  assert_eq off "$(go_gc_value 24MiB)" 'explicit GC off keeps a finite soft limit'
  assert_eq 100 "$(go_gc_value '')" 'unknown memory limit cannot disable collection'
  assert_eq 100 "$(go_gc_value off)" 'unlimited memory setting cannot disable collection'
  assert_eq 100 "$(go_gc_value 0MiB)" 'zero memory limit cannot disable collection'
}
test_default_state_and_roundtrip() {
  apply_network_tune
  assert_eq "$EXPECTED_STATE" "$(net_tune_state_file)" 'default state path'
  assert_json '.items|length == 3'
  assert_eq "$MOCK_QDISC" "$(jq -r .observed_qdisc "$EXPECTED_STATE")" 'full complex qdisc preserved as observation'
  assert_eq 3 "$(write_count)"
  assert_all_desired
  MOCK_PHASE=restore
  restore_network_tune
  assert_eq 6 "$(write_count)"
  assert_all_original
  [[ ! -e "$EXPECTED_STATE" ]] || fail 'fully restored journal should be removed'
}
test_override_path_with_spaces() {
  NET_TUNE_STATE_DIR="$CASE_DIR/private state override"
  EXPECTED_STATE="$NET_TUNE_STATE_DIR/state.json"
  apply_network_tune
  assert_eq "$EXPECTED_STATE" "$(net_tune_state_file)" 'override state path'
  [[ -f "$EXPECTED_STATE" && ! -e "$BASE_DIR/network-tune" ]] || fail 'override leaked into default state directory'
  MOCK_PHASE=restore
  restore_network_tune
  assert_all_original
}
test_atomic_journal_replacement() {
  local old_json old_inode journal_fd held_json
  net_tune_state_prepare
  old_json="$(cat "$EXPECTED_STATE")"
  old_inode="$(command stat -c %i "$EXPECTED_STATE")"
  exec {journal_fd}<"$EXPECTED_STATE"
  apply_network_tune
  held_json="$(cat <&"$journal_fd")"
  exec {journal_fd}<&-
  assert_eq "$old_json" "$held_json" 'open old journal descriptor must retain the previous complete snapshot'
  [[ "$old_inode" != "$(command stat -c %i "$EXPECTED_STATE")" ]] || fail 'journal was changed in place'
  assert_json '.items|length == 3'
  assert_all_desired
}
test_reapply_is_idempotent() {
  local original_state count
  apply_network_tune
  original_state="$(cat "$EXPECTED_STATE")"; count="$(write_count)"
  apply_network_tune
  assert_eq "$count" "$(write_count)" 'reapply of owned values must avoid redundant writes'
  assert_eq "$original_state" "$(cat "$EXPECTED_STATE")" 'reapply must retain the first before values'
}
test_previews_with_existing_journal() {
  local before
  apply_network_tune
  before="$(case_fingerprint)"
  plan_network_tune >"$CASE_DIR/output/plan.txt"
  apply_network_tune --dry-run >"$CASE_DIR/output/apply-dry.txt"
  restore_network_tune --dry-run >"$CASE_DIR/output/restore-dry.txt"
  assert_eq "$before" "$(case_fingerprint)" 'existing journal and live values must survive all previews unchanged'
  printf 'external-value\n' >"$VALUES_DIR/mtu:mock0"
  before="$(case_fingerprint)"
  expect_failure restore_network_tune --dry-run
  assert_eq "$before" "$(case_fingerprint)" 'conflicting restore preview must be read-only'
}
test_journal_commit_failure_prevents_writes() {
  local before inode
  net_tune_state_prepare
  before="$(cat "$EXPECTED_STATE")"; inode="$(command stat -c %i "$EXPECTED_STATE")"
  MOCK_STATE_RENAME_FAIL=1
  expect_failure apply_network_tune
  assert_no_writes
  assert_all_original
  assert_eq "$before" "$(cat "$EXPECTED_STATE")" 'failed state commit must keep complete old JSON'
  assert_eq "$inode" "$(command stat -c %i "$EXPECTED_STATE")" 'failed state commit must retain old inode'
  [[ -z "$(find "$(dirname "$EXPECTED_STATE")" -name '.state.*' -print)" ]] || fail 'failed commit leaked temporary journal files'
}
test_write_failure_retains_recoverable_record() {
  local variant
  for variant in failure no-effect; do
    (
      fixture "write-$variant"
      : >"$PLAN_FILE"
      printf 'sysctl\tnet.core.somaxconn\t4096\n' >"$PLAN_FILE"
      if [[ "$variant" == failure ]]; then MOCK_WRITE_FAILURE=sysctl:net.core.somaxconn;
      else MOCK_WRITE_NO_EFFECT=sysctl:net.core.somaxconn; fi
      expect_failure apply_network_tune
      assert_json '.items["sysctl:net.core.somaxconn"] == {kind:"sysctl",key:"net.core.somaxconn",before:"128",after:"4096"}'
      assert_eq 128 "$(mock_current sysctl net.core.somaxconn)"
      assert_eq 1 "$(write_count)"
      MOCK_WRITE_FAILURE=''; MOCK_WRITE_NO_EFFECT=''; MOCK_PHASE=restore
      restore_network_tune
      assert_eq 1 "$(write_count)" 'a failed apply left original value, so restore must not write it again'
      [[ ! -e "$EXPECTED_STATE" ]] || fail 'already restored failed-apply record was not removed'
      assert_integrity
    )
  done
}
test_restore_preserves_external_changes() {
  local conflict
  for conflict in sysctl:net.core.somaxconn mtu:mock0; do
    (
      fixture "restore-${conflict//:/-}"
      apply_network_tune
      printf 'administrator-value\n' >"$VALUES_DIR/$conflict"
      MOCK_PHASE=restore
      expect_failure restore_network_tune
      assert_eq administrator-value "$(cat "$VALUES_DIR/$conflict")" 'restore must preserve external value'
      jq -e --arg id "$conflict" '(.items|length == 1) and (.items[$id] != null)' "$EXPECTED_STATE" >/dev/null || fail 'only unresolved record should remain'
      assert_eq 5 "$(write_count)" 'other owned values should still be restored'
      expect_failure restore_network_tune
      assert_eq 5 "$(write_count)" 'repeated conflicting restore must not rewrite values'
      printf '%s\n' "$(cat "$DESIRED_DIR/$conflict")" >"$VALUES_DIR/$conflict"
      restore_network_tune
      assert_eq 6 "$(write_count)"
      assert_all_original
      [[ ! -e "$EXPECTED_STATE" ]] || fail 'resolved conflict left a journal'
      assert_integrity
    )
  done
}
test_already_restored_values_need_no_write() {
  local path
  apply_network_tune
  for path in "$ORIGINAL_DIR"/*; do cp -- "$path" "$VALUES_DIR/${path##*/}"; done
  MOCK_PHASE=restore
  restore_network_tune
  assert_eq 3 "$(write_count)" 'current == before must be treated as already restored'
  [[ ! -e "$EXPECTED_STATE" ]] || fail 'already restored values left journal entries'
}
test_reapply_refuses_ownership_conflicts() {
  local before
  apply_network_tune
  before="$(cat "$EXPECTED_STATE")"
  printf '9001\n' >"$VALUES_DIR/sysctl:net.core.somaxconn"
  expect_failure apply_network_tune
  assert_eq 9001 "$(mock_current sysctl net.core.somaxconn)" 'reapply must preserve outside changes'
  assert_eq "$before" "$(cat "$EXPECTED_STATE")" 'conflict must not replace original ownership record'
  assert_eq 3 "$(write_count)"
  printf '4096\n' >"$VALUES_DIR/sysctl:net.core.somaxconn"
  printf 'sysctl\tnet.core.somaxconn\t8192\n' >"$PLAN_FILE"
  expect_failure apply_network_tune
  assert_eq "$before" "$(cat "$EXPECTED_STATE")" 'new desired value must not overwrite an unrestored original record'
  assert_eq 3 "$(write_count)"
}
test_no_snapshot_keeps_legacy_and_qdisc() {
  local before
  before="$(case_fingerprint)"
  restore_network_tune
  restore_network_tune --dry-run
  reapply_net_tune_qdisc
  assert_eq "$before" "$(case_fingerprint)" 'no snapshot means no guessing, legacy cleanup, qdisc mutation, or state creation'
  assert_no_writes
}
test_unsupported_and_unchanged_values() {
  : >"$PLAN_FILE"
  add_entry sysctl net.test.equal 42 42
  add_entry sysctl net.test.unsupported ignored 7
  rm -- "$VALUES_DIR/sysctl:net.test.unsupported"
  apply_network_tune
  assert_no_writes
  if [[ -f "$EXPECTED_STATE" ]]; then assert_json '.items|length == 0'; fi
  MOCK_PHASE=restore
  restore_network_tune
  assert_no_writes
}
test_real_plan_requires_explicit_mtu_and_available_bbr() {
  local before value
  before="$(case_fingerprint)"
  net_tune_original_plan_entries >"$CASE_DIR/output/default.tsv"
  if grep -q $'^mtu\t' "$CASE_DIR/output/default.tsv"; then fail 'default plan changed MTU'; fi
  if grep -qE '^qdisc|modules-load|sysctl.d' "$CASE_DIR/output/default.tsv"; then fail 'plan included unowned qdisc or boot configuration'; fi
  assert_contains "$CASE_DIR/output/default.tsv" $'sysctl\tnet.core.default_qdisc\tfq'
  assert_contains "$CASE_DIR/output/default.tsv" $'sysctl\tnet.ipv4.udp_rmem_min\t16384'
  assert_contains "$CASE_DIR/output/default.tsv" $'sysctl\tnet.ipv4.udp_wmem_min\t16384'
  assert_contains "$CASE_DIR/output/default.tsv" $'sysctl\tnet.ipv4.tcp_congestion_control\tbbr'
  MOCK_MTU_SETTING=1420
  net_tune_original_plan_entries >"$CASE_DIR/output/mtu.tsv"
  assert_contains "$CASE_DIR/output/mtu.tsv" $'mtu\tmock0\t1420'
  for value in 0 575 9001 auto invalid; do
    MOCK_MTU_SETTING="$value"
    net_tune_original_plan_entries >"$CASE_DIR/output/invalid-mtu.tsv"
    if grep -q $'^mtu\t' "$CASE_DIR/output/invalid-mtu.tsv"; then fail "invalid MTU entered plan: $value"; fi
  done
  MOCK_AVAILABLE_CC='cubic reno'
  net_tune_original_plan_entries >"$CASE_DIR/output/no-bbr.tsv"
  if grep -q 'tcp_congestion_control' "$CASE_DIR/output/no-bbr.tsv"; then fail 'plan attempted unavailable BBR'; fi
  assert_eq "$before" "$(case_fingerprint)" 'real plan must not load modules, mutate legacy files, or create journal'
}
test_unsafe_state_is_rejected_before_write() {
  local variant
  for variant in invalid-json wrong-format wrong-items public-mode wrong-owner symlink hardlink ancestor-symlink; do
    (
      fixture "unsafe-$variant"
      mkdir -p -- "$(dirname "$EXPECTED_STATE")"
      printf '{"format":1,"items":{}}\n' >"$EXPECTED_STATE"
      chmod 0600 "$EXPECTED_STATE"
      case "$variant" in
        invalid-json) printf 'truncated-json\n' >"$EXPECTED_STATE" ;;
        wrong-format) printf '{"format":99,"items":{}}\n' >"$EXPECTED_STATE" ;;
        wrong-items) printf '{"format":1,"items":[]}\n' >"$EXPECTED_STATE" ;;
        public-mode) chmod 0644 "$EXPECTED_STATE" ;;
        wrong-owner) MOCK_STATE_OWNER=42 ;;
        symlink) mv "$EXPECTED_STATE" "$CASE_DIR/victim.json"; ln -s "$CASE_DIR/victim.json" "$EXPECTED_STATE" ;;
        hardlink) ln "$EXPECTED_STATE" "$CASE_DIR/another-link.json" ;;
        ancestor-symlink)
          mkdir "$CASE_DIR/real-state"
          ln -s "$CASE_DIR/real-state" "$CASE_DIR/linked-state"
          NET_TUNE_STATE_DIR="$CASE_DIR/linked-state/child"
          EXPECTED_STATE="$NET_TUNE_STATE_DIR/state.json"
          ;;
      esac
      expect_failure apply_network_tune
      assert_no_writes
      assert_all_original
      assert_integrity
    )
  done
}
test_lock_failure_prevents_state_and_writes() {
  local before
  before="$(case_fingerprint)"; MOCK_LOCK_FAILURE=1
  expect_failure apply_network_tune
  assert_eq "$before" "$(case_fingerprint)" 'failed lock must not mutate values or create state'
  assert_no_writes
}

TESTS=(
  test_dry_runs_without_state test_disabled_values test_explicit_opt_in_values
  test_numeric_inputs_are_bounded_and_decimal test_relative_state_path_fails_without_hanging
  test_gc_policy_tracks_the_finite_role_budget
  test_default_state_and_roundtrip test_override_path_with_spaces
  test_atomic_journal_replacement test_reapply_is_idempotent test_previews_with_existing_journal
  test_journal_commit_failure_prevents_writes test_write_failure_retains_recoverable_record
  test_restore_preserves_external_changes test_already_restored_values_need_no_write
  test_reapply_refuses_ownership_conflicts test_no_snapshot_keeps_legacy_and_qdisc
  test_unsupported_and_unchanged_values test_real_plan_requires_explicit_mtu_and_available_bbr
  test_unsafe_state_is_rejected_before_write test_lock_failure_prevents_state_and_writes
)
passed=0; failed=0
printf 'Network tune library SHA256: %s\n' "$LIB_HASH"
for test_name in "${TESTS[@]}"; do
  # Do not place the subshell in an if/&& list: Bash would disable errexit inside
  # every function under test. Expected failures are checked explicitly instead.
  set +e
  (
    set -Eeuo pipefail
    trap 'printf "Unexpected command failure at line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR
    fixture "$test_name"
    "$test_name"
    assert_integrity
  ) >"$RUN_DIR/$test_name.log" 2>&1
  result=$?
  set -e
  if [[ "$result" == 0 ]]; then
    passed=$((passed + 1)); printf 'ok - %s\n' "$test_name"
  else
    failed=$((failed + 1)); printf 'not ok - %s (exit %s)\n' "$test_name" "$result"
    cat "$RUN_DIR/$test_name.log"
  fi
done
printf '%s passed, %s failed (%s test groups).\n' "$passed" "$failed" "${#TESTS[@]}"
[[ "$failed" == 0 ]]
