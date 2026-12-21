#!/usr/bin/env bash
set -eEuo pipefail

cli_add_usage() {
  cat <<'EOF'
用法: xm add --protocol PROTOCOL [选项]

协议:
  reality         VLESS + Vision + Reality (TCP)
  xhttp-reality   VLESS + XHTTP + Reality
  grpc-reality    VLESS + gRPC + Reality
  ws              VLESS + WS + TLS + CDN
  xhttp-cdn       VLESS + XHTTP + TLS + CDN
  grpc-cdn        VLESS + gRPC + TLS + CDN
  argo            VLESS + WS/XHTTP/gRPC + Argo
  tuic            TUIC v5 (official tuic-server, UDP)
  hy2             Hysteria2 (official hysteria, UDP)

选项:
  --port PORT          监听端口；省略随机选择
  --name NAME          节点名称
  --sni DOMAIN         SNI；可用 auto 自动检测
  --uuid UUID          指定 UUID
  --password VALUE     指定密码
  --server-ip IP       分享链接使用的服务器 IP
  --direct-host HOST   直连协议使用的域名
  --cdn-host HOST      CDN 优选域名/地址
  --transport MODE     Argo 传输：ws / xhttp / grpc（默认 xhttp）
  --path PATH          WS/XHTTP 路径
  --service-name NAME  gRPC serviceName
  --argo-mode MODE     Argo 模式：temp / token（默认 temp）
  --argo-token TOKEN   Cloudflared 隧道 Token
  --endpoint-domain D  Argo 固定隧道域名
EOF
}

random_free_port() {
  local p
  # 复用 port_available（含元数据端口与 TCP+UDP 双查），避免撞上既有节点或 UDP sidecar 监听。
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    p=$(( (RANDOM * 32768 + RANDOM) % 50000 + 10000 ))
    if declare -F port_available >/dev/null 2>&1; then
      if port_available "${p}"; then
        printf '%s' "${p}"
        return 0
      fi
    elif ! command -v ss >/dev/null 2>&1 || ! ss -ltnuH 2>/dev/null | grep -q "[:.]${p} "; then
      printf '%s' "${p}"
      return 0
    fi
  done
  printf '%s' "443"
}

sni_candidates() {
  cat <<'EOF'
www.sinet.ad.jp
www.osaka-u.ac.jp
www.kyushu-u.ac.jp
www.nus.edu.sg
www.hku.hk
www.hkust.edu.hk
www.polyu.edu.hk
www.cmu.edu
www.waikato.ac.nz
www.ncku.edu.tw
www.ncu.edu.tw
www.ethz.ch
EOF
}

detect_sni_best() {
  local host result best tmp index=0 pid
  local -a pids=()
  command -v curl >/dev/null 2>&1 || return 1
  tmp="$(mktemp -d 2>/dev/null)" || return 1
  while IFS= read -r host; do
    [ -n "${host}" ] || continue
    (
      if result="$(curl -fsS --head --http2 --tlsv1.3 -o /dev/null --connect-timeout 3 --max-time 6 \
        -w '%{time_appconnect}\t%{http_version}' "https://${host}" 2>/dev/null)"; then
        printf '%s\t%s\n' "${host}" "${result}" >"${tmp}/${index}"
      fi
    ) &
    pids+=("$!")
    index=$((index + 1))
  done < <(sni_candidates)
  for pid in "${pids[@]}"; do
    wait "${pid}" 2>/dev/null || true
  done
  best="$(LC_ALL=C awk -F '\t' '
    NF == 3 && $3 == "2" && $2 ~ /^[0-9]+([.][0-9]+)?$/ && $2+0 > 0 && (!fastest || $2+0 < fastest) {
      fastest=$2+0; host=$1
    }
    END {print host}
  ' "${tmp}"/* 2>/dev/null </dev/null || true)"
  rm -rf -- "${tmp}"
  [ -n "${best}" ] || return 1
  printf '%s' "${best}"
}

cli_sni() {
  local best
  print_info "正在检测 Reality SNI 候选（TLS 1.3 + HTTP/2）..."
  if best="$(detect_sni_best)"; then
    print_ok "推荐 SNI：${best}"
  else
    print_warn "自动检测失败，建议使用 ${DEFAULT_TLS_SERVER}"
    return 1
  fi
}

# All option parsing finishes before auto_install may touch persistent state.
cli_require_value() {
  if [ "$#" -lt 2 ] || [ -z "${2:-}" ] || [[ "${2:-}" == --* ]]; then
    print_err "参数 ${1:-} 缺少值"
    return 2
  fi
}

cli_port_value() {
  [[ "${1:-}" =~ ^[0-9]{1,5}$ ]] || return 1
  local number=$((10#$1))
  [ "${number}" -ge 1 ] && [ "${number}" -le 65535 ] || return 1
  printf '%s' "${number}"
}

cli_add() {
  require_root
  local protocol="" port="" name="" sni="" uuid="" password="" server_ip="" direct_host=""
  local cdn_host="" transport="" path="" service_name="" argo_mode="" argo_token="" endpoint_domain=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --protocol|--port|--name|--sni|--uuid|--password|--server-ip|--direct-host|--cdn-host|--transport|--path|--service-name|--argo-mode|--argo-token|--endpoint-domain)
        cli_require_value "$@" || return 2 ;;
    esac
    case "$1" in
      --protocol) protocol="${2:-}"; shift 2 ;;
      --port) port="${2:-}"; shift 2 ;;
      --name) name="${2:-}"; shift 2 ;;
      --sni) sni="${2:-}"; shift 2 ;;
      --uuid) uuid="${2:-}"; shift 2 ;;
      --password) password="${2:-}"; shift 2 ;;
      --server-ip) server_ip="${2:-}"; shift 2 ;;
      --direct-host) direct_host="${2:-}"; shift 2 ;;
      --cdn-host) cdn_host="${2:-}"; shift 2 ;;
      --transport) transport="${2:-}"; shift 2 ;;
      --path) path="${2:-}"; shift 2 ;;
      --service-name) service_name="${2:-}"; shift 2 ;;
      --argo-mode) argo_mode="${2:-}"; shift 2 ;;
      --argo-token) argo_token="${2:-}"; shift 2 ;;
      --endpoint-domain) endpoint_domain="${2:-}"; shift 2 ;;
      -h|--help) cli_add_usage; return 0 ;;
      *) print_err "未知参数：$1"; cli_add_usage; return 2 ;;
    esac
  done
  [ -n "${protocol}" ] || { print_err "缺少 --protocol"; cli_add_usage; return 2; }
  if [ -z "${port}" ]; then
    port="$(random_free_port)"
  fi
  port="$(cli_port_value "${port}")" || { print_err "--port 必须为 1-65535 的整数"; return 2; }
  case "${protocol,,}" in
    reality|vless-reality|xhttp-reality|xhttp|grpc-reality|grpc|ws|vless-ws|vless-ws-tls|vless-ws-cdn|xhttp-cdn|grpc-cdn|argo|vless-argo|tuic|tuic-v5|tuic5|hysteria2|hy2) ;;
    *) print_err "不支持的协议：${protocol}"; return 2 ;;
  esac
  case "${transport}" in ''|ws|xhttp|grpc) ;; *) print_err "--transport 仅支持 ws/xhttp/grpc"; return 2 ;; esac
  case "${argo_mode}" in ''|temp|token) ;; *) print_err "--argo-mode 仅支持 temp/token"; return 2 ;; esac
  [ -n "${name}" ] || name="${protocol}-${port}"
  if [ "${sni}" = "auto" ]; then
    sni="$(detect_sni_best || printf '%s' "$DEFAULT_TLS_SERVER")"
  fi
  export name
  [ -n "${uuid}" ] && export uuid
  [ -n "${password}" ] && export passwd="${password}"
  [ -n "${server_ip}" ] && export server_ip
  [ -n "${direct_host}" ] && export direct_host
  [ -n "${cdn_host}" ] && export cdn_host
  [ -n "${path}" ] && export ws_path="${path}" xhttp_path="${path}"
  [ -n "${service_name}" ] && export grpc_service="${service_name}"
  case "${protocol,,}" in
    reality|vless-reality)
      export vlrt="${port}"
      [ -n "${sni}" ] && export vl_sni="${sni}"
      ;;
    xhttp-reality|xhttp)
      export xrpt="${port}"
      [ -n "${sni}" ] && export xr_sni="${sni}"
      ;;
    grpc-reality|grpc)
      export grpt="${port}"
      [ -n "${sni}" ] && export gr_sni="${sni}"
      ;;
    ws|vless-ws|vless-ws-tls|vless-ws-cdn)
      export wspt="${port}"
      [ -n "${sni}" ] && export ws_sni="${sni}"
      ;;
    xhttp-cdn)
      export xwpt="${port}"
      [ -n "${sni}" ] && export xw_sni="${sni}"
      ;;
    grpc-cdn)
      export gwpt="${port}"
      [ -n "${sni}" ] && export gw_sni="${sni}"
      ;;
    argo|vless-argo)
      export argo="vlpt" argo_pt="${port}"
      export argo_transport="${transport:-xhttp}"
      [ -n "${argo_mode}" ] && export argo_mode="${argo_mode}"
      [ -n "${argo_token}" ] && export argo_token="${argo_token}"
      [ -n "${endpoint_domain}" ] && export endpoint_domain="${endpoint_domain}"
      ;;
    tuic|tuic-v5|tuic5)
      export tupt="${port}"
      [ -n "${sni}" ] && export tu_sni="${sni}"
      ;;
    hysteria2|hy2)
      export hypt="${port}"
      [ -n "${sni}" ] && export hy_sni="${sni}"
      ;;
    *)
      print_err "不支持的协议：${protocol}"; return 2
      ;;
  esac
  auto_install ins
}

cli_status() {
  local format="table" n=0 state cc
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --format)
        [ "$#" -ge 2 ] || { print_err "--format 缺少参数值（可选 table/json/tsv）"; return 2; }
        format="$2"
        shift 2
        ;;
      --json) format="json"; shift ;;
      --tsv) format="tsv"; shift ;;
      *) shift ;;
    esac
  done
  init_storage
  n="$(jq 'length' "${NODES_FILE}" 2>/dev/null || printf '0')"
  state="$(service_state)"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf 'unknown')"
  case "${format}" in
    json)
      jq -n \
        --arg version "${SCRIPT_VERSION}" \
        --arg service "${state}" \
        --arg nodes "${n}" \
        --arg config "${CONFIG_FILE}" \
        --arg congestion "${cc}" \
        '{version:$version,service:$service,nodes:($nodes|tonumber),config:$config,congestion:$congestion}'
      ;;
    tsv)
      printf '%s\t%s\t%s\t%s\t%s\n' "${SCRIPT_VERSION}" "${state}" "${n}" "${CONFIG_FILE}" "${cc}"
      ;;
    *)
      printf '版本: %s\n' "${SCRIPT_VERSION}"
      printf '服务: %s\n' "${state}"
      printf '节点: %s\n' "${n}"
      printf '配置: %s\n' "${CONFIG_FILE}"
      component_status_text
      ;;
  esac
}

cli_doctor() {
  local fail=0 warn=0 cert avail_mb cc rc=0
  printf '== %s doctor ==\n' "${SCRIPT_VERSION}"
  component_status_text
  printf '资源（只读）：\n'
  resource_memory_snapshot
  resource_budget_snapshot || { print_warn '资源预算未知。'; warn=$((warn + 1)); }
  if [ -x "${XRAY_BIN}" ]; then
    print_ok "内核可执行"
  else
    print_err "内核不可执行：${XRAY_BIN}"
    fail=1
  fi
  if [ -s "${CONFIG_FILE}" ]; then
    print_ok "配置文件存在"
  else
    print_err "配置文件缺失：${CONFIG_FILE}"
    fail=1
  fi
  if [ -x "${XRAY_BIN}" ] && [ -s "${CONFIG_FILE}" ]; then
    if ! command_exists timeout; then
      print_err "缺少 timeout，无法有界执行配置校验。"
      fail=1
    else
      # 慢机（低配 ARM/小内存）冷启动校验可达十余秒；15s 会把正常配置误判为失败。
      timeout -k 1 30 "${XRAY_BIN}" run -test -c "${CONFIG_FILE}" >/dev/null 2>&1 || rc=$?
      if [ "${rc}" = 0 ]; then
        print_ok "配置校验通过"
      elif [ "${rc}" = 124 ] || [ "${rc}" = 137 ]; then
        print_err "配置校验超时（30 秒内未完成），请检查系统负载后重试。"
        fail=1
      else
        print_err "配置校验失败（退出码 ${rc}）"
        fail=1
      fi
    fi
  fi
  case "$(service_state)" in
    *运行中*) print_ok "服务运行中" ;;
    未知*) print_warn '服务状态未知；请检查服务管理器。'; fail=1 ;;
    *) print_err "服务未运行"; fail=1 ;;
  esac
  if argo_required && [ ! -x "${CLOUDFLARED_BIN}" ]; then
    print_err "已启用 Argo 但缺少 cloudflared：${CLOUDFLARED_BIN}"
    fail=1
  fi
  local tags tag protocol config binary pidfile port
  tags="$(iter_node_tags)" || { print_err '节点清单读取失败。'; fail=1; tags=''; }
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    protocol="$(node_value "$tag" protocol)" || { fail=1; continue; }
    if ! xray_protocol_supported "$protocol"; then
      print_err "节点协议不受支持：$tag (${protocol:-<空>})"
      fail=1
      continue
    fi
    case "$protocol" in
      tuic-v5) config="$TUIC_CONFIG_FILE"; binary="$TUIC_BIN"; pidfile="$TUIC_PID_FILE" ;;
      hy2) config="$HYSTERIA_CONFIG_FILE"; binary="$HYSTERIA_BIN"; pidfile="$HYSTERIA_PID_FILE" ;;
      *-argo) aux_pid_alive "$RUNTIME_DIR/$tag.pid" "$CLOUDFLARED_BIN" || { print_err "Argo 未就绪：$tag"; fail=1; }; continue ;;
      *) continue ;;
    esac
    port="$(aux_config_port "$config")" && aux_listener_ready "$pidfile" "$binary" "$port" || { print_err "sidecar 未就绪：$tag"; fail=1; }
  done <<<"$tags"
  if [ -d "${CERT_DIR}" ] && command_exists openssl; then
    while IFS= read -r cert; do
      [ -n "${cert}" ] || continue
      if ! openssl x509 -in "${cert}" -noout -checkend 604800 >/dev/null 2>&1; then
        print_warn "证书已过期或将于 7 天内到期：${cert}"
        warn=$((warn + 1))
      fi
    done < <(find "${CERT_DIR}" -maxdepth 1 -type f -name '*.crt' 2>/dev/null)
  fi
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  if [ -n "${cc}" ]; then
    if [ "${cc}" = "bbr" ]; then
      print_ok "内核拥塞控制：${cc}"
    else
      print_info "内核拥塞控制：${cc}（可在菜单 7 启用 BBR）"
    fi
  fi
  avail_mb="$(df -Pm "${BASE_DIR}" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
  if [[ "${avail_mb}" =~ ^[0-9]+$ ]] && [ "${avail_mb}" -lt 200 ]; then
    print_warn "磁盘剩余空间较低：${avail_mb}MB（建议清理日志/缓存）"
    warn=$((warn + 1))
  fi
  if [ "${fail}" -eq 0 ]; then
    if [ "${warn}" -gt 0 ]; then
      print_ok "doctor 检查通过（含 ${warn} 项提醒）"
    else
      print_ok "doctor 检查通过"
    fi
  else
    print_warn "doctor 检查发现问题"
  fi
  return "${fail}"
}

cli_fw_usage() {
  cat <<'EOF'
用法: xm fw list
      xm fw open --port PORT [--proto tcp|udp]
      xm fw close --port PORT [--proto tcp|udp]

PORT 为 1-65535 的十进制整数。仅使用已启用的 ufw / firewalld；
否则操作已安装的 iptables 和 ip6tables，裸规则仅当前运行期生效。
EOF
}

cli_fw() {
  require_root
  local cmd="${1:-list}" port="" proto="tcp" backend="" ufw_status="" tool rc
  [ "$#" -eq 0 ] || shift
  case "${cmd}" in -h|--help) cli_fw_usage; return 0 ;; esac
  if [ "${cmd}" = list ] && [ "$#" -gt 0 ]; then
    print_err "用法: xm fw list"; return 2
  fi
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --port|--proto) cli_require_value "$@" || return 2 ;;
    esac
    case "$1" in
      --port) port="$2"; shift 2 ;;
      --proto) proto="$2"; shift 2 ;;
      -h|--help) cli_fw_usage; return 0 ;;
      *) print_err "未知参数：$1"; cli_fw_usage; return 2 ;;
    esac
  done
  case "${cmd}" in
    list)
      [ -z "${port}" ] && [ "${proto}" = tcp ] || { print_err "用法: xm fw list"; return 2; }
      ;;
    open|close)
      port="$(cli_port_value "${port}")" || { print_err "--port 必须为 1-65535 的整数"; return 2; }
      case "${proto}" in tcp|udp) ;; *) print_err "--proto 仅支持 tcp/udp"; return 2 ;; esac
      ;;
    *) print_err "未知 fw 子命令：${cmd}"; cli_fw_usage; return 2 ;;
  esac

  if command -v ufw >/dev/null 2>&1; then
    ufw_status="$(LC_ALL=C ufw status)" || { print_err "无法读取 ufw 状态"; return 1; }
    if printf '%s\n' "${ufw_status}" | grep -Eq '^Status:[[:space:]]+active([[:space:]]|$)'; then
      backend=ufw
    elif ! printf '%s\n' "${ufw_status}" | grep -Eq '^Status:[[:space:]]+inactive([[:space:]]|$)'; then
      print_err "无法识别 ufw 状态"; return 1
    fi
  fi
  if [ -z "${backend}" ] && command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    backend=firewalld
  fi

  case "${backend}" in
    ufw)
      case "${cmd}" in
        list) printf '%s\n' "${ufw_status}"; return 0 ;;
        open) ufw allow "${port}/${proto}" || return 1 ;;
        close) ufw delete allow "${port}/${proto}" || return 1 ;;
      esac
      ;;
    firewalld)
      case "${cmd}" in
        list) firewall-cmd --list-all; return $? ;;
        open)
          firewall-cmd --add-port="${port}/${proto}" >/dev/null || return 1
          firewall-cmd --permanent --add-port="${port}/${proto}" >/dev/null || { print_err "运行期规则已添加，但永久规则保存失败"; return 1; }
          ;;
        close)
          firewall-cmd --remove-port="${port}/${proto}" >/dev/null || return 1
          firewall-cmd --permanent --remove-port="${port}/${proto}" >/dev/null || { print_err "运行期规则已删除，但永久规则删除失败"; return 1; }
          ;;
      esac
      ;;
    *)
      local -a tools=() rule=(-p "${proto}" --dport "${port}" -j ACCEPT)
      for tool in iptables ip6tables; do
        if command -v "${tool}" >/dev/null 2>&1; then
          tools+=("${tool}")
          if [ "${cmd}" != list ]; then
            "${tool}" -S INPUT >/dev/null || { print_err "无法读取 ${tool} INPUT 规则"; return 1; }
          fi
        else
          print_warn "未检测到 ${tool}，对应地址族规则未处理。"
        fi
      done
      [ "${#tools[@]}" -gt 0 ] || { print_err "未检测到已启用的 ufw/firewalld 或 iptables/ip6tables"; return 1; }
      for tool in "${tools[@]}"; do
        case "${cmd}" in
          list) printf '== %s ==\n' "${tool}"; "${tool}" -S INPUT || return 1 ;;
          open|close)
            if "${tool}" -C INPUT "${rule[@]}" >/dev/null 2>&1; then
              if [ "${cmd}" = close ]; then
                "${tool}" -D INPUT "${rule[@]}" || return 1
              fi
            else
              rc=$?
              [ "${rc}" -eq 1 ] || { print_err "${tool} 规则检查失败（${rc}）"; return 1; }
              if [ "${cmd}" = open ]; then
                "${tool}" -I INPUT "${rule[@]}" || return 1
              fi
            fi
            ;;
        esac
      done
      [ "${cmd}" = list ] && return 0
      print_warn "裸 iptables/ip6tables 规则不会自动持久化，请自行保存。"
      ;;
  esac
  print_ok "防火墙${cmd}：${port}/${proto}"
}
