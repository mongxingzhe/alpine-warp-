# Alpine WARP 一键部署脚本

适用于 **Alpine Linux 3.x / x86_64 / musl** 的 NAT VPS。脚本安装 sing-box，并配置：

- Hysteria2（HY2）入站：内部 UDP `20000`，自签名证书
- VLESS Reality 入站：内部 TCP `20001`
- Cloudflare WARP：通过 WireGuard endpoint 为指定 Google / YouTube / AI 域名分流
- OpenRC 开机启动
- 安装、备份、恢复、诊断四个命令

> **注意：** 本项目当前版本已通过 shell 语法检查，但尚未在不同 NAT 商家环境中完成端到端验证。请先在测试 VPS 部署，确认 NAT 面板端口映射和客户端连接正常后再用于生产环境。脚本不会替你创建商家的 NAT 端口映射。

## 适用环境

- Alpine Linux 3.x
- x86_64
- root 权限
- VPS 能访问 GitHub、Cloudflare WARP 注册接口和公网 IPv4 查询服务
- NAT 商家允许自定义 UDP、TCP 端口映射

## 手机 SSH 部署

先在 VPS 上执行：

```sh
apk add --no-cache curl
curl -fL https://raw.githubusercontent.com/mongxingzhe/alpine-warp/main/alpine-warp.sh -o /root/alpine-warp.sh
chmod 700 /root/alpine-warp.sh
sh /root/alpine-warp.sh install
```

安装时按提示填写：

1. 商家面板映射到内部 UDP `20000` 的公网 UDP 端口
2. 商家面板映射到内部 TCP `20001` 的公网 TCP 端口
3. Reality 握手 SNI（默认 `www.microsoft.com`）

安装完成后，进入 NAT 商家面板，建立对应的端口映射：

| 协议 | 公网端口 | VPS 内部端口 |
|---|---:|---:|
| UDP | 安装时填写 | 20000 |
| TCP | 安装时填写 | 20001 |

脚本会显示 HY2 和 VLESS Reality 分享链接。节点私密信息保存在 VPS：`/etc/sing-box/node-info.txt`，文件权限为 `600`。

## 管理命令

```sh
sh /root/alpine-warp.sh install
sh /root/alpine-warp.sh backup
sh /root/alpine-warp.sh restore
sh /root/alpine-warp.sh diagnose
```

恢复指定备份：

```sh
sh /root/alpine-warp.sh restore /root/alpine-warp-backups/备份文件名.tar.gz
```

## WARP 分流说明

脚本先执行 sing-box `sniff` 动作，再按域名后缀将配置列表中的 Google、YouTube、ChatGPT、OpenAI、Claude、Perplexity 等域名路由到 WARP；未命中规则的流量默认直连。

域名分流依赖连接可被嗅探出域名。ECH、加密 DNS、直接使用 IP 访问或其他无法识别域名的连接，可能不会命中域名规则。请在客户端实际测试目标服务的出口 IP 和可用性。

## 安全提醒

- **不要**把 `/etc/sing-box/node-info.txt`、`wgcf-account.toml`、`wgcf-profile.conf`、`config.json`、备份压缩包或任何分享链接上传到公开 GitHub 仓库。
- 这些文件可能包含 UUID、密码、Reality 私钥、WARP 私钥和账户信息。
- HY2 使用自签名证书，客户端需要允许不安全证书（分享链接包含 `insecure=1`）。
- WARP 由第三方 `wgcf` 工具注册和生成 WireGuard 配置；Cloudflare 服务端策略或接口变化可能影响注册和连接。
- NAT 映射必须由 VPS 商家面板设置；本机显示端口正在监听，不代表公网映射一定可用。

## 依赖项目

- [SagerNet/sing-box](https://github.com/SagerNet/sing-box)
- [ViRb3/wgcf](https://github.com/ViRb3/wgcf)

## License

MIT，见 [LICENSE](LICENSE)。
