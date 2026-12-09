#!/usr/bin/env bash
# SOURCE_ROOT 由 xm_load_all 的 xm_module_path 消费（跨文件引用），豁免 SC2034。
# shellcheck disable=SC2034
set -eEuo pipefail

umask 077

BASE_DIR="${BASE_DIR:-/usr/local/etc/xray-manager}"
LIB_DIR="${LIB_DIR:-/usr/local/lib/xray-manager}"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}"
CONFIG_FILE="${CONFIG_FILE:-${BASE_DIR}/config.json}"
RUNTIME_DIR="${RUNTIME_DIR:-${BASE_DIR}/runtime}"
LOG_DIR="${LOG_DIR:-${BASE_DIR}/logs}"
SERVICE_NAME="${SERVICE_NAME:-xray-manager}"
PID_FILE="${PID_FILE:-${RUNTIME_DIR}/xray.pid}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_ROOT=""
if [ -f "${SCRIPT_DIR}/../lib/env.sh" ]; then
  SOURCE_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
  # shellcheck source=../lib/env.sh
  . "${SCRIPT_DIR}/../lib/env.sh"
elif [ -f "${LIB_DIR}/env.sh" ]; then
  # shellcheck source=/usr/local/lib/xray-manager/env.sh
  . "${LIB_DIR}/env.sh"
else
  echo "未找到 env.sh。" >&2
  exit 1
fi

# XR-12：upstream.env 提供 sidecar 资产表/镜像地址；缺它时 watchdog 里
# ensure_aux_services 一旦真的要装核心就会读到未定义数组。
if [ -n "${SOURCE_ROOT}" ] && [ -f "${SOURCE_ROOT}/metadata/upstream.env" ]; then
  # shellcheck source=metadata/upstream.env
  . "${SOURCE_ROOT}/metadata/upstream.env"
elif [ -f "${LIB_DIR}/upstream.env" ]; then
  # shellcheck source=/usr/local/lib/xray-manager/upstream.env
  . "${LIB_DIR}/upstream.env"
fi

if ! xm_load_all; then
  exit 1
fi

require_bash4
setup_common_traps

start_non_systemd_singbox() {
  if [ ! -x "${XRAY_BIN}" ] || [ ! -f "${CONFIG_FILE}" ]; then
    return 0
  fi

  if ! "${XRAY_BIN}" run -test -c "${CONFIG_FILE}" >/dev/null 2>&1; then
    print_warn "配置校验失败，已跳过 xray 重启。"
    return 0
  fi
  stage_xray_data_plane_config || return 1

  rotate_log_file "${LOG_DIR}/xray.log" || true
  local mem_limit
  mem_limit="$(go_mem_limit_value)"
  local env_prefix=()
  if [ -n "${mem_limit}" ]; then
    env_prefix+=(GOMEMLIMIT="${mem_limit}")
  fi
  env_prefix+=(GOGC="$(go_gc_value "${mem_limit}")")
  (
    trap '' HUP
    close_inherited_lock_fd
    [ "${#env_prefix[@]}" -eq 0 ] || export "${env_prefix[@]}"
    cd "$DATA_PLANE_DIR" || exit 1
    XM_BIND_LOW_PORT=1 run_data_plane "$XRAY_BIN" run -c "$DATA_PLANE_DIR/xray.json"
  ) >>"${LOG_DIR}/xray.log" 2>&1 </dev/null &
  write_pid_file "${PID_FILE}" "$!"
}

ensure_log_rotation() {
  rotate_log_file "${LOG_DIR}/xray.log" || true
  # cloudflared 节点日志同样按大小轮转，防止长期运行无上限增长
  local lf
  while IFS= read -r lf; do
    [ -n "${lf}" ] || continue
    rotate_log_file "${lf}" || true
  done < <(find "${LOG_DIR}" -type f -name '*.cloudflared.log' 2>/dev/null)
  # 1.1：cache.db 连接缓存超阈值清空。XR-12：只能在 xray 未运行时删——
  # 运行中的实例持有该文件，删除会让它继续写已 unlink 的 inode，重启后缓存空档。
  local cache_file cache_size
  cache_file="${RUNTIME_DIR}/cache.db"
  if [ -f "${cache_file}" ] && ! xray_process_running; then
    cache_size="$(wc -c <"${cache_file}" 2>/dev/null | tr -d '[:space:]')"
    if [ -n "${cache_size}" ] && [ "${cache_size}" -gt $((LOG_ROTATE_SIZE_MB * 1024 * 1024)) ]; then
      rm -f "${cache_file}"
      print_warn "cache.db 超过 ${LOG_ROTATE_SIZE_MB}MB，已清空重建。"
    fi
  fi
}

# XR-12：判断 xray 是否在跑（systemd/openrc/standalone 三种部署统一语义），
# 供 cache.db 清理与 sidecar 决策使用。
xray_process_running() {
  if systemd_available; then
    systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null && return 0
  elif openrc_available; then
    rc-service "${SERVICE_NAME}" status >/dev/null 2>&1 && return 0
  fi
  local pid
  pid="$(read_pid_file "${PID_FILE}" 2>/dev/null || true)"
  [ -n "${pid}" ] && pid_matches_binary_or_alive "${pid}" "${XRAY_BIN}"
}

# 5.2：数据面健康判定——TCP 任一可探活即健康；全 UDP / 混合部署在进程存活前提下
# 额外旁路 UDP(QUIC) 端口绑定探测（TCP 探活对 hy2/tuic 无意义）：
#   UDP 节点存在且全部未绑定 → 假活；status=2(全 UDP) 且绑定正常 → 健康。
singbox_healthy() {
  local status=0 udp_cnt
  # set -e 下用 || 捕获探活退出码，防止假死/不适用时提前退出
  singbox_probe_status || status=$?
  [ "${status}" = 0 ] && return 0
  udp_cnt="$(udp_node_count)"
  if [ "${udp_cnt}" -gt 0 ]; then
    if any_udp_port_bound; then
      return 0
    fi
    return 1
  fi
  [ "${status}" = 2 ] && return 0
  return 1
}

# P2：数据面探活失败计数与升级——按 XM_PROBE_FAIL_LIMIT（默认 3）
# 允许达 N 次连续失败后才强制重启（失败计数在下一轮探活成功时清零）。
# 三态语义见 singbox_probe_status：0=健康、1=假死候选、2=不适用。
probe_fail_escalate() {
  # XR-12：入参是部署形态（systemd/openrc/standalone），不是待 eval 的命令串。
  # 旧实现把命令拼成字符串再 eval，节点 tag/域名一旦含特殊字符就会执行注入内容。
  local mode="$1"
  local probe_fail_file="${RUNTIME_DIR}/probe_fail_count"
  local probe_fail probe_fail_limit
  probe_fail_limit="${XM_PROBE_FAIL_LIMIT:-3}"
  if [ -f "${probe_fail_file}" ]; then
    probe_fail="$(tr -dc '0-9' <"${probe_fail_file}" 2>/dev/null || true)"
  fi
  probe_fail="${probe_fail:-0}"
  probe_fail=$((probe_fail + 1))
  printf '%s' "${probe_fail}" >"${probe_fail_file}"
  chmod 600 "${probe_fail_file}"
  if [ "${probe_fail}" -lt "${probe_fail_limit}" ]; then
    print_warn "xray 数据面探活失败 ${probe_fail}/${probe_fail_limit} 次，暂不重启（避免瞬断误杀）。"
    return 0
  fi
  rm -f "${probe_fail_file}"
  print_warn "xray 连续 ${probe_fail} 次数据面探活失败，判定假死，强制重启。"
  # 保留崩溃前日志快照，避免重启后覆盖故障现场
  if [ -s "${LOG_DIR}/xray.log" ] && [ ! -L "${LOG_DIR}/xray.log" ] && [ ! -L "${LOG_DIR}/xray.log.prev" ]; then
    cp -p -- "${LOG_DIR}/xray.log" "${LOG_DIR}/xray.log.prev" 2>/dev/null || true
    chmod 600 "${LOG_DIR}/xray.log.prev" 2>/dev/null || true
  fi
  # 1.2：重启前 dump 当前活动连接快照到运行时日志，辅助根因定位
  clash_api_dump_connections || true
  case "${mode}" in
  systemd) systemctl restart "${SERVICE_NAME}" >/dev/null 2>&1 || true ;;
  openrc) rc-service "${SERVICE_NAME}" restart >/dev/null 2>&1 || rc-service "${SERVICE_NAME}" start >/dev/null 2>&1 || true ;;
  standalone)
    kill_pid_file "${PID_FILE}" "${XRAY_BIN}"
    start_non_systemd_singbox
    ;;
  *) print_warn "未知重启形态 ${mode}，跳过重启。" ;;
  esac
}

ensure_singbox() {
  if [ ! -x "${XRAY_BIN}" ] || [ ! -f "${CONFIG_FILE}" ]; then
    return 0
  fi

  local pid

  if systemd_available; then
    if ! systemctl is-active --quiet "${SERVICE_NAME}"; then
      systemctl restart "${SERVICE_NAME}" >/dev/null 2>&1 || true
      return 0
    fi
    if singbox_healthy; then
      rm -f "${RUNTIME_DIR}/probe_fail_count"
      return 0
    fi
    probe_fail_escalate "systemd"
    return 0
  fi

  if openrc_available; then
    if rc-service "${SERVICE_NAME}" status >/dev/null 2>&1; then
      if singbox_healthy; then
        rm -f "${RUNTIME_DIR}/probe_fail_count"
        return 0
      fi
      probe_fail_escalate "openrc"
      return 0
    fi
    kill_pid_file "${PID_FILE}" "${XRAY_BIN}"
    rc-service "${SERVICE_NAME}" restart >/dev/null 2>&1 || rc-service "${SERVICE_NAME}" start >/dev/null 2>&1 || true
    return 0
  fi

  pid="$(read_pid_file "${PID_FILE}" 2>/dev/null || true)"
  # 存活且（/proc 可用时）确为 xray 实例才认为健康，防止 PID 复用导致漏重启
  if [ -n "${pid}" ] && pid_matches_binary_or_alive "${pid}" "${XRAY_BIN}"; then
    # S1：进程存活但数据传输面无响应时视为假死候选，按失败计数升级重启；
    # 全 UDP 部署由 singbox_healthy 的端口绑定旁路判定。
    if singbox_healthy; then
      rm -f "${RUNTIME_DIR}/probe_fail_count"
      return 0
    fi
    probe_fail_escalate "standalone"
    return 0
  fi

  rm -f "${PID_FILE}"
  start_non_systemd_singbox
}

start_temp_tunnel() {
  local tag="$1"
  local local_port pid_file log_file domain tmp_pid
  local_port="$(node_value "$tag" "port")"
  pid_file="${RUNTIME_DIR}/${tag}.pid"
  log_file="${LOG_DIR}/${tag}.cloudflared.log"

  : >"${log_file}"
  chmod 600 "${log_file}"
  # 截断（非追加）启动：日志只含本次进程内容，避免 parse_trycloudflare_domain
  # 从上一轮已死的 cloudflared 进程残留中误取旧域名（stale domain）。
  # 与 xm.sh start_argo_node 的 `: >` 语义一致。
  # 启动前清空旧域名：隧道失败时分享链接不再显示失效地址。
  # 用非阻塞 try_acquire_lock：watchdog 场景外层已释放锁，拿不到锁时
  # 跳过本轮写（与 watchdog 兜底语义一致），绝不在此阻塞占用 watch 周期。
  if ! try_acquire_lock; then
    print_warn "无法获取锁，跳过 ${tag} 的临时 Argo 域名清理。"
    return 1
  fi
  json_set_field "${NODES_FILE}" "${tag}" "endpoint_domain" "" 2>/dev/null || true
  release_lock
  # XR-12：复用 launch_cloudflared，避免 watchdog 与 argo.sh 参数漂移
  launch_cloudflared "${log_file}" "" --url "http://127.0.0.1:${local_port}"
  tmp_pid="${CLOUDFLARED_LAST_PID}"
  write_pid_file "${pid_file}" "${tmp_pid}"

  # 域名需通过公共 DNS 发布确认（DoH）才写入节点，防止"看似成功实则不可解析"；
  # 传入 pid：进程假死/提前退出时快速失败，不等满 60s 超时
  if domain="$(wait_for_trycloudflare_domain_verified "${log_file}" 60 1 "${tmp_pid}")"; then
    try_acquire_lock || {
      kill_pid_file "${pid_file}" "${CLOUDFLARED_BIN}"
      print_warn "写入 ${tag} 的临时 Argo 域名时无法获取锁，已保留隧道待下轮确认。"
      return 1
    }
    if jq -e --arg tag "$tag" 'has($tag)' "${NODES_FILE}" >/dev/null 2>&1; then
      if ! json_set_field "${NODES_FILE}" "${tag}" "endpoint_domain" "${domain}"; then
        kill_pid_file "${pid_file}" "${CLOUDFLARED_BIN}"
        print_warn "写入 ${tag} 的临时 Argo 域名失败。"
      fi
    else
      kill_pid_file "${pid_file}" "${CLOUDFLARED_BIN}"
    fi
    release_lock
  else
    kill_pid_file "${pid_file}" "${CLOUDFLARED_BIN}"
    try_acquire_lock || {
      print_warn "等待 ${tag} 的临时 Argo 域名超时，且无法获取锁清除旧域名。"
      return 1
    }
    json_set_field "${NODES_FILE}" "${tag}" "endpoint_domain" "" 2>/dev/null || true
    release_lock
    print_warn "等待 ${tag} 的临时 Argo 域名超时（含 DNS 发布确认），已清除旧域名。"
  fi
}

start_token_tunnel() {
  local tag="$1"
  local token pid_file log_file
  token="$(secret_value "$tag" "argo_token")"
  if [ -z "${token}" ]; then
    print_warn "节点 ${tag} 的 Argo Token 为空，已跳过启动。"
    return 0
  fi
  pid_file="${RUNTIME_DIR}/${tag}.pid"
  log_file="${LOG_DIR}/${tag}.cloudflared.log"

  : >"${log_file}"
  chmod 600 "${log_file}"
  # token 经环境变量传入，避免明文出现在进程命令行（ps 可见）
  launch_cloudflared "${log_file}" "${token}" run
  write_pid_file "${pid_file}" "${CLOUDFLARED_LAST_PID}"
  date +%s >"${RUNTIME_DIR}/${tag}.started_at" 2>/dev/null || true
}

ensure_argo_nodes() {
  local tag protocol mode pid_file pid
  local restarts last_restart now backoff restart_at_file
  [ -f "${NODES_FILE}" ] || return 0
  [ -x "${CLOUDFLARED_BIN}" ] || return 0

  # 9.3：jq 批量化——一次 bulk 拿到全部 (tag, protocol, argo_mode)，替代逐 tag node_value
  # node_meta_bulk 输出 4 列(key/protocol/port/argo_mode)：port 用占位列吸收，
  # 否则 mode 拿到的仍是 port，token 节点会被当临时隧道重启（F-09）
  while IFS=$'\t' read -r tag protocol _port mode; do
    [ -n "${tag}" ] || continue
    case "${protocol}" in *-argo) ;; *) continue ;; esac

    pid_file="${RUNTIME_DIR}/${tag}.pid"
    pid="$(read_pid_file "${pid_file}" 2>/dev/null || true)"
    # 存活且（/proc 可用时）确为 cloudflared 实例才跳过重启，防止 PID 复用漏拉起
    if [ -n "${pid}" ] && pid_matches_binary_or_alive "${pid}" "${CLOUDFLARED_BIN}"; then
      # 5.4：token 固定隧道做健康探活（endpoint_domain:443）；临时隧道不探（域名属云端分配）
      if [ "${mode}" = "token" ]; then
        if probe_token_tunnel "${tag}"; then
          reset_restart_count "${tag}"
        fi
      else
        # 隧道长时间稳定运行：清零崩溃计数，避免旧失败影响后续退避
        reset_restart_count "${tag}"
      fi
      continue
    fi

    # S2：崩溃退避——按 2^(n-1) 秒退避（封顶 30min），防止崩溃循环秒级重启风暴
    restarts="$(read_restart_count "$tag")"
    if [ "${restarts}" -gt 0 ]; then
      backoff="$(argo_backoff_delay "${restarts}")"
      restart_at_file="${RUNTIME_DIR}/${tag}.restart_at"
      if [ -f "${restart_at_file}" ]; then
        last_restart="$(tr -dc '0-9' <"${restart_at_file}" 2>/dev/null | head -c 12 || true)"
        last_restart="${last_restart:-0}"
        now="$(date +%s 2>/dev/null || echo 0)"
        if [ -n "${now}" ] && [ $((now - last_restart)) -lt "${backoff}" ]; then
          print_warn "节点 ${tag} 处于退避窗口（第 ${restarts} 次崩溃，${backoff}s 内不再重启）。"
          continue
        fi
      fi
    fi

    rm -f "${pid_file}"
    if [ "${mode}" = "token" ]; then
      if start_token_tunnel "${tag}"; then
        bump_restart_count "${tag}"
        date +%s >"${RUNTIME_DIR}/${tag}.restart_at" 2>/dev/null || true
      fi
    else
      release_lock
      if start_temp_tunnel "${tag}"; then
        # 临时隧道启动即记录，成功与否由下轮域名核验/进程存活清空计数
        bump_restart_count "${tag}"
        date +%s >"${RUNTIME_DIR}/${tag}.restart_at" 2>/dev/null || true
      fi
      try_acquire_lock || true
    fi
  done < <(node_meta_bulk)
}

# 5.4：token 固定隧道的健康探活。
# 不能只看公网 endpoint_domain:443：该探测会受本机 DNS/出网、Cloudflare 边缘
# 和隧道刚启动尚未注册影响；旧逻辑两轮失败就 SIGTERM，实测把已注册的健康隧道
# 每两分钟杀掉一次，表现为 Argo 永久 530。
# 现在的判定：
#   1) 启动后 XM_TUNNEL_PROBE_GRACE 秒内不判死（cloudflared 注册常需 60-90s）；
#   2) 日志出现 Registered tunnel connection 且没有 terminal 事件 -> 健康；
#   3) 公网 443 探测仅作告警，不作为杀进程依据；
#   4) 只有 grace 后仍无注册、或日志明确 no more connections/Tunnel server stopped
#      才累计失败并按 XM_TUNNEL_PROBE_LIMIT 退避重启。
probe_token_tunnel() {
  local tag="$1"
  local domain fail_file fails now started_at grace elapsed log_file
  domain="$(node_value "$tag" "endpoint_domain")"
  [ -n "${domain}" ] || return 0

  log_file="${LOG_DIR}/${tag}.cloudflared.log"
  grace="${XM_TUNNEL_PROBE_GRACE:-180}"
  now="$(date +%s 2>/dev/null || printf 0)"
  started_at="$(tr -dc '0-9' <"${RUNTIME_DIR}/${tag}.started_at" 2>/dev/null | head -c 12 || true)"
  started_at="${started_at:-0}"
  if [ "${started_at}" -eq 0 ] && [ -f "${log_file}" ]; then
    started_at="$(stat -c %Y "${log_file}" 2>/dev/null || printf 0)"
  fi
  if [ "${started_at}" -gt 0 ] && [ "${now}" -gt 0 ]; then
    elapsed=$((now - started_at))
    if [ "${elapsed}" -lt "${grace}" ]; then
      return 0
    fi
  fi

  if grep -q 'Registered tunnel connection' "${log_file}" 2>/dev/null &&
     ! tail -n 80 "${log_file}" 2>/dev/null | grep -qE 'no more connections active|Tunnel server stopped'; then
    # 已注册连接：公网 443 探测失败可能只是本机 DNS/边缘策略，保留进程。
    if ! probe_tcp_port "${domain}" 443 3; then
      print_warn "token 隧道 ${tag} 已注册，但本机探测 ${domain}:443 失败；保留隧道，稍后复核。"
    fi
    rm -f "${RUNTIME_DIR}/${tag}.tunnel_probe_fail"
    return 0
  fi

  fail_file="${RUNTIME_DIR}/${tag}.tunnel_probe_fail"
  fails="$(tr -dc '0-9' <"${fail_file}" 2>/dev/null || true)"
  fails="${fails:-0}"
  fails=$((fails + 1))
  printf '%s' "${fails}" >"${fail_file}"
  chmod 600 "${fail_file}" 2>/dev/null || true
  if [ "${fails}" -ge "${XM_TUNNEL_PROBE_LIMIT:-2}" ]; then
    print_warn "token 隧道 ${tag} 连续 ${fails} 轮无注册连接（${domain}:443），判定假活，准备退避重启。"
    rm -f "${fail_file}"
    kill_pid_file "${RUNTIME_DIR}/${tag}.pid" "${CLOUDFLARED_BIN}"
    return 1
  fi
  print_warn "token 隧道 ${tag} 第 ${fails}/${XM_TUNNEL_PROBE_LIMIT:-2} 轮无注册连接（${domain}:443 不可达）。"
  return 0
}

# 5.5：minimal metrics——每轮 watchdog 追加一行 jsonl（探活三态，秒级时间戳），
# 供运维排障回溯探活失败窗口；超过 5MB 裁为 backups 仅留最近一份。
write_metrics_line() {
  local ts probe=0 sz
  ts="$(date +%s 2>/dev/null || printf 0)"
  # F1：set -e 下必须用 || 捕获探活退出码，否则探活失败（1/2）时整行被吞，指标永不落盘
  singbox_probe_status || probe=$?
  printf '{"ts":%s,"probe":%s,"aux_ok":%s}\n' "${ts}" "${probe}" "${WATCHDOG_AUX_OK:-1}" >>"${RUNTIME_DIR}/metrics.jsonl" 2>/dev/null || true
  sz="$(wc -c <"${RUNTIME_DIR}/metrics.jsonl" 2>/dev/null | tr -d '[:space:]' || printf 0)"
  if [ -n "${sz}" ] && [ "${sz}" -gt 5242880 ]; then
    mv "${RUNTIME_DIR}/metrics.jsonl" "${RUNTIME_DIR}/metrics.jsonl.1" 2>/dev/null || true
  fi
}

require_root
require_bash4
init_storage
sanitize_permissions
# 拿不到锁说明另一实例正在工作：静默跳过本轮，不报错
if ! try_acquire_lock; then
  exit 0
fi
# v1.5.3：单步失败不再中断整轮。旧写法在 set -e 下遇到一次非零返回就退出，
# 后面的 argo/订阅/指标与权限收敛全被跳过；改为累积失败码，末尾统一退出。
rc=0
ensure_log_rotation || rc=1
reconcile_state || true
ensure_singbox || rc=1
WATCHDOG_AUX_OK=1
if ! ensure_aux_services; then
  WATCHDOG_AUX_OK=0
  rc=1
  print_err "watchdog: sidecar 恢复失败（本轮退出码 1），其他保活检查继续。"
fi
reapply_net_tune_qdisc || true
ensure_argo_nodes || rc=1
ensure_sub || true
write_metrics_line || rc=1
sanitize_permissions || rc=1
release_lock
exit "$rc"
