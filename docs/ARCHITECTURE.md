# Xray Manager v1.3.0 架构与恢复边界

本文对应当前源码。旧文档中的 common.sh、nodes.sh、v1.4.0 计划与 209 断言不再描述本仓库。

## 入口与加载

xm.sh 是命令入口；mtp.sh 保持可独立部署的单文件入口。install.sh 校验固定版本发布包及摘要后，通过同一个发布事务引擎安装 xm、mtp、模块、元数据与 watchdog。

lib/env.sh 的 XM_MODULES 是唯一有序清单，共 24 个模块：

| 模块 | 职责 |
|---|---|
| env / io / fmt | 路径、陷阱、统一加载；下载与编码；输入校验 |
| storage / settings / network | 文件权限、锁、JSON、快照和状态事务；设置；端口和地址 |
| cert / core / render / links | 证书校验；独立核心；配置渲染；分享链接 |
| node-add / node-spec / node-auto / node-cmd | 交互、参数规格、环境变量安装与重建、节点命令 |
| argo / tune / service | 隧道进程；显式调优及条件还原；服务与数据面生命周期 |
| sub / sub-report | 订阅文件、身份与地址校验；Worker/Sub-Store 上报 |
| release / install | 独立发布事务；下载、核心候选校验及安装升级编排 |
| menu / cli-add / cli | 交互菜单、添加参数、命令分发 |

xm.sh、watchdog 和安装验证共用 xm_load_all。打包脚本按 lib/*.sh 收集模块，发布验证要求清单与实际模块完全对应。

## 两类持久事务

### 发布替换

release_apply_tree 在主锁内预校验版本、完整模块集合和 Bash 语法，保存新旧模块并集、xm、mtp、元数据、watchdog、已知核心路径和服务单元的存在性、内容及模式。已安装实例另存节点状态快照和原服务运行状态。

在任何替换前，私有 .release-transaction 日志原子发布，包含冻结的独立 engine.sh、路径上下文及 v2 快照读取函数。逐文件采用同目录 mktemp 和 rename，删除候选包已移除的旧模块。候选核心/配置、渲染、服务、Argo 和订阅检查全部成功才提交；错误及 INT/TERM 回滚，失败保留日志与快照。

在替换首个模块前，xm 入口先原子切换为临时独立恢复入口，因此旧版 env.sh 尚无恢复预加载时也能从 xm 恢复。新版 lib/env.sh 在加载其余模块之前检测并调用可信日志中的独立恢复器，支持进程被 SIGKILL 后下次启动恢复。恢复使用冻结的新快照读取器和旧版服务代码，避免旧版误读新格式。需要 util-linux flock；不具备该能力时拒绝发布替换。

### 节点状态变更

rep、ins 和删除全部节点在主锁内先完整备份，再发布 .state-transaction 日志，然后停止服务或清空记录。v2 快照涵盖 nodes、secrets、Xray/TUIC/Hysteria 配置、settings、证书树、数据面树及私有 sub 状态，包含存在性；订阅锁 inode 留在原处。

统一 EXIT/ERR/INT/TERM 路径按精确快照恢复并保留原退出码。SIGKILL 无法立即执行陷阱，下一次获取主锁时先恢复未提交事务。恢复失败标记 restore-failed、返回失败并保留材料；不使用“最新备份”猜测，也不以 reconcile 重写原始状态。

主锁优先 flock，回退 mkdir 锁记录 BASHPID、启动身份与 boot ID；只回收确认死亡或 PID 已复用的锁，不按时长删除活锁。订阅直报锁顺序为主状态锁再报告锁。

## 数据面与凭据

Xray 与管理流程仍保留现有 root 运行边界；没有宣称完成全平台主核心降权。TUIC/HY2 使用 root 所有的 0750 配置目录和 0640 组可读文件；临时文件来自可信目录的 mktemp，拒绝配置和证书源/目标符号链接及硬链接。高端口降权进程清空能力，低端口仅保留 NET_BIND_SERVICE；BusyBox 无相应降权能力时保留有告警的 root 低端口回退。

watchdog 的 ProtectSystem=strict 写入白名单包含实际数据面目录；恢复和辅助核心失败向上传播。证书验证优先 SAN，有 SAN 不回退 CN，通配符只匹配一层；显式自定义证书无效则失败，不降级为自签。

## 订阅并发与身份

身份持久化为私有随机 ID、旧路由 key 和显示名；旧显式路由继续使用，机器名原始大小写保留。新 ID 不依赖可能碰撞的 slug，不自动删除旧后端路由。

订阅地址默认仅 HTTPS。HTTP 必须同时设置 sub_allow_http=1 和精确 sub_http_allowed_hosts；控制字符、凭据、query 和 fragment 拒绝。读写令牌分别取原始环境值并保留大小写。

共享 Sub-Store 要显式 sub_shared_cas=etag，并由后端实际强制执行条件写。更新要求强 ETag 与 If-Match，创建用 If-None-Match:*；409/412 最多三轮重新读取合并。只删除上一轮确认成功的完整本机行，保存按后端/API/订阅名隔离的成功快照。没有 CAS 保证、没有合法 ETag 或持续冲突均失败，不推进本地成功记录。

## 网络调优

默认关闭，仅 1/on/yes/true 显式启用。plan/dry-run 只读。每个运行时 sysctl 或显式 MTU 修改前原子记录 before/after；还原仅在当前值仍为己方 after 或原 before 时执行，外部修改保留并返回冲突。完整 qdisc 无法可靠重建时保持原状；不写或删除共享 sysctl.d/modules-load.d 文件。没有旧版快照时不猜测历史原值。卸载先还原，冲突时保留日志并取消卸载。

## 验证范围

回归位于 tests/：真实 Xray 配置/链接冒烟，证书/地址/令牌/前端行为，root 权限和 readonly sandbox 的 watchdog，真实 HTTP 并发 CAS，以及发布/状态事务故障注入和调优还原。scripts/check-version.sh 校验版本、模块、语法、Worker 同步和包摘要。具体本轮结果见审计升级验收记录；历史 NAT 机队结果不是本版本的新线上验收。

本轮不自动推送、不在真实 VPS 执行升级，不升级上游核心版本钉选，不替代公网客户端握手与多发行版部署验证。
