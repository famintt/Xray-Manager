# Xray Manager v1.5.7

本次更新基于 `v1.5.6` 的提交 `3feca13`。把“最新 Release tag 发现”统一为一处共享实现：`curl`、`wget`、`git` 三个工具任意一个可用即可工作，不再要求必须安装 curl 或 git；管理器自身版本与 cloudflared 最新版本走同一套逻辑。全程不调用 GitHub REST/GraphQL API。

## 使用变化

- 新增共享 helper `github_latest_release_tag <owner> <repo> <tag-regex>`（位于 `lib/io.sh`），依次尝试三种只读公开方式，任一成功即返回：
  1. `curl -w '%{url_effective}'` 跟随 `https://github.com/<owner>/<repo>/releases/latest` 的公开重定向，解析 `/releases/tag/<tag>`；
  2. `wget -S --spider` 读取响应头中的 `Location:`，再解析 `/releases/tag/<tag>`；
  3. `git ls-remote --tags --refs` 读取标签并按版本排序取最新。
- `latest_release_tag`（管理器自身版本发现）、`cloudflared_latest_info` 与 `cloudflared_latest_tag`（cloudflared 最新版本发现）都改为调用该 helper；`update_script` 改用 `latest_release_tag`，不再内联 curl，无 curl 但有 wget/git 的机器也能更新。行为与 singbox-manager、Mihomo-Manager 一致。
- 版本号：`v1.5.7`。

## 升级与校验

发布附件包括 `install.sh`、`install.sh.sha256`、`xray-manager-v1.5.7.tar.gz` 和 `checksums.txt`。下载到同一目录后，分别运行 `sha256sum -c install.sh.sha256` 与 `sha256sum -c checksums.txt`。

升级请按 README 说明执行。升级前备份节点、证书与配置；升级后运行 `xm doctor` 与 `xm list` 确认服务与节点正常。如需回退，使用 v1.5.6 的安装脚本与发布包，必要时恢复升级前的备份。

| 文件 | SHA-256 |
| --- | --- |
| `xray-manager-v1.5.7.tar.gz` | `d313fc9022f568d30c1f3894031af8e6e47ac9da4d5d868b722bc5dacf4fbaea` |
| `install.sh` | `a8db3cf6c0f55db1fce3b3d4b8b08e1d9768439b870e15f7c8df7710a1a291f3` |
| `install.sh.sha256` | `9cb242bd6ab9f07fd61e84e7bb91cdf478ae7d3b5acfe4bfdec644f907e3dd8c` |
| `checksums.txt` | `d2a444a1958521f06017e224e9600f40952b2678b40c8c82d1270a9dea6e9d92` |

## 本地验证

- WSL Debian 13：全部脚本 `bash -n` 通过；`shellcheck -x -S error` 通过（退出码 0）；`bash scripts/check-version.sh --tag v1.5.7` 通过。
- `tests/smoke.sh` 146 项通过 / 0 项失败（新增 3 条：无 curl 时 `wget` 回退解析 tag、无 curl/wget 时 `git` 回退取最新 tag、`cloudflared_latest_info` 无 curl 时走 `wget`）。
- `tests/transport-regression.sh`、`tests/io-atomic-regression.sh`、`tests/release-transaction.sh`（pass=11 fail=0）、`tests/upgrade-regression.sh`（9 组）均通过。
