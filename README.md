# MySB — 自建安全版 Sing-box 五协议一键部署脚本

对标 `sing-box-yg` 核心体验、从零手写的干净自建版脚本：全部明文可读、零混淆、零回传遥测、零第三方订阅转换，二进制仅从官方 GitHub Release 拉取并自动核验 SHA-256。

## 为什么这套脚本更安全（如何自己审计）

1. **单文件纯明文**：`mysb.sh` 约 750 行，没有任何 base64 加密命令、没有 `eval` 执行远程代码、没有第三方短链或统计接口。
2. **唯一官方二进制源 + SHA-256 校验**：
   - `sing-box` 仅从 `https://github.com/SagerNet/sing-box/releases` 官方拉取，并用 GitHub API 返回的 `digest (sha256)` 自动校验完整性。
   - `cloudflared`（仅启用 Argo 时下载）仅从 `https://github.com/cloudflare/cloudflared/releases` 官方拉取并校验 SHA-256。
   - 证书签发仅用本机 `openssl` 自签或官方 `https://get.acme.sh`。
3. **离线快捷命令不静默联网**：安装后的 `mysb` 命令直接执行本地 `/usr/local/bin/mysb`，不会每次打开菜单都从网上拉取不明更新。
4. **本地生成全部配置与订阅**：分享链接、Base64 订阅、Clash/Mihomo YAML、Sing-box JSON 全部在本机生成，节点信息永不经过任何在线转换站。
5. **默认最小暴露面**：
   - 配置文件与私钥自动设 `chmod 600`。
   - 每次修改配置先跑 `sing-box check`，通过才重启。
   - 本地 HTTP 订阅服务默认**关闭**，按需开启时强制 24 位随机长 Token 恒定时间比对，导入客户端后建议随手关闭。

## 支持功能一览

- **五协议一键共存**（可单独开关）：
  - `VLESS + Reality + Vision`（TCP，免证书，抗主动探测）
  - `VMess + WebSocket`（TCP，支持直连 TLS 或 Cloudflare Argo 隧道 + 优选 IP）
  - `Hysteria2`（UDP，抗丢包高速）
  - `TUIC v5`（UDP，BBR 拥塞控制）
  - `AnyTLS`（TCP，sing-box 1.12+ 原生协议）
- **兼容系统**：Ubuntu / Debian / CentOS / Rocky / Alma / Fedora（`systemd`）与 Alpine Linux（`OpenRC` + 自动匹配 `musl` 包），支持 `amd64 / arm64 / armv7 / 386`，支持纯 IPv4 / 纯 IPv6 / 双栈。
- **双证书切换**：默认免域名本地自签 ECDSA P-256 证书（回车三次即完成部署）；可随时在菜单 4 一键切换为 Let's Encrypt ACME 真实域名证书并自动续签。
- **Argo 隧道**：支持临时隧道（免域名）与固定隧道（Zero Trust Token），支持填多个优选 IP 批量输出节点。
- **原生分流**：按 sing-box 1.12–1.14+ 新规范生成配置（无弃用警告），内置原生 WireGuard Endpoint 对接 Cloudflare WARP（仅指定域名或全局），支持出站 IPv4/IPv6 优先切换与 BBR 开启。

## 使用方法

### 方式一：直接上传到 VPS 运行（最安全，不经过任何外部托管）

在本地电脑终端执行（替换成你的 VPS IP）：

```bash
scp mysb.sh root@你的VPS_IP:/root/mysb.sh
ssh root@你的VPS_IP "bash /root/mysb.sh"
```

安装完成后，以后在 VPS 上直接输入：

```bash
mysb
```

即可随时唤出管理菜单。

### 方式二：从你自己的私有 GitHub 仓库拉取

本仓库地址：`https://github.com/y405850779/my-sing-box`（私有仓库）。

在 VPS 上带上你的 GitHub Personal Access Token（具备 `repo` 或该仓库只读 `Contents: Read` 权限）下载并执行：

```bash
curl -fsSL -H "Authorization: Bearer 你的GitHub_Token" \
  https://raw.githubusercontent.com/y405850779/my-sing-box/main/mysb.sh \
  -o /root/mysb.sh && bash /root/mysb.sh
```

> 提示：如果后续把仓库改成 Public（公开），去掉 `-H "Authorization: ..."` 即可直接免密拉取。建议始终先 `-o` 下载落地再执行，不裸跑 `curl | bash`。

## 客户端导入方式

所有产物均保存在 VPS 的 `/etc/my-sb/` 目录：

| 文件 | 适用客户端 |
| --- | --- |
| `/etc/my-sb/nodes.txt` | v2rayN、Shadowrocket、Nekobox、v2rayNG（逐行复制或终端扫码） |
| `/etc/my-sb/sub.txt` | Base64 通用订阅 |
| `/etc/my-sb/clash.yaml` | Clash Party (Mihomo Party)、Clash Verge Rev、OpenClash（直接导入或通过菜单 7 临时开本地订阅拉取） |
| `/etc/my-sb/client-singbox.json` | Sing-box 官方客户端 SFA / SFI / SFW（1.12 ~ 1.14+） |

例如用 `scp` 直接把 Clash 配置拉回本地电脑导入 Clash Party（甚至不需要开任何 HTTP 订阅端口）：

```bash
scp root@你的VPS_IP:/etc/my-sb/clash.yaml ./my-vps-clash.yaml
```

## 常用提示

- 云厂商（阿里云/腾讯云/AWS/甲骨文/GCP 等）控制台若有安全组，记得放行安装完成后显示的 TCP 和 UDP 端口（尤其是 Hysteria2 和 TUIC 的 **UDP** 端口）。
- 脚本内置 `--self-test` 参数，可在任意带 `bash` 与 `python3` 的机器上无侵入验证五协议配置生成是否正常：
  ```bash
  bash mysb.sh --self-test
  ```
