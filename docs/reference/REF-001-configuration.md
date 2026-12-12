# 配置与目录

> ID: REF-001 · Status: Current
> Created: 2026-05-01 · Updated: 2026-12-13
> Purpose: 说明运行目录、配置所有权、规则库更新和备份边界。

默认运行目录为：

```text
/etc/xray-agent
```

## 主要目录

| 路径 | 说明 |
| --- | --- |
| `/etc/xray-agent/install.sh` | 管理入口 |
| `/etc/xray-agent/lib` | 脚本运行模块 |
| `/etc/xray-agent/profiles` | 安装组合和协议选项 |
| `/etc/xray-agent/templates` | 脚本生成配置时使用的基础文件 |
| `/etc/xray-agent/state` | 出口策略、项目网络资源所有权和外部 WARP Provider 记录 |
| `/etc/xray-agent/state/hysteria2-hop.json` | 启用端口跳跃时的端口范围 `ports` 和间隔秒数 `interval` |
| `/etc/xray-agent/state/reverse_proxies.custom.json` | 反向代理、前置模式和站点 |
| `/etc/xray-agent/state/custom_rules.json` | 用户订阅规则 |
| `/etc/xray-agent/backups` | 菜单生成的本机离线备份 |
| `/etc/xray-agent/tls` | TLS 证书和 acme 日志 |
| `/etc/xray-agent/xray` | Xray-core、geosite、geoip |
| `/etc/xray-agent/xray/conf` | Xray 拆分 JSON 配置 |
| `/etc/nginx/conf.d` | Nginx 站点配置 |

## 脚本管理范围

脚本会管理自己的运行目录、证书、Xray 配置和脚本托管的 Nginx 配置。一般用户不需要手动编辑这些文件；通过菜单修改会更安全，脚本也会在关键操作前做检查。

宝塔、1Panel、OpenResty、Caddy、Apache 等第三方站点配置不会被脚本自动改写。脚本只会检测它们是否存在，并给出接入建议。

WARP 上游脚本生成的 WireGuard 配置和基础路由不属于 xray-agent。xray-agent 只维护自己的出口策略和补充路由；遇到同优先级外部规则时拒绝应用。

## 规则库更新

菜单 `14` 和每周规则库更新任务共用下载入口。`geosite.dat`、`geoip.dat` 先下载到临时目录；已有 Xray 配置时，使用新规则库执行配置校验，通过后才替换文件。下载或校验失败会保留原有规则库，不重启服务，错误写入 `/etc/xray-agent/crontab_geo.log`。

## 出口策略文件

`/etc/xray-agent/state/egress-policy.json` 是菜单管理网络出口的唯一策略源。`09_routing.json`、`10_outbounds.json` 和 `11_dns.json` 由它生成，打开菜单不会重写这些文件。

`/etc/xray-agent/state/network-ownership.json` 只记录 xray-agent 创建的 Linux 策略路由资源，不是第二份用户策略。卸载和策略切换只清理这里记录的资源。

## 升级边界

按配置结构判断，不按安装日期猜测。菜单 16 先备份，再用菜单 15 更新脚本，重新执行 `vasma`，通过菜单 14 升级到 Xray-core `v26.11.9` 或更高正式版。脚本更新不会替换核心。

- 受管 TLS 或 Reality 套餐须包含 XHTTP，各入口账号一致。重装沿用账号、Reality 密钥和 short IDs、已有 XHTTP 模式、流量嗅探、TCP Fast Open 和额外端口。缺失的可选设置补默认值，显式关闭的设置不会因为值为 `false` 而丢失。MPTCP 统一关闭。
- WS/VMess 用户先在旧版保存订阅，确认客户端能用 VLESS XHTTP。更新管理脚本和移除旧入口分别确认，默认取消。升级核心或重装确认后旧链接失效，须重新获取订阅。新版不生成旧链接，也不通过菜单 16 恢复含退役入口的备份。
- 更新时整体替换项目模块、模板和内置 profile。原 `profiles/nginx`、`profiles/subscription` 下的两个自定义文件导入同名的 `state/` 文件；冲突或损坏时停止，不选一份覆盖另一份。
- 现有路由文件必须有可读的 [schema 2 出口策略](REF-004-network-routing.md)。配置损坏、账号不符或缺少策略时先恢复有效数据。无法满足当前结构时，另存原安装目录和证书后重新安装，不要直接修改版本号。
- 核心更新先在临时目录校验候选配置，再切换；启动失败尝试恢复原核心、配置和服务状态。重装以主配置重载成功为提交点，此前失败尝试恢复受管配置和服务文件，此后失败不会撤销主配置。系统包安装、证书签发、云防火墙等外部操作不回滚。详见[安装与入站设置](REF-007-inbound-settings.md)。

## 备份建议

升级或迁移前优先使用菜单 `16.备份与恢复管理` 创建备份。备份包默认写入：

```text
/etc/xray-agent/backups
```

菜单 16 仅备份受管配置、证书及私钥、状态和 Nginx 站点文件。恢复使用本机当前脚本和受支持的核心，不安装备份里的程序。校验清单、数据、证书和候选配置后备份当前状态；恢复后检查配置并刷新原先运行的服务，失败则尝试回滚。备份含私钥，请妥善保管。

更新脚本、升级核心、重装或恢复备份时，旧入站的 `finalmask.quicParams.udpHop` 会迁入独立状态，保留 Brutal；已有独立状态时以它为准。状态损坏时停止常规操作，可从菜单 16 恢复。不要只复制入站 JSON 来迁移跳跃设置。

如果需要手工备份，可以使用：

```bash
tar -czf /root/xray-agent-backup.tgz /etc/xray-agent /etc/nginx/conf.d
```

如果只想保留证书，至少备份：

```text
/etc/xray-agent/tls
```

## 现有网站和反代

先确认谁管理入口。脚本只维护系统 Nginx 下的 `/etc/nginx/conf.d/alone.conf`（本机回落）和 `alone.stream`（可选的公网 TCP/443 分流）。

- 检测到宝塔、1Panel、OpenResty 或独立运行但不受活动 `nginx.service` 管理的 Nginx 时，拒绝自动管理入口，不切换到面板目录。单独的 Reality 套餐可以选空闲端口；已装 TLS 时新增 Reality 仍需同步 Nginx 回落路径，不能绕过检查。非标准路径、容器端口映射和独立网络命名空间可能无法识别，需自行核对。
- 已装普通 Nginx 时，首次接入需明确同意，回车取消。不会自动卸载、升级或改写已有主配置。服务运行时只请求重载，不因重载失败改为重启；服务未运行时安装和菜单更新可以启动它。重载会让其他站点的待生效编辑一同生效，请先核对。无 Nginx 时，仅在原配置目录不存在、软件源文件无冲突且 80/443 均可确认空闲时自动安装；只在这次新装中停用随包创建的默认站点。
- TCP/80 临时验证见[证书操作](../guides/OPS-002-certificates.md)。TCP/443 是长期入口：直接监听遇到占用时可保留网站改选端口、自行迁移后复检，或取消。需要使用固定 443 的 Nginx 前置时可在迁移后复检或取消，脚本不会自动停止网站来抢占 443。
- 已有一个套餐直连时，添加另一个套餐默认保留独立端口；也可以明确同意改为 Nginx 共用 443。原有受管前置继续沿用。前置复用要求原托管文件通过校验、每个 TCP/443 监听均可归属到服务主进程且 `nginx -T` 加载了该文件。端口检查是本机当时的快照，不是端口预留。
- 新生成的站点文件首行记录文件名及正文 SHA-256，用于辨认和检测误改，不是防伪签名。无标记、内容变化、符号链接或多硬链接文件不自动覆盖、备份或删除。恢复含冲突站点文件的备份也会停止。卸载只清理受管站点，保留 Nginx、主配置和其他网站。

**旧版升级**：无标记的原入口仍可读取，但必须由管理员确认归属。先另存原文件和完整配置，核对域名、后端和监听；不要只凭文件名移走网站。确认是旧脚本文件后，在维护窗口移出加载目录，按原参数重新配置。原来共用 443 的入口若仍在运行，需先由管理员安排释放端口；脚本不会替你停站。未确认归属前不要卸载依赖该入口的服务。

推荐做法是把已有真实网站放在本机端口上，例如 `http://127.0.0.1:8080`，再在菜单中注册为本机/自有网站。脚本会优先把浏览器访问转发到这个真实网站，并默认使用安装域名访问它。

已注册的本机/自有网站会作为统一回落目标优先使用：TLS 浏览器访问会转发到该网站；Reality 新安装或重配时会优先建议该网站域名；Hysteria2 默认回落 URL 也会优先使用同一个域名。已有 Reality 或 Hysteria2 配置会先询问是否保留，用户仍可手动输入自己的目标。

443 入口的 PROXY protocol 使用 `auto/on/off` 三种模式。默认 `auto` 会尽量开启；如果检测到已有 HTTPS 网站可能不兼容，就会关闭并提示原因。用户可以在菜单中切换，但切换前会看到受影响的后端。

HTTPS SNI 透传后端只适合高级场景。PROXY protocol 是 443 入口的全局开关，不能对不同 HTTPS 后端分别开关；未知后端会按不安全处理，避免把已有网站打坏。

## 手动修改提醒

不建议直接编辑 `/etc/xray-agent/xray/conf` 下的路由和出站文件。它们会从 `egress-policy.json` 重新生成；需要长期保留的出口变更应通过菜单 `6`、`7`、`8` 完成。
