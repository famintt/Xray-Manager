# Xray Manager v1.5.9

本次更新基于 `v1.5.8` 的提交 `82ca054`。修复实机测试暴露的 Alpine / gcompat 环境进程识别问题。

## 修复

- `pid_matches_binary`：gcompat（ELF 加载器 `/lib/ld-musl-*.so.1` 等）下 xray 的 `/proc/<pid>/exe` 指向加载器，旧逻辑恒判不匹配，`kill_pid_file` 因而跳过终止。现在当 exe 为 `ld-linux*.so*` / `ld-musl*.so*` 时，回退读取 `/proc/<pid>/cmdline`，任一 argv 元素精确等于目标程序路径即认定匹配。
- 版本号：`v1.5.9`。

## 升级与校验

发布附件包括 `install.sh`、`install.sh.sha256`、`xray-manager-v1.5.9.tar.gz` 和 `checksums.txt`。下载到同一目录后，分别运行 `sha256sum -c install.sh.sha256` 和 `sha256sum -c checksums.txt`。

升级请按 README 说明执行。同时备份当前版本文件、节点、证书与配置；升级后运行 `xm doctor` 与 `xm list` 确认服务与节点正常。如需回退，使用 `v1.5.8` 的安装脚本与发布包，必要时恢复升级前备份。

| 文件 | SHA-256 |
| --- | --- |
| `xray-manager-v1.5.9.tar.gz` | `772bc88a64488a70ac683a13f9457ad1fe8b573a3e747c46d18827ee5feb55ad` |
| `install.sh` | `1dda3c8c871ce3e6f523916d3500278d60f53a44f2c78e043529173e63796348` |
| `install.sh.sha256` | `b73e5391999e34b8c755be028dd48ee414da10132fb6f374e4b31c9684fc2b1a` |
| `checksums.txt` | `d87d39f9df397946c3f14d900267a585d879c1d1d13d39d41c1b86d0f3bc40f8` |

## 本地验证

- WSL Debian 13：全部脚本 `bash -n` 通过；`shellcheck -x -S error` 通过（退出码 0）；`bash scripts/check-version.sh --tag v1.5.9` 通过。
- `tests/smoke.sh` 151 项通过 / 0 项失败（新增 ELF 加载器 exe 回退识别回归）。
- `tests/transport-regression.sh`、`tests/io-atomic-regression.sh`、`tests/release-transaction.sh`（pass=11 fail=0）、`tests/upgrade-regression.sh`（9 组）均通过。
