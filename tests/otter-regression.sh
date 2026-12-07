#!/usr/bin/env bash
# Focused Otter v0.2.7 regression tests. Downloads and servers are local fixtures.
set -Eeuo pipefail
export XM_TEST_MODE=1
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
children=()
cleanup() {
  local pid
  for pid in "${children[@]}"; do kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; done
  rm -rf -- "$T"
}
trap cleanup EXIT
source "$ROOT/metadata/upstream.env"
source "$ROOT/lib/settings.sh"
source "$ROOT/lib/resources.sh"
source "$ROOT/lib/process.sh"
source "$ROOT/lib/otter.sh"
source "$ROOT/lib/node-auto.sh"
BASE_DIR="$T/control"
SETTING_FILE="$T/settings.json"
printf '{}\n' >"$SETTING_FILE"
print_info() { :; }
print_ok() { :; }
print_warn() { printf '%s\n' "$*" >&2; }
print_err() { printf '%s\n' "$*" >&2; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "$3: got <$1>, wanted <$2>"; }
assert_absent() { [ ! -e "$1" ] || fail "unexpected path $1"; }
pass() { printf 'PASS %s\n' "$*"; }

assert_eq "$OTTER_VERSION" 0.2.7 'version pin'
assert_eq "$OTTER_RELEASE_TAG" v0.2.7 'release tag'
assert_eq "${OTTER_STATIC_SHA256[x86_64]}" 712a48b5850cb649c266beba29062f896e2a11589ce635db81ebe65afee4e2dd 'x86_64 static pin'
assert_eq "${OTTER_STATIC_SHA256[aarch64]}" 5e2450b01505574ba14b6ff5f64c3080c2118d1351cd14561a8eb35b64d152ef 'aarch64 static pin'
assert_eq "${OTTER_ARCHIVE_SHA256[x86_64]}" cde6e8c8ca49e40fe47c357482007398eb79231dd393e3ba814cc94821790617 'x86_64 archive pin'
assert_eq "${OTTER_ARCHIVE_SHA256[aarch64]}" cb6b0c8bfa0e750e809e303631aa01a7957864e4235954802eaf23bf3bd9b9ed 'aarch64 archive pin'
[[ "$OTTER_RELEASE_BASE" == */releases/download/v0.2.7 ]] || fail 'upstream URL is not version pinned'
[[ "$OTTER_STATIC_BASE" == */otter-static-0.2.7 ]] || fail 'static URL is not version pinned'
OTTER_RELEASE_BASE=https://fixture.invalid/releases/v0.2.7 \
  OTTER_STATIC_BASE=https://fixture.invalid/static/0.2.7 \
  bash -c 'source "$1"; [[ "$OTTER_RELEASE_BASE" == https://fixture.invalid/releases/v0.2.7 && "$OTTER_STATIC_BASE" == https://fixture.invalid/static/0.2.7 ]]' _ "$ROOT/metadata/upstream.env" || fail 'metadata discarded environment URL overrides'
for arch in x86_64 aarch64; do
  [[ "${OTTER_STATIC_SHA256[$arch]}" =~ ^[a-f0-9]{64}$ ]] || fail "static digest $arch"
  [[ "${OTTER_ARCHIVE_SHA256[$arch]}" =~ ^[a-f0-9]{64}$ ]] || fail "upstream digest $arch"
done
arch_for_digest_test="$(otter_target_arch)"
static_pin="${OTTER_STATIC_SHA256[$arch_for_digest_test]}"
archive_pin="${OTTER_ARCHIVE_SHA256[$arch_for_digest_test]}"
OTTER_TEST_STATIC_SHA256=$(printf 'a%.0s' {1..64})
OTTER_TEST_ARCHIVE_SHA256=$(printf 'b%.0s' {1..64})
assert_eq "$(otter_static_sha256)" "$OTTER_TEST_STATIC_SHA256" 'test-only static digest override'
assert_eq "$(otter_archive_sha256)" "$OTTER_TEST_ARCHIVE_SHA256" 'test-only archive digest override'
assert_eq "$(XM_TEST_MODE=0 otter_static_sha256)" "$static_pin" 'production static digest ignores test override'
assert_eq "$(XM_TEST_MODE=0 otter_archive_sha256)" "$archive_pin" 'production archive digest ignores test override'
assert_eq "${OTTER_STATIC_SHA256[$arch_for_digest_test]}" "$static_pin" 'static production pin unchanged'
assert_eq "${OTTER_ARCHIVE_SHA256[$arch_for_digest_test]}" "$archive_pin" 'archive production pin unchanged'
unset OTTER_TEST_STATIC_SHA256 OTTER_TEST_ARCHIVE_SHA256
pass 'v0.2.7 release URLs and both architecture digests are pinned'

# Use the actual cgroup-aware memory probe with a constrained fixture host.
mkdir -p "$T/proc/self" "$T/fs/sys/fs/cgroup/tenant"
printf 'MemTotal: 4194304 kB\n' >"$T/proc/meminfo"
printf '0::/tenant\n' >"$T/proc/self/cgroup"
printf '1 0 0:1 / /sys/fs/cgroup rw - cgroup2 cgroup rw\n' >"$T/proc/self/mountinfo"
printf '268435456\n' >"$T/fs/sys/fs/cgroup/tenant/memory.max"
printf 'max\n' >"$T/fs/sys/fs/cgroup/memory.max"
export RESOURCE_PROC_ROOT="$T/proc" RESOURCE_FS_ROOT="$T/fs"
assert_eq "$(otter_quic_window_profile)" default 'cgroup 256MiB default profile'
printf '536870912\n' >"$T/fs/sys/fs/cgroup/tenant/memory.max"
assert_eq "$(otter_quic_window_profile)" high '512MiB profile boundary'
printf '536869888\n' >"$T/fs/sys/fs/cgroup/tenant/memory.max"
assert_eq "$(otter_quic_window_profile)" default 'below 512MiB profile boundary'
assert_eq "$(ot_quic_window=high otter_quic_window_profile)" high 'explicit high profile'
assert_eq "$(ot_quic_window=default otter_quic_window_profile)" default 'explicit default profile'
printf '{"ot_quic_window":"high"}\n' >"$SETTING_FILE"
assert_eq "$(otter_quic_window_profile)" high 'saved profile'
assert_eq "$(ot_quic_window=default otter_quic_window_profile)" default 'environment profile precedence'
if ot_quic_window=typo otter_quic_window_profile; then fail 'invalid profile accepted'; fi
printf '{}\n' >"$SETTING_FILE"
pass 'QUIC profile follows effective cgroup memory, threshold and explicit override'

DIR="$T/config"
mkdir -p "$DIR"
printf '\060\003\002\001\000' >"$DIR/server.crt"
printf fixture >"$DIR/server.key"
otter_write_server_toml "$DIR" 24444 'a"b\c' 1 default
python3 - "$DIR/server.toml" <<'PY'
import sys,tomllib
with open(sys.argv[1],'rb') as f: c=tomllib.load(f)
assert c['enable_quic'] and c['listen_quic']=='0.0.0.0:24444'
assert c['token']=='a"b\\c'
assert [c[k] for k in ('quic_stream_receive_window_bytes','quic_receive_window_bytes','quic_send_window_bytes')]==[8388608,33554432,16777216]
PY
otter_write_server_toml "$DIR" 24444 token 0 high
python3 - "$DIR/server.toml" <<'PY'
import sys,tomllib
with open(sys.argv[1],'rb') as f: c=tomllib.load(f)
assert c['enable_quic'] is False and c['listen_quic']==''
assert [c[k] for k in ('quic_stream_receive_window_bytes','quic_receive_window_bytes','quic_send_window_bytes')]==[16777216,67108864,33554432]
PY
pass 'server TOML emits validated v0.2.7 default/high windows and TCP-only mode'

CUSTOM=$'香港 "A"\\B #50%\tEdge'
otter_write_invitation "$DIR" '[2001:db8::1]:24444' www.apple.com 't"\x' 0 "$CUSTOM"
LINK="$(otter_link_from_invitation "$DIR")"
python3 - "$DIR/invitation.json" "$LINK" "$CUSTOM" <<'PY'
import base64,json,sys
p,link,name=sys.argv[1:]
inv=json.load(open(p))
assert inv['name']==name and inv['enable_quic'] is False
assert inv['certificate']=='MAMCAQA=' and inv['server']=='[2001:db8::1]:24444'
payload,fragment=link.removeprefix('otter://').split('#',1)
assert '=' not in payload and '+' not in payload and '/' not in payload
assert json.loads(base64.urlsafe_b64decode(payload+'='*(-len(payload)%4)))==inv
assert fragment=='香港%20"A"\\B%20%2350%25%09Edge',fragment
PY
before="$(cat "$DIR/invitation.json")"
if otter_write_invitation "$DIR" host:443 sni token 1 '   '; then fail 'blank name accepted'; fi
assert_eq "$(cat "$DIR/invitation.json")" "$before" 'invalid name preserves invitation'
otter_write_invitation "$DIR" host:443 sni.example token 1
jq -e '(has("name")|not) and (has("enable_quic")|not)' "$DIR/invitation.json" >/dev/null
[[ "$(otter_link_from_invitation "$DIR")" == *'#sni.example' ]] || fail 'SNI fallback fragment'
assert_eq "$(otter_resolve_node_name sni.example '')" sni.example 'SNI display name fallback'
assert_eq "$(otter_resolve_node_name sni.example HK)" HK-Otter 'generic name prefix'
assert_eq "$(ot_name='  Custom #  ' otter_resolve_node_name sni.example HK)" 'Custom #' 'explicit trimmed name'
if ot_name='   ' otter_resolve_node_name sni.example HK; then fail 'blank explicit ot_name accepted'; fi
printf '{"ot_name":"Saved name"}\n' >"$SETTING_FILE"
assert_eq "$(otter_resolve_node_name sni.example HK)" 'Saved name' 'saved name'
assert_eq "$(ot_name=Environment otter_resolve_node_name sni.example HK)" Environment 'environment name precedence'
printf '{}\n' >"$SETTING_FILE"
pass 'v0.2.7 invitations preserve custom names, credentials, certificate and fragment escaping'

# Exercise auto_add_otter without requiring a real server or generic name helper.
generate_tag() { printf otter-auto; }
otter_new_token() { printf auto-token; }
manager_env_or_setting() {
  case "$1" in direct_host) printf '2001:db8::42' ;; *) env_var "$1" ;; esac
}
auto_save_node() { printf '%s\n' "$2" >"$T/auto-node.json"; }
get_public_ip() { fail 'unexpected public IP lookup'; }
export ENV_NAME=machine
OTTER_DEFAULT_SNI=www.apple.com
ot_name='My Otter #1' auto_add_otter 24444
jq -e '.name=="My Otter #1" and .otter_advertise=="[2001:db8::42]:24444"' "$T/auto-node.json" >/dev/null
jq -e '.name=="My Otter #1"' "$(otter_node_file otter-auto invitation.json)" >/dev/null
pass 'automatic Otter creation wires custom name and bracketed IPv6 advertise address'

# Refresh an existing node without changing any authentication/certificate data.
REFRESH_DIR="$(otter_node_dir historical)"
mkdir -p "$REFRESH_DIR"
cp "$DIR/server.crt" "$REFRESH_DIR/server.crt"
cp "$DIR/server.key" "$REFRESH_DIR/server.key"
otter_write_server_toml "$REFRESH_DIR" 24444 stable-token 0 default
printf '# custom option\nallow_private_targets = true\n[extra]\npolicy = "kept"\n' >>"$REFRESH_DIR/server.toml"
otter_write_invitation "$REFRESH_DIR" '[2001:db8::1]:24444' sni.example stable-token 0
printf 'stable-token\n' >"$REFRESH_DIR/token"
identity_before="$(jq -c '{server,server_name,token,certificate,enable_quic}' "$REFRESH_DIR/invitation.json")"
cert_before="$(sha256sum "$REFRESH_DIR/server.crt")"
key_before="$(sha256sum "$REFRESH_DIR/server.key")"
node_value() { case "$2" in tls_server) printf sni.example ;; name) printf 'Historical name' ;; esac; }
ot_quic_window=high otter_refresh_node historical
assert_eq "$(jq -c '{server,server_name,token,certificate,enable_quic}' "$REFRESH_DIR/invitation.json")" "$identity_before" 'refresh preserves invitation identity'
assert_eq "$(sha256sum "$REFRESH_DIR/server.crt")" "$cert_before" 'refresh preserves certificate'
assert_eq "$(sha256sum "$REFRESH_DIR/server.key")" "$key_before" 'refresh preserves private key'
assert_eq "$(cat "$REFRESH_DIR/token")" stable-token 'refresh preserves saved token'
jq -e '.name=="Historical name"' "$REFRESH_DIR/invitation.json" >/dev/null
python3 - "$REFRESH_DIR/server.toml" <<'PY'
import sys,tomllib
with open(sys.argv[1],'rb') as f:c=tomllib.load(f)
assert c['token']=='stable-token' and c['enable_quic'] is False
assert c['allow_private_targets'] and c['extra']['policy']=='kept'
assert c['quic_stream_receive_window_bytes']==16777216
assert 'quic_stream_receive_window_bytes' not in c['extra']
PY
pass 'existing-node refresh preserves credentials, certificates, TCP-only mode and custom config'

if ! command -v cc >/dev/null 2>&1; then printf 'SKIP native upgrade fixtures (cc missing)\n'; exit 0; fi
mkdir -p "$(otter_bin_dir)" "$T/fixture"
cat >"$T/fixture/server.c" <<'C'
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#ifndef VERSION
#define VERSION "0.2.7"
#endif
int main(int argc,char **argv) {
  if(argc==2 && strcmp(argv[1],"--version")==0){printf("otter-server %s\n",VERSION);return 0;}
  sleep(180);return 0;
}
C
cc "$T/fixture/server.c" -DVERSION='"0.2.6"' -o "$(otter_server_bin)"
cc "$T/fixture/server.c" -o "$T/fixture/new-server"
cc "$T/fixture/server.c" -DVERSION='"0.2.70"' -o "$T/fixture/wrong-server"
arch="$(otter_target_arch)"
OTTER_TEST_STATIC_SHA256="$(otter_sha256_file "$T/fixture/new-server")"
DOWNLOAD_PAYLOAD="$T/fixture/new-server"
CURL_FAIL=0
curl() {
  local output=''
  while [ "$#" -gt 0 ]; do
    case "$1" in -o) output="$2"; shift 2 ;; *) shift ;; esac
  done
  printf 'download\n' >>"$T/downloads"
  [ "$CURL_FAIL" = 0 ] || return 22
  cp -- "$DOWNLOAD_PAYLOAD" "$output"
}
old_inode="$(stat -c %i "$(otter_server_bin)")"
"$(otter_server_bin)" run --config "$DIR/server.toml" & live=$!; children+=("$live")
sleep .1
birth="$(managed_proc_birth "$live")"
: >"$(otter_server_bin).static"
otter_install_binary
assert_eq "$("$(otter_server_bin)" --version)" 'otter-server 0.2.7' 'existing 0.2.6 binary replaced'
[ "$(stat -c %i "$(otter_server_bin)")" != "$old_inode" ] || fail 'binary was overwritten in place'
assert_eq "$(managed_proc_birth "$live")" "$birth" 'running old server survives replacement'
managed_proc_exe "$live" "$(otter_server_bin)" || fail 'old inode process loses ownership'
otter_binary_pin_matches || fail 'valid receipt does not match bytes'
otter_binary_is_static || fail 'static receipt not recognized'
assert_eq "$(wc -l <"$T/downloads")" 1 'initial download count'
otter_install_binary
assert_eq "$(wc -l <"$T/downloads")" 1 'verified receipt skips repeated download'
pass '0.2.6 upgrades atomically, live process survives and receipt prevents repeat downloads'

# A partial/corrupt response, valid hash of the wrong version, and failed rename
# each retain the complete prior executable and receipt.
saved_hash="$(otter_sha256_file "$(otter_server_bin)")"
cp "$(otter_binary_receipt)" "$T/saved-receipt"
printf corrupted >"$T/fixture/corrupt"
DOWNLOAD_PAYLOAD="$T/fixture/corrupt"
rm "$(otter_binary_receipt)"
if otter_install_binary; then fail 'corrupt static download accepted'; fi
assert_eq "$(otter_sha256_file "$(otter_server_bin)")" "$saved_hash" 'corrupt response preserves binary'
DOWNLOAD_PAYLOAD="$T/fixture/wrong-server"
OTTER_TEST_STATIC_SHA256="$(otter_sha256_file "$DOWNLOAD_PAYLOAD")"
if otter_install_binary; then fail 'substring 0.2.70 accepted as 0.2.7'; fi
assert_eq "$(otter_sha256_file "$(otter_server_bin)")" "$saved_hash" 'wrong version preserves binary'
DOWNLOAD_PAYLOAD="$T/fixture/new-server"
OTTER_TEST_STATIC_SHA256="$saved_hash"
cp "$T/saved-receipt" "$(otter_binary_receipt)"
printf '\n' >>"$(otter_server_bin)"
if otter_binary_pin_matches; then fail 'tampered installed bytes accepted'; fi
otter_install_binary
assert_eq "$(otter_sha256_file "$(otter_server_bin)")" "$saved_hash" 'tampered binary repaired'
[ -z "$(find "$(otter_bin_dir)" -name '.otter-install.*' -print -quit)" ] || fail 'installer staging directory leaked'
assert_eq "$(managed_proc_birth "$live")" "$birth" 'failed upgrades preserve live server'
pass 'checksum, exact version and receipt checks reject corrupt assets and repair tampered bytes'

# Fail the publish rename before bytes change, and the receipt rename after bytes
# change. Both must restore the exact old version without touching its live PID.
DOWNLOAD_PAYLOAD="$T/fixture/new-server"
OTTER_TEST_STATIC_SHA256="$saved_hash"
cp "$T/fixture/wrong-server" "$(otter_server_bin).old-fixture"
command mv -f "$(otter_server_bin).old-fixture" "$(otter_server_bin)"
old_hash="$(otter_sha256_file "$(otter_server_bin)")"
rm -f "$(otter_binary_receipt)"
for failure in binary receipt; do
  FAIL_RENAME="$failure"
  mv() {
    local argc="$#" destination previous source
    destination="${!argc}"; previous=$((argc-1))
    source="${!previous}"
    if [ "$FAIL_RENAME" = binary ] && [ "$destination" = "$(otter_server_bin)" ] && [[ "$source" == */.otter-install.*/otter-server ]]; then
      return 1
    fi
    if [ "$FAIL_RENAME" = receipt ] && [ "$destination" = "$(otter_binary_receipt)" ] && [[ "$source" == */.otter-install.*/receipt ]]; then
      return 1
    fi
    command mv "$@"
  }
  if otter_install_binary; then fail "$failure rename failure accepted"; fi
  assert_eq "$(otter_sha256_file "$(otter_server_bin)")" "$old_hash" "$failure publish failure preserves old binary"
  assert_absent "$(otter_binary_receipt)"
done
unset -f mv
assert_eq "$(managed_proc_birth "$live")" "$birth" 'rename failure preserves running server'
otter_install_binary
pass 'binary or receipt publication failure preserves the old binary and running service'

# Official fallback is explicit and uses the pinned archive digest before extraction.
mkdir -p "$T/archive/otter-proxy-linux-$arch"
cp "$T/fixture/new-server" "$T/archive/otter-proxy-linux-$arch/otter-server"
tar -czf "$T/fixture/upstream.tar.gz" -C "$T/archive" "otter-proxy-linux-$arch"
OTTER_TEST_ARCHIVE_SHA256="$(otter_sha256_file "$T/fixture/upstream.tar.gz")"
DOWNLOAD_PAYLOAD="$T/fixture/upstream.tar.gz"
rm "$(otter_binary_receipt)"
OTTER_ALLOW_UPSTREAM=1 otter_install_binary
grep -Fxq source=upstream "$(otter_binary_receipt)" || fail 'upstream receipt missing'
assert_absent "$(otter_server_bin).static"
otter_binary_pin_matches || fail 'official archive receipt not accepted'
pass 'explicit official fallback verifies archive digest, version and receipt'
