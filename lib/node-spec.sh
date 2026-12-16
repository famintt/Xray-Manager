#!/usr/bin/env bash
set -eEuo pipefail
umask 077

# 环境变量驱动的自动安装规格层。
env_port() {
  local __env_key="$1"
  local __env_value
  __env_value="$(env_var "$__env_key")"
  if [ -z "$__env_value" ]; then
    return 1
  fi
  if ! [[ "$__env_value" =~ ^[0-9]{1,5}$ ]] || [ "$__env_value" -lt 1 ] || [ "$__env_value" -gt 65535 ]; then
    print_warn "环境变量 ${__env_key} 不是有效端口（1-65535）：${__env_value}，已忽略。"
    return 1
  fi
  printf '%d' "$((10#$__env_value))"
}

auto_has_node_env() {
  local v
  for v in vlrt xrpt grpt wspt xwpt gwpt tupt hypt argo; do
    if [ -n "$(env_var "$v")" ]; then
      return 0
    fi
  done
  return 1
}

auto_collect_specs() {
  local entry var proto raw port
  for entry in \
    vlrt:vless-reality \
    xrpt:vless-xhttp-reality \
    grpt:vless-grpc-reality \
    wspt:vless-ws-cdn \
    xwpt:vless-xhttp-cdn \
    gwpt:vless-grpc-cdn \
    tupt:tuic-v5 \
    hypt:hy2 ; do
    var="${entry%%:*}"
    proto="${entry##*:}"
    raw="$(env_var "$var")"
    [ -n "${raw}" ] || continue
    if ! port="$(env_port "$var")"; then
      print_err "环境变量 ${var}=${raw} 不是有效端口。"
      return 1
    fi
    printf '%s %s\n' "${proto}" "${port}"
  done
  if auto_argo_requested; then
    if ! port="$(auto_argo_local_port)"; then
      print_err "环境变量 argo_pt=$(env_var "argo_pt") 不是有效端口。"
      return 1
    fi
    printf '%s %s\n' "vless-$(auto_argo_transport)-argo" "${port}"
  fi
  return 0
}

auto_save_node() {
  local tag="$1"
  local node_json="$2"
  local secret_json="$3"
  save_node_bundle "$tag" "$node_json" "$secret_json"
}

auto_argo_requested() {
  local v
  v="$(env_var "argo")"
  case "${v,,}" in
  vlpt | vless | true | 1 | yes) return 0 ;;
  *)
    # argo=2-65535：启用 Argo，并直接使用该数字作为本地端口。
    if [[ "${v}" =~ ^[1-9][0-9]{0,4}$ ]] && [ "${v}" -ge 2 ] && [ "${v}" -le 65535 ]; then
      return 0
    fi
    return 1
    ;;
  esac
}

# Argo 本地端口：argo=2-65535 数字时用该值；其次显式 argo_pt；默认 8001。
# 8001 已被占用（例如同机 mihomo 节点监听 8001）时，自动回退到 8002-8050
# 的首个空闲端口，避免整批自动安装因单端口冲突被撤销。显式指定的端口
# 不在此静默改写，仍由安装阶段的自检报告冲突。
auto_argo_local_port() {
  local v candidate
  v="$(env_var "argo")"
  if [[ "${v}" =~ ^[1-9][0-9]{0,4}$ ]] && [ "${v}" -ge 2 ] && [ "${v}" -le 65535 ]; then
    printf '%s' "${v}"
    return 0
  fi
  v="$(env_var "argo_pt")"
  if [ -n "${v}" ]; then
    if ! [[ "${v}" =~ ^[0-9]{1,5}$ ]] || [ "$((10#${v}))" -lt 1 ] || [ "$((10#${v}))" -gt 65535 ]; then
      return 1
    fi
    printf '%d' "$((10#${v}))"
    return 0
  fi
  if declare -F port_available >/dev/null 2>&1 && ! port_available 8001; then
    for candidate in {8002..8050}; do
      if port_available "${candidate}"; then
        print_warn "默认 Argo 本地端口 8001 已被占用，改用 ${candidate}。"
        printf '%s' "${candidate}"
        return 0
      fi
    done
    print_warn "默认 Argo 本地端口 8001 已被占用，且 8002-8050 无空闲端口，继续使用 8001。"
  fi
  printf '8001'
}

auto_argo_transport() {
  local v
  v="$(env_var "argo_transport")"
  case "${v,,}" in
  ws | grpc | xhttp) printf '%s' "${v,,}" ;;
  *) printf '%s' "xhttp" ;;
  esac
}

auto_positive_or_default() {
  local __env_key="$1"
  local __env_default="$2"
  local __env_value
  __env_value="$(env_var "$__env_key")"
  if [[ "$__env_value" =~ ^[0-9]+$ ]] && [ "$__env_value" -gt 0 ]; then
    printf '%s' "$__env_value"
  else
    printf '%s' "$__env_default"
  fi
}

auto_try_port() {
  local port="$1"
  local label="$2"
  if ! port_available "$port"; then
    print_warn "端口 ${port} 已被占用，跳过 ${label} 节点。"
    return 1
  fi
  return 0
}
