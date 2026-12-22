#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
export XM_TEST_MODE=1
export BASE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/xm-smoke.XXXXXX")"
trap 'rm -rf -- "$BASE_DIR"' EXIT
export LIB_DIR="${LIB_DIR:-${BASE_DIR}/lib}"
export LOCK_FILE="${LOCK_FILE:-${BASE_DIR}/control.lock}"
# XR-18：旧值写死作者本机的 WSL 路径，换机器/换用户的 CI 直接失败。
# 优先用调用方传入的 XRAY_BIN，其次仓库内 tests/bin/xray，最后退回 PATH。
if [ -z "${XRAY_BIN:-}" ]; then
  if [ -x "${ROOT}/tests/bin/xray" ]; then
    XRAY_BIN="${ROOT}/tests/bin/xray"
  elif command -v xray >/dev/null 2>&1; then
    XRAY_BIN="$(command -v xray)"
  else
    XRAY_BIN="/usr/local/bin/xray"
  fi
fi
export XRAY_BIN
export TUIC_BIN="${TUIC_BIN:-/bin/true}"
export HYSTERIA_BIN="${HYSTERIA_BIN:-/bin/true}"
unset XM_XHTTP_MODE

mkdir -p "${BASE_DIR}"/{certs,logs,runtime,backups}

# shellcheck source=/dev/null
source "${ROOT}/xm.sh"
trap - ERR
init_storage

PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); printf 'ok   %s\n' "$*"; }
fail() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$*"; }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected [$3], actual [$2])"; fi; }
# 用 [[ == ]] 而不是 `printf | grep -q`：set -o pipefail 下 grep -q 命中即退出，
# printf 收到 SIGPIPE 会让整条管道返回 141，断言随机变红（本文件历史上多次偶发）。
check_contains() { if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1 (missing [$3])"; fi; }

check_eq "版本" "$(cat VERSION)" "v${SCRIPT_VERSION}"
check_contains "UI 有 Sub-Store 选项" "$(cat interface/index.html)" 'value="substore"'
check_contains "UI 有 Sub-Store API" "$(cat interface/index.html)" 'id="sub-api"'
check_contains "UI 有 Sub-Store 共享名" "$(cat interface/index.html)" 'id="sub-shared-name"'
check_contains "worker.js 包含 substore" "$(cat interface/worker.js)" 'substore'

# Sub-Store 直报
check_eq "sub_mode substore" "substore" "$(sub_mode=substore; sub_mode)"
check_eq "substore_api 默认 official" "official" "$(unset -v sub_api; substore_api)"
check_eq "substore_target 默认 SingBox" "SingBox" "$(unset -v sub_target; substore_target)"
check_eq "official target 默认 sing-box" "sing-box" "$(unset -v sub_target; substore_official_target)"
check_eq "official target SingBox 归一" "sing-box" "$(sub_target=SingBox; substore_official_target)"
check_eq "official target ClashMeta 归一" "mihomo" "$(sub_target=ClashMeta; substore_official_target)"
check_eq "official target auto 为空" "" "$(sub_target=auto; substore_official_target)"
check_eq "sub_report_dir" "${BASE_DIR}/sub" "$(sub_report_dir)"
check_eq "substore_links_file 复用 links.txt" "$(sub_links_file)" "$(substore_links_file)"
r="$(mktemp)"; l="$(mktemp)"; o="$(mktemp)"
printf '%s\n' 'vless://11111111-1111-1111-1111-111111111111@1.1.1.1:443?security=reality&sni=a.com#other-Reality' >"$r"
printf '%s\n' 'vless://11111111-1111-1111-1111-111111111111@2.2.2.2:443?security=reality&sni=a.com#demo-Reality' >"$l"
sub_merge_lines "$r" "$l" "$o" >"$o.out"
check_eq "sub_merge_lines 两行" "2" "$(wc -l <"$o.out" | tr -d ' ')"
check_contains "sub_merge_lines 保留他机" "$(cat "$o.out")" "other-Reality"
check_contains "sub_merge_lines 保留本机" "$(cat "$o.out")" "demo-Reality"
rm -f "$r" "$l" "$o" "$o.out"
check_contains "入口名称" "$(head -n 15 xm.sh)" "Xray 管理器"
check_contains "UI 有 TUIC 卡" "$(cat interface/index.html)" 'id="tupt"'
check_contains "UI 有 TUIC SNI" "$(cat interface/index.html)" 'id="tu_sni"'
check_contains "UI 有 XHTTP 模式" "$(cat interface/index.html)" 'id="xhttp_mode"'
check_contains "UI 有 Vision 标签" "$(cat interface/index.html)" 'VLESS+Vision+Reality'
if grep -q 'vx_security' interface/index.html; then fail "UI 不应有 vx_security"; else pass "UI 无 XUDP 安全层"; fi
if grep -q 'SOCKS5' interface/index.html; then fail "UI 不应有 SOCKS5"; else pass "UI 无 SOCKS5"; fi

openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -subj '/CN=www.apple.com' -addext 'subjectAltName=DNS:www.apple.com' \
  -keyout "${BASE_DIR}/certs/test.key" -out "${BASE_DIR}/certs/test.crt" >/dev/null 2>&1

CRT="${BASE_DIR}/certs/test.crt"
KEY="${BASE_DIR}/certs/test.key"
jq -n --arg c "$CRT" --arg k "$KEY" '{
  p1:{protocol:"vless-reality",name:"p1",port:21001,reality_server:"www.bing.com",public_key:"pk",short_id:"abcd"},
  p2:{protocol:"vless-xhttp-reality",name:"p2",port:21002,reality_server:"www.bing.com",public_key:"pk",short_id:"abcd",ws_path:"/x"},
  p3:{protocol:"vless-grpc-reality",name:"p3",port:21003,reality_server:"www.bing.com",public_key:"pk",short_id:"abcd",ws_path:"svc"},
  p4:{protocol:"vless-ws-cdn",name:"p4",port:21004,preferred_domain:"edge.example.com",host_domain:"origin.example.com",ws_path:"/ws",ws_mode:"cdn",cdn_port:443,cdn_sni:"origin.example.com",certificate_mode:"self-signed",certificate_path:$c,key_path:$k},
  p5:{protocol:"vless-xhttp-cdn",name:"p5",port:21005,preferred_domain:"edge.example.com",host_domain:"origin.example.com",ws_path:"/xh",ws_mode:"cdn",cdn_port:443,cdn_sni:"origin.example.com",certificate_mode:"self-signed",certificate_path:$c,key_path:$k},
  p6:{protocol:"vless-grpc-cdn",name:"p6",port:21006,preferred_domain:"edge.example.com",host_domain:"origin.example.com",ws_path:"svc",ws_mode:"cdn",cdn_port:443,cdn_sni:"origin.example.com",certificate_mode:"self-signed",certificate_path:$c,key_path:$k},
  p7:{protocol:"vless-ws-argo",name:"p7",port:21007,ws_path:"/argo",preferred_domain:"argo-edge.example.com",endpoint_domain:"argo.example.com"},
  p8:{protocol:"vless-xhttp-argo",name:"p8",port:21008,ws_path:"/argo-x",preferred_domain:"argo-edge.example.com",endpoint_domain:"argo.example.com"},
  p9:{protocol:"vless-grpc-argo",name:"p9",port:21009,ws_path:"svc",preferred_domain:"argo-edge.example.com",endpoint_domain:"argo.example.com"},
  p10:{protocol:"hy2",name:"p10",port:21010,tls_server:"www.apple.com",certificate_mode:"self-signed",certificate_path:$c,key_path:$k,up_mbps:200,down_mbps:200},
  p11:{protocol:"tuic-v5",name:"p11",port:21011,tls_server:"www.apple.com",certificate_mode:"self-signed",certificate_path:$c,key_path:$k}
}' >"${NODES_FILE}"
jq -n '{
  p1:{uuid:"11111111-1111-1111-1111-111111111111",private_key:"gK1-0qevln1-obIttkNQRucQ9D3_vuPE8-qx42Byk1c"},
  p2:{uuid:"22222222-2222-2222-2222-222222222222",private_key:"gK1-0qevln1-obIttkNQRucQ9D3_vuPE8-qx42Byk1c"},
  p3:{uuid:"33333333-3333-3333-3333-333333333333",private_key:"gK1-0qevln1-obIttkNQRucQ9D3_vuPE8-qx42Byk1c"},
  p4:{uuid:"44444444-4444-4444-4444-444444444444"},
  p5:{uuid:"55555555-5555-5555-5555-555555555555"},
  p6:{uuid:"66666666-6666-6666-6666-666666666666"},
  p7:{uuid:"77777777-7777-7777-7777-777777777777",argo_token:""},
  p8:{uuid:"88888888-8888-8888-8888-888888888888",argo_token:""},
  p9:{uuid:"99999999-9999-9999-9999-999999999999",argo_token:""},
  p10:{password:"hy-pass"},
  p11:{uuid:"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",password:"tuic-pass"}
}' >"${SECRETS_FILE}"

check_eq "node_meta 25 字段" "$(node_meta p1 | wc -l | tr -d ' ')" "25"
check_eq "node_meta 协议" "$(node_meta p1 | sed -n '1p')" "vless-reality"
check_eq "node_meta UUID" "$(node_meta p1 | sed -n '4p')" "11111111-1111-1111-1111-111111111111"

for tag in p1 p2 p3 p4 p5 p6 p7 p8 p9; do
  if render_inbound_for_tag "$tag" >"${BASE_DIR}/render-${tag}.json" 2>"${BASE_DIR}/render-${tag}.err"; then pass "render ${tag}"; else fail "render ${tag}: $(cat "${BASE_DIR}/render-${tag}.err")"; fi
done
check_eq "XHTTP 默认模式" "$(render_inbound_for_tag p2 | jq -r '.streamSettings.xhttpSettings.mode')" "auto"
check_eq "XHTTP CDN 模式" "$(render_inbound_for_tag p5 | jq -r '.streamSettings.xhttpSettings.mode')" "auto"
check_eq "XHTTP Argo 模式" "$(render_inbound_for_tag p8 | jq -r '.streamSettings.xhttpSettings.mode')" "auto"
check_eq "XHTTP Argo 入站不绑定重启前的临时域名" "$(render_inbound_for_tag p8 | jq -r '.streamSettings.xhttpSettings.host')" ""
check_eq "XHTTP CDN 入站继续绑定配置的Host" "$(render_inbound_for_tag p5 | jq -r '.streamSettings.xhttpSettings.host')" "origin.example.com"
check_eq "XHTTP 默认无 sc 参数" "$(render_inbound_for_tag p2 | jq -r '.streamSettings.xhttpSettings | has("scMinPostsIntervalMs")')" "false"
check_eq "XHTTP 默认无单 POST 上限" "$(render_inbound_for_tag p2 | jq -r '.streamSettings.xhttpSettings | has("scMaxEachPostBytes")')" "false"
check_eq "XHTTP 默认无缓冲配置" "$(render_inbound_for_tag p2 | jq -r '.streamSettings.xhttpSettings | has("scMaxBufferedPosts")')" "false"
check_eq "XHTTP 显式 fast 模式" "$(XM_XHTTP_MODE=stream-one render_inbound_for_tag p2 | jq -r '.streamSettings.xhttpSettings.mode')" "stream-one"
check_eq "XHTTP 显式 fast sc" "$(XM_XHTTP_MODE=stream-one XM_XHTTP_SC_MIN_POSTS_INTERVAL_MS=5 render_inbound_for_tag p2 | jq -r '.streamSettings.xhttpSettings.scMinPostsIntervalMs')" "5"
check_eq "TUIC/HY 不写入 Xray" "$(render_inbound_for_tag p10 2>/dev/null)$(render_inbound_for_tag p11 2>/dev/null)" ""
render_config
check_eq "Xray inbounds 数量" "$(jq '.inbounds|length' "${CONFIG_FILE}")" "9"
check_eq "WS 只协商 HTTP/1.1" "$(jq -c '.inbounds[] | select(.tag=="p4") | .streamSettings.tlsSettings.alpn' "$CONFIG_FILE")" '["http/1.1"]'
check_eq "XHTTP 可协商 h2 或 HTTP/1.1" "$(jq -c '.inbounds[] | select(.tag=="p5") | .streamSettings.tlsSettings.alpn' "$CONFIG_FILE")" '["h2","http/1.1"]'
check_eq "gRPC 只协商 h2" "$(jq -c '.inbounds[] | select(.tag=="p6") | .streamSettings.tlsSettings.alpn' "$CONFIG_FILE")" '["h2"]'
check_eq "Argo 入站仅在回环监听且不附带公网 sockopt" "$(jq '[.inbounds[] | select(.listen=="127.0.0.1" and .streamSettings.security=="none" and (.streamSettings|has("sockopt")|not))] | length' "$CONFIG_FILE")" 3
if "$XRAY_BIN" run -test -c "${CONFIG_FILE}" >"${BASE_DIR}/xray-test.out" 2>&1; then pass "Xray 配置校验"; else fail "Xray 配置校验: $(tail -3 "${BASE_DIR}/xray-test.out")"; fi
check_contains "TUIC 配置" "$(cat "${TUIC_CONFIG_FILE}")" '"users"'
# Hysteria 读 YAML，但配置由 jq 生成（JSON 是合法 YAML 子集）；
# 早期断言按 YAML 裸文本写死，生成方式改为 jq 后失效，这里按语义判定。
if jq -e '.auth.type == "password" and (.tls.cert|type=="string") and (.listen|test("^:[0-9]+$"))' "${HYSTERIA_CONFIG_FILE}" >/dev/null 2>&1; then
  pass "Hysteria 配置"
else
  fail "Hysteria 配置: $(cat "${HYSTERIA_CONFIG_FILE}" | head -5)"
fi

if bash "${ROOT}/tests/legacy-otter-migration.sh"; then pass "legacy Otter migration regressions"; else fail "legacy Otter migration regressions"; fi

set_setting server_ip 203.0.113.10
check_eq "批量 URI 编码保留以横杠开头的字段" "$(url_encode_many 'a&b.com' /p --arg-test)" $'a%26b.com\n%2Fp\n--arg-test'
check_eq "jq 1.5 逐项 URI 编码回退" "$(
  _jq_real="$(type -P jq)"
  jq() {
    if [[ "$1" == "--version" ]]; then
      printf '%s\n' 'jq-1.5'
    else
      "$_jq_real" "$@"
    fi
  }
  url_encode_many 'a&b.com' /p --arg-test
)" $'a%26b.com\n%2Fp\n--arg-test'
links="$(for tag in p1 p2 p3 p4 p5 p6 p7 p8 p9 p10 p11; do build_share_link "$tag"; printf '\n'; done)"
check_contains "Vision Reality 链接" "$links" 'flow=xtls-rprx-vision'
check_contains "XHTTP Reality 链接" "$links" 'type=xhttp'
check_eq "XHTTP auto 链接数量" "$(printf '%s' "$links" | grep -o 'mode=auto' | wc -l | tr -d ' ')" "3"
check_eq "XHTTP 链接无 extra" "$(printf '%s' "$links" | grep -o 'extra=' | wc -l | tr -d ' ')" "0"
check_contains "gRPC Reality 链接" "$links" 'type=grpc&serviceName='
check_contains "WS CDN 链接" "$links" 'type=ws'
check_contains "XHTTP CDN 链接" "$links" 'path=%2Fxh'
check_contains "CDN 边缘地址" "$links" '@edge.example.com:443?'
check_contains "CDN SNI 回源" "$links" 'sni=origin.example.com'
check_contains "CDN Host 回源" "$links" 'host=origin.example.com'
check_contains "Argo 链接" "$links" 'argo.example.com'
check_contains "Argo 优选地址" "$links" '@argo-edge.example.com:443?'
check_contains "Argo SNI 为域名" "$links" 'sni=argo.example.com'
check_contains "Argo Host 为隧道域名" "$links" 'host=argo.example.com'
if printf '%s' "$links" | grep -Fq '@:443'; then fail "Argo 链接出现空 host"; else pass "Argo host 非空"; fi
if printf '%s' "$links" | grep -Fq 'sni=443'; then fail "Argo SNI 被端口污染"; else pass "Argo SNI 未被污染"; fi
check_contains "Hysteria2 链接" "$links" 'hysteria2://'
check_contains "TUIC 链接" "$links" 'tuic://aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:tuic-pass@'
check_contains "TUIC 参数" "$links" 'congestion_control=bbr&alpn=h3'
check_contains "HY2 自签" "$links" 'insecure=1'

export tupt=21011
if auto_has_node_env; then pass "auto_has_node_env tupt"; else fail "auto_has_node_env tupt"; fi
check_contains "auto_collect_specs tupt" "$(auto_collect_specs)" 'tuic-v5 21011'
unset tupt

# 回归：auto_add_argo 的 local 变量不得遮蔽同名环境变量，否则 token 会退化成 temp。
export argo_mode=token endpoint_domain=argo.example.com argo_token=test-token
export ENV_UUID=bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb ENV_NAME=token-test
export ENV_ARGO_CDN_HOST=cf.example.com ENV_CDN_HOST=cdn.example.com ENV_ARGO_CDN_PORT=443
# XR-09：Argo 入站不得监听公网（cloudflared 回源只连 127.0.0.1）
if jq -e '.[] | select(.protocol == "vless-xhttp-argo")' "${NODES_FILE}" >/dev/null 2>&1; then
  in_argo="$(render_inbound_for_tag "$(jq -r 'to_entries[] | select(.value.protocol=="vless-xhttp-argo") | .key' "${NODES_FILE}" | head -n1)")"
  if [ "$(printf '%s' "${in_argo}" | jq -r '.listen')" = "127.0.0.1" ]; then
    pass "Argo 入站只绑本机"
  else
    fail "Argo 入站监听 0.0.0.0"
  fi
fi

# XR-07：第二个 TUIC/HY2 必须在写节点前被拒绝
if aux_singleton_available "tuic-v5" "tuic-second" >/dev/null 2>&1; then
  fail "aux_singleton_available 未拦截第二个 TUIC"
else
  pass "aux_singleton_available 拦截重复 TUIC"
fi

# XR-15：调试产物不得落到 /tmp
if grep -q '/tmp/xm-' lib/render.sh; then
  fail "render.sh 仍有 /tmp 调试产物"
else
  pass "调试产物不落 /tmp"
fi

if awk '/^prepare_data_plane_permissions\(\)/,/^}/' lib/service.sh | grep -F 'ensure_data_plane_user' >/dev/null; then
  pass "数据面权限前先建用户"
else
  fail "prepare_data_plane_permissions 未先 ensure_data_plane_user"
fi
# XR-04：数据面配置必须暂存到独立目录（/usr/local/etc 可能 0700 不可穿过）
if grep -q '^DATA_PLANE_DIR="${DATA_PLANE_DIR:-/var/lib/xray-manager/data}"' lib/service.sh \
   && grep -q 'stage_data_plane_config' lib/core.sh; then
  pass "数据面配置暂存"
else
  fail "数据面配置未走暂存路径"
fi

# XR-04：BusyBox setpriv 没有 --reuid，必须存在可移植降权回退
if grep -q 'data_plane_setpriv_supported' lib/service.sh \
   && grep -q 'exec su -s /bin/sh -c' lib/service.sh; then
  pass "BusyBox setpriv 降权回退"
else
  fail "缺少 BusyBox setpriv 降权回退"
fi

# XR-14：Xray 只发 .zip，必须有 unzip 之外的解压回退（EOL 系统装不上 unzip）
if grep -q 'python3 -m zipfile -e' lib/install.sh; then
  pass "zip 解压回退"
else
  fail "缺少 zip 解压回退"
fi

# XR-16：发布摘要门禁文件存在
if [ -f install.sh.sha256 ]; then pass "install.sh.sha256 存在"; else fail "缺少 install.sh.sha256"; fi

auto_add_argo 21012 >/dev/null 2>&1
if jq -e '.[] | select(.protocol == "vless-xhttp-argo" and .argo_mode == "token" and .endpoint_domain == "argo.example.com" and .preferred_domain == "cf.example.com")' "${NODES_FILE}" >/dev/null; then
  pass "auto_add_argo token 模式"
else
  fail "auto_add_argo token 模式被降级"
fi
if jq -e '.[] | select(.protocol == "vless-xhttp-argo" and .preferred_domain == "cf.example.com")' "${NODES_FILE}" >/dev/null; then
  pass "auto_add_argo 优选地址"
else
  fail "auto_add_argo 优选地址丢失"
fi

# 节点显示名：机器名原样保留，协议名固定大小写。
check_eq "命名：小写机器名+Reality" "$(ENV_NAME=hk-yt auto_node_name Reality)" "hk-yt-Reality"
check_eq "命名：大小写机器名+XHTTP" "$(ENV_NAME=HK-YT auto_node_name XHTTP)" "HK-YT-XHTTP"
check_eq "命名：TUIC" "$(ENV_NAME= auto_node_name TUIC)" "TUIC"
check_eq "命名：XUDP" "$(ENV_NAME=MiXeD auto_node_name XUDP)" "MiXeD-XUDP"



# --- 拓扑校验 ---------------------------------------------------------------
if XRAY_TOPOLOGY_ROWS=$'a\tvless-reality\t21001\t' xray_validate_topology 2>/dev/null; then pass "拓扑校验 接受合法节点集"; else fail "拓扑校验 接受合法节点集"; fi
if XRAY_TOPOLOGY_ROWS=$'a\tvless-reality\t21001\t\nb\totter\t21002\t' xray_validate_topology 2>/dev/null; then fail "拓扑校验 拒绝已退役 Otter 协议"; else pass "拓扑校验 拒绝已退役 Otter 协议"; fi
if xray_protocol_supported otter; then fail "协议表拒绝 Otter"; else pass "协议表拒绝 Otter"; fi
if grep -Fq otter_node_ready "${ROOT}/lib/cli-add.sh"; then fail "doctor 不再调用 Otter readiness"; else pass "doctor 不再调用 Otter readiness"; fi
if grep -Fq ot_quic_window "${ROOT}/lib/node-auto.sh"; then fail "自动安装不再保存 Otter 设置"; else pass "自动安装不再保存 Otter 设置"; fi
if grep -Eiq 'otter=1|Otter|OTTO' "${ROOT}/lib/sub.sh"; then fail "订阅不再广告 Otter"; else pass "订阅不再广告 Otter"; fi
if grep -Eq 'otter_start_node|otter_stop_all|otter_node_running|otter_service_unit' "${ROOT}/lib/uninstall.sh"; then fail "卸载回滚不再恢复 Otter"; else pass "卸载回滚不再恢复 Otter"; fi
if XRAY_TOPOLOGY_ROWS=$'a\tvless-reality\t21001\t\nb\tvless-xhttp-reality\t21001\t' xray_validate_topology 2>/dev/null; then fail "拓扑校验 拒绝端口冲突"; else pass "拓扑校验 拒绝端口冲突"; fi
if XRAY_TOPOLOGY_ROWS=$'a\tss\t21001\t' xray_validate_topology 2>/dev/null; then fail "拓扑校验 拒绝未支持协议"; else pass "拓扑校验 拒绝未支持协议"; fi
if XRAY_TOPOLOGY_ROWS=$'a\tvless-reality\t70000\t' xray_validate_topology 2>/dev/null; then fail "拓扑校验 拒绝越界端口"; else pass "拓扑校验 拒绝越界端口"; fi
if XRAY_TOPOLOGY_ROWS=$'a\ttuic-v5\t21001\t\nb\ttuic-v5\t21002\t' xray_validate_topology 2>/dev/null; then fail "拓扑校验 拒绝重复 TUIC sidecar"; else pass "拓扑校验 拒绝重复 TUIC sidecar"; fi
if XRAY_TOPOLOGY_ROWS=$'a\tvless-ws-argo\t21001\tbogus' xray_validate_topology 2>/dev/null; then fail "拓扑校验 拒绝非法 Argo 模式"; else pass "拓扑校验 拒绝非法 Argo 模式"; fi
if XRAY_TOPOLOGY_ROWS=$'a\thy2\t21001\t\nb\thy2\t21002\t' xray_validate_topology 2>/dev/null; then fail "拓扑校验 拒绝重复 Hysteria2 sidecar"; else pass "拓扑校验 拒绝重复 Hysteria2 sidecar"; fi
if grep -q "xray_validate_topology" lib/render.sh; then pass "render_config 渲染前调用拓扑校验"; else fail "render_config 渲染前调用拓扑校验"; fi

# --- 卸载前置校验 -----------------------------------------------------------
if uninstall_path_guard /usr/local/etc/xray-manager /usr/local/etc/xray-manager; then pass "uninstall_path_guard 接受字面量匹配路径"; else fail "uninstall_path_guard 接受字面量匹配路径"; fi
if uninstall_path_guard /usr/local/etc/xray-manager-x /usr/local/etc/xray-manager; then fail "uninstall_path_guard 拒绝路径漂移"; else pass "uninstall_path_guard 拒绝路径漂移"; fi
if uninstall_path_guard /usr/local/../etc /usr/local/../etc; then fail "uninstall_path_guard 拒绝 .. 组件"; else pass "uninstall_path_guard 拒绝 .. 组件"; fi
if uninstall_path_guard / /; then fail "uninstall_path_guard 拒绝根目录"; else pass "uninstall_path_guard 拒绝根目录"; fi
if uninstall_no_mounts /proc; then fail "uninstall_no_mounts 拒绝挂载点"; else pass "uninstall_no_mounts 拒绝挂载点"; fi
if uninstall_no_mounts /usr/local/etc/xray-manager; then pass "uninstall_no_mounts 接受普通目录"; else fail "uninstall_no_mounts 接受普通目录"; fi
if BASE_DIR=/tmp/xray-manager-drift uninstall_preflight; then fail "uninstall_preflight 拒绝被改写的 BASE_DIR"; else pass "uninstall_preflight 拒绝被改写的 BASE_DIR"; fi
# --- fake-IP DNS 不应被当作真实解析 ---
if argo_addr_is_fake_ip 198.18.1.12; then pass "fake-IP 地址被识别为非真实解析"; else fail "fake-IP 地址被识别为非真实解析"; fi
if argo_addr_is_fake_ip 1.1.1.1; then fail "真实地址不误判为 fake-IP"; else pass "真实地址不误判为 fake-IP"; fi



# --- cloudflared 跟随最新版通道 ---
# --- Xray 25.x 的 x25519 输出是 "Password:"（26.x 是 "Password (PublicKey):"）
for f in lib/node-auto.sh lib/node-add.sh; do
  if grep -q 'Password:\[\[:space:\]\]\*' "$f"; then pass "Reality 公钥解析兼容 Password 行 ($f)"; else fail "Reality 公钥解析兼容 Password 行 ($f)"; fi
done
_km="$(printf 'PrivateKey: SK\nPassword: PK\nHash32: HH\n')"
_got="$(printf '%s\n' "$_km" | sed -n 's/^Public[Kk]ey:[[:space:]]*//p; s/^Password:[[:space:]]*//p; s/^Password [Pp]ublic[Kk]ey:[[:space:]]*//p; s/^Password (PublicKey):[[:space:]]*//p; s/^Public key:[[:space:]]*//p' | head -n1)"
if [ "$_got" = "PK" ]; then pass "25.x 公钥可解析"; else fail "25.x 公钥可解析（得到 $_got）"; fi
_km2="$(printf 'PrivateKey: SK\nPassword (PublicKey): PK2\n')"
_got2="$(printf '%s\n' "$_km2" | sed -n 's/^Password (PublicKey):[[:space:]]*//p' | head -n1)"
if [ "$_got2" = "PK2" ]; then pass "26.x 公钥可解析"; else fail "26.x 公钥可解析"; fi
# --- Xray 内核固定版本（26.x 的 Reality 用 ML-KEM-768，Go 客户端只做 X25519）---
if grep -qE '^XRAY_VERSION="v25\.' "${ROOT}/metadata/upstream.env"; then pass "xray 固定在 25.x（兼容 mihomo/sing-box Reality)"; else fail "xray 固定在 25.x"; fi
if [ "$(grep -c '\[amd64\]="' "${ROOT}/metadata/upstream.env")" -ge 1 ] \
   && grep -qE '^XRAY_VERSION_PLAIN="25\.' "${ROOT}/metadata/upstream.env"; then pass "xray 版本与摘要表同步"; else fail "xray 版本与摘要表同步"; fi
if declare -F xray_core_version_matches_pin >/dev/null; then pass "xray 内核版本判定函数存在"; else fail "xray 内核版本判定函数存在"; fi
if awk '/^install_core_locked\(\)/,/^}/' "${ROOT}/lib/install.sh" | grep -F 'xray_core_version_matches_pin' >/dev/null; then pass "安装流程按固定版本跳过重复下载"; else fail "安装流程按固定版本跳过重复下载"; fi
if grep -qE "^CLOUDFLARED_CHANNEL=.*latest" "${ROOT}/metadata/upstream.env"; then pass "cloudflared 默认通道为 latest"; else fail "cloudflared 默认通道为 latest"; fi
if awk "/^install_cloudflared_candidate\(\)/,/^}/" "${ROOT}/lib/install.sh" | grep -F cloudflared_record_digest >/dev/null; then pass "TOFU 分支记录摘要"; else fail "TOFU 分支记录摘要"; fi
if declare -F cloudflared_resolve_target >/dev/null; then pass "cloudflared 通道解析器存在"; else fail "cloudflared 通道解析器存在"; fi
if grep -q "pin|latest|sha256" "${ROOT}/lib/install.sh"; then pass "cloudflared 候选接受 pin/latest"; else fail "cloudflared 候选接受 pin/latest"; fi
if bash "${ROOT}/tests/uninstall-transaction.sh" >/dev/null 2>&1; then pass "卸载隔离失败恢复、未知状态拒绝与共享入口保留"; else fail "卸载事务回归"; fi
if awk '/^node_tags_by_protocol\(\)/,/^}/' "${ROOT}/lib/core.sh" | grep -F 'sort_by(.key)' >/dev/null; then pass "协议筛选单次 jq"; else fail "协议筛选单次 jq"; fi
if grep -q 'value="ins" selected' "${ROOT}/interface/index.html"; then pass "网页默认追加式安装"; else fail "网页默认追加式安装"; fi
_cf_out="$(cloudflared_latest_tag() { printf 2099.2.2; }; CLOUDFLARED_CHANNEL=latest CLOUDFLARED_ALLOW_TOFU=1; cloudflared_resolve_target amd64 cloudflared-linux-amd64 2>/dev/null)"
_cf_a="${_cf_out%%|*}"; _cf_r="${_cf_out#*|}"; _cf_b="${_cf_r%%|*}"; _cf_c="${_cf_r#*|}"
if [ "${_cf_a}" = "2099.2.2" ] && [ -z "${_cf_b}" ] && [ "${_cf_c}" = "tofu" ]; then pass "latest 新版本走 TOFU（空摘要不丢字段）"; else fail "latest 新版本走 TOFU (actual [${_cf_out}])"; fi
_cf_out="$(cloudflared_latest_tag() { return 1; }; CLOUDFLARED_CHANNEL=latest; cloudflared_resolve_target amd64 cloudflared-linux-amd64 2>/dev/null)"
_cf_c="${_cf_out##*|}"
if [ "${_cf_c}" = "pin" ]; then pass "latest 查询失败回退固定版本"; else fail "latest 查询失败回退固定版本 (actual [${_cf_out}])"; fi

# --- v1.5.7 版本发现：curl / wget / git 任一可用 ---
_tag_out="$(command_exists() { [ "$1" = curl ] && return 1; return 0; }; wget() { printf '  Location: https://github.com/famintt/Xray-Manager/releases/tag/v9.9.8\n'; }; latest_release_tag 2>/dev/null)"
if [ "${_tag_out}" = "v9.9.8" ]; then pass "latest_release_tag 在无 curl 时回退 wget"; else fail "latest_release_tag 在无 curl 时回退 wget (actual [${_tag_out}])"; fi
_tag_out="$(command_exists() { case "$1" in curl|wget) return 1 ;; esac; return 0; }; git() { printf 'abc\trefs/tags/v9.9.7\n'; }; latest_release_tag 2>/dev/null)"
if [ "${_tag_out}" = "v9.9.7" ]; then pass "latest_release_tag 在无 curl/wget 时回退 git"; else fail "latest_release_tag 在无 curl/wget 时回退 git (actual [${_tag_out}])"; fi
_tag_out="$(command_exists() { [ "$1" = curl ] && return 1; return 0; }; wget() { printf '  Location: https://github.com/cloudflare/cloudflared/releases/tag/2099.2.2\n'; }; cloudflared_latest_tag 2>/dev/null)"
if [ "${_tag_out}" = "2099.2.2" ]; then pass "cloudflared_latest_tag 在无 curl 时回退 wget"; else fail "cloudflared_latest_tag 在无 curl 时回退 wget (actual [${_tag_out}])"; fi

# --- 菜单 1 与 7 合并（v1.3.6）---
if grep -q "1. 安装/更新（代码+组件+配置）" lib/menu.sh; then pass "菜单合并为安装/更新（代码+组件+配置）"; else fail "菜单合并为安装/更新（代码+组件+配置）"; fi
if grep -q "更新项目文件" lib/menu.sh; then fail "菜单不再有独立的更新项目文件"; else pass "菜单不再有独立的更新项目文件"; fi
if awk '/^update_all\(\)/,/^}/' lib/install.sh | grep -F "MANAGER_CHAIN_UPDATE" >/dev/null; then pass "update_all 先更新代码再装组件"; else fail "update_all 先更新代码再装组件"; fi
if grep -q "^  core)" lib/cli.sh; then pass "CLI 提供 core 动作"; else fail "CLI 提供 core 动作"; fi
if grep -q "CLOUDFLARED_ALLOW_TOFU:-0" lib/install.sh; then pass "TOFU 默认关闭（无摘要时回退固定版本）"; else fail "TOFU 默认关闭（无摘要时回退固定版本）"; fi
if awk '/^install_cloudflared_candidate\(\)/,/^}/' lib/install.sh | awk '/cloudflared_runtime_version_ok/{v=NR} /install_atomic/{i=NR} END{exit !(v>0 && i>0 && v<i)}'; then pass "候选在发布前校验运行版本"; else fail "候选在发布前校验运行版本"; fi
if awk '/^install_cloudflared_candidate\(\)/,/^}/' lib/install.sh | awk '/cloudflared_record_digest/{r=NR} /install_atomic/{i=NR} END{exit !(r>0 && i>0 && r<i)}'; then pass "TOFU 摘要先落盘再发布"; else fail "TOFU 摘要先落盘再发布"; fi
if awk '/^install_cloudflared_candidate\(\)/,/^}/' lib/install.sh | grep -F '下载 cloudflared ${version} 失败' >/dev/null; then pass "下载失败路径带错误信息"; else fail "下载失败路径带错误信息"; fi
if awk '/^cloudflared_runtime_version_ok\(\)/,/^}/' lib/install.sh | grep -F 'timeout -s KILL "$seconds"' >/dev/null; then pass "候选版本探测有超时"; else fail "候选版本探测有超时"; fi
# --- v1.5.8 SNI 候选与默认值改为冷门大学域名 ---
if sni_candidates | grep -qx "www.waikato.ac.nz" && sni_candidates | grep -qx "www.hku.hk" && ! sni_candidates | grep -qx "pypi.org"; then pass "SNI 候选使用大学域名"; else fail "SNI 候选使用大学域名"; fi
if grep -q 'DEFAULT_REALITY_SERVER="www.waikato.ac.nz"' xm.sh && grep -q 'DEFAULT_TLS_SERVER="www.waikato.ac.nz"' xm.sh; then pass "默认 SNI 改为大学域名"; else fail "默认 SNI 改为大学域名"; fi
if grep -q "www.ethz.ch" interface/index.html && ! grep -q "pypi.org" interface/index.html; then pass "interface 下拉列表同步大学域名"; else fail "interface 下拉列表同步大学域名"; fi

# ELF 加载器（Alpine gcompat）：exe 指向 ld-* 时按 argv 识别真实二进制
if command -v sleep >/dev/null 2>&1; then
  _sleep_bin="$(command -v sleep)"
  for _cand in /lib/ld-musl-*.so.1 /lib/ld-linux-*.so* /lib64/ld-linux-*.so* /usr/lib/*-linux-gnu/ld-linux-*.so*; do
    [ -x "${_cand}" ] || continue
    "${_cand}" "${_sleep_bin}" 20 &
    _ld_pid=$!
    sleep 0.3
    if kill -0 "${_ld_pid}" 2>/dev/null && [[ "$(readlink "/proc/${_ld_pid}/exe" 2>/dev/null || true)" == *ld-*.so* ]]; then
      if pid_matches_binary "${_ld_pid}" "${_sleep_bin}"; then pass "pid_matches_binary 识别 ELF 加载器启动的程序"; else fail "pid_matches_binary 识别 ELF 加载器启动的程序"; fi
      if pid_matches_binary "${_ld_pid}" "/nonexistent/other-binary"; then fail "pid_matches_binary 加载器场景拒绝无关程序"; else pass "pid_matches_binary 加载器场景拒绝无关程序"; fi
      kill "${_ld_pid}" 2>/dev/null || true
      break
    fi
    kill "${_ld_pid}" 2>/dev/null || true
    wait "${_ld_pid}" 2>/dev/null || true
  done
fi

if [ "${FAIL}" -gt 0 ]; then
  printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
  exit 1
fi
printf '\n%d passed, 0 failed\n' "${PASS}"
