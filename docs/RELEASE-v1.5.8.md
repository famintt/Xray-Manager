# Xray Manager v1.5.8

本次更新基于 `v1.5.7` 的提交 `4b65f06`。把 Reality TLS SNI 的默认值、候选列表与界面提示改为冷门大学/地区机构域名（参考 onebox 的 SNI 候选），替换原来的公共 CDN/开发者站（如 pypi.org、deb.debian.org、crates.io 等）。只读公开探测与版本发现逻辑不变，全程不调用 GitHub REST/GraphQL API。

## 使用变化

- `sni_candidates()` 候选由 9 个改为 onebox 教育网（edu）类 12 个：`www.sinet.ad.jp、www.osaka-u.ac.jp、www.kyushu-u.ac.jp、www.nus.edu.sg、www.hku.hk、www.hkust.edu.hk、www.polyu.edu.hk、www.cmu.edu、www.waikato.ac.nz、www.ncku.edu.tw、www.ncu.edu.tw、www.ethz.ch`。
- 默认 SNI（`DEFAULT_REALITY_SERVER`、`DEFAULT_TLS_SERVER`，见 `xm.sh` 与 `lib/env.sh`）由 `pypi.org` 改为 `www.waikato.ac.nz`；`--sni auto` 自动检测失败时回退到 `$DEFAULT_TLS_SERVER`，提示文案改为「自动检测失败，建议使用 ${DEFAULT_TLS_SERVER}」。
- `interface/index.html`：SNI 候选列表（`SNI_LIST`）同步为上述 12 个域名；提示改为「Reality 留空自动检测；其他协议 www.waikato.ac.nz」；占位提示改为「留空默认 www.waikato.ac.nz；输入 auto 自动检测」。
- README 示例同步：`--sni www.waikato.ac.nz`、`--sni www.nus.edu.sg`。
- 版本号：`v1.5.8`。

## 升级与校验

发布附件包括 `install.sh`、`install.sh.sha256`、`xray-manager-v1.5.8.tar.gz` 和 `checksums.txt`。下载到同一目录后，分别运行 `sha256sum -c install.sh.sha256` 与 `sha256sum -c checksums.txt`。

升级请按 README 说明执行。升级前备份节点、证书与配置；升级后运行 `xm doctor` 与 `xm list` 确认服务与节点正常。如需回退，使用 v1.5.7 的安装脚本与发布包，必要时恢复升级前的备份。

| 文件 | SHA-256 |
| --- | --- |
| `xray-manager-v1.5.8.tar.gz` | `2b39dd2fe08ffb48bbc51e7c9a86ad7f5da0860ce4d8eb9f20a20cef89f240bc` |
| `install.sh` | `d88cfd0f5b829343d310677ff1da0cc777384c6575a4f0ca3c7b9ecbc20a9399` |
| `install.sh.sha256` | `e605b7841752b7180a4d5f6852e250dcd9eb72a28e4b3460aedc044e67dec7ad` |
| `checksums.txt` | `624ad8aa96559c2f053ab3cf37f452faee6707bc4b6aa97fe90280ec0e90197e` |

## 本地验证

- WSL Debian 13：全部脚本 `bash -n` 通过；`shellcheck -x -S error` 通过（退出码 0）；`bash scripts/check-version.sh --tag v1.5.8` 通过。
- `tests/smoke.sh` 149 项通过 / 0 项失败（新增 3 条：`sni_candidates` 含大学域名且不含 pypi.org、默认 SNI 常量、interface 列表同步）。
- `tests/transport-regression.sh`、`tests/io-atomic-regression.sh`、`tests/release-transaction.sh`（pass=11 fail=0）、`tests/upgrade-regression.sh`（9 组）均通过。
