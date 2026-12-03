#!/usr/bin/env bash
set -eEuo pipefail

umask 077

get_setting() {
  local key="$1"
  local default="${2:-}"
  local value=""
  if [ -r "${SETTING_FILE}" ]; then
    value="$(jq -r --arg key "$key" '.[$key] // empty' "${SETTING_FILE}" 2>/dev/null | tr -d '\r')" || value=""
  fi
  printf '%s' "${value:-${default}}"
}

# URL/显示名称校验必须读取原值，不能先剥离控制字符再判断是否合法。
# 调用方若需保留结尾换行，应在命令替换中追加哨兵后再移除。
get_setting_raw() {
  local key="$1" default="${2:-}" value=""
  if [ -r "${SETTING_FILE}" ]; then
    value="$(jq -jr --arg key "$key" '.[$key] // empty | tostring' "${SETTING_FILE}" 2>/dev/null; printf '.')"
    value="${value%.}"
  fi
  printf '%s' "${value:-${default}}"
}

manager_env_or_setting_raw() {
  local key="$1" default="${2:-}" value
  value="${!key:-}"
  if [ -n "${value}" ]; then
    printf '%s' "${value}"
  else
    get_setting_raw "${key}" "${default}"
  fi
}

env_var() {
  local __env_key="$1"
  local __env_value="${!__env_key:-}"
  __env_value="${__env_value//[[:cntrl:]]/}"
  while [[ "${__env_value}" == [[:space:]]* ]]; do __env_value="${__env_value#?}"; done
  while [[ "${__env_value}" == *[[:space:]] ]]; do __env_value="${__env_value%?}"; done
  printf '%s' "${__env_value}"
}

manager_env_or_setting() {
  local _key="$1"
  local _default="${2:-}"
  local _v
  _v="$(env_var "$_key")"
  if [ -n "${_v}" ]; then
    printf '%s' "${_v}"
    return 0
  fi
  printf '%s' "$(get_setting "$_key" "$_default")"
}

set_setting() {
  local key="$1"
  local value="$2"
  init_storage
  # shellcheck disable=SC2016
  json_update "${SETTING_FILE}" --arg key "$key" --arg value "$value" '.[$key] = $value'
}
