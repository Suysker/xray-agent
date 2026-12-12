# 安装与入站设置

> ID: REF-007 · Status: Current
> Created: 2026-12-13 · Updated: 2026-12-13
> Purpose: 说明安装、重装、菜单修改与核心更新怎样读取、提交和恢复受管入站设置。

## 范围与判定

对象是 [CLI](../../lib/cli.sh) 菜单 1、2、10、11 和 14 的核心版本切换。状态包括当前套餐、正式配置目录、候选与恢复目录、服务初态和是否已经提交。按每个协议的文件分别读取，不以某个主入口代表全机。这里只讨论受管的 TLS、Reality、XHTTP、Hysteria2 的嗅探和 TCP 开关，不承诺逐键保留任意手写的核心配置。

[配置预检](../../lib/configuration.sh) 的 `xray_agent_validate_inbound_source` 要求识别到的协议文件是单一 JSON 对象、单入口、账号集合一致，主套餐须有 XHTTP。发现未完成的同名 .tmp、未知的 *_inbounds.json 或不支持的布局时停止。WS/VMess 只能走已确认的退役流程。依据是磁盘内容，不假定进程已加载这些内容。

| 命题 | 前提、验证方法和例外 |
| --- | --- |
| 默认值只补缺项 | [xray_agent_inbound_settings_json](../../lib/features.sh) 对新文件取空对象；已存在时用默认对象加右侧原对象，逐键以右侧为准，随后判型。因此显式 false、空数组不会被默认值替换；null、字符串开关或非字符串数组不变成默认值。脚本使用布尔型 TFO。默认开启嗅探，覆盖 http/tls/quic，关闭 metadataOnly、routeOnly，TCP 入口默认开启 TFO。这里是脚本设定，不是检测到的运行时行为。 |
| 重绘保留选项 | [套餐渲染](../../lib/installer.sh) 和 [核心更新](../../lib/configuration.sh) 都从上述结果取得 sniffing 和 sockopt。前者把值传给各协议模板，后者写入候选。MPTCP 是安全策略，不是用户偏好：重绘强制关闭，重装也处理未重绘入口上的显式开启。TFO 不给 UDP 补默认值。tcpNoDelay 不再生成，代理头按传输方式和前置配置重新计算。未重绘入口不承诺补齐其他缺项。 |
| 菜单只改目标 | [xray_agent_settings_menu](../../lib/features.sh) 一次枚举并固定文件与编号。全部开关从 true 开始，遇任一 false 变为 false，故最终取反等于“至少有一个关闭”。单选只反转对应编号的 enabled。TFO 集合排除 Hysteria2；MPTCP 只允许关闭，没有开启项时不提交。写入者 `xray_agent_stage_settings` 只给对应 JSON 路径赋值，不顺带补其他缺项。保证是 JSON 语义，不是排版或文件元数据。 |
| 准备失败不提交候选 | 菜单 10/11 和核心升级在副本上写入，写入或核心校验失败先于第一次移动；故原目录不变。安装则**不是**先写副本，依赖完整快照恢复，不能从这个命题推出任意时刻磁盘都一致。 |
| 返回失败等于旧版本仍生效 | **命题过强**。主配置提交后，规则任务等后续步骤仍可能失败；服务或文件恢复也可能失败。观察提示、恢复目录和进程，不能按退出码直接重试。 |

## 状态转移与故障边界

下表假设运行目录可信、写入者遵守管理锁，文件系统移动与恢复按返回值执行。普通 CLI 在初始化前持共享锁，安装、重装、账号变更、菜单 10/11、菜单 17 切换访问日志和核心切换申请独占锁。锁忙返回，不排队自动重试。

| 入口与事件 | 允许的转移和副作用 | 禁止或中止 |
| --- | --- | --- |
| 菜单 1/2 → [xray_agent_run_install_profile](../../lib/installer.sh) | 空目录按 [TLS](../../profiles/install/tls_vision_xhttp.profile) 或 [Reality](../../profiles/install/reality_vision_xhttp.profile) 创建；已安装时从 [readConfigHostPathUUID](../../lib/runtime.sh) 取现值。已有 TLS 且已卸载 Hysteria2 时不自动装回。已有核心须受支持。 | 入口数据不合法、退役未确认、备份失败均不进入安装步骤。 |
| 安装快照 → 写入 → reload_core | [xray_agent_install_transaction](../../lib/configuration.sh) 保存 [受管文件](../../lib/backup.sh)、服务文件和初态；依 profile 停服、渲染、校验。重载验证成功才设置 install_committed。 | 此前失败：Hysteria2 内层只恢复自己的文件和规则，不重启。外层先恢复受管文件和服务文件，再按初态激活。恢复失败尝试停服并报告快照路径。此后可选协议、规则任务或显示步骤失败，不再回滚主配置。 |
| 菜单 10/11 → 选择 → 暂存 | [xray_agent_apply_inbound_change](../../lib/configuration.sh) 与菜单 3 共用切换和恢复，在 xray/.settings.*/conf 准备整套配置，执行当前核心 run -test，再核验服务初态。 | EOF、错误编号、核心拒绝或服务正在切换时不重启。开启 TFO 还要在切换前执行 [sysctl](../../lib/system.sh)，失败不切换。系统参数及其持久化不在配置回滚内。 |
| 暂存 → 撤出旧目录 → 切入 → 验证 | 旧目录改名 previous-conf，候选移入，验证重启后解除退出恢复处理。目录位置和服务恢复顺序见[账号事务](REF-006-account-transactions.md)，目录前缀改为 .settings.。 | 第二次移动失败时恢复原目录；已尝试重启则原为 active 时恢复再验证，否则停服。恢复不完整时留现场；提交后清理失败不能当成未提交。残留目录阻断普通初始化、升级预检及定时规则更新。 |
| 菜单 14 → [xray_agent_install_xray_release](../../lib/core.sh) | 候选核心测试 .xray-update.*/conf 后才切换目录及核心，验证进程 PID、可执行文件和活动状态后提交。旧核心用硬链接保留。 | 切换失败尝试恢复旧核心、目录、端口跳跃状态和原服务；恢复文件残留时按提示人工核查。清理阶段报错不保证版本已回退。 |

## 其他写入者与复核

- [本机防火墙](../../lib/system.sh) 的单端口与跳跃端口段共用 `allowPort`，按 netfilter-persistent、UFW、firewalld 的顺序选择首个活动后端。firewalld 只操作 public 区的永久和运行时规则，不全局重载。主端口放行失败会中止该步骤；跳跃端口在配置生效后放行，失败会提示人工检查，不回滚已生效配置。放行规则不属于配置目录事务，也不代表云端已放行。

- [账号管理](../../lib/accounts.sh) 改 clients；[额外端口](../../lib/system.sh) 和 [Nginx 前置](../../lib/nginx_render.sh) 可改端口、监听及代理头；它们不持有嗅探和 TFO 的另一份状态。[Hysteria2 管理](../../lib/protocols.sh) 可单独重绘或删除该入口，单独重配失败的恢复与套餐内回滚不同。
- 菜单 16 [备份恢复](../../lib/backup.sh) 以备份为数据源，经预检和核心配置暂存后替换，不合并当前偏好。菜单 15 [更新脚本](../../packaging/install-layout.sh) 做预检与必要的跳跃状态迁移，不等同于核心升级。卸载会移除运行目录。
- [证书续签](../../lib/tls.sh) 和 [规则任务](../../lib/system.sh) 可触发重载，不负责重写上述开关。已有定时脚本通过 common.sh 的 `xray_agent_require_account_recovery_clear` 检查残留，保留此调用名。手动 systemctl、任意外部写入和旧版不持锁的任务不在互斥保证内。
- [入站回放](../../tests/inbound_settings_test.sh) 使用临时证书、合成账号和真实核心校验，替代系统安装、外部网络、服务管理和 sysctl。设置 XRAY_AGENT_TEST_XRAY_BINARY 为受支持核心的绝对路径，运行 `bash tests/inbound_settings_test.sh`；可追加场景名，例如 `mixed single bundle restart restore postcommit`。实际核心进程切换另见[核心升级测试](../../tests/core_upgrade_test.sh)。
- 这些是有前提的推导和有限回放。两次目录移动间可能短暂缺失正式目录；SIGKILL、断电、恢复介质损坏、真实 systemd 的任意重试时序及公网协议可用性没有自动恢复证明。不要在未核查现场前删除残留目录或反复重装。
