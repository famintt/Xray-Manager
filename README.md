# Xray Manager (xm)

面向 Linux 服务器的 Xray-core 管理工具，用于安装/更新核心、配置 VLESS Reality、XHTTP、gRPC、WS-TLS、Argo、TUIC 和 Hysteria2 节点，并管理服务、分享链接和订阅。另提供独立的 MTProxy 管理脚本。

## 用法

### 安装

```bash
bash <(curl -fsSL https://github.com/famintt/Xray-Manager/releases/latest/download/install.sh)
xm
```

无 curl 时可使用 wget：

```bash
bash <(wget -qO- https://github.com/famintt/Xray-Manager/releases/latest/download/install.sh)
```

### 添加节点

安装时使用端口变量创建节点；后续 ins 追加，rep 清空并重建：

```bash
vlrt=2083 xrpt=8443 grpt=8444 hypt=11443 name='HK' bash <(curl -fsSL https://github.com/famintt/Xray-Manager/releases/latest/download/install.sh)
xm ins
xm rep
```

常用端口变量：vlrt（VLESS Vision Reality）、xrpt（XHTTP Reality）、grpt（gRPC Reality）、wspt（WS-TLS）、xwpt（XHTTP-TLS）、gwpt（gRPC-TLS）、tupt（TUIC）、hypt（Hysteria2）。Argo 可设置 argo=vlpt（或 1/true/yes）启用，也可直接写 argo=2-65535 的端口号同时指定本地端口；argo_transport 可选 ws、xhttp 或 grpc；argo_pt 可显式指定本地端口。name 设置节点名前缀。

未显式指定 argo_pt 时，Argo 本地端口默认 8001；若 8001 已被其它服务占用，会自动改用 8002–8050 中首个空闲端口并给出提示（显式 argo_pt 被占用时仍按端口冲突报错，便于发现配置问题）。

就绪检查与临时隧道重试可用环境变量调节：XM_READINESS_RETRIES（默认 10）控制数据面监听/TCP 端口探测的总尝试次数；XM_ARGO_QUICK_MAX_ATTEMPTS（默认 5）与 XM_ARGO_QUICK_RETRY_DELAY（默认 2 秒，指数退避、单次上限 30 秒）控制 Cloudflare 临时隧道分配的重试预算，整体仍受 60 秒期限约束。

也可从命令行添加节点：

```bash
xm add --protocol reality --port 2083 --sni www.waikato.ac.nz
xm add --protocol xhttp-reality --port 8443
xm add --protocol tuic --port 11444 --sni www.nus.edu.sg
xm add --protocol hy2 --port 11443
```

### 常用命令

```bash
xm             # 交互菜单
xm list        # 查看节点和分享链接
xm status      # 查看服务状态
xm restart     # 重启服务
xm sub url     # 查看订阅链接
xm un          # 卸载
```

MTProxy 使用独立的 mtp 命令管理。
