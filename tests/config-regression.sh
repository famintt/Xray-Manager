#!/usr/bin/env bash
# Isolated regression: no service commands, network requests, or installed state.
# Settings are consumed indirectly through ${!key} in sourced functions.
# shellcheck disable=SC2034
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/xm-config-test.XXXXXX")"
trap 'rm -rf "${TEST_ROOT}"' EXIT
BASE_DIR="${TEST_ROOT}/base"
SETTING_FILE="${BASE_DIR}/settings.json"
CERT_DIR="${BASE_DIR}/certs"
LOG_DIR="${BASE_DIR}/logs"
RUNTIME_DIR="${BASE_DIR}/runtime"
mkdir -p "${BASE_DIR}" "${CERT_DIR}" "${LOG_DIR}" "${RUNTIME_DIR}"
printf '{}\n' >"${SETTING_FILE}"
# shellcheck source=/dev/null
. "${ROOT}/lib/settings.sh"
# shellcheck source=/dev/null
. "${ROOT}/lib/cert.sh"
# shellcheck source=/dev/null
. "${ROOT}/lib/sub.sh"
command_exists() { command -v "$1" >/dev/null 2>&1; }
ensure_dir_mode() { mkdir -p "$1" && chmod "$2" "$1"; }
generate_hex() { openssl rand -hex "$1"; }
print_err() { printf '%s\n' "$*" >&2; }
print_warn() { printf '%s\n' "$*" >>"${TEST_ROOT}/warnings"; }
print_ok() { :; }
url_encode() { jq -nr --arg s "$1" '$s|@uri'; }
set_setting() {
  jq --arg key "$1" --arg value "$2" '.[$key]=$value' "${SETTING_FILE}" >"${SETTING_FILE}.tmp"
  mv "${SETTING_FILE}.tmp" "${SETTING_FILE}"
}
checks=0
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { checks=$((checks + 1)); }
expect_ok() { local label="$1"; shift; if "$@" >"${TEST_ROOT}/result" 2>&1; then pass; else cat "${TEST_ROOT}/result" >&2; fail "${label}"; fi; }
expect_fail() { local label="$1"; shift; if "$@" >"${TEST_ROOT}/result" 2>&1; then fail "${label} unexpectedly succeeded"; else pass; fi; }
expect_eq() { [ "$1" = "$2" ] || fail "$3: expected [$1], got [$2]"; pass; }
make_cert() {
  local tag="$1" cn="$2" san="${3:-}"
  local -a args=(-x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=${cn}" -keyout "${CERT_DIR}/${tag}.key" -out "${CERT_DIR}/${tag}.crt")
  [ -z "${san}" ] || args+=(-addext "subjectAltName=${san}")
  openssl req "${args[@]}" >/dev/null 2>&1
}

make_cert san cn.example DNS:san.example
make_cert wildcard unused.example 'DNS:*.example.com'
make_cert cn CnOnly.Example
make_cert ip unused.example 'IP:192.0.2.4,IP:2001:db8::4,DNS:dns.example'
make_cert ipcn 192.0.2.4
make_cert uri cn.example 'URI:https://uri.example'
expect_ok 'matching DNS SAN' cert_covers_host "${CERT_DIR}/san.crt" san.example
expect_fail 'CN must not override SAN mismatch' cert_covers_host "${CERT_DIR}/san.crt" cn.example
expect_ok 'case-insensitive DNS' cert_covers_host "${CERT_DIR}/san.crt" SAN.EXAMPLE
expect_ok 'one-label wildcard' cert_covers_host "${CERT_DIR}/wildcard.crt" one.example.com
expect_fail 'wildcard cannot cover base' cert_covers_host "${CERT_DIR}/wildcard.crt" example.com
expect_fail 'wildcard cannot cover multiple labels' cert_covers_host "${CERT_DIR}/wildcard.crt" two.one.example.com
expect_ok 'CN fallback only without SAN' cert_covers_host "${CERT_DIR}/cn.crt" cnonly.example
expect_fail 'non-DNS SAN suppresses CN fallback' cert_covers_host "${CERT_DIR}/uri.crt" cn.example
expect_ok 'IPv4 SAN' cert_covers_host "${CERT_DIR}/ip.crt" 192.0.2.4
expect_ok 'IPv6 SAN canonical equivalence' cert_covers_host "${CERT_DIR}/ip.crt" 2001:0db8:0:0:0:0:0:4
expect_ok 'bracketed IPv6 SAN' cert_covers_host "${CERT_DIR}/ip.crt" '[2001:db8::4]'
expect_fail 'IPv4 mismatch' cert_covers_host "${CERT_DIR}/ip.crt" 192.0.2.5
expect_fail 'IP may not use DNS CN' cert_covers_host "${CERT_DIR}/ipcn.crt" 192.0.2.4
expect_ok 'compressed IPv6 literal syntax' _cert_ipv6_valid '2001:db8::4'
expect_ok 'expanded IPv6 literal syntax' _cert_ipv6_valid '2001:0db8:0:0:0:0:0:4'
expect_ok 'IPv4-mapped IPv6 literal syntax' _cert_ipv6_valid '::ffff:192.0.2.4'
expect_fail 'malformed IPv4 octet' _cert_ipv4_valid 256.0.2.4
expect_fail 'malformed certificate host' cert_covers_host "${CERT_DIR}/ip.crt" '2001:::4'
expect_fail 'multiple IPv6 compression markers' _cert_ipv6_valid '2001::db8::4'
expect_fail 'IPv6 group exceeds 16 bits' _cert_ipv6_valid '2001:db8::10000'
expect_fail 'IPv6 compression cannot omit zero groups' _cert_ipv6_valid '1:2:3:4:5:6:7:8::'
expect_ok 'certificate key pair' validate_certificate_pair "${CERT_DIR}/san.crt" "${CERT_DIR}/san.key"
expect_fail 'mismatched custom key' validate_certificate_pair "${CERT_DIR}/san.crt" "${CERT_DIR}/cn.key"
printf 'not a certificate\n' >"${CERT_DIR}/invalid.crt"
expect_fail 'invalid custom certificate' validate_certificate_pair "${CERT_DIR}/invalid.crt" "${CERT_DIR}/san.key"
expect_ok 'custom certificate mismatch requests insecure' cert_needs_insecure custom "${CERT_DIR}/san.crt" cn.example
expect_fail 'matching custom certificate does not request insecure' cert_needs_insecure custom "${CERT_DIR}/san.crt" san.example
printf 'PASS certificate matching and failure paths\n'

unset -v sub_token sub_report_token sub_read_token SUB_REPORT_TOKEN SUB_READ_TOKEN || true
printf '%s\n' '{"sub_token":"LeGaCy-CaSe","sub_report_token":"WrItE-CaSe","sub_read_token":"ReAd-CaSe"}' >"${SETTING_FILE}"
expect_eq WrItE-CaSe "$(sub_report_token)" 'settings report token case preserved'
expect_eq ReAd-CaSe "$(sub_read_token)" 'settings read token case preserved'
expect_ok 'different settings tokens are split' sub_token_is_split
sub_report_token='EnvWrItE'; sub_read_token='EnvReAd'
expect_eq EnvWrItE "$(sub_report_token)" 'lowercase env write token priority'
expect_eq EnvReAd "$(sub_read_token)" 'lowercase env read token priority'
expect_ok 'different lowercase env tokens are split' sub_token_is_split
sub_read_token='EnvWrItE'
expect_fail 'same nonempty tokens are not split' sub_token_is_split
unset -v sub_report_token sub_read_token
printf '%s\n' '{"sub_token":"LeGaCy-CaSe"}' >"${SETTING_FILE}"
SUB_REPORT_TOKEN='WrongUppercase'; SUB_READ_TOKEN='OtherUppercase'
expect_eq LeGaCy-CaSe "$(sub_report_token)" 'uppercase variable name must not override actual config'
expect_eq LeGaCy-CaSe "$(sub_read_token)" 'legacy read fallback preserves case'
expect_fail 'legacy shared token is not split' sub_token_is_split
unset -v SUB_REPORT_TOKEN SUB_READ_TOKEN
sub_read_token='OnlyReAd'
expect_ok 'mixed legacy writer and distinct reader' sub_token_is_split
unset -v sub_read_token
printf 'PASS effective token sources and case preservation\n'

printf '{}\n' >"${SETTING_FILE}"
unset -v sub_domain sub_allow_http sub_http_allowed_hosts || true
expect_eq 'https://example.com' "$(sub_validate_base_url example.com/)" 'implicit HTTPS and trailing slash'
expect_eq 'https://example.com:8443/base' "$(sub_validate_base_url HTTPS://ExAmPlE.Com:8443/base/)" 'canonical host scheme and base path'
expect_ok 'HTTPS IPv4' sub_validate_base_url https://192.0.2.1:443
expect_ok 'HTTPS IPv6' sub_validate_base_url 'https://[2001:db8::1]:8443/base'
expect_ok 'HTTPS IPv4 mapped IPv6' sub_validate_base_url 'https://[::ffff:192.0.2.1]'
for bad in '' 'http://example.com' 'http://127.0.0.1:8080' 'ftp://example.com' 'https://user:pass@example.com' 'https://example.com?token=x' 'https://example.com#fragment' 'https://example.com:' 'https://example.com:0' 'https://example.com:65536' 'https://example.com:abc' 'https://bad..example' 'https://-bad.example' 'https://bad_.example' 'https://999.1.1.1' 'https://127.00.0.1' 'https://[::1:]' 'https://[1:2:3]' 'https://[:::1]' 'https://[2001::1::2]' 'https://[::1]evil' 'https://example.com/a/../b' 'https://example.com/%2fadmin' 'https://example.com/%2e%2e' 'https://example.com/%' 'https://example.com\evil' 'https://exa mple.com' $'https://example.com\r' $'https://example.com\n' $'https://exam\tple.com' $'https://example.com/\001'; do
  expect_fail "invalid URL ${bad}" sub_validate_base_url "${bad}"
done
sub_domain=$'https://example.com\n'
expect_fail 'raw environment trailing newline must not disappear' sub_worker_base
unset -v sub_domain
printf '%s\n' '{"sub_domain":"https://example.com\r\n"}' >"${SETTING_FILE}"
expect_fail 'raw saved CRLF must not disappear' sub_worker_base
printf '{}\n' >"${SETTING_FILE}"
sub_allow_http=1
expect_fail 'HTTP switch alone is insufficient' sub_validate_base_url http://127.0.0.1:8080
sub_http_allowed_hosts='127.0.0.1, ::1, legacy.example'
expect_ok 'explicit loopback HTTP exception' sub_validate_base_url http://127.0.0.1:8080/base
expect_ok 'explicit IPv6 HTTP exception' sub_validate_base_url 'http://[::1]:8080/base'
expect_ok 'explicit exact public HTTP exception' sub_validate_base_url http://legacy.example
expect_fail 'HTTP allowlist does not match suffix' sub_validate_base_url http://legacy.example.evil
sub_allow_http=0
expect_fail 'allowlist alone is insufficient' sub_validate_base_url http://legacy.example
unset -v sub_allow_http sub_http_allowed_hosts
printf 'PASS strict URLs and explicit HTTP exception\n'

printf '{}\n' >"${SETTING_FILE}"
unset -v sub_machine name || true
name="My Node 中文 / O'Brien"
id="$(sub_machine_id)"
[[ "${id}" =~ ^xm-[0-9a-f]{32}$ ]] || fail 'machine ID format'; pass
expect_eq "${id}" "$(sub_machine_id)" 'identity persists'
expect_eq "${id}" "$(sub_machine)" 'new routes use identity'
expect_eq "${name}" "$(sub_machine_display_name)" 'display name unmodified'
expect_eq 600 "$(stat -c '%a' "$(sub_machine_identity_file)")" 'identity permissions'
expect_eq 700 "$(stat -c '%a' "$(sub_dir)")" 'identity directory permissions'
name='Renamed Display'
expect_eq "${id}" "$(sub_machine_id)" 'display rename does not rotate ID'
expect_eq "${id}" "$(sub_machine)" 'display rename does not rename route'
expect_eq 'Renamed Display' "$(sub_machine_display_name)" 'current display retained'
BASE_DIR="${TEST_ROOT}/legacy"; mkdir -p "${BASE_DIR}"
SETTING_FILE="${BASE_DIR}/settings.json"
printf '%s\n' '{"sub_machine":"Old-Legacy-Key"}' >"${SETTING_FILE}"
legacy_id="$(sub_machine_id)"
expect_eq old-legacy-key "$(sub_machine)" 'existing route retained'
expect_eq old-legacy-key "$(sub_machine_legacy_key)" 'legacy mapping recorded'
printf '{}\n' >"${SETTING_FILE}"
expect_eq old-legacy-key "$(sub_machine)" 'legacy route survives setting cleared during reinstall'
expect_eq "${legacy_id}" "$(sub_machine_id)" 'legacy machine keeps independent persistent identity'
BASE_DIR="${TEST_ROOT}/parallel"; mkdir -p "${BASE_DIR}"
SETTING_FILE="${BASE_DIR}/settings.json"; printf '{}\n' >"${SETTING_FILE}"
pids=()
for i in 1 2 3 4 5 6 7 8; do
  (sub_machine_id; printf '\n') >"${TEST_ROOT}/id.${i}" &
  pids+=("$!")
done
for pid in "${pids[@]}"; do wait "${pid}" || fail 'concurrent identity creation failed'; done
expect_eq 1 "$(cat "${TEST_ROOT}"/id.* | sort -u | wc -l | tr -d ' ')" 'concurrent identity converges'
BASE_DIR="${TEST_ROOT}/corrupt"; mkdir -p "${BASE_DIR}/sub"
SETTING_FILE="${BASE_DIR}/settings.json"; printf '{}\n' >"${SETTING_FILE}"
printf 'bad-json\n' >"$(sub_machine_identity_file)"
expect_fail 'corrupt identity does not silently regenerate' sub_machine_id
expect_eq bad-json "$(cat "$(sub_machine_identity_file)")" 'corrupt identity preserved for recovery'
printf 'PASS private persistent identity, concurrency, and legacy mapping\n'

BASE_DIR="${TEST_ROOT}/report"; mkdir -p "${BASE_DIR}"
SETTING_FILE="${BASE_DIR}/settings.json"; printf '{}\n' >"${SETTING_FILE}"
sub_domain=https://worker.example
sub_report_token='WrItE-Token'; sub_read_token='ReAd-Token'
sub_file() { printf '%s/content.txt' "$(sub_dir)"; }
sub_links_file() { printf '%s/links.txt' "$(sub_dir)"; }
ensure_dir_mode "$(sub_dir)" 700
printf 'ZmFrZQ==\n' >"$(sub_file)"; printf 'vless://fake\n' >"$(sub_links_file)"
curl() {
  local output='' header='' arg
  while [ "$#" -gt 0 ]; do
    arg="$1"; shift
    case "${arg}" in -o) output="$1"; shift ;; -H) header="$1"; shift ;; esac
  done
  cat "${header#@}" >"${TEST_ROOT}/sent-headers"
  if [ -n "${worker_fixture:-}" ]; then printf '%s' "$worker_fixture" >"$output"
  else jq -n --arg hash "$(tr -d '[:space:]' <"$(sub_file)" | sha256sum | awk '{print $1}')" '{ok:true,changed:true,nodes:1,manual:false,hash:$hash}' >"$output"; fi
  printf 200
}
expect_ok 'mocked report succeeds' sub_report
expect_ok 'write token used only in header' grep -Fx 'Authorization: Bearer WrItE-Token' "${TEST_ROOT}/sent-headers"
expect_ok 'read token used in URL' grep -F '/ReAd-Token' "$(sub_url_file)"
expect_fail 'write token absent from URL' grep -F WrItE-Token "$(sub_url_file)"
worker_fixture='{"ok":false}'
expect_fail 'HTTP200 without valid receipt rejected' sub_report
worker_fixture="$(jq -n --arg hash "$(tr -d '[:space:]' <"$(sub_file)" | sha256sum | awk '{print $1}')" '{ok:true,changed:false,manual:false,hash:$hash}')"
expect_ok 'unchanged Worker receipt may omit nodes' sub_report
valid_worker_fixture="$worker_fixture"
receipt_state_before="$(sha256sum "$SETTING_FILE" "$(sub_url_file)")"
worker_fixture="$valid_worker_fixture
$valid_worker_fixture"
expect_fail 'multiple Worker receipt documents rejected' sub_report
worker_fixture="$(printf '%s' "$valid_worker_fixture" | jq '.hash="wrong"')"
expect_fail 'receipt must acknowledge exact uploaded payload' sub_report
worker_fixture="$(printf '%s' "$valid_worker_fixture" | jq '.changed=true')"
expect_fail 'changed receipt requires node count' sub_report
worker_fixture="$(printf '%s' "$valid_worker_fixture" | jq '.nodes=-1')"
expect_fail 'negative receipt node count rejected' sub_report
worker_fixture="$(printf '%s' "$valid_worker_fixture" | jq '.nodes=1.5')"
expect_fail 'fractional receipt node count rejected' sub_report
worker_fixture="$(printf '%s' "$valid_worker_fixture" | jq '.manual="false"')"
expect_fail 'manual receipt flag must be a boolean' sub_report
expect_eq "$receipt_state_before" "$(sha256sum "$SETTING_FILE" "$(sub_url_file)")" 'invalid receipts preserve successful local state'
worker_fixture="$(printf '%s' "$valid_worker_fixture" | jq '.manual=true')"
expect_fail 'manual override is explicitly reported as incomplete' sub_report
unset worker_fixture
printf 'PASS mocked Worker report token separation\n'
printf 'PASS %s shell configuration checks\n' "${checks}"
node "${ROOT}/tests/frontend-regression.js"
