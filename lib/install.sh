#!/usr/bin/env bash
set -eEuo pipefail

umask 077

detect_arch() {
  case "$(uname -m)" in
  x86_64 | amd64) printf 'amd64' ;;
  aarch64 | arm64) printf 'arm64' ;;
  armv7l | armv7) printf 'armv7' ;;
  armv6l | armv6) printf 'armv6' ;;
  *) return 1 ;;
  esac
}

pkg_install() {
  if [ "$#" -eq 0 ]; then
    fatal "未解析出需要安装的依赖包。"
  fi
  if command_exists apt-get; then
    export DEBIAN_FRONTEND=noninteractive
    # 单个第三方源损坏不应阻断整个安装：update 失败仅告警，最终由
    # verify_runtime_prereqs 校验真正缺失的命令。
    apt-get update -y >/dev/null 2>&1 || print_warn "apt-get update 失败，继续尝试安装依赖。"
    apt-get install -y "$@" || {
      apt-get update -y >/dev/null 2>&1 || true
      apt-get install -y "$@"
    }
  elif command_exists dnf; then
    dnf install -y "$@"
  elif command_exists yum; then
    yum install -y "$@"
  elif command_exists apk; then
    apk update >/dev/null 2>&1 || true
    apk add --no-cache "$@"
  elif command_exists pacman; then
    pacman -Sy --noconfirm "$@"
  elif command_exists zypper; then
    zypper --non-interactive install "$@"
  else
    fatal "暂不支持当前包管理器，请手动安装以下依赖：$*"
  fi
}

required_commands() {
  # unzip 不是硬性依赖：官方发布包是 .tar.gz，只有上游改用 .zip 时才需要，
  # 在解包处按需检查（Debian 11 等 EOL 系统装不上 unzip，实测会卡住安装）。
  printf '%s\n' curl tar jq openssl awk sed grep find head mktemp install nohup tr hostname kill rm mv chmod cat cp flock stat sort
  if systemd_available; then
    printf '%s\n' systemctl
  elif openrc_available; then
    printf '%s\n' rc-service rc-update
  fi
}

deps_present() {
  local cmd
  while IFS= read -r cmd; do
    command_exists "${cmd}" || return 1
  done < <(required_commands)
  command_exists ss || command_exists netstat || return 1
  return 0
}

ensure_dependencies() {
  # 依赖齐全时跳过包管理器（避免每次菜单操作都全量刷新软件源索引）
  if ! deps_present; then
    local packages=()
    if command_exists apt-get; then
      packages=(ca-certificates curl tar unzip jq openssl procps iproute2 util-linux findutils grep sed gawk coreutils)
    elif command_exists dnf || command_exists yum; then
      packages=(ca-certificates curl tar unzip jq openssl procps-ng iproute util-linux findutils grep sed gawk coreutils)
    elif command_exists apk; then
      packages=(ca-certificates curl tar unzip jq openssl procps iproute2 util-linux findutils grep sed gawk coreutils gcompat)
    elif command_exists pacman; then
      packages=(ca-certificates curl tar unzip jq openssl procps-ng iproute2 util-linux findutils grep sed gawk coreutils)
    elif command_exists zypper; then
      packages=(ca-certificates curl tar unzip jq openssl procps iproute2 util-linux findutils grep sed gawk coreutils)
    fi

    # 包管理器失败不应直接终止：Debian 11（EOL）等系统的索引已失效，实测
    # apt-get 会 404；真正缺什么由下面的 verify_runtime_prereqs 精确报告。
    pkg_install "${packages[@]}" || print_warn "依赖安装未完全成功，继续并检查运行期必需命令。"
  fi
  verify_runtime_prereqs
}

verify_runtime_prereqs() {
  local missing=() cmd
  while IFS= read -r cmd; do
    command_exists "${cmd}" || missing+=("${cmd}")
  done < <(required_commands)

  if ! command_exists ss && ! command_exists netstat; then
    missing+=("ss/netstat")
  fi

  if [ "${#missing[@]}" -gt 0 ]; then
    fatal "缺少必要命令：${missing[*]}"
  fi
}

ensure_binary_runs() {
  local binary="$1"
  local label="$2"
  shift 2

  if "$binary" "$@" >/dev/null 2>&1; then
    return 0
  fi

  if command_exists apk; then
    print_info "检测到 Alpine，正在安装 gcompat 兼容层"
    apk update >/dev/null 2>&1 || true
    apk add --no-cache gcompat >/dev/null 2>&1
  fi

  "$binary" "$@" >/dev/null 2>&1 || fatal "${label} 已安装，但当前系统无法运行。"
}

sync_project_assets_from_source() {
  [ -n "${SOURCE_ROOT:-}" ] || return 0
  release_apply_tree "$SOURCE_ROOT"
}

install_release_bundle() {
  local tag="$1"
  local bundle_url checksums_url install_url bundle_name tmpdir bundle_file checksums_file installer_file expected root_dir

  tmpdir="$(mktemp -d)"
  bundle_name="xray-manager-${tag}.tar.gz"
  bundle_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}/${bundle_name}"
  checksums_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}/checksums.txt"
  install_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}/install.sh"
  bundle_file="${tmpdir}/${bundle_name}"
  checksums_file="${tmpdir}/checksums.txt"
  installer_file="${tmpdir}/install.sh"

  if ! download_file "${checksums_url}" "${checksums_file}"; then
    # 兼容历史 Release 未上传 checksums.txt 的情况：回退从同 tag 的 install.sh
    # 读取 PACKAGE_SHA256（发布包摘要始终内嵌在安装器里），避免 xm update 永久 404。
    print_warn "checksums.txt 不可用，尝试从 install.sh 读取发布包校验值。"
    if ! download_file "${install_url}" "${installer_file}"; then
      rm -rf "${tmpdir}"
      print_err "下载 checksums.txt / install.sh 均失败，无法更新。"
      return 1
    fi
    expected="$(grep -m1 '^PACKAGE_SHA256=' "${installer_file}" 2>/dev/null | grep -o '[a-f0-9]\{64\}' || true)"
  else
    # 兼容 GNU sha256sum 二进制模式输出（文件名带 * 前缀）与 CRLF
    expected="$(awk -v file="${bundle_name}" '{ sub(/\r$/, "", $2); sub(/^\*/, "", $2); if ($2 == file) print $1 }' "${checksums_file}")"
  fi
  if ! download_file "${bundle_url}" "${bundle_file}"; then
    rm -rf "${tmpdir}"
    print_err "下载 ${bundle_name} 失败。"
    return 1
  fi
  if [ -z "${expected}" ]; then
    rm -rf "${tmpdir}"
    print_err "未找到 ${bundle_name} 的校验值，已取消更新。"
    return 1
  fi
  if ! sha256_matches "${bundle_file}" "${expected}"; then
    rm -rf "${tmpdir}"
    print_err "发布包 SHA256 校验失败，已取消更新。"
    return 1
  fi

  tar -xzf "${bundle_file}" -C "${tmpdir}"
  root_dir="$(find "${tmpdir}" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  if [ -z "${root_dir}" ]; then
    rm -rf "${tmpdir}"
    print_err "发布包结构异常：未找到根目录。"
    return 1
  fi

  # 安装前先校验候选脚本，避免中断/半写入造成新旧版本混装
  if ! bash -n "${root_dir}/xm.sh" || ! bash -n "${root_dir}/scripts/watchdog.sh"; then
    rm -rf "${tmpdir}"
    print_err "发布包脚本语法校验失败，已取消安装（原文件未改动）。"
    return 1
  fi
  for lib_file in "${root_dir}"/lib/*.sh; do
    if ! bash -n "$lib_file"; then
      rm -rf "${tmpdir}"
      print_err "发布包脚本语法校验失败，已取消安装（原文件未改动）。"
      return 1
    fi
  done

  local install_rc=0
  release_apply_tree "$root_dir" || install_rc=$?
  rm -rf -- "$tmpdir"
  return "$install_rc"
}

extract_zip() {
  # 上游 Xray 只发 .zip。Debian 11 这类 EOL 系统装不上 unzip（apt 源 404），
  # 因此按 unzip → python3 zipfile → bsdtar 依次回退。
  local src="$1" dest="$2"
  if command_exists unzip; then
    unzip -q "${src}" -d "${dest}"
  elif command_exists python3; then
    python3 -m zipfile -e "${src}" "${dest}"
  elif command_exists bsdtar; then
    bsdtar -xf "${src}" -C "${dest}"
  else
    return 1
  fi
}

# 已装核心是否与固定版本一致（一致则跳过 20MB 重新下载）。
xray_core_version_matches_pin() {
  local actual
  [ -x "${XRAY_BIN}" ] || return 1
  actual="$("${XRAY_BIN}" version 2>/dev/null | grep -oE '[0-9]{4}\.[0-9]+\.[0-9]+' | head -n 1 || true)"
  [ -n "${actual}" ] || return 1
  [ "${actual}" = "${XRAY_VERSION_PLAIN}" ]
}

install_xray_core() {
  local arch asset tmpdir archive binary expected
  local -a urls
  arch="$(detect_arch)" || fatal "暂不支持当前 CPU 架构：$(uname -m)"
  asset="${XRAY_ASSET[$arch]:-}"
  expected="${XRAY_SHA256[$arch]:-}"
  [ -n "${asset}" ] || fatal "未配置 ${arch} 对应的 xray 安装包。"
  [ -n "${expected}" ] || fatal "未配置 ${arch} 对应的 xray 校验值。"

  # 官方源优先，官方源不可达时回退本仓库镜像（SHA256 校验不因换源放松）
  local -a urls=()
  urls+=("https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/${asset}")
  [ -n "${XRAY_MIRROR_BASE:-}" ] && urls+=("${XRAY_MIRROR_BASE}/${asset}")

  tmpdir="$(mktemp -d)"
  archive="${tmpdir}/${asset}"
  print_info "正在安装 xray ${XRAY_VERSION} (${arch})"
  if ! download_file_multi "${archive}" "${urls[@]}"; then
    rm -rf "${tmpdir}"
    fatal "下载 xray 失败（已尝试 ${#urls[@]} 个源）。"
  fi
  verify_sha256 "${archive}" "${expected}"
  extract_zip "${archive}" "${tmpdir}" || fatal "解压 xray 发行包失败（缺少 unzip/python3/bsdtar）。"
  binary="$(find "${tmpdir}" -type f -name xray | head -n 1)"
  [ -n "${binary}" ] || fatal "安装包中未找到 xray 可执行文件。"
  # 先在候选位置验证可执行性与现有配置，不能先覆盖最后一份可用核心。
  chmod 0755 "$binary" || return 1
  ensure_binary_runs "$binary" "xray candidate" version || return 1
  if [ -s "$CONFIG_FILE" ]; then
    "$binary" run -test -config "$CONFIG_FILE" >/dev/null 2>&1 || {
      print_err "候选 xray 无法加载现有配置，保留旧核心。"; rm -rf "$tmpdir"; return 1;
    }
  fi
  local previous=""
  if [ -f "$XRAY_BIN" ]; then
    previous="$(mktemp "$BASE_DIR/.xray-previous.XXXXXX")" || return 1
    cp -p "$XRAY_BIN" "$previous" || return 1
  fi
  if ! install_atomic "$binary" "$XRAY_BIN" 0755 || ! "$XRAY_BIN" version >/dev/null 2>&1; then
    if [ -n "$previous" ]; then
      install_atomic "$previous" "$XRAY_BIN" 0755 || { print_err "旧核心恢复失败，保留 $previous"; return 1; }
    else rm -f "$XRAY_BIN"; fi
    rm -rf "$tmpdir"; [ -z "$previous" ] || rm -f "$previous"
    return 1
  fi
  [ -z "$previous" ] || rm -f "$previous"
  rm -rf "${tmpdir}"
  print_ok "xray 已安装到 ${XRAY_BIN}"
}

cloudflared_runtime_version_ok() {
  local file="$1"
  local expected="$2"
  local actual
  chmod 0755 "${file}" 2>/dev/null || return 1
  actual="$("${file}" version 2>/dev/null | grep -oE '[0-9]{4}\.[0-9]+\.[0-9]+' | head -n 1 || true)"
  [ "${actual}" = "${expected}" ]
}

# 尝试安装单个 cloudflared 版本；失败只返回 1，由调用方决定回退，绝不中途退出。
install_cloudflared_candidate() {
  local version="$1"
  local expected="$2"
  local verify_mode="$3"
  local asset="$4"
  local tmpfile arch digest
  local -a urls=()

  urls+=("https://github.com/cloudflare/cloudflared/releases/download/${version}/${asset}")
  [ -n "${CLOUDFLARED_MIRROR_BASE:-}" ] && urls+=("${CLOUDFLARED_MIRROR_BASE}/${asset}")

  tmpfile="$(mktemp)" || return 1
  print_info "正在安装 cloudflared ${version}（${asset}）"
  if ! download_file_multi "${tmpfile}" "${urls[@]}"; then
    rm -f "${tmpfile}"
    print_warn "下载 cloudflared ${version} 失败（已尝试 ${#urls[@]} 个源）。"
    return 1
  fi
  case "${verify_mode}" in
    pin|latest|sha256) ;;
    tofu) [ "${CLOUDFLARED_ALLOW_TOFU:-1}" = 1 ] || { print_warn "cloudflared 新版本尚无可信摘要，且 CLOUDFLARED_ALLOW_TOFU=0。"; return 1; } ;;
    *) rm -f "${tmpfile}"; print_warn "cloudflared 未知校验模式 ${verify_mode}，拒绝安装。"; return 1 ;;
  esac
  if [ "${verify_mode}" = "sha256" ] || [ "${verify_mode}" = "pin" ] || [ "${verify_mode}" = "latest" ]; then
    if ! sha256_matches "${tmpfile}" "${expected}"; then
      rm -f "${tmpfile}"
      print_warn "cloudflared ${version} SHA256 校验失败，已丢弃该文件。"
      return 1
    fi
  elif [ "${verify_mode}" = "tofu" ]; then
    digest="$(sha256_file "${tmpfile}" 2>/dev/null || true)"
    if ! printf '%s' "${digest}" | grep -Eq '^[a-fA-F0-9]{64}$'; then
      rm -f "${tmpfile}"
      print_warn "无法计算 cloudflared ${version} 的 SHA256，已丢弃该文件。"
      return 1
    fi
    if ! cloudflared_runtime_version_ok "${tmpfile}" "${version}"; then
      rm -f "${tmpfile}"
      print_warn "cloudflared ${version} 运行时版本校验失败。"
      return 1
    fi
  elif ! cloudflared_runtime_version_ok "${tmpfile}" "${version}"; then
    rm -f "${tmpfile}"
    print_warn "cloudflared ${version} 运行时版本校验失败。"
    return 1
  else
    rm -f "${tmpfile}"
    print_warn "cloudflared 校验模式 ${verify_mode} 不受支持，拒绝安装。"
    return 1
  fi
  if ! install_atomic "${tmpfile}" "${CLOUDFLARED_BIN}" 0755; then
    rm -f "${tmpfile}"
    print_warn "写入 ${CLOUDFLARED_BIN} 失败。"
    return 1
  fi
  rm -f "${tmpfile}"
  if ! ensure_binary_runs "${CLOUDFLARED_BIN}" "cloudflared" version; then
    return 1
  fi
  if [ "${verify_mode}" = "tofu" ]; then
    arch="$(detect_arch)" && cloudflared_record_digest "${version}" "${arch}" "$(printf '%s' "${digest}" | tr 'A-F' 'a-f')" \
      || print_warn "无法写入 cloudflared 摘要缓存（已安装，但下次仍按 TOFU 处理）。"
    print_warn "已记录 cloudflared ${version} 的 SHA256：$(printf '%s' "${digest}" | tr 'A-F' 'a-f')"
  fi
  print_ok "cloudflared 已安装到 ${CLOUDFLARED_BIN}（${version}，校验：${verify_mode}）"
  return 0
}

# 输出以 | 分隔的三段：<version>|<digest|空>|<pin|latest|tofu>。
# 必须用非空白分隔符：TAB 属于 IFS 空白，连续两个 TAB 会像空格一样被折叠，空摘要仍会被吞掉。
# 网络失败、无缓存摘要时都给出确定的回退路径，绝不裸装未校验二进制。
cloudflared_resolve_target() {
  local arch="$1" asset="$2" version expected latest cached
  version="${CLOUDFLARED_VERSION:-${CLOUDFLARED_FALLBACK_VERSION:-}}"
  expected="${CLOUDFLARED_SHA256_OVERRIDE:-}"
  [ -n "$expected" ] || expected="${CLOUDFLARED_SHA256[$arch]:-}"
  if [ "${CLOUDFLARED_CHANNEL:-pin}" != "latest" ]; then
    printf '%s|%s|pin\n' "$version" "$expected"
    return 0
  fi
  latest="$(cloudflared_latest_tag 2>/dev/null || true)"
  if [ -z "$latest" ]; then
    print_warn "无法获取 cloudflared 最新版本（网络或 git 不可用），使用固定版本 ${version}。"
    printf '%s|%s|pin\n' "$version" "$expected"
    return 0
  fi
  if [ "$latest" = "$version" ]; then
    printf '%s|%s|pin\n' "$version" "$expected"
    return 0
  fi
  cached="$(cloudflared_cached_digest "$latest" "$arch" 2>/dev/null || true)"
  if [ -n "$cached" ]; then
    printf '%s|%s|latest\n' "$latest" "$cached"
    return 0
  fi
  printf '%s|%s|tofu\n' "$latest" ""
}

install_cloudflared_bin() {
  local arch asset version expected mode
  arch="$(detect_arch)" || return 1
  asset="${CLOUDFLARED_ASSET[$arch]:-}"
  [ -n "$asset" ] || return 1
  IFS='|' read -r version expected mode < <(cloudflared_resolve_target "$arch" "$asset")
  [ -n "$mode" ] || { print_err "cloudflared 通道解析缺少模式字段（内部错误）。"; return 1; }
  [[ "$version" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] || return 1
  case "$mode" in
    latest)
      print_info "cloudflared 跟随最新版：${version}（摘要取自本地 pin 缓存）"
      ;;
    tofu)
      print_warn "cloudflared 新版本 ${version} 首次出现：官方不提供校验文件，安装后记录其 SHA256，后续安装强制校验。"
      ;;
    *)
      ;;
  esac
  install_cloudflared_candidate "$version" "$expected" "$mode" "$asset"
}

install_core() {
  local took_install_lock=0 install_status=0
  if ! lock_owned_by_self; then
    acquire_lock || return 1
    took_install_lock=1
  fi
  install_core_locked || install_status=$?
  [ "$took_install_lock" = 0 ] || release_lock || install_status=1
  return "$install_status"
}

install_core_locked() {
  ensure_dependencies || return 1
  init_storage || return 1
  sync_project_assets_from_source || return 1
  if xray_core_version_matches_pin; then
    print_info "xray 已是固定版本 ${XRAY_VERSION_PLAIN}，跳过重新下载。"
  else
    install_xray_core || return 1
  fi
  ensure_aux_cores_for_nodes || return 1
  if argo_required; then
    install_cloudflared_bin || return 1
  else
    print_info "未启用 Argo：跳过 cloudflared 安装（仅 Argo 节点需要，节省磁盘与内存）。"
    cleanup_unused_cloudflared || return 1
  fi
  ensure_low_memory_guard || return 1
  render_config || return 1
  # 容器/精简内核可能禁止写 sysctl（Oracle NAT 只读）：调优失败只告警，不能中断安装。
  apply_network_tune || print_warn "网络调优未应用（容器只读 sysctl 或精简内核），已跳过，不影响节点运行。"
  if systemd_available; then
    create_systemd_units || return 1
  elif openrc_available; then
    create_openrc_units || return 1
    create_cron_watchdog || return 1
  else
    create_cron_watchdog || return 1
  fi
  start_service || return 1
  restart_all_argo_nodes || return 1
  sanitize_permissions || return 1
}

update_script() {
  local latest_tag resolved rc=0
  resolved="$(curl -fsSL --retry 1 --connect-timeout 10 --max-time 30 -o /dev/null -w '%{url_effective}' \
    "https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/latest" 2>/dev/null)" || return 1
  latest_tag="${resolved#https://github.com/$REPO_OWNER/$REPO_NAME/releases/tag/}"
  [[ "$resolved" == "https://github.com/$REPO_OWNER/$REPO_NAME/releases/tag/$latest_tag" && "$latest_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    print_err '发布页面未返回有效版本号。'; return 1;
  }
  acquire_lock || return 1
  install_release_bundle "$latest_tag" || rc=$?
  release_lock || rc=1
  if [ "$rc" != 0 ]; then
    print_err '更新失败；请检查回退结果或保留的 .release-transaction 恢复材料。'
    return "$rc"
  fi
  print_ok "项目文件与服务验收完成：$latest_tag"
}

# 最新发布 tag：只跟随 releases/latest 的重定向，不调用 API。
latest_release_tag() {
  local resolved
  resolved="$(curl -fsSL --retry 1 --connect-timeout 10 --max-time 30 -o /dev/null -w '%{url_effective}' \
    "https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/latest" 2>/dev/null)" || return 1
  case "$resolved" in
  "https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/tag/"v[0-9]*.[0-9]*.[0-9]*)
    printf '%s\n' "${resolved##*/}"
    ;;
  *) return 1 ;;
  esac
}

# 菜单 1：先更新项目文件（有新版本时），再用新代码安装/更新组件并重渲染配置。
# install_core 只会按“当前进程内存里的代码”渲染配置，因此代码更新后必须换进程执行。
update_all() {
  local latest="" cli=""
  cli="$(command -v xm 2>/dev/null || true)"
  [ -n "$cli" ] || cli="${INSTALL_BIN:-/usr/local/bin/xm}"
  latest="$(latest_release_tag 2>/dev/null || true)"
  if [ -n "$latest" ] && [ "$latest" != "v${SCRIPT_VERSION}" ]; then
    print_info "发现项目新版本 ${latest}（当前 v${SCRIPT_VERSION}），先更新项目文件…"
    # 子 shell 隔离：更新失败路径不应带走菜单。
    if ( update_script ); then
      print_ok "项目文件已更新到 ${latest}，重新载入后继续安装组件…"
      if ! MANAGER_CHAIN_UPDATE=1 "$cli" core; then
        print_err "组件安装未完成；代码已是 ${latest}，请重新执行 xm 后选择 1 继续。"
        return 1
      fi
      exec "$cli"
    fi
    print_warn "项目文件更新失败，改用当前版本继续安装组件。"
  fi
  install_core
}

# ---- 卸载前置校验 ---------------------------------------------------------
# 删除前把每个待删路径钉死到字面量预期值，并排除符号链接、非 root 属主、
# 可写祖先与挂载点。路径被改写、单元被顶替时拒绝卸载，而不是照删。
uninstall_path_guard() {
  local path="$1" expected="$2" owner="${3:-root}" part="" component mode
  [ "$path" = "$expected" ] || return 1
  case "$path" in /*) ;; *) return 1 ;; esac
  [ "$path" != / ] || return 1
  local -a components=()
  IFS=/ read -r -a components <<<"$path"
  for component in "${components[@]}"; do
    [ -n "$component" ] || continue
    case "$component" in .|..) return 1 ;; esac
    part="$part/$component"
    [ ! -L "$part" ] || return 1
    [ -e "$part" ] || continue
    [ "$owner" != root ] || [ "$(stat -c %u "$part" 2>/dev/null)" = 0 ] || return 1
    mode="$(stat -c %a "$part" 2>/dev/null)" || return 1
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
    # 组/其他可写会让别人替换目标；粘滞位目录（/tmp）不算。
    if (( (8#$mode & 8#022) != 0 )); then
      (( (8#$mode & 8#1000) != 0 )) || return 1
    fi
  done
  return 0
}

# 目标本身或它的子路径是挂载点时拒绝：rm -rf 会把挂载卷内容清空。
uninstall_no_mounts() {
  local path="$1" mount rest
  [ -n "$path" ] || return 1
  [ -r /proc/self/mountinfo ] || return 0
  while read -r _ _ _ _ mount rest; do
    case "$mount" in "$path"|"$path"/*) return 1 ;; esac
  done </proc/self/mountinfo
  return 0
}

# 单元文件存在时必须是 systemd 真正加载的那一份，且没有 drop-in 覆盖。
uninstall_unit_drift() {
  local file="$1" name state frag drops
  [ -e "$file" ] || return 0
  systemd_available || return 1
  name="${file##*/}"
  state="$(systemctl show -p LoadState --value "$name" 2>/dev/null)" || return 1
  [ "$state" = loaded ] || return 1
  frag="$(systemctl show -p FragmentPath --value "$name" 2>/dev/null)" || return 1
  [ "$frag" = "$file" ] || return 1
  drops="$(systemctl show -p DropInPaths --value "$name" 2>/dev/null)" || return 1
  [ -z "$drops" ] || return 1
  return 0
}

uninstall_preflight() {
  local entry name expected owner
  [ "$(id -u 2>/dev/null)" = 0 ] || return 1
  for name in stat id grep rm; do command -v "$name" >/dev/null 2>&1 || return 1; done
  [ "$SERVICE_NAME" = 'xray-manager' ] || return 1
  [ "$WATCHDOG_SERVICE_NAME" = 'xray-manager-watchdog' ] || return 1
  [ "$WATCHDOG_TIMER_NAME" = 'xray-manager-watchdog.timer' ] || return 1
  while IFS='|' read -r name expected owner; do
    [ -n "$name" ] || continue
    uninstall_path_guard "${!name}" "$expected" "${owner:-root}" || return 1
  done <<'SBM_UNINSTALL_TABLE'
BASE_DIR|/usr/local/etc/xray-manager|root
LIB_DIR|/usr/local/lib/xray-manager|root
INSTALL_BIN|/usr/local/bin/xm|root
XRAY_BIN|/usr/local/bin/xray|root
TUIC_BIN|/usr/local/bin/tuic-server|root
HYSTERIA_BIN|/usr/local/bin/hysteria|root
MTP_BIN|/usr/local/bin/mtp|root
DATA_PLANE_DIR|/var/lib/xray-manager/data|any
SYSTEMD_SERVICE_FILE|/etc/systemd/system/xray-manager.service|root
SYSTEMD_WATCHDOG_SERVICE_FILE|/etc/systemd/system/xray-manager-watchdog.service|root
SYSTEMD_WATCHDOG_TIMER_FILE|/etc/systemd/system/xray-manager-watchdog.timer|root
OPENRC_SERVICE_FILE|/etc/init.d/xray-manager|root
SBM_UNINSTALL_TABLE
  [ -d "$BASE_DIR" ] || return 1
  [ -d "$LIB_DIR" ] || return 1
  for entry in '/usr/local/etc/xray-manager /usr/local/lib/xray-manager /var/lib/xray-manager/data'; do
    uninstall_no_mounts "$entry" || return 1
  done
  for name in SYSTEMD_SERVICE_FILE SYSTEMD_WATCHDOG_SERVICE_FILE SYSTEMD_WATCHDOG_TIMER_FILE; do
    uninstall_unit_drift "${!name}" || return 1
  done
  return 0
}

uninstall_project() {
  local tag
  if ! confirm_yes "这将卸载 ${PROJECT_NAME}，是否继续？"; then
    print_info "已取消卸载。"
    return 1
  fi

  if ! uninstall_preflight; then
    print_err "卸载前置校验未通过：安装路径与预期不一致（被改写、被符号链接顶替、落在挂载点上，或服务单元被覆盖）。已拒绝删除，请人工核对后再操作。"
    return 1
  fi

  acquire_lock
  if ! restore_network_tune; then
    print_err "调优还原有冲突，保留快照并取消卸载；请先处理外部修改。"
    release_lock
    return 1
  fi
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    stop_argo_node "${tag}"
  done < <(iter_node_tags)

  local stop_failed=0
  stop_service || stop_failed=1
  sub_stop || stop_failed=1
  if [ "$stop_failed" -ne 0 ]; then
    print_err "停止 Xray/订阅失败，已保留安装文件，未执行删除。"
    release_lock
    return 1
  fi

  if systemd_available; then
    systemctl disable --now "${WATCHDOG_TIMER_NAME}" >/dev/null 2>&1 || true
    systemctl disable --now "${SERVICE_NAME}" >/dev/null 2>&1 || true
    rm -f "${SYSTEMD_SERVICE_FILE}" "${SYSTEMD_WATCHDOG_SERVICE_FILE}" "${SYSTEMD_WATCHDOG_TIMER_FILE}"
    systemctl daemon-reload || true
  elif openrc_available; then
    rc-update del "${SERVICE_NAME}" default >/dev/null 2>&1 || true
    rm -f "${OPENRC_SERVICE_FILE}"
  fi

  if command_exists crontab; then
    (crontab -l 2>/dev/null | grep -Fv "${WATCHDOG_TARGET}" | grep -Fv "no crontab for" || true) | crontab -
  fi

  # XR-14：只清本实例资源。原先还会 pkill -x darkhttpd（会杀掉同机其他实例的
  # 订阅服务），漏删 sidecar 与网络调优文件（重装后残留旧二进制/旧 sysctl）。
  rm -rf "${BASE_DIR}" "${LIB_DIR}" "${INSTALL_BIN}" "${XRAY_BIN}"
  # 数据面暂存目录（配置/证书副本）与二进制一起清掉，避免残留凭据
  rm -rf "${DATA_PLANE_DIR:-/var/lib/xray-manager/data}"
  rm -f "${TUIC_BIN}" "${HYSTERIA_BIN}" 2>/dev/null || true
  print_info "保留没有本版本快照所有权的历史 sysctl/modules-load 配置。"
  rm -f "${MTP_BIN:-/usr/local/bin/mtp}" 2>/dev/null || true
  print_info "保留 cloudflared（可能被其他项目共用）。"
  # 锁从外置目录持有：先删本项目目录再解锁，避免删到一半被新进程拿到锁
  release_lock
  print_ok "项目已卸载。"
  return 0
}
