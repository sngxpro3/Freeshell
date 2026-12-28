<div align="center">

简体中文 | [English](README.en.md)

<img src="docs/icon.png" width="128" alt="Freeshell 图标">

# Freeshell

**免费、本地优先的 iOS SSH 客户端：主机管理、终端、SFTP、监控面板、小组件，一次到位**

无账号 · 无订阅 · 无追踪 · 服务器数量不限 · iOS 14+

![Version](https://img.shields.io/github/v/release/sngxpro3/Freeshell?style=for-the-badge)
![Platform](https://img.shields.io/badge/Platform-iOS%2014.0%2B-blue?style=for-the-badge)
![License](https://img.shields.io/badge/License-Apache--2.0-green?style=for-the-badge)
![Stars](https://img.shields.io/github/stars/sngxpro3/Freeshell?style=for-the-badge)

**当前版本 v1.0.1 (2)** · 开发者：公众号少年歌行pro

📣 Telegram 频道 [@sngxpost](https://t.me/sngxpost) — 新版本与更新通知

</div>

## 📖 目录

- [✨ 功能总表](#-功能总表)
- [🖥️ 主机管理](#️-主机管理)
- [🔑 身份与密钥](#-身份与密钥)
- [⌨️ 终端](#️-终端)
- [📁 SFTP 文件](#-sftp-文件)
- [📊 监控面板](#-监控面板)
- [🔀 转发与代理](#-转发与代理)
- [🧩 小组件与快捷指令](#-小组件与快捷指令)
- [🔄 备份与同步](#-备份与同步)
- [🛡️ 安全与隐私](#️-安全与隐私)
- [🌐 多语言](#-多语言)
- [🚀 用法](#-用法)
- [📦 安装说明](#-安装说明)
- [📝 更新日志](#-更新日志)
- [🙏 致谢与上游参考](#-致谢与上游参考)
- [⚠️ 免责声明](#️-免责声明)

## ✨ 功能总表

状态说明：✅ 已实现 · 🔶 部分实现（有限制） · 🧩 预留（接口已留，首版不提供完整功能）

| 类别 | 功能 | 状态 |
| --- | --- | --- |
| 主机 | 增删改、分组、标签、收藏、最近、搜索、Ping 延迟 | ✅ |
| 主机 | 导入 `~/.ssh/config` | ✅ |
| 主机 | 每主机启动命令 / 默认目录 / tmux 会话 / 主题 | ✅ |
| 认证 | 密码、Ed25519 / RSA / ECDSA 密钥、身份复用 | ✅ |
| 认证 | 应用内生成 Ed25519、导入 OpenSSH/PEM 私钥（含密码短语） | 🔶 ECDSA OpenSSH 格式与 RSA PEM 暂不支持，见下 |
| 认证 | 键盘交互 2FA（keyboard-interactive） | 🧩 Citadel 0.9.2 未实现，已预留 |
| 认证 | 主机指纹 TOFU 保存、变更强警告 | ✅ |
| 终端 | SwiftTerm 引擎、xterm-256color / 真彩色、链接识别、复制粘贴 | ✅ |
| 终端 | 键盘条 Esc/Ctrl/Alt/Tab/方向键/Home/End/PgUp/PgDn | ✅ |
| 终端 | 多会话、字号、5 套主题、保持常亮、中文输入法 | ✅ |
| 终端 | 断线自动重连退避、保活、自动 attach tmux | ✅ |
| 终端 | Mosh | 🧩 只预留 Transport 接口，不做假 UI |
| SFTP | 浏览、上传下载（Files/iCloud）、新建/重命名/删除、chmod | ✅ |
| SFTP | 文本编辑、日志/文本预览、传输队列进度 | ✅ |
| SFTP | 断点续传 | 🧩 预留 |
| 监控 | CPU 总/每核、内存/Swap、磁盘、网络速率、负载、运行时长 | ✅ |
| 监控 | 进程、Docker 容器启停重启、systemd 服务、监听端口 | ✅ |
| 转发 | 本地转发、动态 SOCKS5 转发 | ✅ |
| 转发 | 远程转发、Agent 转发 | 🧩 Citadel 0.9.2 未暴露接口，已预留 |
| 网络 | 跳板机链、SOCKS5 / HTTP 前置代理 | ✅ |
| 效率 | 命令片段带变量、多主机批量执行 | ✅ |
| 效率 | Shortcuts / App Intents（iOS 16+）、`freeshell://` 深链 | ✅ |
| 小组件 | 小/中/大信息面板、锁屏小组件（iOS 16+） | ✅ |
| 同步 | 加密导出/导入（AES-GCM + PBKDF2） | ✅ |
| 同步 | WebDAV / iCloud 加密同步 | ✅ |
| 安全 | 应用锁 Face ID / PIN、后台隐私遮罩、剪贴板自动清理 | ✅ |
| 语言 | 简体中文 + English，默认跟随系统，设置里可切换 | ✅ |

## 🖥️ 主机管理

- 主机不限数量；分组、标签、收藏、最近连接、搜索排序、逐台或全部 Ping（TCP 连接计时）测延迟。
- 一键导入 `~/.ssh/config`（Host / HostName / Port / User / IdentityFile / ProxyJump 解析，重复自动跳过）。
- 每台主机可单独设置启动命令、默认目录、tmux 会话名、终端主题、是否开启监控采样。
- 适配所有 iPhone 尺寸与 Duo 折叠形态：横竖屏、安全区、Dynamic Type、折叠展开时终端尺寸自动重算。

## 🔑 身份与密钥

- 三种认证：密码、密钥、身份（Identity）复用——身份把用户名与密码/密钥绑定，多台主机共用。
- 应用内生成 Ed25519 密钥对，公钥一键复制，贴到服务器 `~/.ssh/authorized_keys` 即可免密登录。
- 导入私钥：OpenSSH 格式 Ed25519 / RSA（含密码短语，bcrypt KDF + AES-CTR 解密）、PEM 格式 ECDSA P-256。ECDSA 的 OpenSSH 格式与 RSA 的 PEM 格式受 Citadel 0.9.2 限制暂不支持，导入时会明确报错，不会静默失败。
- 键盘交互 2FA：Citadel 0.9.2 未实现 keyboard-interactive，只开键盘交互的服务器暂时登不上；接口已预留，后续补齐。
- 凭据只存 iOS Keychain（本机、首次解锁后可用），配置文件里只有元数据；可选 Face ID 应用锁保护。
- 主机指纹 TOFU：首次连接弹出指纹确认，之后每次核对；指纹变更强警告，必须手动确认才放行，绝不静默接受。

## ⌨️ 终端

- SwiftTerm 1.21.0 引擎：xterm-256color、真彩色、回滚、链接点按打开、OSC52 复制。
- 自带键盘条：Esc、Ctrl（粘滞）、Alt（粘滞）、Tab、方向键、Home/End、PgUp/PgDn、C-c/C-d/C-z/C-l、常用符号、粘贴。
- 多会话：多台主机同时连，会话页切换，滑动关闭。
- 字号可调，5 套主题（午夜 / Dracula / Solarized / 纸面 / Matrix），可保持屏幕常亮。
- 断线自动重连（指数退避，最多 8 次）、30 秒保活、网络切换感知；配置了 tmux 会话名时连接后自动 attach，切后台被系统挂起回来也能接上原会话。
- iOS 限制说明：App 切后台后系统会挂起进程，SSH 连接无法长期保持，这是 iOS 平台限制；tmux + 自动重连是标准解法。Mosh 只预留了 Transport 接口，首版不宣称支持。

## 📁 SFTP 文件

- 浏览目录、进入/返回、刷新；上传对接 Files / iCloud，下载后走系统分享保存。
- 新建文件夹、重命名、删除（目录递归删除）、chmod 改权限。
- 文本/日志文件直接预览与在线编辑保存；大文件分块传输带进度与队列状态。
- 断点续传暂未实现（接口预留），大文件请在稳定网络下传输。

## 📊 监控面板

FinalShell 式的服务器状态面板，搬到手机上：

- CPU 总占用与每核占用、内存 / Swap、磁盘、网络上下行速率、负载、运行时长、进程数。
- 进程列表（按 CPU 排序）、Docker 容器状态与启动/停止/重启、systemd 服务状态与操作、监听端口。
- 实现方式：SSH exec 通道定时采样，服务器上执行一段只读脚本读 `/proc` 等系统信息，**服务器零安装**，不需要装 agent。先支持 Linux，非 Linux 或缺命令时优雅降级（对应区块不显示）。
- 采样间隔可在设置里调（1–10 秒）；每次采样同时写入小组件快照。

## 🔀 转发与代理

- 本地转发（-L）与动态 SOCKS5 转发（-D）：在编辑主机里添加规则，详情页一键启停，连接期间有效。
- 跳板机链：每台主机可指定跳板机，可多级串联（自动检测成环）。
- 前置代理：SOCKS5（含账号密码）与 HTTP CONNECT（含 Basic 认证）均可，代理密码存 Keychain。
- 远程转发（-R）与 Agent 转发：Citadel 0.9.2 未暴露 tcpip-forward 与 auth-agent 通道，首版明确标注不支持，规则模型与接口已预留，后续版本补齐；界面里不会假装可用。

## 🧩 小组件与快捷指令

- 桌面小组件做信息面板（参考 Scripting 数据面板思路）：小/中/大三种尺寸，显示主机名、在线状态、CPU / 内存 / 磁盘进度、网络速率、负载、运行时长、更新时间；中/大尺寸可多台主机同屏。
- 锁屏小组件（iOS 16+）：圆形 / 矩形 / 单行。点按小组件深链 `freeshell://host/<id>` 直达对应主机。
- 小组件不直连 SSH：主 App 采样后把快照写入 App Group 共享容器，扩展只读快照；快照超过 30 分钟明确标注过期，不假装实时。自签环境若 App Group entitlement 被签名工具改掉，小组件会显示降级占位，重新签名时保留 App Group 即可恢复。
- Shortcuts / App Intents（iOS 16+）：「打开 Freeshell」「服务器状态」两个快捷指令，标题中英双语。
- 交互式小组件按钮（iOS 17+）首版不做假刷新，只做深链；原因见源码注释。

## 🔄 备份与同步

- 加密导出/导入：全部配置（可选含密码与私钥）打包后 AES-GCM 加密，密钥由密码经 PBKDF2 强 KDF 派生；导入可合并或全覆盖。
- WebDAV 同步：把加密包传到你自己的 WebDAV，服务器上只有密文。
- iCloud 同步：经 iCloud 键值存储同步加密包（体积受限，配置过大时提示改用 WebDAV）。
- AltStore 源导出：设置里可导出 AltStore 标准源 JSON。
- 没有账号体系，也没有官方服务器：同步走你自己的存储。

## 🛡️ 安全与隐私

- 无账号、无订阅、无统计 SDK、无追踪；隐私清单声明零数据收集。
- 密码、私钥、密码短语、代理密码、PIN 哈希只存 Keychain；日志不记录任何凭据。
- 应用锁（Face ID / Touch ID / PIN）、切后台隐私遮罩、剪贴板自动清理（可选 30/60/300 秒）。
- 加密导出密码至少 8 位；包含凭据的导出包请当作私钥文件保管。

## 🌐 多语言

- 起手即双语：简体中文（zh-Hans）+ English，覆盖全部 UI 文案、错误提示、小组件、快捷指令标题与权限说明；终端输出本身不翻译。
- 默认跟随系统语言；设置 → 语言可手动切换，立即生效。
- iOS 14 兼容实现：`zh-Hans.lproj` / `en.lproj` 的 Localizable.strings + 自定义 bundle 查找，不用高版本本地化 API。

## 🚀 用法

1. 安装后点右上角 + 添加主机：填名称、地址、端口、用户名，选密码或密钥认证。
2. 首次连接核对主机指纹，确认无误点「信任并连接」。
3. 点主机行直接进终端；长按可编辑、收藏、测延迟、复制、删除。
4. 主机详情里分「终端 / 文件 / 监控 / 转发」四页；会话页管理多个同时连接。
5. 片段页管理常用命令，支持 `{{变量}}` 占位与多主机批量执行。
6. 设置里生成/导入密钥、开应用锁、切语言、加密备份与同步。

## 📦 安装说明

- 系统要求：**iOS 14.0 及以上**（iPhone / iPad）。最低版本依据：Citadel 0.9.2 与 SwiftTerm 1.21.0 均声明 iOS 14，GitHub Actions 以 Xcode 26 系列工具链编译 iOS 14 目标；注意未来 Xcode 27 起不再支持低于 iOS 15 的部署目标，届时最低版本会被迫抬到 15。
- Release 提供**未签名 IPA**（`Freeshell.ipa` + SHA256 校验文件），需自行签名安装：AltStore / SideStore / TrollStore（视系统版本）/ 开发者证书均可。免费 Apple ID 签名 7 天过期需重签，付费开发者证书一年。
- 签名时请尽量保留 App Group（`group.com.sngxpro3.freeshell`）与 Keychain 共享组，否则小组件快照与部分凭据共享会降级（App 本体功能不受影响）。
- 也可以从源码构建：`brew install xcodegen && xcodegen generate` 后用 Xcode 打开 `Freeshell.xcodeproj`，或直接看 `.github/workflows/build-ios.yml` 的 CI 流程。

### 实机测试清单

- [ ] 签名安装成功，图标与启动屏正常
- [ ] 添加主机，密码登录成功，首次指纹确认弹窗正常
- [ ] 生成 Ed25519 密钥，公钥贴到服务器后密钥登录成功
- [ ] vim / htop / tmux 显示与按键正常，键盘条 Ctrl/方向键可用，中文输入法组合输入正常
- [ ] SFTP 浏览、上传、下载、编辑文本、chmod 正常
- [ ] 监控面板数据刷新，Docker/systemd 操作正常
- [ ] 添加小组件，显示最近采样主机，点按深链进对应主机
- [ ] 切后台再回来、断网重连、tmux 自动 attach 正常
- [ ] 设置里切换中英文，界面立即生效
- [ ] 加密导出后删除主机，再导入恢复正常

## 📝 更新日志

### v1.0.1 (2) — 2026-12-28

- 修复桌面图标不显示：AppIcon 改为 iPhone/iPad 全尺寸标准配置。
- 修复首次连接主机指纹信任流程：连接成功前不再自动跳到会话页，终端横幅与主机详情页提供「信任并连接」，指纹变更强警告；自动重连遇到未确认指纹会停下等确认，不再循环。
- 修复设置页「导出 AltStore 源」：版本号/build 跟随 App，下载地址按版本生成，文件大小未知时省略；按钮下新增分享说明小字。

### v1.0.0 (1) — 2026-12-28

- 首版发布：主机管理、身份密钥、终端、多会话、断线重连、SFTP、监控面板、本地/动态转发、跳板机、SOCKS5/HTTP 代理、命令片段与批量执行、小组件信息面板、快捷指令、加密备份、WebDAV/iCloud 同步、应用锁、中英双语。
- 最低 iOS 14.0；未签名 IPA 需自签。

## 🙏 致谢与上游参考

- [Citadel](https://github.com/orlandos-nl/Citadel) 0.9.2 — Swift SSH 客户端（MIT），含 OpenBSD Blowfish/bcrypt 组件（BSD/ISC）。
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) 1.21.0 — 终端模拟引擎（MIT）。
- [SwiftNIO](https://github.com/apple/swift-nio) / [swift-nio-ssh](https://github.com/Joannis/swift-nio-ssh)、[swift-crypto](https://github.com/apple/swift-crypto)、[swift-log](https://github.com/apple/swift-log)（Apache-2.0）；[BigInt](https://github.com/attaswift/BigInt)、ColorizeSwift（MIT）。完整署名见 [NOTICE](NOTICE)。
- 架构参考（未复制代码）：Pockterm（Apache-2.0）、term.it（MIT）、ShinobiTerm（MIT）。
- 功能对比参考 FinalShell 与 Termius，矩阵见 [docs/comparison.md](docs/comparison.md)；架构与接口说明见 [docs/architecture.md](docs/architecture.md)。

## ⚠️ 免责声明

- Freeshell 是个人开发的开源工具，按 Apache-2.0 许可证「按原样」提供，不提供任何担保。
- 请只连接你有权访问的服务器；因使用本软件造成的服务器数据丢失、账号封禁等后果由使用者自行承担。
- 凭据安全依赖你的设备与签名方式：设备丢失、越狱环境、来历不明的重签包都可能导致凭据泄露，请从本仓库 Release 获取 IPA 并核对 SHA256。
- FinalShell、Termius 等名称仅用于功能对比说明，商标归其各自权利人所有，与本项目无隶属关系。
