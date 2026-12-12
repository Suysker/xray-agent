# xray-agent

[![License: AGPL v3](https://img.shields.io/badge/License-AGPL--3.0-blue.svg)](LICENSE)
[![Xray-core](https://img.shields.io/badge/Xray--core-supported-brightgreen.svg)](https://github.com/XTLS/Xray-core)
[![Shell](https://img.shields.io/badge/Shell-Bash-4EAA25.svg)](https://www.gnu.org/software/bash/)
[![Platform](https://img.shields.io/badge/Platform-Linux-lightgrey.svg)](#系统要求)

xray-agent 是一个面向 Xray-core 的一体化安装与管理脚本，提供 TLS、Reality、XHTTP、Hysteria2、证书、账号、路由、WARP、Nginx 网站回落等常用能力。大多数操作都可以通过菜单完成，适合不想手动编辑多份配置文件的用户。

> 本项目仅供学习、研究和合法的网络管理用途。网络环境会持续变化，任何工具都不能保证在所有地区、所有运营商或所有客户端中长期可用。本项目的目标是减少常见配置错误，并尽量让生成的配置与当前 Xray-core 正式版能力保持一致。

## 为什么选择 xray-agent

xray-agent 的目标不是把所有协议简单堆在一起，而是把常用的 Xray-core 能力做成一套可以长期维护的菜单工具。你可以从同一个菜单完成安装、证书、账号、分享链接、网站回落、路由、WARP、Hysteria2、日志和内核管理，不需要在多个脚本、配置文件和外部项目之间来回切换。

- **一套入口管理多协议**：TLS 套餐默认提供 VLESS TCP Vision、XHTTP 和 Hysteria2；Reality 套餐默认提供 VLESS TCP Reality 和 XHTTP Reality，并可按需启用 Hysteria2。
- **配置集中管理**：协议、证书、Nginx 和分享链接都由菜单统一处理，减少手动编辑多个配置文件带来的错误。
- **证书流程更稳**：证书管理会先展示证书库存、解析结果、端口占用和网络栈状态，再推荐 HTTP-01 或 DNS-01，减少因为 DNS、防火墙或端口冲突导致的反复失败。
- **面向真实网络环境**：安装和路由逻辑会考虑 IPv4-only、IPv6-only、双栈、多公网 IP、WARP 默认路由和 WARP 专用接口等常见 VPS 场景。
- **内置 Hysteria2，不额外拉服务**：使用 Xray-core 内置 Hysteria2，默认占用 UDP/443，可选端口跳跃，与 TCP/443 上的 Nginx/Xray 分流共存，账号跟随现有用户体系。
- **失败前先检查**：涉及 Nginx、Xray、证书、端口、防火墙、备份恢复的关键操作会尽量先做状态检查或配置测试，避免无提示写坏运行环境。

## 功能特性

- 只使用 Xray-core，不引入 sing-box、订阅系统或外部 Hysteria YAML 服务。
- Xray-core 最低版本为 `v26.11.9`。升级顺序：菜单 16 备份 → 菜单 15 更新脚本 → 重新运行 `vasma` → 菜单 14 升级核心。请同步更新 Linux 内核。
- WS/VMess 已退役。先将客户端切换到 XHTTP；只有明确确认后才移除旧入口。无法识别的安装不会猜测转换，请参阅[升级与恢复](docs/reference/REF-001-configuration.md#升级边界)。
- Reality 套餐默认包含 `VLESS-TCP Reality Vision` 和 `XHTTP Reality`，二者都不依赖 Nginx 或外部回落站点；Reality 主配置完成并重载成功后，可选择继续启用 Hysteria2。
- 支持多用户管理、分享链接生成、自定义 UUID、端口管理、日志查看、卸载与脚本更新。
- 支持一键备份/恢复，备份包包含配置、证书和脚本管理的 Nginx 配置，恢复前会先校验。
- 支持 ACME 证书申请与续签，包含 HTTP-01、DNS-01、Cloudflare、DNSPod、Aliyun 和手动 TXT。
- 支持 IPv4-only、IPv6-only、双栈、多公网 IP、WARP 专用接口与 WARP 默认路由场景。
- 支持原生/WARP 四物理出口、TCP/UDP 双栈自动出口、WARP 域名名单及中国大陆域名或 IP 分流开关；UDP 不承诺连接失败后自动回退。
- **已有网站先看[共存边界](docs/reference/REF-001-configuration.md#现有网站和反代)**：检测到宝塔、1Panel 或 OpenResty 时不自动管理 Nginx。保留网站的 80/443，可在未安装 TLS 套餐时单独安装 Reality 并选择空闲端口。
- 443 入口会自动选择合适的 PROXY protocol 模式：确认安全时开启，检测到可能影响已有 HTTPS 网站时关闭，并在菜单中提示原因。
- 重装保留现有账号、密钥和有效设置，缺少的选项使用当前默认值。候选配置校验失败时停止，不自动移除加密或重置分流策略。

## 支持协议

| 套餐 | 协议 | 说明 |
| --- | --- | --- |
| TLS | VLESS TCP Vision | TCP/443 入口，负责 TLS 分流与回落 |
| TLS | VLESS XHTTP TLS | 默认经 Nginx 反代到本机 Xray |
| TLS | Hysteria2 | Xray-core 内置协议，默认 UDP/443，可选端口跳跃 |
| Reality | VLESS TCP Reality Vision | 默认推荐的 Reality 入口 |
| Reality | VLESS XHTTP Reality | 通过 Reality 回落规则转到本机 XHTTP 入口，不依赖 Nginx |
| Reality 可选 | Hysteria2 | 复用或申请同域名 TLS 证书 |

更多协议和分享链接说明见 [协议说明](docs/reference/REF-002-protocols.md)。

## 系统要求

- 建议使用纯净系统：Debian 11/12 或 Ubuntu 20.04/22.04/24.04。
- 需要 root 用户执行。
- 需要一个已解析到服务器的域名；Reality 目标域名不是证书域名。
- 服务器安全组/云防火墙需要放行 TCP/80、TCP/443；启用 Hysteria2 时还需要放行 UDP/443，若开启端口跳跃还要放行对应 UDP 范围。
- CentOS 可尝试使用，但不作为首选环境；过旧系统不建议使用。

## 安装

```bash
wget -P /root -N --no-check-certificate "https://raw.githubusercontent.com/Suysker/xray-agent/master/install.sh" && chmod 700 /root/install.sh && /root/install.sh
```

首次只下载单个 `install.sh` 时，脚本会自动铺设完整运行目录。以后打开菜单不会用 `~/install.sh` 覆盖已安装的入口。若系统已有同名命令，脚本不会替换它，请直接使用下方运行时入口。否则可用快捷命令重新打开菜单：

```bash
vasma
```

运行时入口：

```text
/etc/xray-agent/install.sh
```

快速开始见 [快速开始](docs/getting-started.md)。

## 菜单概览

```text
1. 安装TLS套餐
2. 安装Reality套餐
3. 账号管理
4. 网站/反代管理
5. 证书管理
6. IPv4/IPv6出站策略
7. 访问阻断（黑名单/中国大陆）
8. WARP 分流（域名名单/中国大陆）
9. 添加新端口
10. 流量嗅探管理
11. sockopt 高级选项
12. Hysteria2管理
13. 订阅管理
14. Xray-core 管理
15. 更新脚本
16. 备份与恢复管理
17. 查看日志
18. 卸载脚本
19-25. AdGuardHome、WARP、BBR、测速、回程、流媒体、VPS信息
```

完整说明见 [菜单参考](docs/reference/REF-003-menu-reference.md)。

## 文档

- [快速开始](docs/getting-started.md)
- [协议说明](docs/reference/REF-002-protocols.md)
- [证书管理](docs/guides/OPS-002-certificates.md)
- [网络与路由](docs/reference/REF-004-network-routing.md)
- [IPv4/IPv6 与 WARP 出站现状基线](docs/network-egress-current-state.md)
- [IPv4/IPv6 与 WARP 四出口架构方案](docs/network-egress-design.md)
- [菜单参考](docs/reference/REF-003-menu-reference.md)
- [配置与目录](docs/reference/REF-001-configuration.md)
- [故障排查](docs/guides/OPS-001-troubleshooting.md)
- [安全与兼容性](docs/reference/REF-005-security-and-compatibility.md)

## 注意事项

- 如果域名接入 Cloudflare，使用 TLS/XHTTP/CDN 场景时请确认 SSL/TLS 模式为 Full 或 Full(strict)。
- Oracle Cloud、GCP、部分云厂商有额外安全组或本机防火墙，请同时检查云控制台和系统防火墙。
- Hysteria2 默认使用 UDP/443，不会占用 TCP/443；但云防火墙必须单独放行 UDP。启用端口跳跃时，还要在云安全组放行所选 UDP 端口范围，脚本会在本机把跳跃端口转到 UDP/443。
- Reality 的目标站点应选择真实、稳定、TLS 行为合适的站点；不要把 Reality 目标站点当作自己的证书域名。
- XHTTP可以配合 CDN；Reality TCP、Hysteria2 和普通 TCP TLS 不会默认套用 CDN 或未发布的实验能力。
- 修改证书、Nginx、端口和路由前，建议先确认当前菜单中的状态提示。

## License

本项目基于 [AGPL-3.0](LICENSE) 许可证发布。
