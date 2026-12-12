# 协议说明

> ID: REF-002 · Status: Current
> Created: 2026-05-01 · Updated: 2026-12-13
> Purpose: 说明安装套餐、协议参数与客户端分享格式。

xray-agent 只使用 Xray-core。协议组合由安装套餐决定，用户可以在菜单中管理账号、分享链接和部分运行参数。

## TLS 套餐

TLS 套餐默认包含：

- `VLESS-TCP TLS Vision`：公开 TCP/443 入口，适合常规 TLS 连接。
- `VLESS-XHTTP TLS`：适合使用 XHTTP 的客户端。
- `Hysteria2`：Xray-core 内置协议，默认 UDP/443，可选端口跳跃。

TLS 套餐使用用户自己的域名和证书。分享链接优先使用域名，不暴露服务器随机公网 IP。

不再生成 WS/VMess 入站、回落或订阅。已有客户端请先按[升级边界](REF-001-configuration.md#升级边界)迁移。

## Reality 套餐

Reality 套餐默认包含：

- `VLESS-TCP Reality Vision`
- `VLESS-XHTTP Reality`

单独安装 Reality TCP 和 Reality XHTTP 不需要 Nginx 或自行申请网站证书。与 TLS 套餐共用公网 TCP/443 时，Nginx 按 SNI 分流，不在这里终止 TLS。XHTTP 会通过 Reality 的回落规则转到本机 XHTTP 入口。Reality 主配置完成并重载成功后，可以选择继续启用 Hysteria2。Hysteria2 仍需要用户自己控制的域名和 TLS 证书，不使用 Reality 目标站点签发证书。

Reality 通用链接包含 `pbk`、`spx`，非空短 ID 对应 `sid`。配置了 ML-DSA-65 时，TCP 和 XHTTP 链接都会从当前种子派生 `pqv`。派生失败时停止导出，不生成缺少校验参数的替代链接。[Mihomo 的 RealityOptions](https://github.com/MetaCubeX/mihomo/blob/Meta/adapter/outbound/reality.go) 没有对应的签名验证字段；本站生成的 Mihomo YAML 不包含这项校验。

Reality 按指定域名和端口执行 Xray-core 的 `tls ping`。仅采信带 SNI 的握手结果，必须能识别 TLS 1.3 和证书允许的域名；通配符只匹配一层。再用 `openssl s_client` 补充检查握手。后量子增强判断复用同一次带 SNI 的证书链和密钥交换结果。探测不等同于在客户端所在网络完成真实连接。

签名配置的启用条件、换目标时的种子处理和密钥交换的区别见 [REALITY 目标站点](REF-005-security-and-compatibility.md#reality-目标站点)。

## Hysteria2

Hysteria2 使用 Xray-core 内置能力，不依赖官方 Hysteria YAML 服务。

- 端口模型：默认 UDP/443；启用端口跳跃后，分享链接会增加 `mport=<端口范围>`。
- 证书域名：新装默认复用当前 TLS 域名，重配优先保留原选择，详见[证书管理](../guides/OPS-002-certificates.md)。
- 账号认证：跟随脚本里的 UUID 用户体系。
- 分享格式：`hysteria2://<auth>@<domain>:443/?sni=<domain>#<name>`；启用端口跳跃时会增加类似 `mport=20000-50000` 的参数。
- 带宽参数：按服务端视角填写。服务端上行约等于客户端下载，服务端下行约等于客户端上传；填 `0` 或直接回车表示不写 Brutal 参数，不是自动测速。
- 端口跳跃：客户端按分享链接或订阅中的端口范围连接。Xray 仍只监听 UDP/443，脚本通过本机 REDIRECT 转发，并在 `xray.service` 启动前检查和修复规则。云安全组需要自行放行对应 UDP 端口。端口和间隔由[脚本状态文件](REF-001-configuration.md)保存，不再写入服务端 `udpHop`。
- 重配 Hysteria2 时，UDP/443 如果已经由当前 `xray.service` 主进程占用，脚本会视为可复用；只有外部进程占用时才会阻断。

如果服务器有多个公网 IP 或复杂 UDP 出口路由，需要确认云防火墙和系统默认路由，避免 UDP 回复源地址不一致。

排查端口跳跃时，需要同时确认客户端端口范围、脚本状态、本机 REDIRECT 和云防火墙。菜单中的 Hysteria2 状态会显示 `端口跳跃 REDIRECT`，也可以使用以下命令检查：

```bash
iptables -t nat -vnL PREROUTING --line-numbers | grep -E 'xray-agent|hysteria|REDIRECT'
ip6tables -t nat -vnL PREROUTING --line-numbers | grep -E 'xray-agent|hysteria|REDIRECT'
nft -a list ruleset | grep -A2 -B2 -E 'xray-agent|hysteria|redirect'
```

## XHTTP

XHTTP 会使用脚本生成的路径。TLS 场景下通过你的域名访问；Reality 场景下与 Reality 入口配合使用。

服务端默认 `mode=auto`，继续接受原有客户端。TLS 入口使用脚本生成的同路径 Nginx gRPC 转发时，自动模式的 VLESS 链接和 Mihomo 订阅优先给出 `stream-up`，减少分包上行的等待。Reality 和未识别该转发的入口仍使用原模式，明确指定的非自动模式不改写。

如果另有 CDN 或反代缓冲流式请求，可在客户端改回 `auto` 或 `packet-up`（服务端保持自动）。实际吞吐、延迟和抗干扰表现取决于链路、中间设备和客户端，不能用单一套餐或本地测量保证。

XHTTP 可配合 CDN。新生成的 XHTTP 配置在启用 VLESS Encryption 时使用 Vision flow，分享链接和 Mihomo 订阅按实际配置输出。

## 正式版增强能力

在[支持的核心版本](REF-005-security-and-compatibility.md)上：

- VLESS Encryption：新装默认用于无回落的 XHTTP；重装保留显式设置的 `none`。
- REALITY ML-DSA-65：目标站点通过后量子增强检查时才启用，分享链接输出 `pqv`。
- TLS ECH：优先复用现有密钥；生成或配置校验失败时停止。
- Hysteria2 QUIC 参数：只有设置了非零带宽时才写入 Brutal。单独开启端口跳跃不会生成 `finalmask`。

部分入口需要兼容浏览器回落或协议分流，脚本会自动选择是否启用 VLESS Encryption，避免生成无法启动的配置。

预览版 Xray-core 中的未发布能力不会作为默认生产配置。需要测试预览版时，请从 Xray-core 管理菜单显式选择预览版升级。
