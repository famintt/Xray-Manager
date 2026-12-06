#!/bin/sh
# shellcheck shell=bash
# Alpine 等最小化系统自举：若当前 shell 不是 bash（例如纯净 Alpine 的 ash / sh install.sh），
# 先补齐 bash/curl 等常用依赖，再在 bash 下重新执行本脚本，确保其余部分（仅 bash 兼容）正常解析运行。
# 已是 bash 时（如 ubuntu bash -c 或 bash <(curl ...)）直接跳过，避免对进程替换 fd 二次读取。
if [ -z "${XM_INSTALL_BOOTSTRAPPED:-}" ] && [ -z "${BASH_VERSION:-}" ]; then
  XM_INSTALL_BOOTSTRAPPED=1
  export XM_INSTALL_BOOTSTRAPPED

  has_cmd() { command -v "$1" >/dev/null 2>&1; }

  # Bootstrap only what is needed to read the verified manager package.
  MIN_PACKAGES="bash curl ca-certificates"

  if has_cmd apk; then
    # 先更新索引再安装：纯净 Alpine 首次 apk add --no-cache 会因索引未初始化而失败，
    # 必须 apk update 先行（busybox 上实测缺 curl 即因此）。
    echo "[xm] 检测到 Alpine，apk update 并安装缺失依赖（${MIN_PACKAGES}）..."
    apk update >/dev/null 2>&1 || true
    # shellcheck disable=SC2086
    apk add --no-cache ${MIN_PACKAGES} >/dev/null 2>&1 || true
    # 逐项兜底：apk 一次性批量装失败时逐个重试
    if ! has_cmd bash || ! has_cmd curl; then
      for pkg in ${MIN_PACKAGES}; do
        apk add --no-cache "${pkg}" >/dev/null 2>&1 || true
      done
    fi
  fi

  if ! has_cmd bash; then
    echo "缺少 bash，请先安装：apk add bash（或其它发行版对应方式）" >&2
    exit 1
  fi

  if ! has_cmd curl && ! has_cmd wget; then
    echo "缺少 curl/wget，请先安装。Alpine: apk update && apk add curl" >&2
    exit 1
  fi

  exec bash "$0" "$@"
fi

set -eEuo pipefail

umask 077

REPO_OWNER="famintt"
REPO_NAME="Xray-Manager"
PROJECT_VERSION="v1.5.0"
PACKAGE_NAME="xray-manager-${PROJECT_VERSION}.tar.gz"
# 发布流程：scripts/build-release-bundle.sh 构建可复现 bundle，其 SHA256 与此处一致
PACKAGE_SHA256="c4d81353f6467207bad7d646bf12f84ff082fb5d906494145a156b928aa2b632"
PACKAGE_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${PROJECT_VERSION}/${PACKAGE_NAME}"

INSTALL_BIN="/usr/local/bin/xm"
MTP_BIN="/usr/local/bin/mtp"
LIB_DIR="/usr/local/lib/xray-manager"
BASE_DIR="/usr/local/etc/xray-manager"
WATCHDOG_PATH="${BASE_DIR}/watchdog.sh"
UPSTREAM_ENV="${LIB_DIR}/upstream.env"

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "请使用 root 用户运行。" >&2
  exit 1
fi

download() {
  local url="$1"
  local out="$2"
  local budget="${XM_DOWNLOAD_TIMEOUT:-300}" now deadline remain uptime unused
  [[ "$budget" =~ ^[1-9][0-9]*$ ]] || return 2
  read -r uptime unused </proc/uptime || return 1
  deadline=$(( ${uptime%%.*} + budget ))
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 0 --connect-timeout "$((budget < 10 ? budget : 10))" --max-time "$budget" "$url" -o "$out" && return 0
  fi
  read -r uptime unused </proc/uptime || return 1
  now="${uptime%%.*}"; remain=$((deadline - now))
  [ "$remain" -gt 0 ] || return 124
  if command -v wget >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
    timeout -s TERM -k 1 "$remain" wget -qO "$out" --tries=1 --timeout="$remain" "$url" && return 0
  fi
  return 1
}

sha256_file() {
  local target="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$target" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$target" | awk '{print $1}'
  else
    openssl dgst -sha256 "$target" | awk '{print $2}'
  fi
}

verify_bundle() {
  local bundle="$1"
  local actual
  actual="$(sha256_file "$bundle")"
  if [ "$actual" != "$PACKAGE_SHA256" ]; then
    echo "安装包校验失败。" >&2
    echo "预期值: $PACKAGE_SHA256" >&2
    echo "实际值: $actual" >&2
    exit 1
  fi
}

install_bundle() {
  local bundle="$1"
  local tmpdir root_dir lib_file
  local all_ok=0

  tmpdir="$(mktemp -d)"
  tar -xzf "$bundle" -C "$tmpdir"
  root_dir="$(find "$tmpdir" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  if [ -z "$root_dir" ]; then
    rm -rf "$tmpdir"
    echo "发布包结构异常：未找到根目录。" >&2
    exit 1
  fi

  # 安装前校验候选脚本语法，避免半写入造成混装
  # L9：每个脚本只 bash -n 一次（原先在 lib 循环内 每 个 lib 都重复 校验 sb/mtp/watchdog）
  for lib_file in "${root_dir}"/lib/*.sh; do
    bash -n "$lib_file" || all_ok=1
  done
  bash -n "${root_dir}/xm.sh" || all_ok=1
  bash -n "${root_dir}/mtp.sh" || all_ok=1
  bash -n "${root_dir}/scripts/watchdog.sh" || all_ok=1
  if [ "${all_ok}" = "1" ]; then
    rm -rf "$tmpdir"
    echo "发布包脚本语法校验失败，已取消安装。" >&2
    exit 1
  fi

  # 候选包使用统一事务引擎，并先恢复上次未完成的发布。
  SOURCE_ROOT="$root_dir"
  WATCHDOG_TARGET="$WATCHDOG_PATH"
  . "$root_dir/lib/env.sh" || return 1
  . "$root_dir/metadata/upstream.env" || return 1
  xm_load_all || return 1
  setup_common_traps
  ensure_dependencies || return 1
  init_storage || return 1
  acquire_lock || return 1
  local install_rc=0
  release_apply_tree "$root_dir" || install_rc=$?
  release_lock || install_rc=1
  rm -rf -- "$tmpdir"
  return "$install_rc"
}

resolve_action() {
  # 显式传入动作（rep / ins）优先生效；未传参但检测到节点环境变量时，
  # 默认走非破坏性的 ins（追加），避免残留变量静默触发覆盖式重装
  local action="${1:-}"
  local var
  if [ -n "${action}" ]; then
    printf '%s' "${action}"
    return 0
  fi
  for var in vlrt xrpt grpt wspt xwpt gwpt tupt hypt argo; do
    if [ -n "${!var:-}" ]; then
      printf 'ins'
      return 0
    fi
  done
  printf ''
}

main() {
  local bundle action mtp_install_done
  bundle="$(mktemp)"
  if [ -n "${XM_LOCAL_BUNDLE:-}" ]; then
    [ -f "$XM_LOCAL_BUNDLE" ] && [ ! -L "$XM_LOCAL_BUNDLE" ] && cp -- "$XM_LOCAL_BUNDLE" "$bundle" || { rm -f "$bundle"; exit 1; }
  elif ! download "${PACKAGE_URL}" "${bundle}"; then
    rm -f "${bundle}"
    echo "下载发布包失败：${PACKAGE_URL}" >&2
    exit 1
  fi
  verify_bundle "${bundle}"
  install_bundle "${bundle}"
  rm -f "${bundle}"
  echo "Xray Manager ${PROJECT_VERSION} 安装完成：${INSTALL_BIN} / ${MTP_BIN}"

  # MTProxy 独立脚本：设了 mtpt 即调用 mtp 完成安装（与 xm 动作完全独立）
  mtp_install_done=0
  if [ -n "${mtpt:-}" ]; then
    bash "${MTP_BIN}" || {
      echo "MTProxy 安装失败。" >&2
      exit 1
    }
    mtp_install_done=1
  fi

  action="$(resolve_action "$@")"
  if [ -n "${action}" ]; then
    exec "${INSTALL_BIN}" "${action}"
  fi
  # 既无可解析的 xm 动作又已单独安装 mtp：直接进入 mtp 的命令入口返回（匹配页面只填 mtpt 的场景）
  if [ "${mtp_install_done}" = "1" ]; then
    exit 0
  fi
  exec "${INSTALL_BIN}"
}

main "$@"
