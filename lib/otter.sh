#!/usr/bin/env bash
# Otter Proxy 侧车节点（https://github.com/virgo699/otter-proxy）
#
# otter 是自研协议：sing-box / mihomo / xray 都无法作为客户端连接它，所以
# 不能像 tuic/hy2 那样写进入站配置。这里的做法是把上游 otter-server 作为
# 独立侧车进程托管：每个 otter 节点一个配置目录、一份自签证书、一个 token、
# 一个 otter:// 链接，链路生命周期跟随管理器（start/stop/restart/卸载）。
#
# 链接由邀请信息生成，只能被 otter-client 导入；主流客户端不认，因此不会
# 出现在 Clash/sing-box 订阅里（订阅生成会跳过 otter 节点）。

OTTER_VERSION="${OTTER_VERSION:-0.2.7}"
OTTER_RELEASE_TAG="${OTTER_RELEASE_TAG:-v${OTTER_VERSION}}"
OTTER_RELEASE_BASE="${OTTER_RELEASE_BASE:-https://github.com/virgo699/otter-proxy/releases/download/${OTTER_RELEASE_TAG}}"
# 自建静态二进制（musl，无 glibc 依赖）：官方 Release 只有 glibc>=2.34 构建，
# Debian 10/11、CentOS、Alpine 等机器跑不起来。这里优先用我们的静态构建。
OTTER_STATIC_BASE="${OTTER_STATIC_BASE:-https://github.com/famintt/Singbox-Manager/releases/download/otter-static-${OTTER_VERSION}}"
OTTER_DEFAULT_SNI="${OTTER_DEFAULT_SNI:-www.apple.com}"

otter_root_dir() {
  printf '%s\n' "${BASE_DIR}/otter"
}

otter_bin_dir() {
  printf '%s\n' "$(otter_root_dir)/bin"
}

otter_server_bin() {
  printf '%s\n' "$(otter_bin_dir)/otter-server"
}

otter_node_dir() {
  local tag="$1"
  printf '%s/%s\n' "$(otter_root_dir)" "$tag"
}

otter_node_file() {
  local tag="$1" name="$2"
  printf '%s/%s\n' "$(otter_node_dir "$tag")" "$name"
}

otter_service_unit() {
  local tag="$1"
  printf '/etc/systemd/system/otter-%s.service\n' "$tag"
}

otter_binary_ready() {
  otter_binary_pin_matches
}

# 下载并安装 otter-server：优先使用带固定摘要的静态构建；
# 静态构建不可用时按失败关闭策略中止；显式允许时才使用同版本官方固定摘要。
otter_target_arch() {
  case "$(uname -m)" in
  x86_64 | amd64) printf 'x86_64\n' ;;
  aarch64 | arm64) printf 'aarch64\n' ;;
  *) return 1 ;;
  esac
}

otter_static_asset() {
  local arch
  arch="$(otter_target_arch)" || return 1
  printf 'otter-server-linux-%s-musl\n' "$arch"
}

otter_asset_name() {
  local arch
  arch="$(otter_target_arch)" || return 1
  printf 'otter-proxy-linux-%s.tar.gz\n' "$arch"
}

otter_static_sha256() {
  local arch expected
  arch="$(otter_target_arch)" || return 1
  expected="${OTTER_STATIC_SHA256[$arch]:-}"
  if [ "${XM_TEST_MODE:-0}" = 1 ] && [ -n "${OTTER_TEST_STATIC_SHA256:-}" ]; then
    expected="$OTTER_TEST_STATIC_SHA256"
  fi
  [[ "$expected" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
  printf '%s\n' "${expected,,}"
}

otter_archive_sha256() {
  local arch expected
  arch="$(otter_target_arch)" || return 1
  expected="${OTTER_ARCHIVE_SHA256[$arch]:-}"
  if [ "${XM_TEST_MODE:-0}" = 1 ] && [ -n "${OTTER_TEST_ARCHIVE_SHA256:-}" ]; then
    expected="$OTTER_TEST_ARCHIVE_SHA256"
  fi
  [[ "$expected" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
  printf '%s\n' "${expected,,}"
}

otter_binary_receipt() { printf '%s.receipt\n' "$(otter_server_bin)"; }

otter_sha256_file() {
  local result
  result="$(sha256sum "$1" 2>/dev/null | awk '{print $1}')" || return 1
  [[ "$result" =~ ^[a-f0-9]{64}$ ]] || return 1
  printf '%s\n' "$result"
}

otter_candidate_version_matches() {
  local candidate="$1" output
  if command -v timeout >/dev/null 2>&1; then
    output="$(timeout -k 1 10 "$candidate" --version 2>&1)" || return 1
  else
    output="$("$candidate" --version 2>&1)" || return 1
  fi
  printf '%s\n' "$output" | awk -v want="$OTTER_VERSION" '
    {for(i=1;i<=NF;i++){v=$i; sub(/^v/,"",v); if(v==want) found=1}}
    END{exit !found}'
}

otter_binary_pin_matches() {
  local bin receipt arch source asset_sha binary_sha expected actual
  bin="$(otter_server_bin)"; receipt="$(otter_binary_receipt)"
  [ -x "$bin" ] && [ -f "$receipt" ] && [ ! -L "$bin" ] && [ ! -L "$receipt" ] || return 1
  arch="$(otter_target_arch)" || return 1
  grep -Fxq 'schema=1' "$receipt" && grep -Fxq "version=$OTTER_VERSION" "$receipt" &&
    grep -Fxq "arch=$arch" "$receipt" || return 1
  source="$(sed -n 's/^source=//p' "$receipt")"
  asset_sha="$(sed -n 's/^asset_sha256=//p' "$receipt")"
  binary_sha="$(sed -n 's/^binary_sha256=//p' "$receipt")"
  case "$source" in
  static) expected="$(otter_static_sha256)" || return 1 ;;
  upstream) expected="$(otter_archive_sha256)" || return 1 ;;
  *) return 1 ;;
  esac
  [ "$asset_sha" = "$expected" ] && [[ "$binary_sha" =~ ^[a-f0-9]{64}$ ]] || return 1
  [ "$source" != static ] || [ "$binary_sha" = "$expected" ] || return 1
  actual="$(otter_sha256_file "$bin")" || return 1
  [ "$actual" = "$binary_sha" ]
}

otter_binary_is_static() {
  local receipt
  receipt="$(otter_binary_receipt)"
  [ -f "$receipt" ] && [ ! -L "$receipt" ] && grep -Fxq 'source=static' "$receipt"
}

# One same-filesystem rename preserves a live process's open executable inode.
otter_publish_candidate() {
  local candidate="$1" source="$2" arch="$3" asset_sha="$4" stage="$5"
  local bin receipt binary_sha
  bin="$(otter_server_bin)"; receipt="$(otter_binary_receipt)"
  binary_sha="$(otter_sha256_file "$candidate")" || return 1
  printf 'schema=1\nversion=%s\narch=%s\nsource=%s\nasset_sha256=%s\nbinary_sha256=%s\n' \
    "$OTTER_VERSION" "$arch" "$source" "$asset_sha" "$binary_sha" >"$stage/receipt" || return 1
  chmod 0600 "$stage/receipt" || return 1
  [ ! -e "$bin" ] || cp -p -- "$bin" "$stage/old-binary" || return 1
  [ ! -e "$receipt" ] || cp -p -- "$receipt" "$stage/old-receipt" || return 1
  mv -fT -- "$candidate" "$bin" || return 1
  if ! mv -fT -- "$stage/receipt" "$receipt"; then
    if [ -f "$stage/old-binary" ]; then mv -fT -- "$stage/old-binary" "$bin" || return 1
    else rm -f -- "$bin" || return 1; fi
    if [ -f "$stage/old-receipt" ]; then mv -fT -- "$stage/old-receipt" "$receipt" || return 1
    else rm -f -- "$receipt" || return 1; fi
    return 1
  fi
  if [ "$source" = static ]; then
    : >"$stage/static-marker" || return 1
    mv -fT -- "$stage/static-marker" "$bin.static" || true
  else
    rm -f -- "$bin.static"
  fi
  print_ok "otter-server $OTTER_VERSION 已安装（$source）：$bin"
}

otter_install_static_binary() {
  local asset expected arch bin_dir tmp actual candidate rc=0
  asset="$(otter_static_asset)" || return 1
  expected="$(otter_static_sha256)" || return 1
  command -v curl >/dev/null 2>&1 || return 1
  arch="$(otter_target_arch)" || return 1
  bin_dir="$(otter_bin_dir)"; mkdir -p "$bin_dir" || return 1
  tmp="$(mktemp -d "$bin_dir/.otter-install.XXXXXX")" || return 1
  print_info "下载 otter-server $OTTER_VERSION 静态构建（$asset）..."
  if ! curl -fsSL --connect-timeout 15 --max-time 300 -o "$tmp/$asset" "$OTTER_STATIC_BASE/$asset"; then
    rm -rf -- "$tmp"; print_warn 'Otter 静态构建下载失败。'; return 1
  fi
  actual="$(otter_sha256_file "$tmp/$asset")" || actual=''
  if [ "$actual" != "$expected" ]; then
    rm -rf -- "$tmp"; print_warn "Otter 静态构建 SHA-256 不匹配（期望 $expected，实际 $actual）。"; return 1
  fi
  candidate="$tmp/otter-server"
  install -m 0755 -- "$tmp/$asset" "$candidate" || { rm -rf -- "$tmp"; return 1; }
  if ! otter_candidate_version_matches "$candidate"; then
    rm -rf -- "$tmp"; print_warn "Otter 静态构建未报告目标版本 $OTTER_VERSION。"; return 1
  fi
  otter_publish_candidate "$candidate" static "$arch" "$expected" "$tmp" || rc=$?
  rm -rf -- "$tmp"; return "$rc"
}

otter_install_upstream_binary() {
  local asset expected arch bin_dir tmp actual extracted candidate rc=0
  asset="$(otter_asset_name)" || return 1
  expected="$(otter_archive_sha256)" || return 1
  command -v curl >/dev/null 2>&1 || return 1
  arch="$(otter_target_arch)" || return 1
  bin_dir="$(otter_bin_dir)"; mkdir -p "$bin_dir" || return 1
  tmp="$(mktemp -d "$bin_dir/.otter-install.XXXXXX")" || return 1
  print_info "下载 otter-server $OTTER_VERSION 官方构建（$asset，SHA-256 固定）..."
  if ! curl -fsSL --connect-timeout 15 --max-time 300 -o "$tmp/$asset" "$OTTER_RELEASE_BASE/$asset"; then
    rm -rf -- "$tmp"; print_err "Otter 官方构建下载失败：$OTTER_RELEASE_BASE/$asset"; return 1
  fi
  actual="$(otter_sha256_file "$tmp/$asset")" || actual=''
  if [ "$actual" != "$expected" ]; then
    rm -rf -- "$tmp"; print_err "Otter 官方构建 SHA-256 不匹配（期望 $expected，实际 $actual）。"; return 1
  fi
  if ! tar -xzf "$tmp/$asset" -C "$tmp" 2>/dev/null; then
    rm -rf -- "$tmp"; print_err 'Otter 官方构建解包失败。'; return 1
  fi
  extracted="$(find "$tmp" -type f -name otter-server -print -quit)"
  [ -n "$extracted" ] || { rm -rf -- "$tmp"; print_err 'Otter 官方构建不含 otter-server。'; return 1; }
  candidate="$tmp/otter-server.candidate"
  install -m 0755 -- "$extracted" "$candidate" || { rm -rf -- "$tmp"; return 1; }
  if ! otter_candidate_version_matches "$candidate"; then
    rm -rf -- "$tmp"; print_err "Otter 官方构建未报告目标版本 $OTTER_VERSION。"; return 1
  fi
  otter_publish_candidate "$candidate" upstream "$arch" "$expected" "$tmp" || rc=$?
  rm -rf -- "$tmp"; return "$rc"
}

otter_install_binary() {
  if otter_binary_pin_matches; then return 0; fi
  otter_install_static_binary && return 0
  # Keep the fallback explicit and version/hash pinned.
  if [ "${OTTER_ALLOW_UPSTREAM:-0}" != 1 ]; then
    print_err "Otter $OTTER_VERSION static asset is unavailable or failed verification; install stopped."
    print_info 'If the host supports the upstream glibc build, retry with OTTER_ALLOW_UPSTREAM=1.'
    return 1
  fi
  otter_install_upstream_binary
}

otter_new_token() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 16 2>/dev/null && return 0
  fi
  od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n' && return 0
  return 1
}

# 生成 otter 用的自签证书：必须是终端实体证书（CA:FALSE + serverAuth），
# 否则 rustls 客户端报 CaUsedAsEndEntity 直接握手失败。
# 证书与私钥都存 DER：上游用面向字节的方式读取 cert_file/key_file。
otter_generate_cert() {
  local dir="$1" sni="$2" cfg
  if [ -z "$sni" ]; then
    sni="$OTTER_DEFAULT_SNI"
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    print_err "otter 需要 openssl 生成证书。"
    return 1
  fi
  # 不能直接用 `openssl req -x509 -addext ...`：Debian/Ubuntu 的 req 配置默认带
  # x509_extensions = v3_ca，会在证书里再塞一条 basicConstraints=CA:TRUE，与我们的
  # CA:FALSE 重复，rustls 直接拒绝（ExtensionValueInvalid）。这里用独立配置只输出一次。
  cfg="$dir/openssl.cnf"
  cat >"$cfg" <<EOF
[req]
distinguished_name = req_dn
prompt = no
x509_extensions = req_ext
[req_dn]
CN = ${sni}
[req_ext]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:${sni}
EOF
  if ! openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
    -keyout "$dir/key.pem" -out "$dir/cert.pem" -config "$cfg" >/dev/null 2>&1; then
    rm -f "$cfg"
    print_err "otter 证书生成失败。"
    return 1
  fi
  rm -f "$cfg"
  openssl x509 -in "$dir/cert.pem" -outform DER -out "$dir/server.crt" 2>/dev/null || return 1
  openssl pkcs8 -topk8 -nocrypt -in "$dir/key.pem" -outform DER -out "$dir/server.key" 2>/dev/null || return 1
  chmod 600 "$dir/server.key" "$dir/key.pem" 2>/dev/null || true
  rm -f "$dir/key.pem"
  return 0
}

otter_trim_name() {
  local value="$1"
  while [[ "$value" == [[:space:]]* ]]; do value="${value#?}"; done
  while [[ "$value" == *[[:space:]] ]]; do value="${value%?}"; done
  printf '%s' "$value"
}

otter_resolve_node_name() {
  local sni="$1" generic="${2:-}" value
  if declare -F manager_env_or_setting_raw >/dev/null; then
    value="$(manager_env_or_setting_raw ot_name ''; printf '.')"; value="${value%.}"
  else
    value="${ot_name:-}"
  fi
  if [ -n "$value" ]; then
    value="$(otter_trim_name "$value")"
    [ -n "$value" ] || { print_err 'ot_name must contain a non-whitespace character.'; return 1; }
    printf '%s' "$value"
  elif [ -n "$generic" ]; then
    printf '%s-Otter' "$generic"
  else
    printf '%s' "$sni"
  fi
}

otter_write_invitation() {
  local dir="$1" advertise="$2" sni="$3" token="$4" quic="$5" name="${6:-}"
  local cert_b64 quic_json=true tmp
  command -v jq >/dev/null 2>&1 || { print_err 'Otter invitation generation requires jq.'; return 1; }
  if [ -n "$name" ]; then
    name="$(otter_trim_name "$name")"
    [ -n "$name" ] || { print_err 'Otter node name must not be blank.'; return 1; }
  fi
  cert_b64="$(base64 -w0 <"$dir/server.crt" 2>/dev/null || base64 <"$dir/server.crt" | tr -d '\n')" || return 1
  [ "$quic" != 0 ] || quic_json=false
  tmp="$(mktemp "$dir/invitation.json.XXXXXX")" || return 1
  if ! jq -nc --arg server "$advertise" --arg server_name "$sni" --arg token "$token" \
    --arg certificate "$cert_b64" --arg name "$name" --argjson enable_quic "$quic_json" \
    '{server:$server,server_name:$server_name,token:$token,certificate:$certificate}
     + (if $name == "" then {} else {name:$name} end)
     + (if $enable_quic then {} else {enable_quic:false} end)' >"$tmp"; then
    rm -f -- "$tmp"; return 1
  fi
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$dir/invitation.json" || { rm -f -- "$tmp"; return 1; }
}

# Upstream v0.2.7 encodes whitespace, controls, '#' and '%' in the label.
# Other UTF-8 characters remain readable; the payload is base64url without padding.
otter_link_from_invitation() {
  local dir="$1" payload fragment
  command -v jq >/dev/null 2>&1 || return 1
  payload="$(jq -cj . "$dir/invitation.json" | base64 -w0 2>/dev/null)" || return 1
  payload="$(printf '%s' "$payload" | tr '+/' '-_' | tr -d '=')"
  fragment="$(jq -jr '
    (.name // .server_name) | explode |
    map(. as $c | [.] | implode |
      if $c <= 32 or ($c >= 127 and $c <= 160) or $c == 35 or $c == 37 or
         $c == 5760 or ($c >= 8192 and $c <= 8202) or $c == 8232 or $c == 8233 or
         $c == 8239 or $c == 8287 or $c == 12288 then @uri else . end) | join("")' \
    "$dir/invitation.json")" || return 1
  printf 'otter://%s#%s\n' "$payload" "$fragment"
}

otter_quic_window_profile() {
  local profile memory
  if declare -F manager_env_or_setting >/dev/null; then
    profile="$(manager_env_or_setting ot_quic_window '')"
  else
    profile="${ot_quic_window:-}"
  fi
  case "${profile,,}" in
  default | high) printf '%s\n' "${profile,,}"; return 0 ;;
  '' | auto) ;;
  *) print_err 'ot_quic_window must be auto, default or high.'; return 1 ;;
  esac
  memory=''
  if declare -F effective_memory_kb >/dev/null; then memory="$(effective_memory_kb)" || memory=''; fi
  if [[ "$memory" =~ ^[0-9]+$ ]] && [ "$memory" -ge 524288 ]; then printf 'high\n'
  else printf 'default\n'; fi
}

otter_toml_string() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\n'/\\n}"
  value="${value//$'\r'/\\r}"
  value="${value//$'\t'/\\t}"
  printf '"%s"' "$value"
}

otter_write_server_toml() {
  local dir="$1" port="$2" token="$3" quic="$4" profile="${5:-}" tmp
  [ -n "$profile" ] || profile="$(otter_quic_window_profile)" || return 1
  case "$profile" in default | high) ;; *) return 1 ;; esac
  tmp="$(mktemp "$dir/server.toml.XXXXXX")" || return 1
  {
    printf 'listen_tcp = "0.0.0.0:%s"\n' "$port"
    if [ "$quic" = 0 ]; then
      printf 'listen_quic = ""\nenable_quic = false\n'
    else
      printf 'listen_quic = "0.0.0.0:%s"\nenable_quic = true\n' "$port"
    fi
    printf 'token = %s\n' "$(otter_toml_string "$token")"
    printf 'cert_file = %s\n' "$(otter_toml_string "$dir/server.crt")"
    printf 'key_file = %s\n' "$(otter_toml_string "$dir/server.key")"
    if [ "$profile" = high ]; then
      printf 'quic_stream_receive_window_bytes = 16777216\nquic_receive_window_bytes = 67108864\nquic_send_window_bytes = 33554432\n'
    else
      printf 'quic_stream_receive_window_bytes = 8388608\nquic_receive_window_bytes = 33554432\nquic_send_window_bytes = 16777216\n'
    fi
  } >"$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$dir/server.toml" || { rm -f -- "$tmp"; return 1; }
}

otter_proc_matches() {
  local pid="$1" config
  local -a proc_argv=()
  config="$(otter_node_file "$2" server.toml)"
  managed_proc_exe "$pid" "$(otter_server_bin)" || return 1
  managed_proc_argv "$pid" || return 1
  [ "${#proc_argv[@]}" = 4 ] && [ "${proc_argv[1]}" = run ] &&
    [ "${proc_argv[2]}" = --config ] && [ "${proc_argv[3]}" = "$config" ]
}

otter_proc_owned_tag() {
  local pid="$1" root config tag
  local -a proc_argv=()
  managed_proc_exe "$pid" "$(otter_server_bin)" || return 1
  managed_proc_argv "$pid" || return 1
  [ "${#proc_argv[@]}" = 4 ] && [ "${proc_argv[1]}" = run ] && [ "${proc_argv[2]}" = --config ] || return 1
  root="$(otter_root_dir)"; config="${proc_argv[3]}"
  case "$config" in "$root"/*/server.toml) ;; *) return 1 ;; esac
  tag="${config#"$root/"}"; tag="${tag%/server.toml}"
  [[ "$tag" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$ ]] || return 1
  printf '%s' "$tag"
}

otter_stop_owned_processes() {
  local file pid tag birth rc=0
  for file in /proc/[0-9]*/cmdline; do
    pid="${file#/proc/}"; pid="${pid%/cmdline}"
    tag="$(otter_proc_owned_tag "$pid" 2>/dev/null)" || continue
    birth="$(managed_proc_birth "$pid")" || continue
    otter_stop_node "$tag" || { rc=1; continue; }
    if [ "$(managed_proc_birth "$pid")" = "$birth" ] && otter_proc_matches "$pid" "$tag"; then managed_pid_stop "$pid" "$birth" || rc=1; fi
  done
  return "$rc"
}

otter_node_identity() {
  local tag="$1" unit pid birth identity file
  unit="$(otter_service_unit "$tag")"
  if [ -f "$unit" ] && systemd_available; then
    pid="$(systemctl show -p MainPID --value "otter-${tag}.service" 2>/dev/null)" || return 1
    birth="$(managed_proc_birth "$pid")" && otter_proc_matches "$pid" "$tag" || return 1
    printf '%s %s\n' "$pid" "$birth"
    return
  fi
  file="$(otter_node_file "$tag" pid)"
  if identity="$(managed_pid_read "$file" otter_proc_matches "$tag")"; then printf '%s\n' "$identity"; return; fi
  # Old releases may have recorded a shell PID. Adopt only an exact binary and config.
  for file in /proc/[0-9]*/cmdline; do
    pid="${file#/proc/}"; pid="${pid%/cmdline}"
    otter_proc_matches "$pid" "$tag" 2>/dev/null || continue
    birth="$(managed_proc_birth "$pid")" || continue
    printf '%s %s\n' "$pid" "$birth"
    return 0
  done
  return 1
}

otter_node_running() { otter_node_identity "$1" >/dev/null; }

otter_node_ready() {
  local tag="$1" port
  otter_node_running "$tag" || return 1
  port="$(node_value "$tag" port)" || return 1
  probe_tcp_port 127.0.0.1 "$port" 1 || return 1
  if [ "$(node_value "$tag" otter_quic)" != 0 ]; then udp_port_binding_alive "$port" || return 1; fi
}

otter_start_node() {
  local tag="$1" dir bin port unit pidfile
  dir="$(otter_node_dir "$tag")"
  port="$(node_value "$tag" port 2>/dev/null || true)"
  if [ ! -f "$dir/server.toml" ] || [ -z "$port" ]; then
    print_err "otter 节点缺少配置或端口：$tag"
    return 1
  fi
  if otter_node_running "$tag"; then
    otter_node_ready "$tag"
    return $?
  fi
  bin="$(otter_server_bin)"
  otter_install_binary || return 1
  local compat_env="" env_line=""
  if ! otter_binary_is_static && otter_compat_required; then
    if ! otter_ensure_gcompat; then
      print_err "musl 系统需要 gcompat（glibc 兼容层）才能运行 otter，自动安装失败。"
      return 1
    fi
    if ! otter_ensure_compat_lib; then
      return 1
    fi
    compat_env="LD_PRELOAD=$(otter_compat_lib)"
    env_line="Environment=${compat_env}
"
  fi
  if systemd_available; then
    unit="$(otter_service_unit "$tag")"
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
ReadWritePaths=${dir}
WorkingDirectory=${dir}
${env_line}ExecStart=${bin} run --config ${dir}/server.toml
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || return 1
    if systemctl enable --now "otter-${tag}.service" >/dev/null 2>&1; then
      local attempt
      for ((attempt = 0; attempt < 5; attempt++)); do otter_node_ready "$tag" && return 0; sleep 1; done
      return 1
    fi
    print_warn "otter 服务启动失败：otter-${tag}.service（journalctl -u otter-${tag} 查看原因）"
    return 1
  fi
  pidfile="$(otter_node_file "$tag" pid)"
  local -a launch=("$bin" run --config "$dir/server.toml")
  [ -z "$compat_env" ] || launch=(env "$compat_env" "${launch[@]}")
  managed_spawn "$pidfile" "$dir/server.log" "${launch[@]}" || return 1
  managed_wait_exec "$pidfile" otter_proc_matches "$tag" || return 1
  local attempt
  for ((attempt = 0; attempt < 5; attempt++)); do otter_node_ready "$tag" && return 0; sleep 1; done
  otter_stop_node "$tag" || true
  return 1
}

otter_stop_node() {
  local tag="$1" unit pid birth identity pidfile
  unit="$(otter_service_unit "$tag")"
  if [ -f "$unit" ] && systemd_available; then
    if identity="$(otter_node_identity "$tag")"; then
      systemctl disable --now "otter-${tag}.service" >/dev/null 2>&1 || return 1
    elif systemctl is-active --quiet "otter-${tag}.service"; then return 1; fi
  fi
  pidfile="$(otter_node_file "$tag" pid)"
  if identity="$(otter_node_identity "$tag")"; then
    read -r pid birth <<<"$identity"
    managed_pid_stop "$pid" "$birth" || return 1
  fi
  rm -f "$pidfile"
  return 0
}

otter_status_line() {
  local tag="$1" dir port state
  dir="$(otter_node_dir "$tag")"
  port="$(node_value "$tag" port 2>/dev/null || true)"
  state="stopped"
  if otter_node_running "$tag"; then
    state="running"
  fi
  printf '  %-14s 端口 %-6s %s\n' "$tag" "${port:-?}" "$state"
}

otter_refresh_server_windows() {
  local dir="$1" profile="$2" tmp stream receive send
  case "$profile" in
  default) stream=8388608; receive=33554432; send=16777216 ;;
  high) stream=16777216; receive=67108864; send=33554432 ;;
  *) return 1 ;;
  esac
  [ -f "$dir/server.toml" ] && [ ! -L "$dir/server.toml" ] || return 1
  tmp="$(mktemp "$dir/server.toml.XXXXXX")" || return 1
  # Update only root-level window keys; retain credentials and policy settings.
  if ! awk -v s="$stream" -v r="$receive" -v w="$send" '
    function emit(){
      print "quic_stream_receive_window_bytes = "s
      print "quic_receive_window_bytes = "r
      print "quic_send_window_bytes = "w
      emitted=1
    }
    /^[[:space:]]*\[/ {if(!emitted)emit(); table=1}
    !table && /^[[:space:]]*quic_(stream_receive|receive|send)_window_bytes[[:space:]]*=/ {next}
    {print}
    END {if(!emitted)emit()}' "$dir/server.toml" >"$tmp"; then
    rm -f -- "$tmp"; return 1
  fi
  chmod 0600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  if cmp -s "$tmp" "$dir/server.toml"; then rm -f -- "$tmp"; return 0; fi
  mv -f -- "$tmp" "$dir/server.toml" || { rm -f -- "$tmp"; return 1; }
}

otter_refresh_node() {
  local tag="$1" dir sni name profile
  dir="$(otter_node_dir "$tag")"
  sni="$(node_value "$tag" tls_server)" || return 1
  [ -f "$dir/invitation.json" ] && [ ! -L "$dir/invitation.json" ] &&
    [ -f "$dir/server.crt" ] && [ -f "$dir/server.key" ] || return 1
  jq -e 'type=="object" and (.server|type=="string" and length>0) and
    (.server_name|type=="string" and length>0) and (.token|type=="string" and length>0) and
    (.certificate|type=="string" and length>0)' "$dir/invitation.json" >/dev/null || return 1
  # Existing invitations own their explicit display name; old metadata supplies
  # the migration label, with SNI as the final fallback.
  name="$(jq -r '.name // empty' "$dir/invitation.json" 2>/dev/null)" || name=''
  [ -n "$name" ] || name="$(node_value "$tag" name)" || return 1
  name="$(otter_trim_name "$name")"
  [ -n "$name" ] || name="$sni"
  profile="$(otter_quic_window_profile)" || return 1
  otter_refresh_server_windows "$dir" "$profile" || return 1
  local tmp
  tmp="$(mktemp "$dir/invitation.json.XXXXXX")" || return 1
  if ! jq -c --arg name "$name" '. + {name:$name}' "$dir/invitation.json" >"$tmp"; then
    rm -f -- "$tmp"; return 1
  fi
  chmod 0600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$dir/invitation.json" || { rm -f -- "$tmp"; return 1; }
  tmp="$(mktemp "$dir/link.txt.XXXXXX")" || return 1
  if ! otter_link_from_invitation "$dir" >"$tmp"; then rm -f -- "$tmp"; return 1; fi
  chmod 0600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$dir/link.txt" || { rm -f -- "$tmp"; return 1; }
}

otter_sync_all() {
  local tag tags rc=0 installed=0
  tags="$(iter_node_tags)" || return 1
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    [ "$(node_value "$tag" protocol 2>/dev/null || true)" = "otter" ] || continue
    if [ "$installed" = 0 ]; then otter_install_binary || return 1; installed=1; fi
    otter_refresh_node "$tag" || { print_err "Otter 配置升级失败：$tag"; rc=1; continue; }
    otter_start_node "$tag" || { print_err "Otter 侧车未就绪：$tag"; rc=1; }
  done <<<"$tags"
  return "$rc"
}

otter_stop_all() {
  local tag tags rc=0
  tags="$(iter_node_tags)" || return 1
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    [ "$(node_value "$tag" protocol 2>/dev/null || true)" = "otter" ] || continue
    otter_stop_node "$tag" || rc=1
  done <<<"$tags"
  otter_stop_owned_processes || rc=1
  return "$rc"
}

# 创建/更新一个 otter 节点所需的全部文件（不落库，数据库写入由调用方完成）。
# otter 官方 Release 只提供 glibc 构建：musl(Alpine) 与 glibc < 2.34 无法加载
# （Error relocating otter-server: __res_init: symbol not found）。
otter_libc_kind() {
  # set -o pipefail 下 `ldd --version` 在 musl 上以非零退出（只打印 usage），
  # 管道整体会被判失败，必须先取到文本再判断。
  local out
  out="$(ldd --version 2>&1 | head -n 1 || true)"
  case "$out" in
  *[Mm]usl*) printf 'musl\n' ;;
  *) printf 'glibc\n' ;;
  esac
}

otter_glibc_version() {
  local v
  v="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')"
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

# musl(Alpine) 不提供 glibc 的 __res_init，官方 glibc 构建无法加载
# （Error relocating otter-server: __res_init: symbol not found）。
# 这里内置一个仅导出该符号的最小兼容库（gzip+base64），按架构落地并在启动时 LD_PRELOAD。
OTTER_COMPAT_X86_64_SHA256='75c08de38b896781279d65dc94dc701e1a26c54cf87a4998ac19a44402a84926'
OTTER_COMPAT_AARCH64_SHA256='2ee8511c6fa080e5d3a764566a8851b3b37159fb9ebf091f33e0c4277e6b8c23'

otter_compat_expected_sha() {
  case "$(uname -m)" in
  x86_64) printf '%s\n' "$OTTER_COMPAT_X86_64_SHA256" ;;
  aarch64) printf '%s\n' "$OTTER_COMPAT_AARCH64_SHA256" ;;
  *) return 1 ;;
  esac
}

otter_compat_payload() {
  case "$(uname -m)" in
  x86_64) printf '%s' 'H4sIAAAAAAACCu1bX2gcRRif3fsb0+QumoNqqrfaIhZxc5UK0fbShNNkxTbENgcRide93F5u4f6EvY0kAWlAI5QQ7ZNFn3xQEHzJY1oQLgTzXvqSFyEvhVZBkwdLpJh1dvebu9kx65WiD8X5we5vvm/mN9/s7Owcx3575a3zI6IgIIIAGkQtC6Eh4J0U7RtAnfjci55y2gaRP8ZDXkZxl2xdiLJZPi54mdY58STwMzyBvEzrwvY4ZBjPoJfXIY4kenUi6C6D7vIgw4KXoyAPwvEd9McymU7CrG4b2rF8AnmZzP2lO2bhUeKNg85vPnuRl0m8d7EujB4e5PZehHh+92FN8LJAxZVgzYyOZbFfaASpepGxgzDmALT/8JLxwsD6s5990/PDF+bnfz74au3HMQT1YWp9oCVcDg4LdjkC8/T82fD1G6t73b/c/q3b7/rS1NTROO/jP+7jj/j4Cz7+RXw8iUeZ6HHtTvBfceY80pp41JrPOOpAUg/TUa6oV3WUe3viQq6gGdqMXjc1Y+JCplyrahNqvqy5dYfX5KbnVbsDtawv2marh1zRUCtaTq8Wa9jv563jom7S64Cszx0Y/yTjX4p7N6gos2Ftn3M5TK0Jpz/KL1L+u5Q/QPl3KT+9z+1T/hDi4ODg4ODg4ODgeDwwPrnpsZXV9F6/TaGfbXp930woK6Etu7zcMDusnVhyyW63CYzbbzjtX7tp08kD5equsvHrOWVjP6AIW8qtA7MXd/ARdBC1doqx5Jst/VL6S1yF5kazysfpEbuoXL1jdikr6Tw2rMRpfL47Y1kWru63q3HdavqDmF0nYXsr9B4+C1Okv81iUY4lP3GuJZYcQlgWd2QvZvEYx5yhppMxJ4yVuI//hU7dG8DdE829l7GRxZXrtjW1yc4PBwcHBwcHBwcHBwcHB8fjCKEvcMZ+T2q/I0vsWRZ5P0ze9wqLF5EwHxf6jkSi13CjY8g9ftq1LOdd43B3/FMx0xUewQ34dHJwcHBwcHBwcHBwcPxvQPI1SX7mEVIBdheYJP/0abBJ3mcf2OS/5DPAJP/zGFP/+4FVcwqQtElyMaOQrElylFNQ/wTYy8AkX/YocAT4WtAbpwHcwbR/jhnPA8sdD8k5/QPswH803yQP/ZEx5NJoJvOG9NJweVavatKp0/KrcuokMEJyvVQ3DVPNI7laMzV5pjonzxq1Wc0wFyhXfk4vF17RC8ixSmq9hOTCQrW+UHHZNJBsaGXVNpDsZPzKpjaPz07usayVIC+4VDBaltsypxqGuuC2JGXcjVrRp3G4Gu6joJoqkvP1OpKna5WKVjX/jfnthDVBcoX98uoRsw4QtT5ovV8+PwH7LcUpfNzHa6iZqxzwcorRsfHPwDWIzHNAeBu1nhuB0pP1nYFQIvNcEV5m4gmM/Q6MTWSeK8INn/GT+FlE5eZT+wjhQJv47zP6eJxhRsCkyyOV0ZN9i3C7+DPga94/ycu9be7/HKM/Knn5bJv1Z38H0E2Ns/m9hXx4+yjDK/iIUXqyD08+pP468ubUN7+bId/TCMy+zdyHr+H6ib4BefeNfs/25Rv/W0bfFKT+efwE34OP6CXQR0E/zrSXGHsN4v9tn0h5f8/Y9UPzYb8dJ0B/o836+wvZQSP44DUAAA==' ;;
  aarch64) printf '%s' 'H4sIAAAAAAACCu3VX2hbVRzA8XNv0jRbZ+1mZZ0bW1r3UEFDlYKdTpd0alQ2maWCL5qmS7oG0rQkmWzrw6Y4FJyyMmET3Bi++AeEPRTsBLXb02AoQnFMYWMOlMEmRqfS4NJ4cu+5zb1nzTpBfPp+4OaX87vnd+7Nuefc7H1yy1OmYQiHT3wmai0hIiqed2Ujokc0ys+7RauVbRD1BRu9Uahxqp8BeRTLdrZYNjyxzbTz20xvnanqxJxKzxmeeFw1nRhU3fzqOKPyelwvvNGv4rafCsnq956A3dZjt/BGp+55WRcQt69FxT51vXrz0qLmw4mG67qt1vMTIvbcC+KXN3+fOdL6xcn8G+9FTz770qcrxqOfC3U+6Jp/sU9+90eNam6JPJbKo31j4PDJt39rvjrza/Ot7tknV8GUf6H8cvWkah6TR2iBMbbUyd9bJ99YJ5+sk98jjxXyl4UC3vWw18rffP+GlV8qOvWHFx9KZ9Mi/kz/1ngylUvtSOcLqVz/1s2Z0WyqPzGYSdnnFj4T374rUR0gkUnvqTZrI8SHcomRVDydHRqV+XrZvPyaLrjXgU/d9zW1+Wa1/IH5TWl68k77fEXtQ7+9JhyXXHn31Fxx5d37vejKu6ds1pVvdOWnVN7Urjvtyruve8aVd49THv/q47JPTJTHT3007Yufm78fmS/KsPyHWKnl9OMTIXPduXUh33fOYZ27KM9dts9Z7cuybW6qtX+W7Q67LRfEQbmwJuQr8mC7jJuEuDotRP+Psl/7bKyUEGKy6DM+EbKvdR9a/3Yhznbc2DsTXfbqW+03oodOyf6XZW3vH7HSoFVrzteWx7+0ftP1JlG6S9YPdEQ2yMf18CXZX1yLleRWnbTGF5HSN5XK4e/lYZ0rqnNCnpteNXFW5kNiX99Ah9hwvSlSKo+ftubI6nsjVooYYrI6f4Y1ljhYvWZ7RExUa6dlbXVO5fgrv5aHfEH02ffmnW9jte/RbvXuvzJXqVT3cVulUhmQsV/G6mKdlPGItXYqlSntPWfs6RP+XWuN1cvWWbk2ebwrx+ly9btfHidkbqPKhdT/0fk5+zoi2hw66j/m6z1k9l+8MGO9q9aod0GrvKb1Tn6iueWoecyIXbzQ7Iz7ujw65fmgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA4rjXY8YCKy1R+ym/HO1S7M2DHVapdLBtWXK3aQRXvUXFWnV+jnf9zrjJq1dunRYMzvs+O6jIiZNpxqWrvV7FJxTYVVZk4XrEHVGXiaRVbVWxUcaWKY35v/oTPe5/TKi7RrrdW+z1/V+zfo36OKKm2739+jt/6F45izviXI9kzGNu8+ZFQZzQzls6mQg92hx8Kd92nohDh/HC+kCskBkU4O1pIhXdkd4YHd6YzyQfSSWG1hhP5YRFO7s7md4/YsZAT4Vwqk6g21LexTEGE09m0/CykdsnPIdkQ4dRwfCiXGEnFh5O5WsvuGU/kconddk/nuxwwMZLeLi88KsdIJgoJER7M50V4++jISCpb+E/mt0mtFWd9nTG8cb3W36+1q+vmL7k2nHpn/TuxS1vPQa2+U92Dqe0PJwaN2nV9rnpn3XapvKntNyfu166nr5oeNbap7RcnTte5f+f6vaq+V9t/TnzaVd+yQP0WdU8B7f3kxJZF5j+m1ev7ZJvWXx+vT6sPNXhjUJuwkFb/olbvvE+duNj9v6zqnfnvCXhj9yL1Ga1+LOCNR7T++vp7RR7NrufrvP+L5YX7B7X4mjzudNU7/w+zt1n/jpq7+feq816bU+9/w/u7g9pzPKx+v/5/cbxitwcWuf77Wn1tJo1b3r/jA5Wr7Q9TRWN+f92q/kN1pa6b+nn/Z/X9644L/SetVz1OLLL//wGHBALeGAYBAA==' ;;
  *) return 1 ;;
  esac
}

otter_compat_lib() {
  printf '%s/librescompat.so\n' "$(otter_bin_dir)"
}

# musl 上执行 glibc 二进制还需要 gcompat 提供 ELF 解释器与基础符号。
otter_ensure_gcompat() {
  if [ "$(otter_libc_kind)" != "musl" ]; then
    return 0
  fi
  command -v apk >/dev/null 2>&1 || return 1
  apk info -e gcompat >/dev/null 2>&1 && return 0
  print_info "musl 系统缺少 gcompat，正在安装（otter 需要 glibc 兼容层）……"
  apk add --no-cache gcompat >/dev/null 2>&1 || return 1
  apk info -e gcompat >/dev/null 2>&1
}

otter_compat_required() {
  [ "$(otter_libc_kind)" = "musl" ]
}

otter_compat_file_ok() {
  local file="$1" want
  [ -f "$file" ] || return 1
  want="$(otter_compat_expected_sha)" || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    [ "$(sha256sum "$file" | awk '{print $1}')" = "$want" ] || return 1
  fi
  return 0
}

otter_ensure_compat_lib() {
  local lib payload tmp
  lib="$(otter_compat_lib)"
  otter_compat_file_ok "$lib" && return 0
  payload="$(otter_compat_payload)" || return 1
  mkdir -p "$(otter_bin_dir)" || return 1
  tmp="${lib}.tmp.$$"
  if ! (printf '%s' "$payload" | base64 -d | gzip -dc >"$tmp") 2>/dev/null; then
    rm -f -- "$tmp"
    print_err "解压 otter 兼容库失败（需要 base64 与 gzip）。"
    return 1
  fi
  chmod 0644 "$tmp" 2>/dev/null || true
  if ! otter_compat_file_ok "$tmp"; then
    rm -f -- "$tmp"
    print_err "otter 兼容库校验失败。"
    return 1
  fi
  mv -f -- "$tmp" "$lib"
}

otter_platform_supported() {
  case "$(uname -m)" in
  x86_64 | amd64 | aarch64 | arm64) return 0 ;;
  *) return 1 ;;
  esac
}

otter_platform_reason() {
  local arch kind glibc
  arch="$(uname -m)"
  case "$arch" in
  x86_64 | aarch64) ;;
  *) printf 'otter 仅支持 x86_64/aarch64（当前 %s）' "$arch"; return 0 ;;
  esac
  kind="$(otter_libc_kind)"
  glibc="$(otter_glibc_version 2>/dev/null)" || glibc="?"
  if [ "$kind" = "musl" ]; then
    printf 'Otter 静态构建不可用，回退官方二进制时缺兼容库（musl，glibc %s）' "$glibc"
    return 0
  fi
  printf 'Otter 静态构建不可用，官方二进制需要 glibc >= 2.34（当前 %s）' "$glibc"
}

otter_prepare_node() {
  if ! otter_platform_supported; then
    print_warn "$(otter_platform_reason)；本机跳过 Otter，其余节点不受影响。"
    return 1
  fi
  local tag="$1" port="$2" sni="$3" advertise="$4" quic="$5" token="$6" name="${7:-}" profile="${8:-}"
  local dir
  dir="$(otter_node_dir "$tag")"
  mkdir -p "$dir" || return 1
  chmod 700 "$dir" 2>/dev/null || true
  if [ -z "$token" ]; then
    token="$(otter_new_token)" || return 1
  fi
  if [ ! -f "$dir/server.crt" ] || [ ! -f "$dir/server.key" ]; then
    otter_generate_cert "$dir" "$sni" || return 1
  fi
  otter_write_server_toml "$dir" "$port" "$token" "$quic" "$profile" || return 1
  otter_write_invitation "$dir" "$advertise" "$sni" "$token" "$quic" "$name" || return 1
  otter_link_from_invitation "$dir" >"$dir/link.txt" || return 1
  chmod 600 "$dir/link.txt" 2>/dev/null || true
  printf '%s\n' "$token" >"$dir/token" || return 1
  chmod 600 "$dir/token" 2>/dev/null || true
  return 0
}

otter_node_link() {
  local tag="$1" file
  file="$(otter_node_file "$tag" link.txt)"
  [ -f "$file" ] || return 1
  head -1 "$file"
}

otter_remove_node() {
  local tag="$1" dir
  dir="$(otter_node_dir "$tag")"
  otter_stop_node "$tag" || return 1
  rm -f "$(otter_service_unit "$tag")" || return 1
  if systemd_available; then
    systemctl daemon-reload >/dev/null 2>&1 || return 1
  fi
  rm -rf "$dir" || return 1
  return 0
}

otter_remove_all() {
  local tag
  for tag in $(iter_node_tags 2>/dev/null); do
    [ "$(node_value "$tag" protocol 2>/dev/null || true)" = "otter" ] || continue
    otter_remove_node "$tag" || return 1
  done
  rm -rf "$(otter_root_dir)"
  return 0
}
