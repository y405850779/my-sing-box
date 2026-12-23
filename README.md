# MySB — 自建安全版 Sing-box 一键部署脚本

对标 `sing-box-yg` 核心体验、从零手写的干净自建版脚本：100% 明文可读、零混淆、零回传遥测、零第三方订阅转换，二进制仅从官方 GitHub Release 拉取并自动核验 SHA-256。

## 两个版本怎么选

| 脚本 | 适用场景 | 包含协议 | 特点 |
| --- | --- | --- | --- |
| **`mysb.sh`（五协议全能版）** | 普通线路 / 国际线路 / 丢包线路 / 需 Argo 兜底 | VLESS-Reality-Vision + VMess-WS(Argo) + Hysteria2 + TUIC v5 + AnyTLS | 全协议覆盖，支持 UDP 抗丢包与 Cloudflare Argo 优选 IP |
| **`mysb-lite.sh`（二合一优化线路版）** | **CN2 GIA / 9929 / CMIN2 等精品优化线路** | **VLESS-Reality-Vision + AnyTLS** | 纯 TCP 极简低开销，VLESS 优先抢占 443，内置 BBR + fq + TFO + 缓冲区调优，AnyTLS 连接池保活，Clash 自带故障转移组 |

> 两个版本安装完成后，快捷命令统一为 **`yx`**（离线运行本地副本，随时输入 `yx` 打开管理菜单，不静默联网）。

---

## 快速安装

### 版本 A：二合一优化线路版（仅 VLESS-Reality + AnyTLS）

```bash
curl -fsSL https://raw.githubusercontent.com/y405850779/my-sing-box/main/mysb-lite.sh -o /root/mysb-lite.sh && bash /root/mysb-lite.sh
```

### 版本 B：五协议全能版

```bash
curl -fsSL https://raw.githubusercontent.com/y405850779/my-sing-box/main/mysb.sh -o /root/mysb.sh && bash /root/mysb.sh
```

安装完成后，以后在 VPS 上随时输入：

```bash
yx
```

即可唤出管理菜单。

---

## HTTPS 万能通用订阅（一条链接通吃 Clash / Loon / Sing-box / Shadowrocket / v2rayN）

两个脚本均已内置 **单链接自适应通用订阅服务**（默认关闭，在菜单开启）：

1. **一条链接自动识别客户端**：
   - `https://你的域名:订阅端口/sub/你的随机Token`
   - 服务端自动读取请求头 `User-Agent` 分发对应原生格式（也可用 `?target=clash|loon|singbox|base64` 手动指定）：
     - **Clash Party / Clash Verge / Mihomo / Stash / OpenClash** → 自动返回 `clash.yaml`
     - **Loon（iOS/macOS）** → 自动返回原生 `loon.conf`（VLESS-Reality、AnyTLS、Hysteria2、VMess 全部原生语法）
     - **Sing-box（SFA / SFI / SFW）** → 自动返回 `client-singbox.json`（适配 1.12–1.14+）
     - **Shadowrocket / v2rayN / Nekobox 等** → 自动返回 Base64 通用订阅 `sub.txt`
2. **如何启用受信任的真 HTTPS 订阅（iOS / Loon 必备）**：
   - 准备一个你自己的域名（或二级域名，例如 `sub.yourdomain.com`），把 DNS 的 A/AAAA 记录解析到 VPS IP；
   - 在安装第 3 步选 `2=ACME真实域名证书`，或安装后输入 `yx` → 选 **证书管理** 申请免费 Let's Encrypt ACME 证书；
   - 再去菜单开启 **本地通用订阅服务**，脚本会自动用 Python 标准库 `ssl` 套上你的 ACME 真证书对外提供受信任 HTTPS（无需额外安装 Nginx 或 Caddy），续签证书时自动重启生效。
3. **如果你不想在 VPS 上开放订阅端口**：
   - 所有格式文件都会离线保存在 `/etc/my-sb/`（五协议版）或 `/etc/my-sb-lite/`（二合一版），直接用 `scp` 拉回本地导入即可：
     - `nodes.txt` / `sub.txt` / `clash.yaml` / `loon.conf` / `client-singbox.json`

---

## 为什么这套脚本更安全（可自行逐行审计）

1. **单文件纯明文**：没有 base64 混淆命令、没有 `eval` 执行远程代码、没有统计回传接口。
2. **官方唯一二进制源 + SHA-256 校验**：
   - `sing-box` 仅从 `https://github.com/SagerNet/sing-box/releases` 官方拉取并校验 SHA-256；
   - `cloudflared`（仅五协议版开启 Argo 时下载）仅从 `https://github.com/cloudflare/cloudflared/releases` 拉取并校验 SHA-256；
   - 证书仅用本机 `openssl` 自签或官方 `https://get.acme.sh`。
3. **零第三方订阅转换**：所有客户端配置（含 Clash / Loon / Sing-box）全部在 VPS 本机离线生成，节点与密码永不经过外部转换站。
4. **最小暴露面**：配置与私钥自动 `chmod 600`；每次改配置先 `sing-box check` 通过再重启；本地订阅默认关闭，开启时强制 24 位随机长 Token 恒定时间比对，其余路径一律 404。
