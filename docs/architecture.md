# Freeshell 架构与接口

## 分层

```
Freeshell (App, SwiftUI, iOS 14+)
├── App/        入口、根 Tab、应用锁、隐私遮罩、深链
├── Core/       SSH 传输实现、会话、监控采样、SFTP、转发、同步导出、Keychain、语言管理
└── Features/   主机 / 终端 / 文件 / 监控 / 片段密钥 / 设置 界面

FreeshellWidget (WidgetKit 扩展, iOS 14+)
└── 只读 App Group 快照渲染信息面板，绝不发起 SSH

Packages/FreeshellKit (无第三方依赖, iOS 14 / macOS 11)
├── Models          HostProfile / IdentityProfile / KeyProfile / Snippet /
│                   KnownHost / ForwardRule / ProxyConfig / MonitorSnapshot /
│                   WidgetSnapshot 等 Codable 模型（解码容错，旧数据可升级）
├── Protocols       SSHTransport / HostStore / CredentialStore / MonitorProvider /
│                   SyncProvider / SnippetEngine / ForwardingService 等协议
├── SSHConfigParser ~/.ssh/config 解析（含通配符块默认值合并）
├── MonitorParser   采样脚本输出解析（CPU 双采样差值、网络速率差值）
├── CryptoBox       AES-GCM + PBKDF2 加密导出包
├── WidgetSnapshotStore  App Group 快照读写（不可用时降级 Documents）
├── AltStoreSource  AltStore 标准源 JSON 生成
└── Formatting      字节 / 速率 / 时长 / 百分比本地化格式化
```

设计原则：Kit 不依赖 Citadel/SwiftTerm/UI，模型与解析逻辑可独立单测
（`Packages/FreeshellKit/Tests`）；App 层负责把协议落到真实实现，
每个协议都有真实调用方，不是空壳。

## 关键实现

- **SSH**：Citadel 0.9.2（锁定版本，iOS 14）。密码 / Ed25519 / RSA / ECDSA
  认证；跳板机与 SOCKS5/HTTP 代理先用 SwiftNIO 建通道，再
  `SSHClient.connect(on:)` 在通道上握手；本地/动态转发用 NIO
  `ServerBootstrap` 监听并桥接到 direct-tcpip 通道。
- **主机指纹**：自定义 `NIOSSHClientServerAuthenticationDelegate` 做 TOFU，
  指纹为公钥 blob 的 SHA256（base64 去填充），与 OpenSSH 显示一致。
- **终端**：SwiftTerm 1.21.0 `TerminalView` 经 `UIViewRepresentable` 嵌入，
  自带键盘条；会话输出缓冲 512 KiB，视图重建时回放。
- **监控**：SSH exec 通道周期执行只读采样脚本（读 `/proc/stat` 双采样、
  `/proc/meminfo`、`/proc/net/dev`、`df`、`ps`、docker、systemctl、`ss`），
  输出分段 `KEY=VALUE`，Kit 的 MonitorParser 解析；服务器零安装。
- **小组件**：主 App 采样后写 `WidgetSnapshot` 到 App Group
  `group.com.sngxpro3.freeshell`，扩展只读渲染；快照超 30 分钟标注过期。
- **存储**：配置 JSON 存 Documents（iOS 14 无 SwiftData）；凭据只存
  Keychain。加密导出 = JSON → AES-GCM，密钥 PBKDF2-HMAC-SHA256 派生。
- **多语言**：`zh-Hans.lproj` / `en.lproj` Localizable.strings +
  LanguageManager 自定义 bundle 查找，设置里切换立即生效；
  小组件与权限文案走系统本地化（InfoPlist.strings）。
- **兼容**：最低 iOS 14.0。禁用 NavigationStack / SwiftData / Observation；
  App Intents（iOS 16+）、锁屏小组件（iOS 16+）、containerBackground
  （iOS 17+）全部版本门控。

## 预留接口（首版未完整实现，如实标注）

| 接口 | 状态 | 原因 / 后续 |
| --- | --- | --- |
| Mosh Transport | 🧩 预留 | `TransportKind.mosh` 与 SSHTransport 协议已留，无假 UI |
| 键盘交互 2FA | 🧩 预留 | Citadel 0.9.2 / swift-nio-ssh 0.3.2 未实现 keyboard-interactive |
| 远程转发 (-R) | 🧩 预留 | Citadel 未暴露 tcpip-forward 全局请求；规则模型已含 remote 类型，界面明确禁用 |
| Agent 转发 | 🧩 预留 | swift-nio-ssh 0.3.2 无 auth-agent 通道类型 |
| SFTP 断点续传 | ✅ 已实现 | 下载按本地字节、上传按远端大小续传，队列可暂停/恢复/取消 |
| ECDSA OpenSSH 私钥导入 | 🔶 部分 | PEM P-256 可用；OpenSSH 格式解析缺失 |
| RSA PEM 私钥导入 | 🔶 部分 | OpenSSH 格式可用；PEM 直导未实现 |
| 交互小组件按钮 | 🧩 预留 | iOS 17+；扩展内假刷新无意义，等主 App 后台采样入口 |

## 构建

- 工程由 XcodeGen 从 `project.yml` 生成，不手写 pbxproj，不提交生成物。
- CI：`.github/workflows/build-ios.yml`，runner 锁定 `macos-26`
  （Xcode 26 系列可编译 iOS 14 目标；Xcode 27 起部署目标下限抬到 iOS 15，
  故不用 xcode-27 runner）。产物为未签名 IPA + SHA256，发布到 Release。
- 依赖锁定：Citadel exact 0.9.2、SwiftTerm exact 1.21.0
  （两者均声明 iOS 14；Citadel main 已抬到 iOS 17，升级需同步抬最低版本）。

## 安全边界

- 凭据只进 Keychain，不进配置文件、不进日志、不进同步明文
  （同步/导出均为 AES-GCM 密文包）。
- 小组件扩展不持有任何凭据，只读指标快照。
- 仓库与日志不含任何真实服务器地址、密码或令牌；示例一律用 example.com。
