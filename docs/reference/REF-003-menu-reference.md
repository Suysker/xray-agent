# 菜单参考

> ID: REF-003 · Status: Current
> Created: 2026-05-01 · Updated: 2026-12-13
> Purpose: 列出脚本菜单的操作入口和适用范围。

安装完成后运行 `vasma` 可以重新打开菜单。

## 安装

| 编号 | 功能 |
| --- | --- |
| 1 | TLS 套餐：VLESS-TCP、XHTTP、Hysteria2；重装不重新启用已卸载的 Hysteria2 |
| 2 | 安装或重新安装 Reality 套餐：VLESS-TCP Reality、XHTTP Reality；主配置完成后可选 Hysteria2 |

## 工具管理

| 编号 | 功能 |
| --- | --- |
| 3 | [账号管理](REF-006-account-transactions.md)：查看用户和分享链接；跨协议增删，至少保留一个账号 |
| 4 | 网站/反代管理：注册本机/自有网站、修改外部回落站点、管理高级 HTTPS 透传后端 |
| 5 | 证书管理：申请、续签、删除、查看证书 |
| 6 | 默认 Xray 出站：分别选择 TCP 提供者/地址族优先级和 UDP 单地址族出口 |
| 7 | 黑名单和中国大陆 IP 策略 |
| 8 | Xray 规则分流：域名、geosite、中国大陆域名/IP 选择明确的原生或 WARP 出口 |
| 9 | 添加新端口 |
| 10 | [流量嗅探管理](REF-007-inbound-settings.md)：全部开启时统一关闭，否则统一开启；也可按编号切换单个协议 |
| 11 | [入站套接字选项](REF-007-inbound-settings.md)：1 关闭 MPTCP，3 切换 TCP 入站的 TCP Fast Open，不对 Hysteria2 切换 TFO |
| 12 | Hysteria2 管理：查看、重配、端口跳跃、卸载、后续启用 |

## 版本与脚本

| 编号 | 功能 |
| --- | --- |
| 13 | 订阅管理：查看通用 URI/Base64、Clash/Mihomo YAML、当前协议支持状态和自定义规则源 |
| 14 | Xray-core 管理：升级、预览版、回退、启停、重启、更新 geosite/geoip |
| 15 | 更新脚本 |
| 16 | 备份与恢复管理：创建、查看、恢复本机离线备份 |
| 17 | 查看日志。切换访问日志时仅修改 `log.access`，保留其他字段；经配置校验后应用，失败时尝试回滚。 |
| 18 | 卸载脚本 |

## 其他功能

| 编号 | 功能 |
| --- | --- |
| 19 | AdGuardHome 管理 |
| 20 | WARP 外部工具：安装和系统模式由上游脚本提供，返回后刷新 xray-agent 出口目录 |
| 21 | 内核管理和 BBR 优化 |
| 22 | 五网测速和 IPv6 测试 |
| 23 | 三网回程路由测试 |
| 24 | 流媒体解锁检测 |
| 25 | VPS 基本信息 |

菜单 3-16 会先展示当前安装状态、协议、证书、网络栈、网站回落和关键端口，再显示当前环境可执行的动作。删除用户、修改回落站点、改路由、开新端口、卸载 Hysteria2、恢复备份等操作会要求二次确认。

订阅管理的 Clash/Mihomo YAML 覆盖 VLESS TCP TLS、VLESS TCP Reality、VLESS XHTTP TLS/Reality 和 Hysteria2。菜单添加的自定义规则会保留，升级脚本不会覆盖。

查看账号和导出订阅共用账号校验。入站布局或账号集合不一致时停止，不把不同协议的用户合并成一份名单。每次导出都重新读取配置，所选账号共用本次读取的协议参数。Mihomo 缺少 Reality 公钥或可用入站地址时会提示并跳过相应节点，代理组只引用实际生成的节点。没有可用节点时停止导出。

网站/反代管理只维护脚本自己的 Nginx 配置。它可以注册本机真实网站、修改外部回落站点、登记高级 HTTPS 透传后端、查看现有网站/面板接入建议，并切换 443 入口的 PROXY protocol 模式。

登记 HTTPS 透传后端不会自动接管 443。注册本机真实网站后，状态页标明回落来源；后续默认建议见 [REALITY 目标站点](REF-005-security-and-compatibility.md#reality-目标站点) 和 [Hysteria2](REF-005-security-and-compatibility.md#hysteria2)。

切换 PROXY protocol 前会展示受影响的 TLS、Reality 和 HTTPS 透传后端。确认后脚本检查 Nginx 是否实际包含托管文件，并校验 Xray 配置。只有入站变化时才重启运行中的 Xray。校验或服务操作失败时尝试恢复文件和原服务运行状态；恢复不完整时保留快照并提示路径。

菜单 16 备份和恢复[受管用户数据](REF-001-configuration.md#备份建议)，不替换脚本和核心。
