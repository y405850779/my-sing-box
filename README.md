# Yx v2.1.0 — 自建安全版 Sing-box 一键部署脚本

对标 `sing-box-yg` 核心体验并内置高阶实测调优、从零手写的干净自建版脚本：100% 明文可读、零混淆、零回传遥测、零第三方订阅转换，二进制仅从官方 GitHub Release 拉取并自动核验 SHA-256（支持 API 限流兜底与指定版本）。

## 两个版本怎么选

| 脚本 | 适用场景 | 包含协议 | 特点 |
| --- | --- | --- | --- |
| **`yx.sh`（全能进阶版 v2.1.0）** | 普通线路 / 国际线路 / 丢包线路 / 需 Argo 兜底 | VLESS-Reality-Vision + VMess-WS(Argo 443/80 + CDN) + Hysteria2(Brutal) + **Hysteria2-obfs(Salamander)** + TUIC v5 + AnyTLS | 一键自动开启 BBR+fq+64MB 缓冲、MTU 1500 修正、UDP 多端口跳跃、自动识别地区工整命名（如 `HK01-Yx` / `HK02-Yx`）、主菜单一键刷新配置与订阅、支持单独修改订阅端口、双栈 `-v6` 副本、Argo 临时隧道重启自愈；可选中转副本（`-kr`）、干净出口绑定与 WARP 自动注册 |
| **`yx-lite.sh`（二合一优化线路版 v2.1.0）** | **CN2 GIA / 9929 / CMIN2 等精品优化线路** | **VLESS-Reality-Vision + AnyTLS** | 纯 TCP 极简低开销，VLESS 优先抢占 443，内置 BBR + fq + TFO + 缓冲区与 MTU 调优，自动识别地区工整命名（如 `HK01-Yx` / `HK02-Yx`），主菜单一键刷新配置与订阅，支持单独修改订阅端口，AnyTLS 连接池保活，Clash 自带故障转移组 |

> 两个版本安装完成后，快捷命令统一为 **`yx`**（离线运行本地副本，随时输入 `yx` 打开管理菜单，不静默联网；也支持 `yx --refresh` 一键刷新配置与订阅）。

---

## 快速安装

### 版本 A：二合一优化线路版（仅 VLESS-Reality + AnyTLS）

```bash
curl -fsSL https://raw.githubusercontent.com/y405850779/my-sing-box/main/yx-lite.sh -o /root/yx-lite.sh && bash /root/yx-lite.sh
```

### 版本 B：全能进阶版（五协议 + Hy2 混淆 + 端口跳跃 + Argo）

```bash
curl -fsSL https://raw.githubusercontent.com/y405850779/my-sing-box/main/yx.sh -o /root/yx.sh && bash /root/yx.sh
```

安装完成后，以后在 VPS 上随时输入 `yx` 即可唤出管理菜单。

---

## v2.1.0 开箱即用能力（条件具备自动生效，受限容器/NAT 自动优雅降级）

1. **自动地区识别与工整命名**：多源实时出口 GeoIP（Cloudflare trace / ipinfo / api.country.is / ipwho.is）自动识别地区代码（避免广播 IP 误判），按 `HK01-Yx`、`HK02-Yx` 顺序工整命名（双栈 `-v6` / 中转 `-kr` / Argo 副本自动区分），菜单 3 支持 `auto` 重测或自定义修改。
2. **一键刷新配置与订阅**：主菜单与订阅子菜单均提供一键刷新（命令行 `yx --refresh`），修改端口、凭据、地区命名或 `settings.env` 后，自动重新生成全平台节点与订阅文件、同步防火墙并重载服务；菜单 3 与菜单 6 均支持直接查看并单独修改订阅端口（保留原 Token）。
3. **内核与网络调优**：自动写入 BBR + fq + 64MB UDP/TCP 缓冲（避免 QUIC 丢包）+ TFO + `tcp_mtu_probing`；检测到甲骨文等默认 MTU > 1500（如 9000）时自动降至 1500 并持久化。受限容器逐项跳过不报错。
4. **UDP 多端口跳跃 + Hy2 混淆 + Brutal 带宽**：检测到支持 `iptables -t nat` 时自动开启 Hy2 / Hy2-obfs / TUIC UDP 端口跳跃并注册开机持久化服务；默认启用 Hy2 Brutal `30/200 Mbps` 与 Salamander 混淆副本；NAT 机可在菜单一键关闭。
5. **精准防火墙链**：专用放行链兼容甲骨文默认 `iptables` REJECT、UFW 与 firewalld，绝不清空主机原有安全防火墙或 Docker 规则。
6. **双栈 / 中转 / 干净出口**：检测到公网 IPv4+IPv6 双栈时自动输出 `-v6` 副本；菜单支持一键添加中转入口副本（如 `-kr`）与干净出口副网卡绑定（`inet4_bind_address` + 屏蔽入站扫描）。
7. **Argo 增强与自愈**：Argo 临时隧道内置启动包装器，重启后自动抓取新域名并刷新全部订阅文件；同时输出 443 TLS 与 80 明文双节点，支持 Cloudflare 优选 IP。
8. **证书与订阅全面加固**：
   - 证书支持 **HTTP-01**（自动检测 80 端口占用）、**Cloudflare DNS-01** 和 **DuckDNS DNS-01**（无需 80 端口，支持 NAT 机和 Caddy 共存）；
   - 本地通用订阅支持**真双栈（IPv6+IPv4）+ 子线程非阻塞 TLS 握手（15s 超时，防止扫描器挂死服务）+ GET/HEAD + Token 隔离在 `600` 权限环境文件**；
   - `client-singbox.json` 内置 **TUN + Mixed + 官方 `rule_set` 国内直连**，可直接导入 SFA / SFI / SFW 手机和桌面客户端；
   - 支持纯 Python 自动注册免费 Cloudflare WARP、指定/回退 `sing-box` 版本与脚本自更新。

---

## 本地无侵入自检

无需 root 权限即可校验全部配置生成器和本地订阅服务：

```bash
bash yx.sh --self-test
bash yx-lite.sh --self-test
```
