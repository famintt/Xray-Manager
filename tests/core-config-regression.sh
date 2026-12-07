#!/usr/bin/env bash
# Focused checks for config-generation input bounds and batched topology reads.
# TEST_VALUE is consumed indirectly through xhttp_positive_env.
# shellcheck disable=SC2034
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "${ROOT}/lib/render.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "${1}" == "${2}" ]] || fail "${3}: expected [${1}], got [${2}]"; }

TEST_VALUE=0000000000000005
assert_eq 5 "$(xhttp_positive_env TEST_VALUE 30 1 1024)" 'zero-padded value is decimal'
TEST_VALUE=999999999999999999999999999999999999
assert_eq 1024 "$(xhttp_positive_env TEST_VALUE 30 1 1024)" 'large value clamps without arithmetic overflow'
TEST_VALUE=0
assert_eq 1 "$(xhttp_positive_env TEST_VALUE 30 1 1024)" 'zero uses minimum'
TEST_VALUE=invalid
assert_eq 30 "$(xhttp_positive_env TEST_VALUE 30 1 1024)" 'invalid value uses default'

NODES_FILE="$(mktemp)"
CALLS="$(mktemp)"
trap 'rm -f -- "${NODES_FILE}" "${CALLS}"' EXIT
: >"${CALLS}"
node_meta_bulk() {
  printf 'called\n' >>"${CALLS}"
  printf 'one\tvless-reality\t12345\n'
  printf 'two\thy2\t12346\n'
}
node_meta_array() { fail 'topology must not reopen node metadata per entry'; }
iter_node_tags() { fail 'topology must use the bulk metadata reader'; }
rows="$(xray_topology_rows)"
assert_eq $'one\tvless-reality\t12345\ntwo\thy2\t12346' "${rows}" 'topology rows preserved'
assert_eq 1 "$(wc -l <"${CALLS}" | tr -d ' ')" 'topology uses one bulk read'
printf 'PASS core config regression\n'
