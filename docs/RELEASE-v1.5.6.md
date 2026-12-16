# Xray Manager v1.5.6

本次更新修复 Argo 默认本地端口与同机其它服务冲突导致安装整体撤销的问题，改进 Cloudflare 临时隧道分配失败的重试与退避，并让数据面就绪检查真正遵守重试预算，适配慢机和精简系统。核心版本与节点协议行为未改动。

## 连接与传输

- Argo 本地端口：未显式指定 `argo_pt` 且默认 8001 已被占用时，自动改用 8002–8050 中首个空闲端口，并提示 `默认 Argo 本地端口 8001 已被占用，改用 N`；若整个区间均被占用，保留 8001 由安装流程报端口冲突。显式 `argo_pt` 仍严格校验 1–65535，被占用时不改写，按冲突报错，便于发现配置问题。
- `argo` 除 `vlpt`/`vless`/`true`/`1`/`yes` 外，也接受 2–65535 的端口号：既启用 Argo，又作为本地端口（与 sing-box 管理器一致）。交互式添加 Argo 节点时默认端口同样走上述回退逻辑。安装期 Argo 节点规格由 `auto_collect_specs` 统一生成，回退结果因此对 `ins`/`rep`/首次安装一致生效。
- Cloudflare 临时隧道：识别 `failed to parse quick Tunnel ID`、`failed to request quick Tunnel` 及 429/Too Many Requests 等临时失败，在原 60 秒总期限内重试，默认最多 5 次、首次退避 2 秒并按 2/4/8/16 秒递增（单次上限 30 秒，且不超过剩余期限）。每次仍要求分配域名、`Registered tunnel connection` 与 DNS 发布确认；失败日志保留为 `<log>.attempt-N` 便于排查。可用 `XM_ARGO_QUICK_MAX_ATTEMPTS`、`XM_ARGO_QUICK_RETRY_DELAY` 调整。

## 配置与系统适配

- 数据面就绪检查统一读取 `XM_READINESS_RETRIES`：`verify_data_plane_ready` 原先把 `await_tcp_ports` 重试次数硬编码为 3，导致环境变量不生效、慢机冷启动超过 3 秒即被判定失败并回滚。现默认 10 次（每次间隔 1 秒），非法值回退 10，`await_data_plane_listener` 与 `await_tcp_ports` 行为一致；最后一次失败后不再额外等待 1 秒。
- `xm doctor` 的配置校验改为有界 30 秒（原 15 秒），并显式区分超时（退出码 124/137 时提示 `配置校验超时（30 秒内未完成）`）与普通配置错误；缺少 `timeout` 命令时明确报错而不是静默跳过。`install.sh` 安装/升级时的候选核心 `run -test` 同步放宽到 30 秒。慢速 VPS 上首次启动或大配置校验不再被误判。
- 新增回归：`tests/argo-port-fallback.sh`（11 项断言）、`tests/readiness-retry.sh`（5 项）、`tests/argo-quick-retry.sh` 扩展 429/重试上限/剩余期限压缩用例。

## 校验与构建

可复现 bundle 在 WSL Debian 13（原生文件系统 `/root/xmwork`）构建。`bash scripts/check-version.sh --tag v1.5.6` 已通过：`VERSION`、`xm.sh`/`mtp.sh` 的 `SCRIPT_VERSION` 与 `install.sh` 的 `PROJECT_VERSION` 一致；`interface/worker.js` 与 `index.html` 同步重建；`install.sh.sha256`、`install.sh` 内 `PACKAGE_SHA256` 与 `dist/` 产物一致。

| 文件 | SHA-256 |
| --- | --- |
| `xray-manager-v1.5.6.tar.gz` | `1674829b6c249142bd14e8db49e45a0bcafcf3d7c9767b383ea488b67695fc2d` |
| `install.sh` | `bb951270807f3a74a65c4cc3564a3d49f439ffa29282d5e3fb51f345651234da` |
| `install.sh.sha256` | `16be9b1bc0b36c180dca83264beb55c507efe594c5055988966dd0aa2f7e3e06` |
| `checksums.txt` | `293d7e7ddcf6fb42d3136855924178ddb936f0e645bd1150edcf435c4d947886` |

## 本地验证

- WSL Debian 13 root：`tests/` 全量 31 个脚本/用例通过（含 bash、python3、node 前端回归）。新增 `argo-port-fallback` 11 项、`readiness-retry` 5 项、扩展后的 `argo-quick-retry` 5 项均通过；既有回归（smoke 143 项、config-regression 111+111 项、lifecycle 90 场景 1360 断言、service-security 22 项等）无回归。
- 容器矩阵（每镜像 3 轮，每轮完整运行 `tests/` 31 项）：`mgr-1215:debian`（Debian 13）3/3 通过，`mgr-1215:alpine`（Alpine 3.25）3/3 通过，`famintt-test-ubuntu:final`（Ubuntu 24.04.5）3/3 通过，合计 9 轮 279 项全部通过。
- ShellCheck：改动文件相对 v1.5.5 基线的告警数量与类别不变（均为既有 SC2015/SC2034/SC2119/SC2120/SC2295 存量），新增的 `argo-port-fallback.sh`、`readiness-retry.sh` 零告警，修改的 `argo-quick-retry.sh` 无新增告警。

## 升级与回退

发布附件包括 `install.sh`、`install.sh.sha256`、`xray-manager-v1.5.6.tar.gz` 和 `checksums.txt`。下载到同一目录后，分别运行 `sha256sum -c install.sh.sha256` 与 `sha256sum -c checksums.txt`。

升级请按 README 说明执行。升级前备份节点、证书与配置；升级后运行 `xm doctor` 与 `xm list` 确认服务与节点正常。如 Argo 日志出现端口回退提示，说明 8001 已被其它服务占用，属预期行为。如需回退，使用 v1.5.5 的安装脚本与发布包，必要时恢复升级前的备份。
