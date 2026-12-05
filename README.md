# Xray Manager（xm）

## v1.5.0 事务更新、资源预算与数据面降权

- Xray、TUIC、Hysteria2 按可信摘要和精确运行版本收敛，保存 JSON receipt；失败恢复状态与二进制。
- 主 Xray 使用专用数据用户和 root 暂存配置；读取 cgroup 实际内存，对受管 Go 进程分配统一内存池。
- 下载重试、工具切换与镜像共用总期限；doctor 只读；终端自动适配 NO_COLOR 与非 TTY。
- 卸载先隔离再提交，失败恢复文件与原活动；保留共享 cloudflared 和 mtp。Otter 仅按精确进程身份管理。
- Web 命令预览默认隐藏秘密；覆盖安装需确认。新增 Argo 在写节点前准备 cloudflared，子进程不继承管理锁。

完整完成矩阵、验证命令、两轮实机结果及验收边界见 [升级验收记录](docs/FULL-UPGRADE-20261205.md)。

## v1.4.5 审计整改：cloudflared 摘要分支、停止/卸载保护与协议筛选批量化

- `install_cloudflared_candidate` 的 `pin`/`latest` 分支此前跳过摘要校验（只认字面量 `sha256`），现统一强制 64 位摘要；`tofu` 由 `CLOUDFLARED_ALLOW_TOFU` 控制。
- `stop_service` 的 `systemctl stop` 失败直接判定失败，不再靠 `is-active` 兜底。
- 卸载聚合 `stop_service` / `sub_stop` 错误，失败即保留文件。
- `node_tags_by_protocol` 由逐节点 `node_value` 改为单次 `jq`（100 节点从约 101 次 jq 降到 1 次）。
- 网页命令生成器默认动作改为 `ins`。

## v1.4.4 cloudflared 跟随最新版时的解析修复

- `cloudflared_resolve_target` 输出改为以 `|` 分隔三段：`版本|摘要|模式`，空摘要不再被 `read` 吞掉导致模式字段错位。
- 读取端统一 `IFS='|'` 并校验 `mode` 非空。
- 冒烟测试按字段断言。

## v1.4.1 修复：Reality 与 Clash/OTTO 客户端不兼容

`Xray-core 26.x` 的 Reality 服务端使用 **ML-KEM-768** 做认证，而 mihomo / sing-box 等 Go 客户端只做 X25519，握手时报 `REALITY authentication failed`（本机 mihomo 1.19.34 实测 000，Xray 客户端则正常）。内核已固定到 **v25.12.8**，实测 `204 / 1.07s`。同时加装“版本一致就跳过 20MB 重新下载”的判定。


面向 `Xray-core` 的一键安装 / 节点管理脚本：安装核心、创建节点、生成分享链接、自动保活和订阅上报一体化。项目代号 `xm`，默认安装到 `/usr/local/bin/xm`。

## v1.3.6 菜单合并：安装/更新一步到位

原「1. 安装/更新核心组件」与「7. 更新项目文件」职责分裂（只换内核 / 只换代码）。现已合并为「1. 安装/更新（代码+组件+配置）」：先跟随 `releases/latest` 取版本，有新版先更新项目文件，再以新进程执行 `xm core` 完成内核与 sidecar 安装、配置重渲染、单元重建与服务重启；最新时直接重装组件。`7` 已取消，8/9/10 顺延为 7/8/9，并新增 `xm core`。

## 支持协议

**Xray 主核心：**

- `VLESS + Vision + Reality`
- `VLESS + XHTTP + Reality`
- `VLESS + gRPC + Reality`
- `VLESS + WS + TLS + CDN`
- `VLESS + XHTTP + TLS + CDN`
- `VLESS + gRPC + TLS + CDN`
- `VLESS + WS / XHTTP / gRPC + Argo`

**官方 sidecar：**

- `TUIC v5`：官方 [`tuic-server`](https://github.com/tuic-protocol/tuic)
- `Hysteria2`：官方 [`hysteria`](https://github.com/HyNetworks/hysteria)

TUIC/Hysteria2 只在选择对应协议时下载和安装；不选择不会拉取。两者使用 UDP/QUIC，独立于 Xray 进程运行，由 `xm` 和 watchdog 管理。

CDN 默认传输为 **VLESS + XHTTP**；Argo 也可用 XHTTP，默认 **auto**（稳定优先；cloudflared 回源不支持 stream-one/stream-up 的全双工流），界面和命令行都可切换 WS / XHTTP / gRPC。

## v1.3.3 修复 fake-IP DNS 误判

Clash/v2rayN 的 TUN 常用 198.18.0.0/15 作为 fake-IP 段，会对任意域名作答。此前 `argo_domain_resolvable` 快路径直接采信本机解析结果，导致无效 Argo 域名被判定为"已发布"。现在 198.18.0.0/15 的应答不算解析成功，会继续走 DoH 核验。

## v1.3.4 审计整改（2026-12-04）

- Otter 下载改为失败关闭（静态构建固定摘要；官方构建需显式 `OTTER_ALLOW_UPSTREAM=1` + `OTTER_UPSTREAM_SHA256`）
- Otter 候选二进制校验后原子替换
- Otter systemd 单元加 `NoNewPrivileges`/`PrivateTmp`/`ProtectSystem=strict`/`ReadWritePaths` 等收紧边界
- `start_service` 与 `stop_service` 对称同步 Otter 侧车

## 快速安装

```bash
bash <(curl -fsSL https://github.com/famintt/Xray-Manager/releases/latest/download/install.sh)
xm
```

无 curl 的系统可用：

```bash
bash <(wget -qO- https://github.com/famintt/Xray-Manager/releases/latest/download/install.sh)
```

## 环境变量一键安装

端口变量填了即启用；`rep` 清空重建，`ins` 追加：

```bash
vlrt=2083 xrpt=8443 grpt=8444 \
wspt=2053 xwpt=2087 gwpt=2096 \
tupt=11444 hypt=11443 \
name='HK' xm rep
```

| 变量 | 说明 |
|---|---|
| `vlrt` | VLESS + Vision + Reality 端口 |
| `xrpt` | VLESS + XHTTP + Reality 端口 |
| `grpt` | VLESS + gRPC + Reality 端口 |
| `wspt` | VLESS + WS + TLS + CDN 源站回源端口 |
| `xwpt` | VLESS + XHTTP + TLS + CDN 源站回源端口 |
| `gwpt` | VLESS + gRPC + TLS + CDN 源站回源端口 |
| `tupt` | 官方 TUIC v5 端口（UDP） |
| `hypt` | 官方 Hysteria2 端口（UDP） |
| `argo=vlpt` | 启用 Argo；`argo_pt` 为本地端口，默认 8001 |
| `argo_transport` | Argo 传输：`ws` / `xhttp` / `grpc`，默认 `xhttp` |
| `XM_XHTTP_MODE` | 可选，覆盖全部 XHTTP 模式；留空=`auto`（稳定）。也可填 `packet-up` / `stream-up` / `stream-one` 作为 fast 实验 |
| `argo_cdn_host` / `argo_cdn_port` | 可选 Argo 优选边缘地址/端口；只替换链接的连接地址，SNI/Host 仍用隧道域名 |
| `vl_sni` / `xr_sni` / `gr_sni` | 三种 Reality 的 SNI，默认 `pypi.org` |
| `ws_sni` / `xw_sni` / `gw_sni` | 三种 CDN 的 SNI，默认 `pypi.org` |
| `tu_sni` / `hy_sni` | TUIC / Hysteria2 的 SNI，默认 `pypi.org` |
| `cdn_host` / `cdn_port` | CDN 优选域名/地址和客户端连接端口 |
| `ws_cert_mode` | `self`（默认自签，Cloudflare Full）或 `custom`（Origin CA，Full Strict） |
| `name` / `uuid` / `passwd` | 节点名、UUID、密码（TUIC/HY2 使用密码） |

## 协议与链接

- Reality：`security=reality&pbk=&sid=&fp=chrome`；Vision 仅 `vless-reality` 带 `flow=xtls-rprx-vision`。
- CDN：`security=tls`，客户端连接 `cdn_host:cdn_port`；`wspt/xwpt/gwpt` 是源站回源端口。
- Argo：默认 `xhttp`，链接地址优先用 `argo_cdn_host`（可选优选域名），没有时用固定/临时隧道域名；SNI 和 Host 始终用隧道域名，端口用 `argo_cdn_port`（默认 443）。`argo_transport` 可切换传输。XHTTP 默认 `auto`；需要提速时可显式选 `packet-up`，不要给 Argo 选全双工模式。
- TUIC：`tuic://uuid:password@host:port?congestion_control=bbr&alpn=h3&sni=...&udp_relay_mode=native`
- Hysteria2：`hysteria2://password@host:port?sni=...`
- 自签证书默认追加 `insecure=1` / `allow_insecure=1`。

## Sub-Store 直报（可选）

管理器可把 `sub/links.txt` 明文节点链接直接写入 Sub-Store 的 local 订阅，代替临时隧道或固定 Worker：

```bash
sub=1 \
sub_mode=substore \
sub_domain='https://substore.example.com' \
sub_token='<Sub-Store Admin Token，可选>' \
sub_api='cloudflare' \
sub_machine='my-node' \
sub_shared=1 \
sub_shared_cas=etag \
sub_shared_name='xm-shared' \
sub_target='SingBox' \
bash <(curl -fsSL .../install.sh) rep
```

- `sub_domain` 默认必须为 HTTPS 后端根地址，不要带 `/api` 或 `/download`；拒绝控制字符、URL 凭据、query 与 fragment。仅可信网络确需 HTTP 时，同时显式设置 `sub_allow_http=1` 与精确主机允许列表 `sub_http_allowed_hosts`；不会对 loopback 隐式放行；
- `sub_api=official` 使用官方 `/api/sub/:name`（官方生产器名区分大小写，`SingBox` 归一成 `sing-box`，`ClashMeta` → `mihomo`）；`sub_api=cloudflare` 使用 Cloudflare-native `/api/sources/:name`，下载链接由 `/api/link/source/:name` 生成；
- `sub_target=auto` 时下载链接省略 `?target=`，官方后端按客户端 UA 返回对应格式；
- `sub_token` 可选，填写后作为 `Authorization: Bearer` 发送；
- `sub_shared=1` 时所有机器写入 `sub_shared_name`。必须确认后端强制执行 `If-Match` / `If-None-Match` 后再设置 `sub_shared_cas=etag`；仅返回 ETag 不构成条件写保证。后端不支持时请关闭共享，改为每机独立订阅；
- 共享更新要求强 ETag，创建使用 `If-None-Match: *`；409/412 最多三轮重新读取合并。只替换上次确认成功的完整本机行，不按同名、域名或 IP 删除；读取验证失败不记录成功状态；
- 新实例生成私有持久随机 ID，显示名称与路由 key 分离；已有显式 `sub_machine` / 旧路由继续保留。成功行快照按后端地址、API 和订阅名隔离，避免换后端时误删；
- `sub_report_token` 与 `sub_read_token` 可分别配置，原始大小写会保留；
- 相关命令：`xm sub url`、`xm sub status`、`xm sub stop`。

## CDN 与 Argo

- CDN 回源自签证书时，Cloudflare SSL/TLS 选 **Full**；选 **Full (Strict)** 需要 Origin CA 或受信证书。
- `wspt/xwpt/gwpt` 不是 443 时，在 Cloudflare 添加 **Origin Rule**，把 443 回源改写到对应端口。
- `cdn_host` 只是客户端连接的优选边缘地址；`ws_cdn_sni` 必须填**回源域名**，生成的链接会把它同时用作 SNI 和 Host。不要把优选域名填进 `ws_cdn_sni`，否则 XHTTP Host 与服务端不匹配。
- Argo 临时隧道域名自动分配；固定隧道必须同时填 `endpoint_domain`（隧道域名）和 `argo_token`。生成链接里的地址默认应是该固定域名；若仍是 `*.trycloudflare.com`，说明节点的 `argo_mode` 被保存成了 `temp`，需重新执行 `xm rep`，不要只改界面。
- 如果希望客户端连接 Cloudflare 优选地址，再填 `argo_cdn_host`（如 `cf.cnno.de`）；链接会变成 `@cf.cnno.de:443` 作为连接地址，但 `sni` 和 `host` 仍是 `endpoint_domain`（如 `yt.7168.dpdns.org`）。这样优选地址只负责接入边缘，Cloudflare 仍能按隧道域名回源。
- 注意：`argo_cdn_host` 是**客户端连接地址**，不是隧道域名；不要把 `endpoint_domain` 改成优选域名，否则 cloudflared 的 ingress 和 TLS SNI 会对不上。`xm list` 是校验最终链接的最快方式。
- Argo 默认使用 XHTTP + `auto`；可在界面/命令行选择 WS 或 gRPC。Quick Tunnel 回源是 HTTP/1.1，`stream-one`/`stream-up` 的全双工流会卡住，不要给 Argo 选这两种模式。

## 官方 TUIC / Hysteria2

- 仅在启用 `tupt` / `hypt` 时按架构下载官方二进制并校验 SHA256：

```text
/usr/local/bin/tuic-server
/usr/local/bin/hysteria
```

- 配置路径：

```text
/usr/local/etc/xray-manager/tuic.json
/usr/local/etc/xray-manager/hysteria.yaml
```

- TUIC v5 使用 `uuid` + `password`；Hysteria2 使用 `password`；默认自签证书，复用 SNI。
- 两个 sidecar 不创建独立 systemd unit，由 `xm` 启动流程和 watchdog 管理。

## Otter 节点（自研协议侧车）

otter（https://github.com/virgo699/otter-proxy）是自研协议：xray / sing-box / mihomo 都不能作为客户端连接它。因此管理器把它做成**独立侧车进程**托管，而不是写进入站配置：

- 每个 otter 节点一个目录：`${BASE_DIR}/otter/<tag>/`，含 `server.toml`（DER 证书 + 私钥 + token）、`invitation.json`、`link.txt`；
- 证书必须是终端实体证书（`CA:FALSE` + `serverAuth`），上游用 rustls 校验，用普通自签会报 `CaUsedAsEndEntity`；
- 服务端二进制首次使用时从上游 Release 下载并校验 `SHA256SUMS`，装在 `${BASE_DIR}/otter/bin/otter-server`；
- 链接形如 `otter://<base64url(JSON)>#<server_name>`，**只能由 otter-client 导入**，不会出现在 Clash / sing-box / v2rayN 订阅里；
- 生命周期跟随管理器：`start`/`stop`/`restart` 会同步侧车，删除节点或卸载管理器会停掉并清理侧车与 unit。

```bash
otpt=24444 ot_sni=www.apple.com ot_quic=1 name='HK' bash xm.sh rep
```

- `otpt`：otter 端口（必填）；
- `ot_sni`：证书 CN/SAN 与链接里的 `server_name`，默认 `www.apple.com`；
- `ot_quic`：`1` 同时监听 QUIC（UDP，与 TCP 同端口），`0` 只开 TCP；
- `ot_advertise`：链接里对外公布的地址，默认取 `direct_host` / `server_ip` / 公网 IP 加端口。

客户端需要自行下载 otter-client 并用该链接导入：

```bash
otter-client run --link 'otter://...#www.apple.com' --socks-listen 127.0.0.1:1080
```

## 网络调优

默认关闭，仅 `net_tune=1/on/yes/true` 显式启用运行时调优，不测速、不按带宽推断。已有持久设置仍按显式值处理：

- TCP 缓冲按内存：`<256MB` 用 16MB，`>=256MB` 用 32MB。
- `tcp_mem` 按 `max=min(RAM/4,128MB)`（下限 16MB）、`low=max/4`、`pressure=max/2`。
- 收发默认 256KB，并设置 `netdev_max_backlog=8192`、`somaxconn=4096`、`tcp_max_syn_backlog=8192`、`tcp_fastopen=3`、`tcp_mtu_probing=1`、`tcp_tw_reuse=1`、`ip_local_port_range=10000 65535`、`tcp_slow_start_after_idle=0`；不设 `tcp_notsent_lowat`。
- 每次变更前在私有 `network-tune/state.json` 原子记录原值与己方目标值；菜单 **8** 提供只读计划、应用、状态和条件还原。仅当前值仍属于本次调优时还原，外部改动保留并报冲突；
- 不自动替换无法完整还原的 qdisc，不写入或删除共享 `sysctl.d` / `modules-load.d` 文件；仅在内核已提供 BBR 时切换。无旧版快照时不猜测历史原值；运行时设置重启后不保证持续；
- 卸载先执行条件还原；存在冲突时取消卸载并保留快照。

## 常用命令

```bash
xm                 # 交互菜单
xm list            # 节点与分享链接
xm add --protocol reality --port 2083 --sni www.bing.com
xm add --protocol xhttp-reality --port 8443
xm add --protocol tuic --port 11444 --sni www.apple.com
xm add --protocol hy2 --port 11443
xm status
xm restart
xm un
```

## 目录

```text
/usr/local/bin/xm
/usr/local/bin/xray
/usr/local/lib/xray-manager/
/usr/local/etc/xray-manager/
  config.json          # Xray 主配置
  tuic.json            # TUIC sidecar 配置
  hysteria.yaml        # Hysteria2 sidecar 配置
  nodes.json
  secrets.json
  certs/
  logs/
```

## 项目结构

```text
xm.sh / mtp.sh / install.sh / lib/*.sh / metadata/upstream.env
lib/core.sh                   官方 TUIC/Hysteria2 安装、配置、启停
lib/render.sh                 Xray + sidecar 配置生成
scripts/watchdog.sh           保活
scripts/build-release-bundle.sh
interface/                    网页命令生成器（Pages / Workers）
tests/smoke.sh                冒烟测试
```

## NAT 端口与资源说明

部分云厂商的 NAT 实例只映射指定端口，**本机监听成功不等于公网可用**。部署后应分别验证：

1. **TCP**：用真实客户端完成一次 VLESS 握手并访问 `http://cp.cloudflare.com/`，不要只做 `nc`/`socket.connect`；端口能连但无 TLS 响应，通常表示公网端口指向了其他后端。
2. **UDP**：TUIC/HY2 必须从客户端实际发一次 UDP DNS 查询（例如 `8.8.8.8:53`）验证，不能只看进程或 `ss` 监听。
3. **TUIC 客户端必须带 ALPN `h3`**，否则常见错误是 `tls: no application protocol`；HY2 同样需要正确的 SNI。
4. 128MB/1vCPU 的 NAT 实例建议**逐台、低并发**部署，不要同时批量安装多个协议；安装前后检查 `free -m` 和 `uptime`。
5. Cloudflare Quick Tunnel（Argo 临时隧道）回源是 HTTP/1.1。实测 XHTTP 的 `auto` / `packet-up` 可用，`stream-one` / `stream-up` 会超时；因此 XM 默认使用 `auto`（与 1.0.0 稳定版一致），需要提速时再显式选 `packet-up`。若客户端手动覆盖 `XM_XHTTP_MODE`，不要给 Argo 选全双工模式。

### 2026-11-03 NAT 实测记录

以下为历史记录，不是 v1.3.0 的本轮线上验收，也不保证这些主机当前仍保持相同状态。

| 主机 | Vision | XHTTP | TUIC | HY2 | Argo WS | 备注 |
|---|---|---|---|---|---|---|
| CA-Oracle-nat | 204 | 204 | TCP+UDP | TCP+UDP | 204 | 5 节点内存约 57MB |
| UK-Oracle-nat | 204 | 204 | TCP+UDP | TCP+UDP | 204 | 全部通过 |
| SGW-Oracle-nat | 映射错误 | 204 | TCP+UDP | TCP 通/UDP 超时 | 204 | Vision 21001 指向 Microsoft 证书 |
| IL-Oracle-nat | 204 | 204 | TCP+UDP | TCP 通/UDP 超时 | 204 | HY2 UDP 端口疑似未映射 |
| JP-Oracle-TKY-nat-3 | 204 | 204 | 超时 | TCP+UDP | 204 | TUIC 21013 公网未通 |
| JP-Oracle-OSA-nat | 204 | 204 | 超时 | TCP+UDP | 204 | TUIC 21088 公网未通 |
| MX-Oracle-nat | 204 | 204 | 超时 | TCP+UDP | 204 | TUIC 21148 公网未通 |
| JP-Oracle-TKY-nat-1 | 超时 | 超时 | 超时 | 超时 | 204 | 21276-21279 公网未通，仅 Argo 通 |
| JP-Oracle-TKY-nat-2 | 超时 | 超时 | 超时 | TCP 000 / UDP 通 | 204 | 21096/21097 未通，HY2 UDP 可通 |
| DE-Oracle-FRA-nat | 超时 | 超时 | 超时 | TCP 204 / UDP 超时 | 204 | 21131-21133 未通，HY2 TCP 可通 |
| US-Oracle-SJC-nat-1 | 超时 | 超时 | TCP+UDP | TCP+UDP | 204 | 21036/21037 未通，UDP 21038/21039 正常 |
| US-Oracle-SJC-nat-2 | 超时 | 超时 | 超时 | TCP+UDP | 204 | 21091/21092/21093 未通，HY2 21094 正常 |

- 12 台 NAT 均已安装 XM 并可 SSH；SJC1/SJC2 已补测，公网端口映射按上表记录。
- 表内 TUIC/UDP 失败的主机，服务端 `tuic-server` 均正常监听；优先怀疑 NAT 的 UDP 端口映射/安全组，不应直接改代码。
- JP1/JP2/FRA 的 Vision/XHTTP 公网 TCP 也无 TLS 响应，说明不仅是 UDP 问题，而是对应 TCP 端口未真正转发；Argo 仍可用是因为它走 Cloudflare 出站，不依赖入站映射。
- 128MB/1vCPU 主机实测可稳定运行 5 节点（Xray + TUIC + HY2 + cloudflared），内存约 40–67MB；仍建议逐台部署并观察 `free -m`。

## v1.3.0 报告整改

本轮以 2026-12-03 的 SBM/Xray-Manager 审计报告为依据，针对现有实现升级：

- 完整发布事务覆盖 xm、mtp、全部新旧模块、元数据、watchdog、已知核心与服务单元；预检、逐文件原子替换、候选运行验证、失败回滚，保留独立恢复引擎处理下次启动恢复。需要 `flock`；恢复失败保留日志，不显示成功。
- `rep` / `ins` 在停止或清空前注册持久状态事务，完整保存节点、密钥、配置、证书、sidecar 和订阅状态；EXIT/INT/TERM 回滚，SIGKILL 后下次持锁入口恢复。mkdir 锁按 PID 启动身份判断，不按年龄回收活锁。
- sidecar 配置树改为 root 所有、组只读，使用可信 `mktemp`，拒绝证书/配置符号链接及硬链接；watchdog 的严格只读边界明确允许真实数据目录。高端口进程清空能力，低端口仅保留绑定能力；Xray 主核心与 BusyBox 低端口 root 回退仍是已知边界。
- 证书 SAN 优先，CN 仅在没有 SAN 时回退，通配符只匹配一层；显式自定义证书失败不会降级自签。服务、Argo、订阅失败向上传播。
- 共享订阅、身份、URL、令牌、调优及前端关闭态行为按上文收紧；运行时升级发现改用公共 Release 页面重定向，不调用 GitHub REST/GraphQL API。
- 本轮只做 WSL/Linux 隔离测试和打包验证，保留上游核心版本钉选，不自动推送或操作真实 VPS；具体通过结果及未覆盖项见 `docs/AUDIT-UPGRADE.md`。

## v1.2.0 历史整改清单（安全 / 可靠性）

本节对应 `XM` 审计文档（基线 v1.1.3）的整改项，均为服务端代码级修复，不改变已有节点配置与链接格式。

安全：

- **XR-01 订阅目录隔离**：对外发布的只有 `sub/public/`（`index.html` 与 `<token>.txt`）；`token`、`links.txt`、`url`、上报临时文件留在私有目录。升级后旧目录里的 `<token>.txt` 会被清理，HTTP 服务只挂 `public`。
- **XR-03 订阅令牌分权**：`sub_report_token`（写，仅上报用）与 `sub_read_token`（读，拼进订阅 URL）可分开配置；只配旧 `sub_token` 时两者共用并给出提示。订阅 URL 使用读令牌，上报使用写令牌。
- **XR-04 / XR-09 Argo 入站不监听公网**：`vless-*-argo` 入站只绑 `127.0.0.1`，外部只能经 cloudflared 进入；UUID 认证保持不变。**升级后需 `xm rep` 或重新生成配置才会生效。**
- **XR-05 MTProto 参数校验**：`mtp_secret` 必须 32 位十六进制、`mtp_domain` 走 RFC1123 校验；启动不再经 `sh -c`，改为数组直启并写真实 PID；域名不再用 `%b` 解释，避免被当转义序列。
- **XR-16 交付摘要门禁**：构建时生成 `install.sh.sha256`，`scripts/check-version.sh` 校验其与 `install.sh` 一致，防止"仓库安装器与发布包不匹配"。

可靠性：

- **XR-06 锁归属与就绪传播**：锁记录 `BASHPID`，子 shell 的 `ERR` 不再释放父进程的锁、也不会误触发回滚；回滚使用精确快照目录而非"最新备份"；数据面就绪失败会向上传播（不再 `|| true` 吞掉）。
- **XR-07 单实例 sidecar**：同一协议只允许一个 TUIC / Hysteria2 节点，第二个在写节点前即被拒绝，避免两个 sidecar 抢同一端口。
- **XR-08 CLI 参数**：`hy_up` / `hy_down` 校验为 0-9 位非负整数，`cdn_port` 越界回退 443，端口类参数统一 1-65535。
- **XR-10 sidecar 配置生成**：TUIC / Hysteria2 配置改为临时目录生成再原子替换；生成前校验端口、密码、证书与私钥是否配对（证书/私钥错配会"进程起得来但握手必失败"）。
- **XR-12 watchdog**：加载 `metadata/upstream.env`；重启命令改为固定分支（`systemd` / `openrc` / `standalone`），去掉 `eval`；`cache.db` 只在 Xray 未运行时清理。
- **XR-13 对账保护**：`config.json` 损坏或缺表时不再当作"节点不存在"而删除记录，改为告警跳过。
- **XR-14 版本切换与卸载**：历史整改目标为整包回滚，审计发现实现不完整，已在 v1.3.0 补齐持久发布事务；`latest_tag` 加 `vX.Y.Z` 校验；卸载先释放锁再删目录，只清本实例资源（不再 `pkill darkhttpd`）。
- **XR-15 调试产物**：配置校验失败的文件写到 `logs/`（0600），不再落 `/tmp`。
- **XR-17 / XR-18**：`sub_mode` 未显式传入时不覆写既有 worker 配置；Argo 优选地址为空时回退隧道域名；测试不再依赖固定 `/mnt/d` 路径。

未覆盖（已知）：

- 订阅矩阵的角色权限拆分（读 / 按机写 / 管理）属于 sub-worker 仓库，本次未改。
- 多 TUIC/HY2 节点仍是"一协议一节点"策略；需要多实例要等后续版本。

### v1.2.0 机队实测补充修复

上机队后暴露的四个真实缺陷（均已修复并有 smoke 断言）：

1. **数据面目录父级权限**：`/var/lib/xray-manager` 由 `mkdir` 继承 umask 生成 `0700 root:root`，
   降权进程连目录都穿不过去，sidecar 报 `open .../hysteria.yaml: permission denied`。
   当时修复了父目录穿越权限；v1.3.0 进一步将父目录和数据目录统一为 `0750 root:<数据面组>`，配置/私钥为 `0640 root:<数据面组>`，数据面用户仅可读取。
2. **BusyBox setpriv 无 `--reuid`**：Alpine/BusyBox 的 `setpriv` 只有 `--nnp/--inh-caps`，
   直接传 `--reuid` 会 `unrecognized option`。现在先探测 util-linux 能力，否则回退
   `su -s /bin/sh -c 'exec ...' <用户>`，低端口场景才退回 root 并告警。
3. **zip 解压依赖**：上游 Xray 只发 `.zip`，而 Debian 11 等 EOL 系统 `apt-get` 已 404，
   装不上 `unzip`。现在按 `unzip → python3 -m zipfile → bsdtar` 依次回退，且 `unzip`
   不再列入硬性依赖。
4. **依赖安装失败即中止**：`pkg_install` 失败不再直接 fatal，改由运行期自检精确报告缺什么。


## 说明

- 本项目是独立项目，不修改 sbm/mm；生产使用前请先在测试机验证客户端实际连通。
- `xm rep` 会清空全部节点；执行前自动备份到 `backups/`。
- Argo 临时域名会变化，以 `xm list` 最新输出为准。
- 默认不自动推送 GitHub。

## cloudflared 版本策略（默认跟随最新版）

`cloudflared` 是 Argo 节点的隧道客户端。默认**跟随官方最新版**，同时始终校验摘要：

- `CLOUDFLARED_CHANNEL=latest`（默认）：安装前用 `git ls-remote` 解析官方最新 tag
  - 与内置固定版相同 → 使用 `metadata/upstream.env` 里的固定摘要
  - 是已知新版本 → 使用本地 pin 缓存 `/usr/local/etc/xray-manager/cloudflared-pin.env` 中记录的摘要
  - 首次见到的新版本 → 下载后计算 SHA256、写入缓存并告警，之后该版本再安装就强制校验
  - 无法解析最新版（无 git / 网络不通）→ 回退内置固定版本，安装不中断
- `CLOUDFLARED_CHANNEL=pin`：严格固定 `CLOUDFLARED_VERSION`，完全不联网查询

官方 Release 不提供校验文件，摘要只能由首次下载时计算并记住；`latest` 模式的首次安装因此存在 TOFU 窗口，要求零窗口时用 `pin`。

### 月度检查要求

每月至少检查一次（或每次发版前）：

```bash
bash scripts/update-cloudflared-pin.sh --check
bash scripts/update-cloudflared-pin.sh
bash tests/smoke.sh
```

