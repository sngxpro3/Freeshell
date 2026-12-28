# Freeshell 与 FinalShell / Termius 功能对比

> 口径说明
>
> - 对比日期：2026-12-28。FinalShell / Termius 的功能与价格以其公开资料为准，价格为公开页面标价，不同地区、渠道（官网 / App Store）可能不同，且随时可能调整。
> - Freeshell 一列按首版共享契约与实际交付范围标注，发布前应再逐项复核：
>   - ✅ 已实现：首版交付范围内可用。
>   - 🔶 部分实现：可用但有限制，或只完成其中一部分。
>   - 🧩 预留：数据模型 / 协议已留接口，首版不提供完整功能，不做假 UI。
>   - ❌ 无：明确不提供。
> - 标“—”表示未核实，不等于没有。

## 一句话定位

| 产品 | 定位 |
| --- | --- |
| **Freeshell** | iOS 原生 SSH 客户端：把 FinalShell 式的服务器监控面板 + Termius 式的主机管理搬到 iPhone / iPad，免费、无账号、零追踪，带桌面 / 锁屏小组件。 |
| **FinalShell** | 桌面端（Windows / macOS / Linux）SSH + SFTP + 服务器监控一体化工具，中文用户熟悉，监控面板是招牌；没有 iOS 版。 |
| **Termius** | 全平台 SSH 客户端，主机 / 密钥 / 片段经云端保险库跨设备同步，团队协作成熟；没有服务器性能监控面板。 |

## 功能对比矩阵

| 类别 | 功能 | Freeshell | FinalShell | Termius |
| --- | --- | --- | --- | --- |
| 平台 | iPhone / iPad（iOS） | ✅ iOS 14+ | ❌ 无 iOS 版 | ✅ |
| 平台 | Android | ❌ | ❌ | ✅ |
| 平台 | Windows / macOS / Linux 桌面 | ❌ 首版仅 iOS | ✅ 三平台 | ✅ 三平台 |
| 主机管理 | 分组 / 标签 / 收藏 / 搜索 | ✅ 分组 + 标签 + 收藏 | ✅ 分组管理 | ✅ 分组 + 标签 |
| 主机管理 | 身份（Identity）与密钥独立管理 | ✅ 身份 / 密钥与主机解耦，私钥只存 Keychain | 🔶 密钥随连接配置 | ✅ 密钥独立管理 |
| 主机管理 | `~/.ssh/config` 导入解析 | ✅ | — | ✅ |
| 主机管理 | 启动命令 / 默认目录 / tmux 会话 | ✅ 每主机可配 | 🔶 | ✅ 启动片段 |
| 认证 | 密码 / 私钥登录 | ✅ | ✅ | ✅ |
| 认证 | 主机指纹校验（known_hosts） | ✅ 首次确认 + 后续核对 | ✅ | ✅ |
| 认证 | 键盘交互 2FA（keyboard-interactive） | 🧩 暂不支持：Citadel 0.9.2 / swift-nio-ssh 0.3.2 无此认证接口，UI 明确禁用 | — | ✅ |
| 认证 | SSH Agent 转发 | 🧩 预留，首版不承诺可用 | — | ✅ |
| 认证 | 硬件密钥 / SSH 证书 | ❌ 首版无 | — | ✅ |
| 终端 | 终端模拟（xterm / VT100） | ✅ SwiftTerm 1.21.0 | ✅ | ✅ |
| 终端 | 主题 / 字号等外观 | ✅ 每主机主题 | ✅ 专业版含背景图等 | ✅ |
| 终端 | Mosh | 🧩 预留：只留协议与占位类型，不做假 UI | ❌ | ✅ |
| 终端 | Telnet / 串口 | ❌ | 🔶 含 Windows 远程桌面（RDP） | ✅ Telnet / 串口 |
| 监控 | CPU / 内存 / Swap / 磁盘 / 网络 / 负载 / 运行时长 | ✅ 采样脚本读取，无需服务端装 agent | ✅ 招牌功能，实时曲线 | ❌ 无服务器指标面板 |
| 监控 | 每核 CPU / 进程列表 | ✅ | ✅ 进程管理（高级版更细） | ❌ |
| 监控 | Docker 容器 / systemd 服务 / 监听端口 | ✅ 采样展示 | 🔶 进程 / 网络连接为主 | ❌ |
| 监控 | 延迟 / 路由等网络诊断 | 🔶 基础延迟测量 | ✅ ping 延迟丢包、路由追踪等（部分为高级版） | ❌ |
| SFTP | 文件浏览 / 上传 / 下载 / 改名 / 删除 / 建目录 | ✅ | ✅ 与终端同屏、目录联动 | ✅ |
| SFTP | rz/sz（ZMODEM） | ❌ | ✅ | ❌ |
| 转发 | 本地转发（-L） | ✅ | ✅ SSH 隧道 | ✅ |
| 转发 | 动态转发 / SOCKS（-D） | ✅ | ✅ SSH 隧道 | ✅ |
| 转发 | 远程转发（-R） | 🧩 预留：规则模型已留 `remote` 类型，执行待补 | ✅ SSH 隧道 | ✅ |
| 跳板 | 跳板机（ProxyJump 等价） | ✅ 单级跳板（多级链待补） | 🔶 可经代理 / 跳板配置 | ✅ 主机链（host chain） |
| 代理 | SOCKS5 / HTTP 前置代理 | ✅ 每主机可配 | ✅ 另有官方海外加速服务 | ✅ |
| 片段 | 命令片段（Snippets）/ 快速命令 | ✅ 分组管理 | ✅ 快速命令 | ✅ |
| 片段 | 变量占位（如 `{{name}}`） | ✅ | — | 🔶 片段自动化为 Pro 功能 |
| 同步 | 跨设备同步 | 🔶 部分：本地加密导出 / 导入（AES-GCM + 强 KDF），无账号云同步 | 💰 云同步 ¥49/年，本地加密后上传 | 💰 Pro 云端保险库，端到端加密 |
| 同步 | 团队共享保险库 | ❌ | ❌ | 💰 Team / Business 版 |
| 小组件 | iOS 桌面小组件（小 / 中 / 大） | ✅ 服务器状态信息面板 | ❌ 无 iOS 版 | ❌ 无监控小组件 |
| 小组件 | 锁屏小组件（iOS 16+） | ✅ 圆形 / 矩形 / 单行 | ❌ | 🔶 有连接状态 Live Activity，非指标面板 |
| 小组件 | 数据新鲜度标注 | ✅ 显示更新时间，超 30 分钟标注过期，不假装实时 | — | — |
| 收费 | 基础功能 | ✅ 免费 | ✅ 免费（SSH / SFTP / 监控核心功能） | ✅ Starter 免费（SSH / SFTP / 转发 / 跳板等） |
| 收费 | 付费点 | 无订阅、无付费墙（以发布为准） | 高级版 ¥35 一次性、专业版 ¥128 一次性、云同步 ¥49/年 | Pro 约 US$10/月（年付；App Store 约 US$119/年），Team / Business 更高；主要卖点是同步与片段自动化 |
| 隐私 | 账号要求 | ✅ 无账号 | ✅ 基础功能无账号（同步需账号） | 🔶 本地可用，同步需账号 |
| 隐私 | 追踪 / 分析 | ✅ 零追踪，凭据不进日志 | — | — |
| 语言 | 界面语言 | ✅ 简体中文 + English，默认跟随系统 | 中文为主 | 英文为主 |

## Freeshell 的取舍（诚实版）

**相对 FinalShell**

- 补上了它缺的 iOS：监控面板、SFTP、主机管理都在手机上，另加桌面 / 锁屏小组件。
- 监控深度不如 FinalShell 多年打磨的桌面面板（实时曲线、网络连接归属、路由追踪等），Freeshell 是采样快照式展示。
- 没有 FinalShell 的官方海外加速服务，也没有 RDP、rz/sz。

**相对 Termius**

- 有 Termius 没有的服务器监控与指标小组件；免费且无账号，不为同步付订阅费。
- 平台覆盖远不如 Termius（首版只有 iOS），没有云端保险库与团队共享，跨设备靠加密导出 / 导入。
- Mosh、Agent 转发、硬件密钥、远程转发等 Termius 已成熟的能力，Freeshell 首版为部分实现或预留（见矩阵标注），重度依赖这些功能的用户应优先选 Termius。

**适合谁**：主要在 iPhone / iPad 上管自己的几台 Linux 服务器、想随时看 CPU / 内存 / 磁盘 / 网络状态、又不想为同步订阅付费的用户。

## 开源参考与许可证说明

Freeshell 的实际第三方依赖只有两个，均锁定版本并保留其许可证声明；其余项目仅借鉴架构与交互思路，**不复制其代码**。

| 项目 | 版本 / 许可证 | 与 Freeshell 的关系 |
| --- | --- | --- |
| [Citadel](https://github.com/orlandos-nl/Citadel) | 0.9.2（精确锁定）· MIT | **实际依赖**：纯 Swift SSH 客户端库。锁定 0.9.2 是因为其最新主线已升至 iOS 17，而 Freeshell 最低支持 iOS 14。 |
| [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) | 1.21.0（精确锁定）· MIT | **实际依赖**：xterm / VT100 终端模拟。 |
| [Pockterm](https://github.com/jhancock1975/pockterm) | Apache-2.0 | 仅参考：iOS 上 Citadel + SwiftTerm 的组合方式与无账号 / 无追踪的产品取向，未复制代码。 |
| term.it | MIT | 仅参考：iOS SSH 客户端的会话与界面组织，未复制代码。 |
| ShinobiTerm | MIT | 仅参考：tmux 会话一键连接等交互思路，未复制代码。 |

说明：

- MIT 与 Apache-2.0 均允许商业使用与再分发，前提是保留版权与许可证声明；Apache-2.0 另含专利授权与 NOTICE 要求。Freeshell 发布时应在应用内或仓库中附第三方许可证清单（Third-Party Notices），覆盖 Citadel / SwiftTerm 及其传递依赖（如 swift-nio-ssh、swift-nio 等 Apache-2.0 组件），以实际依赖树为准逐项核对。
- “仅参考”的项目未引入其源码，因此不产生代码层面的许可证义务；此处列出是为致谢与可追溯。
- FinalShell 与 Termius 为闭源商业产品，本文仅作功能层面的公开资料对比，不涉及对其代码或素材的任何使用。

## 资料来源（2026-12-28 核对）

- FinalShell 价格与版本：<http://mobilestalk.net/software/finalshell/>、<https://conchshell.app/finalshell-alternative/>
- Termius 价格与免费 / Pro 功能划分：<https://asepalazhari.com/blog/termius-free-vs-pro-pricing>、<https://myxterm.org/termius-pro-free>、<https://serverchime.app/compare/serverchime-vs-termius>
- Pockterm 许可证：<https://github.com/jhancock1975/pockterm>
- SwiftTerm 许可证：<https://migueldeicaza.github.io/SwiftTerm/documentation/swiftterm/>
