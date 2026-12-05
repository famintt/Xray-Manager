# Xray Manager v1.5.0 升级验收记录

日期：2026-12-05（Asia/Shanghai）。范围为 v1.4.5 至 v1.5.0；核心版本保持 metadata/upstream.env 的可信固定版本，不把“最新版”当作供应链证明。

## 升级完成矩阵

| 审计方向 | 实现与结果 | 验收边界 |
|---|---|---|
| cloudflared 供应链 | 策略/版本/摘要先校验；候选摘要验证后才执行版本探测；TOFU 默认关闭；缓存写失败不发布；未知最新版回退可信固定版本 | pin/latest/显式 TOFU 分支由回归测试覆盖 |
| TUIC / Hysteria 版本收敛 | JSON receipt 记录目标/实际版本、架构、资产与二进制摘要；存在文件不再等于正确版本；候选运行版本、配置及替换后 UDP 就绪验证；失败恢复二进制、receipt 与活动 | 新安装还会由外层部署启动实际 listener；receipt 中 runtime 与 listener 有明确区别 |
| Xray 核心更新 | 候选版本与配置检查后原子替换；持锁的持久化 core journal 包含状态快照、receipt、本项目二进制与主服务单元；失败恢复；独立 code/core stage receipt | 共用 cloudflared 不随本项目事务回退；独立辅进程的“原来故意停止”状态不逐个冻结，恢复运行中的主服务会重建其配置需要的辅服务 |
| 全新安装状态 | systemd 必须成功查询到 LoadState=not-found 才视为未安装；OpenRC 明确缺少受管脚本；部署接受该状态，失败早期回滚跳过不存在主服务的停止 | systemd 查询失败仍为 unknown 并拒绝升级；4 组事务/状态夹具及真实 systemd 缺单元检查 |
| 代码发布与崩溃恢复 | 原有独立 release engine 增加 code stage receipt；恢复锁移至不会被卸载删除的 /run/xray-manager；重启后可重建该私有锁目录 | 11 组 release 故障/进程恢复测试 |
| 卸载事务 | 锁内校验路径/挂载/单元；先保存调度器和活动，再停服务；同文件系统隔离，提交后才清理；失败恢复；root 私有独立恢复器 | 隔离目录移动失败、未知状态拒绝、成功保留共享入口已测；实机卸载由整体交付记录补充 |
| 共存与 Otter | 精确 executable + 配置 argv + PID birth 身份；不按进程名、端口或通配服务名抢占；启动检查实际就绪，停止失败不删除其文件；安装/升级/卸载均保留共享 cloudflared 与 mtp，旧 journal 回退也不删除或覆盖共享发布 | 5 组共享依赖交错/保留测试；不同管理器并发升级共享依赖仍是最后成功发布者生效，未宣称存在跨管理器全局锁；同机端口冲突仍需要分配不同端口 |
| 权限 | 主 Xray 与官方辅核心均使用专用数据用户；配置/证书由 root 暂存，数据用户仅组读；主服务只给低端口绑定能力 | 真实 setpriv、UID、capability、缺失 systemd 单元与严格 watchdog 共 21 项检查通过；BusyBox 低端口缺 setpriv 时保留显式兼容回退 |
| 内存与性能 | 读取进程所在 cgroup v1/v2 及可见祖先；memory.max 为硬容量、memory.high 为压力；未知层级保守限制；一个进程池按角色分配 GOMEMLIMIT | GOMEMLIMIT 是 Go 堆软限制，不是 RSS 上限；TUIC 非 Go，不会因此获得进程 RSS 限额 |
| 下载稳定性 | curl/wget、重试和所有镜像共用一个单调时钟期限；无 timeout 不执行无界 wget；bootstrap 采用相同剩余期限模型 | 本地延迟 HTTP 服务实测 2 秒预算，约 2.14 秒退出且没有重置预算继续访问后续镜像 |
| Argo 新增 | CLI/环境变量及交互入口在节点写入前收敛 cloudflared；安装失败显式返回；子进程关闭管理锁描述符；域名、Registered tunnel connection、DNS 共用一个 60 秒单调期限，持续重试 DNS，阻塞解析受限时器约束 | 5 组就绪/期限测试及 4 组依赖/进程锁测试；DNS-skip 仍要求注册，DoH 全不可达的兼容放行会明确告警；公网链路结果见整体实机报告 |
| 订阅进程锁 | darkhttpd、Python 静态服务及订阅隧道都在 exec 前关闭控制锁，保留原 PID 与输出文件契约 | 真实 Python loopback HTTP 请求及活隧道夹具证明父控制描述符关闭后其他进程可立即获锁 |
| doctor 与终端 | doctor 不初始化/写存储；报告有效内存和服务 unknown；NO_COLOR、非 TTY、TERM=dumb 禁色；清屏仅限 TTY | 实机前后 BASE 所有文件摘要一致；失效/缺核心返回非零 |
| 组件同屏 | status 文本与 doctor 同屏列出目标版本、通过现存字节摘要核验的已装版本、摘要来源及当前进程/监听状态；receipt 字节不符立即显示 unknown | JSON/TSV 原有接口不变；cloudflared running 表示进程存活，不能替代公网链路验收 |
| Web UI | 默认脱敏预览、显式展开秘密；复制完整命令；覆盖安装需再次确认并带确认参数；快捷操作说明、窄屏及键盘焦点样式 | 101 项真实内联前端逻辑/模拟 DOM 检查通过；未把模拟 DOM 计为真实浏览器视觉/读屏验收 |

## 两轮实机与修复

第一轮覆盖 Alpine ARM/OpenRC 安装与 Debian 13 amd64/systemd 的 Reality、TUIC、Hysteria2 启动。Debian 实际客户端至回环 echo：三协议各 65581 字节并核对随机 nonce 与 SHA256。主 Xray 的 User/Group 为 xray-manager。

第二轮 alpha3 暴露新增版本探测错误：误把 cloudflared 的四位年份模式用于 Xray 25.12.8，更新候选被拒绝。core journal 正确恢复原状态，未破坏现有三协议。alpha4 改为完整数字版本 token，并增加两位年份及拒绝长 token 的回归。

第二轮 alpha4 的 Debian 代表机通过重装、连续两次 xm core（第二次跳过已匹配固定核心下载）、restart、只读 doctor、三协议各 65581 字节 SHA 校验。systemd User=xray-manager，NRestarts=0。最终 v1.5.0 在 alpha4 上追加共享 mtp 保留、重启后恢复锁、Argo 依赖前置与锁描述符关闭；最终包的代表机复装/Argo/卸载演练单独记录，不能用 alpha4 的结果代替这些追加检查。

第二轮 alpha4 另完成真实 systemd 卸载失败注入：在所有组件已停止后，`disable xray-manager.service` 返回 73；`xm un` 返回非零并恢复 Xray/TUIC/Hysteria2，binary、nodes、secrets、config、mtp 逐个 SHA 一致，doctor 通过，另一个 Mihomo 服务仍运行。

最终候选的 cloudflared 可信固定版本统一更新为 2026.12.0，四个 Linux 资产摘要取自官方 Release。旧 2026.8.3 在一次实机 quick tunnel 请求中得到空 ID 并退出；随后独立 2026.12.0 摘要、版本、域名分配、Registered tunnel connection 与同机 API 成功请求通过。该证据不能单独证明旧版本是根因，最终管理器新增 Argo 的公网流量验证仍以整体实机记录为准。

最终候选的 Argo 实机新增失败进一步定位为新域名 DNS 发布等待：旧逻辑仅做两次解析，未用完 60 秒预算；完整节点事务自动回滚。修复使用同一总期限分阶段等待域名、边缘注册和 DNS，输出实际失败阶段与 DNS 次数，不能把“日志出现域名”冒充注册成功。跨项目复核同时发现未启用 Argo 的 core 流程会误删共享 cloudflared，已改为始终保留；core/release 的恢复器对旧 journal 中共享依赖也不回退其字节。

## Linux 门禁

```bash
bash scripts/check-version.sh
bash tests/config-regression.sh
bash tests/state-transaction.sh
bash tests/tune-regression.sh
bash tests/lifecycle-regression.sh
bash tests/upgrade-regression.sh
bash tests/audit-resources.sh
bash tests/uninstall-transaction.sh
bash tests/argo-lifecycle.sh
bash tests/argo-readiness.sh
bash tests/fresh-install.sh
bash tests/shared-dependencies.sh
python3 tests/download-deadline.py
python3 tests/sub-report-concurrency.py
node tests/frontend-regression.js
# 需 root、Linux；所有目标、进程及测试单元均为一次性夹具。
bash tests/release-transaction.sh
bash tests/service-security.sh
```

发布包必须在 Linux 原生文件系统构建，DrvFs /mnt 文件模式不作为发布依据。版本、模块清单、worker.js、installer SHA256、tar 权限和内嵌 bundle 摘要由 check-version 统一检查。

冻结候选 bundle SHA256：`8f940243f4879e4f1876a5dbaf1b1d7c30a319ecd4061e5b06e4772afe469330`。严格 Linux 门禁全部通过：94 配置检查、101 前端检查、19 状态检查、18 调优组、116 生命周期场景/232 断言、90 安装锁场景/1360 断言、9 升级组、cgroup 夹具、3 卸载组、4 Argo 生命周期组、5 Argo 就绪组、4 全新安装组、5 共用依赖组、7 订阅并发测试、真实固定 Xray 核心 132 smoke、11 release 故障恢复组与 21 权限/systemd 检查。下载延迟服务实测 2 秒预算约 2.10 秒退出。新增模块 ShellCheck warning 级别与所有 shell 语法检查通过。

## 安全回退方法

更新失败先查看保留的 `.core-transaction`、`.release-transaction` 或 `.aux-update-*`，不要自行删掉最后一份恢复材料。正常持锁命令会先恢复挂起事务。卸载若自动恢复失败，会打印 root 私有恢复器的具体路径；用该路径执行 `bash .../engine.sh --recover`，恢复器先获得外部控制锁，再恢复文件、单元、调度器和此前活动。已提交后清理失败的隔离材料不会伪装成完整回退。
