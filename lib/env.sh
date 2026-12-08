#!/usr/bin/env bash
# 运行期共享全局（LOCK_*/PUBLIC_IP_CACHE/HAS_PUBLIC_IPV4/CLOUDFLARED_LATEST_CACHE/NODE_META 等）
# 由 lib/*.sh 各模块消费，跨文件引用 shellcheck 不可见，文件级豁免 SC2034。
# shellcheck disable=SC2034
set -eEuo pipefail

umask 077

PROJECT_NAME="${PROJECT_NAME:-Xray Manager}"
BASE_DIR="${BASE_DIR:-/usr/local/etc/xray-manager}"
LIB_DIR="${LIB_DIR:-/usr/local/lib/xray-manager}"
CONFIG_FILE="${CONFIG_FILE:-${BASE_DIR}/config.json}"
TUIC_CONFIG_FILE="${TUIC_CONFIG_FILE:-${BASE_DIR}/tuic.json}"
HYSTERIA_CONFIG_FILE="${HYSTERIA_CONFIG_FILE:-${BASE_DIR}/hysteria.yaml}"
NODES_FILE="${NODES_FILE:-${BASE_DIR}/nodes.json}"
SECRETS_FILE="${SECRETS_FILE:-${BASE_DIR}/secrets.json}"
SETTING_FILE="${SETTING_FILE:-${BASE_DIR}/settings.json}"
CERT_DIR="${CERT_DIR:-${BASE_DIR}/certs}"
LOG_DIR="${LOG_DIR:-${BASE_DIR}/logs}"
RUNTIME_DIR="${RUNTIME_DIR:-${BASE_DIR}/runtime}"
LOCK_FILE="${LOCK_FILE:-/run/xray-manager/control.lock}"
LOCK_TIMEOUT="${LOCK_TIMEOUT:-30}"
LOG_ROTATE_SIZE_MB="${LOG_ROTATE_SIZE_MB:-50}"
LOG_ROTATE_BACKUPS="${LOG_ROTATE_BACKUPS:-3}"

XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
TUIC_BIN="${TUIC_BIN:-/usr/local/bin/tuic-server}"
HYSTERIA_BIN="${HYSTERIA_BIN:-/usr/local/bin/hysteria}"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}"
SERVICE_NAME="${SERVICE_NAME:-xray-manager}"
INSTALL_BIN="${INSTALL_BIN:-/usr/local/bin/xm}"
MTP_BIN="${MTP_BIN:-/usr/local/bin/mtp}"
UPSTREAM_ENV="${UPSTREAM_ENV:-${LIB_DIR}/upstream.env}"
WATCHDOG_TARGET="${WATCHDOG_TARGET:-${BASE_DIR}/watchdog.sh}"
WATCHDOG_SERVICE_NAME="${WATCHDOG_SERVICE_NAME:-${SERVICE_NAME}-watchdog}"
WATCHDOG_TIMER_NAME="${WATCHDOG_TIMER_NAME:-${SERVICE_NAME}-watchdog.timer}"
SYSTEMD_SERVICE_FILE="${SYSTEMD_SERVICE_FILE:-/etc/systemd/system/${SERVICE_NAME}.service}"
SYSTEMD_WATCHDOG_SERVICE_FILE="${SYSTEMD_WATCHDOG_SERVICE_FILE:-/etc/systemd/system/${WATCHDOG_SERVICE_NAME}.service}"
SYSTEMD_WATCHDOG_TIMER_FILE="${SYSTEMD_WATCHDOG_TIMER_FILE:-/etc/systemd/system/${WATCHDOG_TIMER_NAME}}"
OPENRC_SERVICE_FILE="${OPENRC_SERVICE_FILE:-/etc/init.d/${SERVICE_NAME}}"
DEFAULT_REALITY_SERVER="${DEFAULT_REALITY_SERVER:-pypi.org}"
DEFAULT_TLS_SERVER="${DEFAULT_TLS_SERVER:-pypi.org}"
TUIC_SERVICE_NAME="${TUIC_SERVICE_NAME:-xray-manager-tuic}"
HYSTERIA_SERVICE_NAME="${HYSTERIA_SERVICE_NAME:-xray-manager-hysteria}"
PID_FILE="${PID_FILE:-${RUNTIME_DIR}/xray.pid}"
TUIC_PID_FILE="${TUIC_PID_FILE:-${RUNTIME_DIR}/tuic.pid}"
HYSTERIA_PID_FILE="${HYSTERIA_PID_FILE:-${RUNTIME_DIR}/hysteria.pid}"
DEFAULT_CDN_DOMAIN="${DEFAULT_CDN_DOMAIN:-saas.sin.fan}"

COLOR_GREEN="\033[1;32m"
COLOR_YELLOW="\033[1;33m"
COLOR_RED="\033[1;31m"
COLOR_BLUE="\033[1;34m"
COLOR_RESET="\033[0m"
COLOR_NUM_HL="\033[1;92m"
if [ -n "${NO_COLOR+x}" ] || [ ! -t 1 ] || [ "${TERM:-dumb}" = dumb ]; then
  COLOR_GREEN=""; COLOR_YELLOW=""; COLOR_RED=""; COLOR_BLUE=""; COLOR_RESET=""; COLOR_NUM_HL=""
fi

LOCK_HELD=false
# XR-12：launch_cloudflared 回传最近一次 cloudflared PID（避免用全局 $! 猜）
CLOUDFLARED_LAST_PID=""
LOCK_FD=""
LOCK_DIR_FALLBACK="${LOCK_FILE}.d"
PUBLIC_IP_CACHE="${PUBLIC_IP_CACHE:-}"
HAS_PUBLIC_IPV4=""
CLOUDFLARED_LATEST_CACHE=""
CLOUDFLARED_VERSION_CACHE=""
_XRAY_SOCKOPT_CACHE=""
NODE_META=()
# 9.2：证书指纹进程级缓存（key 为"证书路径|mtime"），须在 env.sh（源文件最外层）声明，
# 否则会被 xm_load_all 的函数作用域吞掉变为局部变量。
declare -A CERT_FP_CACHE=()
_METADATA_PORTS=""
_SYSTEM_PORTS=""
_NET_TUNE_APPLIED=""

# 独立发布恢复器在模块加载前执行；旧模块可能尚未完整还原。
xm_release_preload_recovery() {
  [ "${XM_RELEASE_RECOVERING:-0}" != 1 ] || return 0
  local journal="${BASE_DIR}/.release-transaction" path owner mode allowed_uid=0
  [ -e "$journal" ] || [ -L "$journal" ] || return 0
  if [ "${XM_READ_ONLY_REQUEST:-0}" = 1 ]; then
    echo "存在待恢复发布事务；只读诊断未执行恢复：$journal" >&2
    return 1
  fi
  if [ "${XM_TEST_MODE:-0}" = 1 ]; then allowed_uid="$(id -u)" || return 1; fi
  [ -d "$journal" ] && [ ! -L "$journal" ] &&
    [ -f "$journal/engine.sh" ] && [ ! -L "$journal/engine.sh" ] || {
      echo "发布恢复入口不是可信普通文件：$journal" >&2; return 1;
    }
  # 每个祖先均不可为链接；只有 root 拥有的 sticky 共享目录允许他人可写。
  for path in "$journal/engine.sh" "${LIB_DIR}"; do
    while :; do
      [ ! -L "$path" ] || return 1
      owner="$(stat -c %u "$path")" && mode="$(stat -c %a "$path")" || return 1
      [ "$owner" = 0 ] || [ "$owner" = "$allowed_uid" ] || return 1
      if [ "$((8#$mode & 0022))" -ne 0 ]; then
        [ -d "$path" ] && [ "$owner" = 0 ] && [ "$((8#$mode & 01000))" -ne 0 ] || return 1
      fi
      [ "$path" != / ] || break
      path="$(dirname "$path")"
    done
  done
  # 当前 shell 与子进程故意使用相同路径值。
  # shellcheck disable=SC2097,SC2098
  BASE_DIR="${BASE_DIR}" LIB_DIR="${LIB_DIR}" LOCK_FILE="${LOCK_FILE}" \
    INSTALL_BIN="${INSTALL_BIN:-/usr/local/bin/xm}" MTP_BIN="${MTP_BIN:-/usr/local/bin/mtp}" \
    WATCHDOG_TARGET="${WATCHDOG_TARGET:-${BASE_DIR}/watchdog.sh}" \
    UPSTREAM_ENV="${UPSTREAM_ENV:-${LIB_DIR}/upstream.env}" \
    bash "$journal/engine.sh" --recover || return 1
}

xm_release_preload_recovery || return 1

# 模块统一加载：source 顺序即依赖顺序，xm.sh / watchdog.sh / 安装校验共用。
# 开发态优先读 SOURCE_ROOT（源码目录），否则读安装态 LIB_DIR。
XM_MODULES=(env io fmt storage settings network cert aux-update core legacy-otter render links node-add node-spec node-auto node-cmd process argo tune resources service sub sub-report release core-transaction install uninstall menu cli-add cli)

xm_module_path() {
  local m="$1"
  if [ -n "${SOURCE_ROOT:-}" ] && [ -f "${SOURCE_ROOT}/lib/${m}.sh" ]; then
    printf '%s' "${SOURCE_ROOT}/lib/${m}.sh"
  elif [ -f "${LIB_DIR}/${m}.sh" ]; then
    printf '%s' "${LIB_DIR}/${m}.sh"
  fi
}

xm_load_all() {
  local m f
  for m in "${XM_MODULES[@]}"; do
    f="$(xm_module_path "$m")"
    if [ -z "${f}" ]; then
      echo "未找到 lib/${m}.sh。" >&2
      return 1
    fi
    # shellcheck source=/dev/null
    . "${f}"
  done
}

require_bash4() {
  if [ -z "${BASH_VERSION:-}" ] || [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
    echo "需要 bash 4.0 及以上版本（当前：${BASH_VERSION:-未知}）。" >&2
    exit 1
  fi
}

hl_num() {
  local v="${1:-}"
  case "${v}" in
  '' | *[!0-9.]*) printf '%s' "${v}" ;;
  *) printf '%b%s%b' "${COLOR_NUM_HL}" "${v}" "${COLOR_RESET}" ;;
  esac
}

print_ok() {
  echo -e "${COLOR_GREEN}[成功]${COLOR_RESET} $*"
}

print_warn() {
  echo -e "${COLOR_YELLOW}[警告]${COLOR_RESET} $*" >&2
}

print_err() {
  echo -e "${COLOR_RED}[错误]${COLOR_RESET} $*" >&2
}

print_info() {
  echo -e "${COLOR_BLUE}[信息]${COLOR_RESET} $*"
}

fatal() {
  print_err "$*"
  exit 1
}

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    fatal "请使用 root 用户运行。"
  fi
}

setup_common_traps() {
  trap 'finish_common_exit "$?" EXIT' EXIT
  trap 'finish_common_exit 130 INT' INT
  trap 'finish_common_exit 143 TERM' TERM
  trap 'handle_common_error "${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}" "${BASH_LINENO[0]:-0}" "$?"' ERR
}

# ERR/EXIT/INT/TERM 只走一次；回滚失败独立报告，原失败/信号码不被覆盖。
finish_common_exit() {
  local exit_code="$1" reason="${2:-EXIT}" rollback_failed=0
  [ "${_COMMON_FINISHING:-}" != "${BASHPID}" ] || exit "$exit_code"
  _COMMON_FINISHING="${BASHPID}"
  trap - ERR EXIT INT TERM
  set +e
  if declare -F lock_owned_by_self >/dev/null && lock_owned_by_self; then
    if [ -n "${RELEASE_CHILD_PID:-}" ]; then
      kill -TERM "$RELEASE_CHILD_PID" 2>/dev/null || true
      wait "$RELEASE_CHILD_PID" 2>/dev/null || true
    fi
    if [ -d "${BASE_DIR}/.release-transaction" ] && declare -F release_restore >/dev/null; then
      RELEASE_JOURNAL="${BASE_DIR}/.release-transaction"
      [ "$exit_code" -ne 0 ] || exit_code=1
      if release_restore; then rm -rf -- "$RELEASE_JOURNAL"; else rollback_failed=1; fi
    fi
    if [ -d "${BASE_DIR}/.core-transaction" ] && declare -F core_transaction_restore >/dev/null; then
      [ "$exit_code" -ne 0 ] || exit_code=1
      core_transaction_restore || rollback_failed=1
    fi
    if [ -d "${STATE_TRANSACTION_DIR:-${BASE_DIR}/.state-transaction}" ]; then
      # 未提交却正常退出同样是失败，不把回滚后的 exit 0 显示为成功。
      [ "$exit_code" -ne 0 ] || exit_code=1
      state_transaction_rollback || rollback_failed=1
    fi
    if ! release_lock; then
      print_err "释放状态锁失败。"
      [ "$exit_code" -ne 0 ] || exit_code=1
    fi
  fi
  if [ "$rollback_failed" -ne 0 ]; then
    print_err "${reason} 触发的恢复失败；保留原退出码 ${exit_code}，请检查持久事务材料。"
  fi
  exit "$exit_code"
}

handle_common_error() {
  local source_file="$1" line_no="$2" exit_code="$3"
  print_err "命令执行失败：${source_file}:${line_no}"
  finish_common_exit "$exit_code" ERR
}
