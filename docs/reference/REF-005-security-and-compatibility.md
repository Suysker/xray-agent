# 安全与兼容性

> ID: REF-005 · Status: Current
> Created: 2026-05-01 · Updated: 2026-12-13
> Purpose: 说明核心升级、入口信任和旧客户端的兼容边界。

本项目的配置策略以 Xray-core 正式版可解析、主流客户端可导入、运行时不生成明显错误配置为目标。它不能保证在任何网络环境中永久可用，也不能替代用户对本地法律法规、服务器网络和客户端兼容性的判断。

“增强能力”不是全部默认打开。脚本会优先保证域名、SNI、Host、证书、回落规则、分享链接和 Xray 配置保持一致；只有当前内核支持且配置测试通过时，才会启用更高级的能力。

## Xray-core 正式版能力

最低支持 Xray-core `v26.11.9`。核心低于此版本时请先通过菜单 14 更新，不生成面向旧版的配置。

- VLESS Encryption：新装用于无回落的 XHTTP，已设置 `none` 的用户重装时不强制开启。
- REALITY ML-DSA-65：按目标条件为临时证书加签，通用链接输出 `pqv`，不是另申请一张 CA 证书。
- TLS ECH：复用现有密钥，分享链接输出 `ech`。
- Hysteria2 QUIC 参数：只在需要时生成 Brutal。端口跳跃由客户端与主机 REDIRECT 配合，不依赖服务端 QUIC 参数。

建议通过菜单 `14.Xray-core 管理` 使用正式版。预览版入口只用于测试新能力；普通升级不会自动切到预览版。

配置重装保留可用的现有核心。菜单 14 升级或回退时，脚本先核对官方 `.dgst` 中的 SHA-256、核心自报版本，再用候选核心和现有规则库检查配置。切换后核对服务状态、主进程及可执行文件；启动验证失败时尝试恢复旧核心、原配置和原先的运行状态。摘要用于检查下载完整性，不是独立签名。

## MPTCP 与系统更新

[Xray-core v26.10.31](https://github.com/XTLS/Xray-core/releases/tag/v26.10.31) 起默认关闭 MPTCP。请更新 Linux 内核，并优先使用最新正式版。新生成的服务通过 [Go 的 multipathtcp 设置](https://go.dev/doc/godebug) 禁用默认启用行为；这不能覆盖显式开启的配置。升级和重装会关闭受管入站的 MPTCP；菜单 11 也可手动关闭，不提供开启选项。仅更新脚本不会替换正在运行的核心。

## 为什么不是所有入口都启用 VLESS Encryption

部分 VLESS 入口需要承担浏览器回落或分流，不能同时开启 VLESS Encryption。脚本会按协议类型自动选择，避免生成 Xray-core 无法启动的配置。

新生成的 XHTTP 配置启用加密时使用 `flow: xtls-rprx-vision`。分享和订阅读取当前入站，不根据版本号猜测。

## REALITY 目标站点

Reality 目标站点应选择真实、稳定、TLS 行为合适的站点。脚本会做必要检查；不合适时会跳过对应高级项，并提示更换目标站点。

按 [Xray REALITY 说明](https://github.com/XTLS/Xray-docs-next/blob/main/docs/config/transports/reality.md#mldsa65seed)，脚本使用带 SNI 的 TLS 1.3 探测结果，按 `tls ping` 报告的证书链总长度决定签名。这里不计算 PEM 文件大小。

| 安装或重配时的目标状态 | 签名与客户端 |
| --- | --- |
| 大于 3500 字节 | 复用有效的独立种子；没有时用核心生成。服务端保存 `mldsa65Seed`，客户端用 `pqv` 对应的 `mldsa65Verify` 校验。 |
| 小于或等于 3500 字节 | 不配置签名；若移除了原有种子，生效后要重新导入客户端链接。 |
| 握手失败、版本不符或长度未知 | 停止本次配置，不因探测失败清除旧种子。 |

密钥交换与证书签名是两件事。只有明确协商到 `X25519MLKEM768` 才报告满足该条件；其他 KEM 不等同于该组。状态页分别报告目标探测和服务端配置，不代表某个客户端已实际校验。查看状态和 ACME 续签都不会轮换 REALITY 种子。

注册真实网站后，只有与本机 TLS 入口域名不同的站点才会作为 Reality 默认建议。切换目标后按所选目标重新检查 SNI。共用 443 时，TLS、Reality 和其他 HTTPS 后端的 SNI 不能重复（不区分大小写）。

Reality `privateKey` 属于服务端敏感材料，不应出现在公开日志、截图或工单中。新版安装输出只展示脱敏值；如果历史安装日志曾经公开泄露完整 `privateKey`，应重新生成 Reality key/shortId，并同步更新所有客户端。

## TLS ECH

ECH 可以减少部分 TLS 明文信息暴露，但它不是万能保护。客户端需要支持分享链接中的 `ech` 字段；如果客户端不支持，可继续使用不带 ECH 的 TLS 分享链接。

配置测试失败时中止并检查报错，不清空 ECH 或移除 Vision flow 后重试。

## Hysteria2

Hysteria2 默认使用 UDP/443，与 TCP/443 不冲突。启用端口跳跃后，Xray 仍只监听 UDP/443；脚本会把本机跳跃端口 REDIRECT 到 UDP/443，并把多端口范围写入分享链接。云安全组仍需要用户自行放行所选 UDP 端口范围。它适合 UDP 质量较好的线路，但对云防火墙、运营商 UDP 策略和多公网出口路由更敏感。带宽参数只写在服务端，不写进分享链接。

Hysteria2 先询问是否复用已有回落 URL；需要新建议时依次考虑已注册真实网站、现有 Nginx 回落站点、Reality 目标或外部站点。回落 URL 可在安装或重配时手动覆盖，不决定[证书域名](../guides/OPS-002-certificates.md)。

Finalmask 的自定义握手、噪声、分片等高级外观参数不会默认启用。默认配置只使用正式版明确支持的参数，避免生成客户端或服务端不稳定的配置。

## 443 入口 PROXY protocol

PROXY protocol 是 443 入口的全局兼容模式，不能对不同 HTTPS 后端分别开关。脚本默认使用 `auto`：能安全开启时开启，检测到未知或不兼容的 HTTPS 后端时关闭。

菜单切换该模式时，会提示哪些后端会受到影响，并同步更新脚本管理的 Nginx 和 Xray 配置。宝塔、1Panel、OpenResty、Caddy、Apache 等第三方配置只做检测和接入提示，脚本不会自动改写它们的配置文件。

只要由 Nginx 前置分流，托管的 TLS 和 Reality 后端就只监听回环地址，即使关闭 PROXY 也不直接对公网开放。TLS 回落到本机 Nginx 的 31300 端口是另一段连接：新配置使用 PROXY v1，单独更新网站时按现有回落的 `xver` 匹配，旧配置不强制切换。

仅 TLS 独占 XHTTP 且本机 Nginx 覆盖转发头时，才信任重写后的 `X-Forwarded-For`。它表示上游实际连接地址，经过 CDN 时不一定是用户地址。普通网站回落不透传这两个来源头。Reality 可直接回落到同一 XHTTP 入站，所以共用时不信任请求头，日志可能显示回环地址。

[`trustedXForwardedFor`](https://xtls.github.io/config/transports/sockopt.html) 的值是请求头名，不是 IP 白名单。不要用客户端提交的地址进行鉴权。

## 使用建议

- 使用真实域名和有效证书。
- 避免在同一台服务器上混用多个脚本管理同一套 Nginx/Xray 配置。
- 定期更新 Xray-core 正式版。
- 复杂网络环境中先确认 IPv4/IPv6、WARP、云防火墙和本机防火墙状态。
