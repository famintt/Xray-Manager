# v1.3.0 审计升级验收记录

日期：2026-12-03。依据《02_Xray-Manager_审计升级优化报告》及总览，基线为 v1.2.2 / db785027d6a6b4a3e8ea0505314a53c4e5292157。本文区分源码修复、本机回归和仍需部署验收的边界。

## 报告问题对应

| 编号 | 本轮处理 | 验证或边界 |
|---|---|---|
| B01 | bootstrap、源码同步和在线更新共用持久发布事务；快照新旧模块并集、xm/mtp、元数据、watchdog、核心路径和服务单元；候选预校验后原子替换 | 独立恢复入口保护旧版首次升级；冻结引擎及新快照读取器；故障、SIGKILL、缺模块、服务失败和恢复失败保留材料回归 |
| B02 | ins/rep/删除全部节点先注册持久状态事务，再执行停止和清空；精确恢复九类状态及存在性 | EXIT、INT、TERM、SIGKILL、恢复重试及 flock/mkdir 双后端测试 |
| B03 | watchdog 严格沙箱允许实际 data-plane 路径写入 | 本机真实 ProtectSystem=strict 单元中杀死并恢复 UDP sidecar；缺白名单的负对照失败 |
| B04 | 服务、辅助核心、Argo、订阅失败传播；未提交正常退出也判失败 | if / `||` 调用矩阵；发布及状态恢复不再把失败显示为成功 |
| B05 | SAN 优先；存在 SAN 时不回退 CN；通配符仅一层 | 证书正反例及 IPv4/IPv6 检查 |
| B06 | xm 与独立 mtp 同步更新并纳入回退 | 发布成功及回滚逐文件比对 |
| B07 | 小写环境变量优先，原始读写令牌保留大小写和控制字符供校验 | Worker header、URL 令牌分离测试；非法地址拒绝 |
| B08 | 架构文档改为实际 v1.3.0、24 模块与恢复边界 | 版本/模块门禁；历史机队结果明确标为历史 |
| B09 | 前端关闭 WS/Argo 后不再产生对应端口、token、优选参数 | 直接执行实际内联 JavaScript 的 DOM 模拟测试 |
| R01 | 数据面目录 root:组 0750，文件 0640；可信 mktemp；拒绝源/目标软硬链接 | root 身份、权限、旧打开文件描述符、链接与沙箱回归 |
| R02 | 高端口 sidecar 清空能力，低端口只留 NET_BIND_SERVICE | **部分完成，未关闭**：主 Xray/管理流程仍为 root；BusyBox 低端口保留告警回退；全平台降权另行验证 |
| R03 | 共享写显式要求后端 CAS；强 ETag + If-Match，创建 If-None-Match:*；409/412 最多三轮重读合并；仅替换上轮成功的完整本机行 | 真实本机 HTTP 并发测试保留远端及两个并发客户端；后端实际执行条件写仍须运营者确认 |
| R04 | 私有随机 machine ID，保留旧路由 key 和原始显示名 | 并发生成、重复 slug、旧路由兼容；不自动删除远端旧记录 |
| R05 | 显式自定义证书失败即失败；订阅默认 HTTPS；HTTP 要双重显式允许 | SAN/证书失败、凭据及控制字符拒绝、HTTP 精确主机白名单测试 |
| R06 | mkdir 锁使用 PID、启动身份与 boot ID，仅回收确认失效的所有者 | 老活锁不抢、死 PID 回收、未知 owner 保留；冷安装保留外层锁；恢复后显式解锁 |
| R07 | 调优默认关闭，plan/dry-run 只读；每项写前记录 before/after；条件还原 | qdisc 保持原状；不猜测历史原值、不删除共享配置；外部改动冲突保留材料并中止卸载 |
| R08 | 版本发现通过公开 releases/latest 重定向，移除运行时 GitHub API 发现 | 本轮仅使用 git 同步仓库，未调用 GitHub REST/GraphQL API |

## 本机实际验证

环境：Windows 主机的 Debian WSL2，Linux 原生临时目录；服务/下载在事务和生命周期测试中模拟。测试不接触真实 VPS。2026-12-03 当前执行结果：

| 回归 | 结果 |
|---|---|
| tests/smoke.sh | 81 passed / 0 failed；使用已核验真实 Xray 二进制进行配置和链接冒烟 |
| tests/config-regression.sh + tests/frontend-regression.js | 94 个 shell 检查、89 个前端行为检查通过 |
| tests/service-security.sh（root） | 20 项通过，含真实 UID/能力及 systemd 只读边界 |
| tests/state-transaction.sh | 19 组通过，含退出码与精确状态清单比较 |
| tests/release-transaction.sh（root） | 11 组通过，含旧版独立入口、缺模块恢复和存活后台进程锁释放 |
| tests/lifecycle-regression.sh | 206 个场景、1,576 个断言通过；其中安装锁 90 场景使用真实 flock，覆盖冷安装与外层锁保持 |
| tests/sub-report-concurrency.py | 7 项测试、41 个矩阵子场景通过；真实 curl + 本机多线程 HTTP 服务 |
| tests/tune-regression.sh（root） | 18 组通过；写前日志、条件恢复、路径及失败注入 |

相关生产脚本经过 Bash 语法及 ShellCheck error 级检查。Worker 由当前 index.html 重新生成。发布包在 Linux 原生目录构建，使用固定模式、排序、mtime、uid/gid 和 gzip -n；scripts/check-version.sh 检查版本、24 模块、语法、Worker 同步、安装器 pin 与摘要。归档和 checksums.txt 为发布产物；install.sh.sha256 对应最终安装器。

复跑方式（Linux；root 项需在隔离环境以 root 执行）：

```bash
XRAY_BIN=/path/to/verified/xray bash tests/smoke.sh
bash tests/config-regression.sh
bash tests/lifecycle-regression.sh
bash tests/state-transaction.sh
bash tests/release-transaction.sh
bash tests/service-security.sh
python3 tests/sub-report-concurrency.py
bash tests/tune-regression.sh
bash scripts/check-version.sh
```

## 升级与部署注意

- 共享 Sub-Store 必须明确设置 sub_shared_cas=etag，且后端实际强制执行条件写；仅返回 ETag 不足以保证安全。不能满足时拒绝共享写，不推进成功快照。
- 自定义证书路径错误、证书与 key 不匹配或地址校验失败将阻止操作，不自动回退。HTTP 测试后端需同时配置 sub_allow_http=1 与 sub_http_allowed_hosts 的精确主机名。
- 网络调优默认关闭；旧版遗留 sysctl/qdisc 没有原值快照时不自动恢复。需要人工确认历史配置。
- .release-transaction / .state-transaction 标记 restore-failed 时须保留日志与快照；处理原始故障后重试恢复，不手工用“最新备份”覆盖。
- 本轮不改变上游核心版本钉选，不增加 AnyTLS/XUDP 产品能力，不进行公网客户端握手、arm64、Alpine 或真实 NAT 机队升级验收。
- 代码及发布产物为本地待审版本；未推送 GitHub、未创建远端 Release、未升级任何 VPS。
