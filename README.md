# Xray Manager

## 项目介绍

面向 Linux 服务器的命令行节点管理工具，可安装和配置 Xray、管理节点与分享链接、发布订阅，并提供服务管理、备份恢复和独立 MTProxy 管理。支持 VLESS + Vision/XHTTP/gRPC + Reality、VLESS + WebSocket/XHTTP/gRPC + TLS/CDN、TUIC v5、Hysteria2、Otter，以及 Cloudflare Argo。

[在线命令生成器](https://xm.1733.dpdns.org/) · [下载与更新](https://github.com/famintt/Xray-Manager/releases)

## 用法介绍

### 安装

以 root 用户运行；准备好 `curl` 或 `wget`。

```bash
bash <(curl -fsSL https://github.com/famintt/Xray-Manager/releases/latest/download/install.sh)
xm
```

使用 wget：

```bash
bash <(wget -qO- https://github.com/famintt/Xray-Manager/releases/latest/download/install.sh)
```

安装后运行 `xm` 打开交互菜单。安装器会在 Alpine 等精简系统中尝试准备 Bash。

### 协议与端口

为端口变量赋值即可启用协议；未填写的协议不会创建。端口范围为 `1–65535`，同机端口不能冲突。TUIC、Hysteria2 和 Otter QUIC 需要开放 UDP。

| 变量 | 协议或用途 |
|---|---|
| `vlrt` | VLESS + Vision + Reality |
| `xrpt` | VLESS + XHTTP + Reality |
| `grpt` | VLESS + gRPC + Reality |
| `wspt` | VLESS + WebSocket + TLS/CDN |
| `xwpt` | VLESS + XHTTP + TLS/CDN |
| `gwpt` | VLESS + gRPC + TLS/CDN |
| `tupt` | TUIC v5 |
| `hypt` | Hysteria2 |
| `otpt` | Otter |
| `argo=vlpt`、`argo_pt` | 启用 Argo 并设置本地端口 |
| `mtpt` | 独立 MTProxy 监听端口 |

### 一键部署与常用参数

以下示例安装管理器并添加 Reality、Hysteria2 节点：

```bash
vlrt=2083 hypt=11443 name='HK' bash <(curl -fsSL https://github.com/famintt/Xray-Manager/releases/latest/download/install.sh) ins
```

管理器已安装时，直接追加节点：

```bash
tupt=10443 name='HK' xm ins
```

`ins` 保留已有节点并追加。`rep` 会按本次参数替换现有节点；已有节点时需要交互确认，或显式设置 `XM_CONFIRM_REPLACE=1`：

```bash
XM_CONFIRM_REPLACE=1 vlrt=2083 hypt=11443 name='HK' xm rep
```

| 参数 | 用途 |
|---|---|
| `name` | 节点名称前缀 |
| `uuid`、`passwd` | 指定 UUID 或密码；留空时自动生成 |
| `vl_sni`、`tu_sni`、`hy_sni` | 设置对应协议的 SNI |
| `server_ip`、`direct_host` | 设置分享链接使用的公网 IP 或域名 |
| `reality_private`、`reality_public` | 固定 Reality 密钥对，需同时提供 |
| `net_tune=1` | 显式启用网络调优；默认关闭 |
| `tuic_zero_rtt=1` | 允许 TUIC 恢复连接使用 0-RTT；默认关闭，需接受早期数据可能重放 |

NAT 主机需在服务商面板映射使用的 TCP/UDP 端口。

### 日常管理

```bash
xm                  # 打开交互菜单
xm list             # 查看节点与分享链接
xm add --protocol reality --port 24483  # 添加 Reality 节点
xm status           # 查看运行状态
xm doctor           # 执行只读诊断
xm logs             # 查看核心日志
xm core             # 安装或更新核心组件并重建配置
xm restart          # 重启服务
xm restore          # 从本地快照恢复
xm delall           # 删除全部节点
xm un               # 卸载 Xray Manager
```

订阅命令：`xm sub url` 查看或生成订阅地址，`xm sub status` 查看状态，`xm sub` 输出 Base64 订阅，`xm sub stop` 停止本地订阅服务。恢复前先检查当前状态和可用快照。

### Worker 固定订阅

先按 [sub-worker](https://github.com/famintt/sub-worker) 的说明部署订阅服务，再将 HTTPS Worker 根地址与凭据传给管理器：

```bash
vlrt=2083 name='HK' sub=1 sub_mode=worker sub_domain='https://sbsub.example.com' sub_read_token='<只读凭据>' sub_report_token='<上报凭据>' xm ins
```

读取凭据和上报凭据应分别设置。`sub_machine` 可用于指定稳定的机器标识。临时本地订阅可设 `sub=1 sub_mode=temp`；该模式使用临时隧道域名。

### Sub-Store 直报

```bash
vlrt=2083 name='HK' sub=1 sub_mode=substore sub_domain='https://substore.example.com' sub_api=cloudflare sub_machine='hk1' sub_token='<Sub-Store 管理凭据>' xm ins
```

`sub_api` 支持 `cloudflare` 和 `official`；命令行未指定时使用 `official`，在线生成器默认选择 `cloudflare`。`sub_target` 可设为 `SingBox`、`ClashMeta` 或 `auto`。

### Argo

默认使用 XHTTP；也可通过 `argo_transport` 选择 `ws` 或 `grpc`。

```bash
argo=vlpt argo_pt=18080 argo_transport=xhttp name='HK' xm ins
```

默认创建临时隧道。固定隧道需同时提供 `argo_mode=token`、`endpoint_domain` 和 `argo_token`。部署后运行 `xm list` 查看分享链接。

### Otter

```bash
otpt=24444 ot_sni=www.apple.com ot_quic=1 ot_name='HK 出口' ot_quic_window=high xm ins
xm list
```

`ot_quic=1` 开启 TCP 与 UDP/QUIC；设为 `0` 时仅使用 TCP。`ot_name` 设置客户端显示名称，留空时使用节点名称或 SNI。`ot_quic_window` 可设 `default` 或 `high`；留空时按可用内存选择。需要指定对外地址时设置 `ot_advertise`。将生成的 `otter://` 邀请链接导入兼容客户端。

### MTProxy

安装并启动 MTProxy：

```bash
mtpt=20086 bash <(curl -fsSL https://github.com/famintt/Xray-Manager/releases/latest/download/install.sh)
mtp info
mtp restart
mtp un
```

可选参数：`mtp_domain` 指定伪装域名，`mtp_secret` 指定 32 位十六进制密钥，`mtp_ip_mode` 选择 `v4`、`v6` 或 `dual` 监听模式。`mtp info` 会显示 Telegram 连接链接。
