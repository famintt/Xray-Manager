#!/usr/bin/env bash
# Isolated health-probe checks: no real sockets, services or node state writes.
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "${ROOT}/lib/network.sh"
T="$(mktemp -d)"
trap 'rm -rf -- "${T}"' EXIT
NODES_FILE="${T}/nodes.json"
printf '{}\n' >"${NODES_FILE}"
EVENTS="${T}/events"
READS="${T}/reads"
: >"${EVENTS}"; : >"${READS}"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "${1}" == "${2}" ]] || fail "${3}: expected [${1}], got [${2}]"; }
node_meta_bulk() { printf 'read\n' >>"${READS}"; printf '%s\n' "${ROWS}"; }
node_value() { fail 'health probes must not invoke per-node JSON lookups'; }
iter_node_tags() { fail 'health probes must use batched metadata'; }
probe_tcp_port() {
  printf 'start %s %s %s\n' "${BASHPID}" "${2}" "${3}" >>"${EVENTS}"
  sleep 0.02
  printf 'end %s %s\n' "${BASHPID}" "${2}" >>"${EVENTS}"
  [[ "${2}" == "${HEALTHY_PORT:-}" ]]
}
udp_port_binding_alive() { [[ "${1}" == 25001 ]]; }

ROWS=$'a\tvless-reality\t25000\nsidecar\thy2\t25001\nother\totter\t25002'
assert_eq 1 "$(tcp_probeable_node_count)" 'only TCP protocols count'
assert_eq 1 "$(udp_node_count)" 'only QUIC protocols count'
any_udp_port_bound || fail 'UDP binding lookup failed'
assert_eq 3 "$(wc -l <"${READS}" | tr -d ' ')" 'one metadata read per count/binding call'

ROWS=''
for ((n=1; n<=37; n++)); do ROWS+="$(printf 'node%s\tvless-reality\t%s\n' "${n}" "$((25000 + n))")"$'\n'; done
XM_PROBE_MAX_PARALLEL=4 XM_PROBE_TIMEOUT_S=0.2
if any_node_port_alive; then fail 'dead TCP ports reported healthy'; fi
awk '
  $1=="start" {active++; if(active>max) max=active; started++}
  $1=="end" {active--; ended++}
  END {exit !(started==37 && ended==37 && active==0 && max<=4 && max>1)}
' "${EVENTS}" || fail 'TCP probes exceeded concurrency bound or left children unfinished'
if jobs -pr | grep -q .; then fail 'probe children still running after return'; fi
if grep '^start ' "${EVENTS}" | grep -qv ' 0.2$'; then fail 'fractional probe timeout changed'; fi

: >"${EVENTS}"
HEALTHY_PORT=25001
any_node_port_alive || fail 'healthy TCP port missed'
assert_eq 4 "$(grep -c '^start ' "${EVENTS}")" 'success stops launching later probe batches'
assert_eq 4 "$(grep -c '^end ' "${EVENTS}")" 'success still reaps the whole active batch'
if jobs -pr | grep -q .; then fail 'probe children still running after success'; fi

XM_PROBE_PARALLEL=0
: >"${EVENTS}"
any_node_port_alive || fail 'serial probe compatibility failed'
assert_eq 1 "$(grep -c '^start ' "${EVENTS}")" 'serial probes stop at first healthy port'
ROWS=$'only-udp\thy2\t25001'
status=0
singbox_probe_status || status=$?
assert_eq 2 "${status}" 'UDP-only deployments retain not-applicable status'
printf 'PASS network probe regression\n'
