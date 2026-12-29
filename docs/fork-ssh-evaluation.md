# Fork SSH 库立项评估：Citadel / swift-nio-ssh

> 评估日期：2026-12-29。本文只做立项评估，不含实现代码。
> 评估对象：Freeshell（iOS 14+）当前锁定的 Citadel 0.9.2 与其依赖的
> swift-nio-ssh 0.3.2（Joannis fork，下文称 NIOSSH）。
> 待补四项：键盘交互式 2FA（RFC 4256）、远程转发 -R（`tcpip-forward`）、
> Agent 转发（`auth-agent-req@openssh.com`）、RSA PEM / ECDSA OpenSSH 私钥认证。

## 0. 结论先行

**有条件立项，且不要一上来双 fork。**

1. **Fork Citadel：值得，且是四项的共同前置。** RSA PEM、ECDSA OpenSSH
   两项大概率只动 Citadel（甚至可先在 App 层解析转换验证），远程转发 -R
   大概率也只需 Citadel 暴露已有原语——Apple 上游 NIOSSH 本就支持
   direct/reverse TCP 转发与 global request，缺的是 Citadel 0.9.2 的
   封装出口，不是协议本身。
2. **Fork swift-nio-ssh：只为键盘交互 2FA 与 Agent 转发才成立。**
   这两项是协议状态机 / 通道类型层面的结构性缺失，delegate 绕不过去。
   其中 2FA 是「登不上服务器」的硬阻断，价值最高；Agent 转发是
   「能登上、少个便利功能」，且把私钥签名权暴露给远端，安全面最大，
   应最后做、甚至先验证需求再决定做不做。
3. **不要借 fork 之机升级到 Citadel main。** main 已抬到 iOS 17 /
   macOS 14（见 §2），与 Freeshell 的 iOS 14 下限直接冲突。fork 的
   基线必须是 0.9.2 / 0.3.2 这条旧线，上游新修复只能 cherry-pick，
   不能整体合并。这是本项目最核心的长期成本，立项时就要认账。
4. 总工作量估算 **约 29–48 人日**（含测试与 App 集成，单人熟悉
   SwiftNIO 的开发者；分项见 §3），外加每年约 **4–10 人日**的
   上游同步与安全跟踪成本（§4）。若只做前三期（密钥 + -R + 2FA），
   约 19–32 人日即可拿到绝大部分用户价值。

推荐分期：**P0 探针 → P1 密钥格式 → P2 远程转发 → P3 键盘交互 2FA →
P4 Agent 转发（需求门控）**，理由见 §8。

---

## 1. 现状证据（本地仓库）

以下均可在当前仓库直接核查，说明四项缺口已被如实标注、且模型/UI 已预留，
fork 补齐后不需要推翻现有结构：

| 证据 | 位置 | 说明 |
| --- | --- | --- |
| 依赖锁定 | `project.yml` | Citadel `exactVersion: 0.9.2`，部署目标 iOS 14.0 |
| 预留接口表 | `docs/architecture.md` | 2FA / -R / Agent 三项标「🧩 预留」并注明原因；ECDSA OpenSSH、RSA PEM 标「🔶 部分」；且注明 Citadel main 已抬 iOS 17 |
| 转发禁用点 | `Freeshell/Core/Forwarding.swift` 文件头注释 + `case "remote"` 抛 `unsupported` | -L / -D 已实现（含流量统计与双向 glue），-R 明确报错不做假 UI；Agent 注明 NIOSSH 0.3.2 无 auth-agent 通道 |
| 密钥认证分发 | `Freeshell/Core/SSHTransport.swift` `CredentialResolver.authMethod` | Ed25519 走 `Curve25519.Signing.PrivateKey(sshEd25519:)`、RSA 走 `Insecure.RSA.PrivateKey(sshRsa:)`（均为 OpenSSH 格式）；ECDSA 只尝试 `P256.Signing.PrivateKey(pemRepresentation:)`，失败即抛「ECDSA OpenSSH 不支持」；RSA PEM 无入口 |
| 导入侧 | `Freeshell/Features/SnippetsKeysView.swift`、`Packages/FreeshellKit/.../PrivateKeyPublicExtractor.swift` | RSA PEM / ECDSA OpenSSH 已能导入并提取公钥与指纹（不解密私钥本体），只差认证这一步——说明用户确实会拿这类密钥来，需求不是假设的 |
| UI 禁用文案 | `zh-Hans.lproj` / `en.lproj` Localizable.strings：`host.auth.2fa.note`、`forward.remote.unsupported`、`settings.dependency.{2fa,agent,remote}`、`credential.ecdsa.openssh` | 四项均有中英双语文案明确禁用，补齐后改文案即可，不必新做信息架构 |
| 对外口径 | `README.md` / `README.en.md`、`docs/comparison.md` | 2FA 记为「认证方法、消息类型与状态机四处均无支持，自定义 delegate 也绕不过去；真支持需 fork 补丁 SSH 库，列入后续评估」——本文即该评估 |
| 许可证清单 | `NOTICE`、设置页许可证行 | Citadel MIT（含 OpenBSD Blowfish/bcrypt 的 BSD/ISC 组件）、NIOSSH/SwiftNIO/swift-crypto/swift-log Apache-2.0、BigInt/ColorizeSwift MIT，已有署名基础 |

两个对估算有利的现状：

- **转发数据面已就绪**：-L/-D 的监听、glue、计数、失败原因展示都在
  `Forwarding.swift`，-R 只缺控制面（global request + 入站通道接入），
  数据面可复用同一套 glue/统计。
- **连接装配集中**：认证方法由 `CredentialResolver` 一处产出
  `SSHAuthenticationMethod`，跳板/代理/直连三条路径共用。2FA 的
  prompt 回调、Agent 的会话级请求都要穿过这一层，改动面可控，
  但也意味着这两项必须同时改 Citadel 的连接 API 形状（见 §3）。

## 2. 上游现状（2026-12-29 联网核查）

### 2.1 Citadel（orlandos-nl/Citadel）

- 0.9.2 时代的 `Package.swift`：平台 macOS 12 / **iOS 14**，
  依赖 swift-nio-ssh `0.3.2..<0.4.0`、swift-crypto `1.0.0..<2.1.0`、
  swift-log、BigInt；target 结构为 `CCitadelBcrypt`（C，bcrypt KDF）+
  `Citadel`（依赖 NIOSSH、Crypto、`_CryptoExtras`、BigInt、Logging）
  + 示例与测试。RSA 是 Citadel 自研的 `Insecure.RSA`（NIOSSH 上游
  只支持现代原语、无 RSA），OpenSSH 私钥解析在 `OpenSSHKey.swift`，
  认证方法在 `SSHAuthenticationMethod.swift`。
- **main 已分叉远去**：当前 main 的 `Package.swift` 为
  swift-tools 5.9、平台 **macOS 14 / iOS 17**，swift-nio-ssh 换成
  Wellz26 的 fork（`0.3.4..<0.4.0`）、swift-crypto 升到 `from: 3.12.3`、
  swift-nio `from: 2.81.0`。最新发布版约 0.12.1（2026-04）。
  main 的 README 仍只展示密码/公钥认证、direct-tcpip 转发、跳板、SFTP，
  未见 keyboard-interactive、Agent 转发或 -R 的公开 API 说明。
- ECDSA OpenSSH 私钥支持在上游是已知诉求（Issue #115
  「Support OpenSSH key for ECDSA algorithm」），即上游至今未补齐，
  与本地「PEM P-256 可用、OpenSSH 格式缺失」的观察一致。

### 2.2 swift-nio-ssh（Apple 上游与 Joannis fork）

- Apple 上游 README 明示功能集：session 通道全部特性、
  **direct 与 reverse TCP 转发**、Ed25519/ECDSA（P-256/384/521）、
  AES-GCM、x25519、**密码与公钥认证**。即：-R 的协议原语
  （`NIOSSHHandler.sendGlobalRequest`、
  `GlobalRequest.TCPForwardingRequest.listen/cancel`、
  `SSHChannelType.forwardedTCPIP` 入站通道）上游早就存在；
  而 keyboard-interactive 与 Agent 通道不在功能集内。
- 通道类型只有 `session` / `directTCPIP` / `forwardedTCPIP` 三种，
  没有 `auth-agent@openssh.com`；认证方法只有 password / publicKey
  （及 hostbased 占位），没有 keyboard-interactive 的消息类型与
  状态机分支。这与本地 README「四处均无支持」的源码核查结论吻合。
- 版本节奏：上游已到 0.13–0.15 量级、要求 Swift 6.x 工具链
  （0.3.x 对应 Swift 5.2）；其 `Package.swift` 平台声明仍含 iOS 13，
  但工具链与依赖（swift-nio、swift-crypto 新版）早已不是 iOS 14
  时代的组合。Joannis fork 0.3.2 是 Citadel 为 RSA 等自定义算法
  维护的旧分叉——**我们 fork 的对象实际上已经是 fork 的 fork**，
  这决定了同步策略只能是「冻结基线 + 选择性 cherry-pick」（§4）。
- 先例佐证工作量：已有第三方在新版 NIOSSH（0.13.0）上以 vendored
  patch 方式补齐完整 RFC 4256，自述改动 9 个文件、全为增量，
  含消息 60 的上下文解码、info-response（61）、delegate 协议等；
  也有在 0.15.0 上补 RSA 的 fork，自述 8 个文件。说明单项 patch
  是「数个文件、增量为主」的量级，不是重写；但那些先例都基于
  新版上游，代码不能直接搬到 0.3.2，只能借设计。

### 2.3 swift-crypto 依赖

- Citadel 依赖 `Crypto` 与 `_CryptoExtras` 两个产品：前者在 Apple
  平台只是 CryptoKit 的再导出，后者（RSA、AES-CTR/CBC 等
  CryptoKit 没有的原语）会把 BoringSSL/XKCP 实现打进 App，
  与平台无关。`_CryptoExtras` 的下划线即「API 可变、须锁版本」。
- 0.9.2 锁定的 swift-crypto 1.x–2.0 区间与 main 的 3.12.3+ 之间
  隔了多个大版本；fork 期间**不要顺手升级 swift-crypto**，
  否则 RSA/AES 接口与 BoringSSL 安全基线同时变动，评估失效。
  代价是旧 BoringSSL 的安全修复也要靠 cherry-pick 或评估后
  单独升级——这是 §4 维护成本的一部分。

## 3. 分项工作量估算

口径：1 名熟悉 SwiftNIO/Citadel 的开发者；含单元/集成测试与
Freeshell App 侧集成；不含上架审核等待；「人日」为净开发日。
每项先给判定（动哪一层），再给文件范围与估算。

### 3.1 RSA PEM 私钥认证 —— 只动 Citadel（或先 App 层验证）

- 现状：RSA OpenSSH 格式已可认证；PEM（PKCS#1 `RSA PRIVATE KEY`、
  PKCS#8 `PRIVATE KEY`）只能导入看指纹。云厂商发放的 `.pem`
  密钥对正是这一格式，用户面不小。
- 做法：在 Citadel `RSA.swift` / `OpenSSHKey.swift` 旁新增 PEM
  解析入口（如 `Insecure.RSA.PrivateKey(pemRepresentation:decryptionKey:)`），
  DER 解出 n/e/d（及 p/q 等 CRT 参数，现有 Storage 是否支持
  quintuple 需探针确认），构造现有私钥类型；签名算法须走
  RFC 8332 的 `rsa-sha2-256/512` 而非 SHA-1 的 `ssh-rsa`
  （OpenSSH 8.8+ 默认禁用后者），需核查现有 RSA 认证的算法名
  写入是否已正确（线缆消息与签名载荷两处必须一致）。
- 文件范围：Citadel 1–2 个源文件 + 测试；App 侧
  `SSHTransport.swift` 认证分发 1 处 + 导入校验 1 处。
- 估算：**未加密 PEM 2–4 人日**；再支持加密 PEM
  （传统 `DEK-Info` AES/DES 加密、PKCS#8 PBES2）**+2–3 人日**，
  且弱 KDF 的传统加密只做解密兼容、不做新生成。
  建议未加密先行，加密格式看需求反馈再补。

### 3.2 ECDSA OpenSSH 私钥认证 —— 只动 Citadel

- 现状：PEM P-256 可认证；OpenSSH 格式（`openssh-key-v1`，
  现代 ssh-keygen 默认产出）不可。Citadel 已有 OpenSSH 容器
  解析与 bcrypt KDF + AES-CTR 解密（Ed25519/RSA 在用），
  缺的是 ECDSA 私钥段的字段解析（曲线名、公钥点、私钥标量）
  与到 `P256/P384/P521.Signing.PrivateKey` 的构造，
  以及 `SSHAuthenticationMethod` 的 p384/p521 入口
  （本地目前只有 p256）。
- 文件范围：Citadel `OpenSSHKey.swift`、密钥类型检测、
  `SSHAuthenticationMethod.swift`，约 2–3 个源文件 + 测试；
  App 侧认证分发按曲线分发 1 处。
- 估算：**P-256（含口令解密复用）3–5 人日**；顺带
  **P-384/P-521 +1–2 人日**。风险点：私钥标量长度与曲线
  阶数的边界校验、公钥点与私钥不一致的畸形密钥拒绝、
  口令错误与格式错误要可区分（UI 提示不同）。

### 3.3 远程转发 -R —— 大概率只动 Citadel（探针先行）

- 现状：规则模型已有 `remote` 类型、转发管理器 UI 已就绪，
  执行层直接抛 unsupported。Apple NIOSSH 原语齐备
  （global request listen/cancel + forwardedTCPIP 入站通道），
  但 Joannis 0.3.2 是否完整保留、Citadel 0.9.2 的
  `SSHClient` 是否把 `NIOSSHHandler` 与入站子通道初始化
  完全封死，需要 P0 探针实测（§8）。
- 做法（原语存在时）：Citadel 暴露
  `requestRemoteForwarding(host:port:handler:)` 一类 API——
  发 `tcpip-forward` global request、处理成功回复
  （请求端口为 0 时服务器分配端口的回读）、把入站
  forwarded-tcpip 通道按监听端口路由给 App；取消时发
  `cancel-tcpip-forward` 并清理。App 侧把入站通道与本机
  目标连接用现有 glue 胶合，复用统计与失败展示。
- 文件范围：Citadel 客户端会话层 1–2 个源文件 + 测试；
  App 侧 `Forwarding.swift` 的 `remote` 分支与停止/清理路径。
- 估算：**原语齐备 4–7 人日**；若探针发现 0.3.2 的 global
  request 或入站通道有缺口、需连带 patch NIOSSH，
  **8–12 人日**。注意点：绑定地址语义（`GatewayPorts` 由
  服务器决定，客户端请求非回环绑定可能被拒，要如实报错）、
  连接断开时监听的失效与重连不自动恢复、半关闭与背压
  （现有 glue 无背压，-R 场景下远端灌入更易放大，至少要
  做窗口/暂停读取的评估）。

### 3.4 键盘交互式 2FA（RFC 4256）—— 必须 fork NIOSSH + Citadel + UI

- 协议要点：客户端以 `keyboard-interactive` 方法发起
  `SSH_MSG_USERAUTH_REQUEST`（language tag 与 submethods
  均为空串）；服务器回 `SSH_MSG_USERAUTH_INFO_REQUEST`
  （消息号 **60**，与公钥认证的 PK_OK、密码改密的
  PASSWD_CHANGEREQ 共用号码，必须按当前认证上下文解码，
  这是全项最易错的一点）；客户端逐轮收集 prompt
  （含 name/instruction、多 prompt、每 prompt 的 echo 标志）
  后回 `SSH_MSG_USERAUTH_INFO_RESPONSE`（61）。
  还要处理：多轮往返、部分成功（先公钥成功、再要求
  keyboard-interactive 的双因素组合，`partial success`
  标志）、失败时服务器返回的可用方法列表、以及大量服务器
  把密码认证也走 keyboard-interactive 的现实
  （PAM 栈），即「密码登录失败时自动尝试 kbd-int 兜底」
  往往是必需行为而非锦上添花。
- 文件范围：NIOSSH 约 6–9 个源文件（认证方法枚举与
  OptionSet、消息编解码、用户认证状态机、客户端认证
  delegate 协议新增 prompt 回调、配置注入）；Citadel
  `SSHAuthenticationMethod` 与连接 API 新增带 prompt
  回调的认证方式（回调须跨 EventLoop 与主线程，
  带超时与用户取消）；App 侧 prompt 弹窗 UI
  （按 echo 决定明文/密文输入、多 prompt 顺序呈现）、
  主机编辑页启用 2FA 选项、连接诊断分类更新。
- 估算：**8–13 人日**（NIOSSH 5–8、Citadel 1–2、App UI 2–3）。
  测试矩阵是隐形大头：OpenSSH + PAM（TOTP）、纯
  keyboard-interactive 密码、公钥+2FA 双因素、错误验证码
  重试轮次、服务器中途断开、用户取消——需自建 sshd
  测试环境，不能只靠单元测试。安全要求：prompt 文案是
  服务器下发的不可信文本，UI 必须标注目标主机、不得
  把验证码/密码写入日志或持久化、echo=false 的输入
  不得回显与自动填充到错误主机。

### 3.5 Agent 转发（auth-agent-req@openssh.com）—— 必须 fork NIOSSH + Citadel + App 内 Agent

- 协议要点：会话通道打开后、shell/exec/subsystem 执行前，
  客户端在该通道上发 `auth-agent-req@openssh.com`
  通道请求；服务器接受后为该会话建 agent socket，
  远端程序连接时服务器反向打开 `auth-agent@openssh.com`
  通道到客户端，通道内跑 SSH Agent 协议
  （请求身份列表、请求签名等；该协议 2026 年已标准化为
  RFC 9987，含新名 `agent-req` 与旧名并存的说明）。
  iOS 上没有外部 ssh-agent 可转发，所谓 Agent 只能是
  **App 内用 Keychain 私钥实现的签名预言机（signing oracle）**。
- 文件范围：NIOSSH 通道类型与通道请求各加一类
  （约 4–6 个源文件：通道类型枚举、子通道多路复用、
  通道请求编解码、入站通道路由）；Citadel 会话层
  暴露「开 PTY/exec 前先请求 agent 转发」的时序钩子
  （现有 `withPTY` 封装需改造，时序错了服务器直接拒绝）；
  App 侧 Agent 协议服务端（身份列表只暴露用户勾选的
  密钥、签名请求按密钥类型分发 Ed25519/RSA/ECDSA）、
  每主机 opt-in 开关与会话级提示、签名确认策略。
- 估算：**10–16 人日**，且安全设计评审不计在内。
  风险定性见 §6：远端 root（或被攻陷的远端进程）在
  连接存续期间可任意请求签名，等价于把私钥使用权
  临时出借；目的地限制等现代约束扩展实现成本高，
  第一版若做，必须默认关、每主机显式开启、只暴露
  指定密钥、断开即失效，并在 UI 明示风险。
  **这是四项中唯一建议先验证真实需求再立项的。**

### 3.6 汇总

| 期 | 内容 | 动哪层 | 人日 |
| --- | --- | --- | --- |
| P0 | 探针与 fork 基建（§8） | — | 2–3 |
| P1 | RSA PEM（未加密）+ ECDSA OpenSSH（P-256 起） | Citadel | 5–9（加密 PEM / P-384/521 另加） |
| P2 | 远程转发 -R | Citadel（大概率） | 4–7（需 patch NIOSSH 时 8–12） |
| P3 | 键盘交互 2FA | NIOSSH + Citadel + UI | 8–13 |
| P4 | Agent 转发 | NIOSSH + Citadel + App Agent | 10–16 |
| | **合计（全做）** | | **约 29–48**（共享 fork 基建已摊入） |
| | **只做 P0–P3** | | **约 19–32** |

## 4. 上游同步与维护成本

这是 fork 决策的真实价格，须按「长期负债」而非一次性开发看待：

- **基线冻结**：fork 点固定在 Citadel 0.9.2 / NIOSSH 0.3.2。
  Citadel main（iOS 17、Wellz26 的 NIOSSH fork、新版
  swift-crypto）与 Apple NIOSSH 新版（Swift 6 工具链）
  都无法整体合并进来；同步的唯一形态是逐条评估上游提交、
  把安全修复与关键 bugfix **cherry-pick 并适配**到旧基线。
- **补丁纪律**：所有本地改动保持增量、集中、带标记注释，
  维护一份 patch 清单（改了哪些文件、为什么、对应上游
  是否已有等价实现）。改动越侵入状态机核心，cherry-pick
  冲突概率越高——2FA 与 Agent 正是侵入最深的两项，
  这也是它们排在后面的原因之一。
- **安全跟踪**：SSH 是高危面。需定期看 Apple swift-nio /
  swift-nio-ssh / swift-crypto（含 BoringSSL）、Citadel
  的安全公告与提交；vendored/fork 代码不会被 Dependabot
  类工具提醒，漏看即裸奔。建议节奏：每月一次上游巡检
  （约 0.5 人日），有安全修复时立即评估移植
  （单次 0.5–2 人日），每季度一次完整回归
  （sshd 矩阵 + 真机）。年化约 **4–10 人日**，
  且不可中断——中断一年，基线与上游的差距可能大到
  安全修复无法移植，只能被迫抬 iOS 下限整体升级。
- **依赖连带**：swift-nio、swift-crypto、swift-log、BigInt
  的版本被旧基线钉住；其中任何一个出高危漏洞而新版
  又要求新工具链/新平台时，会出现「修不了」的窗口。
  缓解手段只有提前演练「抬下限到 iOS 15/17 后整体
  升级」的逃生路线（§7），并把该决策点写进路线图，
  而不是事到临头才想。
- **发布工程**：fork 仓库需自建 CI（iOS 14 目标编译 +
  单元测试 + sshd 集成测试）、版本号规则
  （如 `0.9.2-freeshell.1`）、Freeshell 侧 exact 锁定
  fork 的 tag 而非分支，保证可复现构建。

## 5. 许可证

- Citadel 为 **MIT**（© Orlandos），其内含 OpenBSD 派生的
  Blowfish/bcrypt 代码为 **BSD/ISC** 条款；swift-nio-ssh、
  swift-nio、swift-crypto、swift-log 为 **Apache-2.0**；
  BigInt、ColorizeSwift 为 MIT。Freeshell 本体 Apache-2.0，
  `NOTICE` 已有对应署名，fork 不引入新的许可证冲突。
- fork 时的义务：保留全部版权与许可证声明；Apache-2.0
  要求标注被修改的文件、保留 NOTICE 内容；MIT/BSD/ISC
  要求保留声明随分发。建议在 fork 仓库根目录加
  `FORK-NOTICES` 或在 README 明示「基于 X 的 Y 版本、
  本地修改清单见 patch 清单」，既满足条款也方便日后
  回馈上游时溯源。
- 回馈上游（PR）时注意各仓库的贡献条款（Apple 系项目
  通常有 CLA 流程，提交前查其 CONTRIBUTING），且 PR
  应拆成与 iOS 14 无关的通用增量，否则大概率被要求
  基于新版重做——这本身也是 §7 的成本项。
- 商标与命名：fork 不得暗示上游背书；包名/模块名保持
  `Citadel` / `NIOSSH` 以免 App 侧大改时，应在仓库
  说明中明确区分，避免用户误认官方发布。

## 6. iOS 14 兼容与风险

### 6.1 iOS 14 兼容约束

- fork 的 `Package.swift` 平台声明冻结在 iOS 14
  （Citadel 0.9.2 原值），新增代码禁用 iOS 15+ API；
  并发上沿用现有 EventLoopPromise + async/await 桥接
  模式，不引入新版上游的 Swift 6 并发改造。
- 工具链窗口：本地文档已注明 Xcode 26 系列是能编译
  iOS 14 目标的最后一代，Xcode 27 起部署下限抬到
  iOS 15。fork 的寿命与 Freeshell 的 iOS 14 承诺
  绑定；当 CI 被迫升 Xcode 27 时，应顺势评估整体
  抬下限并回归上游新版，届时 fork 补丁需逐项
  判断「上游已实现 / 仍需携带」。
- `_CryptoExtras` 打包 BoringSSL 的体积与审核影响
  现状已存在，fork 不新增此类负担；但 RSA PEM 若
  引入新的 ASN.1 解析依赖，须先评估其平台下限与
  许可证，优先复用现有 DER 解析代码
  （FreeshellKit 已有最小 DER 提取实现可作参考）。

### 6.2 主要风险

| 风险 | 影响 | 缓解 |
| --- | --- | --- |
| 消息 60 上下文解码错误（2FA） | 把 PK_OK 当 info-request 或反之，认证随机失败/挂死 | 状态机单测覆盖三类 60 号消息的上下文；真机对 OpenSSH+PAM 回归 |
| 部分成功与方法回退（2FA） | 公钥+2FA 组合登不上，或密码被重复提交触发锁定 | 实现 partial success 与可用方法列表驱动的回退；限制重试轮次 |
| prompt 钓鱼（2FA） | 恶意/被劫持服务器用 prompt 文案骗取密码或验证码 | UI 标注主机名与指纹状态、echo=false 不回显、输入不落盘不进日志 |
| Agent 签名预言机滥用 | 远端在连接期间任意签名，横向移动到其他服务器 | 默认关、每主机 opt-in、只暴露勾选密钥、断开失效、UI 明示；需求未验证前不做 |
| -R 绑定暴露 | 请求非回环绑定成功时，本机服务被远端网络访问 | 默认只请求回环绑定；非回环需显式警告；服务器拒绝要如实报错 |
| 入站通道背压缺失（-R/Agent） | 远端灌入导致内存膨胀 | 复用 glue 前先评估窗口控制；至少加缓冲上限与暂停读取 |
| 密钥解析畸形输入（PEM/OpenSSH） | 崩溃、超大整数 DoS、把错误密钥当有效 | 长度/阶数校验、解析失败分类报错、模糊测试样本集 |
| RSA 算法名不一致 | `ssh-rsa`(SHA-1) 被现代服务器拒绝，或签名载荷与线缆不一致 | 统一 rsa-sha2-256/512，两处写入同源；对 OpenSSH 新版回归 |
| 上游安全修复无法移植 | 旧基线裸奔 | §4 的巡检节奏 + 抬下限逃生路线预演 |
| 维护者单点 | fork 知识只在一人脑中 | patch 清单、决策记录随仓库走；每期补丁可独立回滚 |

## 7. 替代方案

1. **等上游**：Citadel main 仍无 2FA/Agent 公开 API 且已抬
   iOS 17；Apple NIOSSH 功能集明确只有密码+公钥认证，
   keyboard-interactive 多年不在路线内（第三方只能
   vendored patch 自救，已有多个先例）；ECDSA OpenSSH
   在 Citadel 是挂了许久的 Issue。结论：等，等于放弃
   这四项且时间不可控，不推荐作为主路线；但每期开工前
   应复查上游是否已补齐，避免重复劳动。
2. **PR 回馈上游**：密钥格式（P1）与 -R 暴露（P2）是
   通用增量，最适合先在 fork 落地、再拆 PR 回 Citadel；
   2FA 的 NIOSSH patch 可尝试投 Apple 上游，但须基于
   新版重写且审核周期长，Freeshell 不能等它合并才用。
   定位应是「fork 先行、回馈随后」，回馈的收益是
   降低长期 cherry-pick 成本，而非替代 fork。
3. **换库**：
   - libssh2 系（NMSSH / SwiftSH 等封装）：协议功能全
     （含 kbd-int、agent、-R），但封装层多年少维护、
     捆绑旧 OpenSSL/libssh2 二进制、同步阻塞 API 与
     现有 SwiftNIO 架构格格不入，换库等于重写传输层
     并接手 C 依赖的交叉编译与安全更新，总成本高于 fork。
   - libssh（C 库）：功能全，但 LGPL 条款与 iOS 静态
     链接的分发义务需专项法务评估，且同样是重写。
   - 新兴纯 Swift 引擎（如 AGPL 授权的 Traversio 一类）：
     功能对齐度高，但 AGPL 与 Freeshell 现行 Apache-2.0
     分发模式冲突（或需商业授权），且成熟度/审计
     记录远不如 NIOSSH，不建议押注。
   - 自研 SSH 引擎：协议面（kex、加密、认证、通道、
     SFTP）过大，安全审计成本最高，明确不推荐。
4. **应用层绕行**：密钥格式可先在 App 层解析转换
   （P1 的验证手段）；但 2FA/Agent/-R 的缺口在协议
   状态机与通道层，App 层无绕行可能，本地 README
   已有此结论。不要在绕行上投入超过探针的成本。

## 8. 建议路线与分期

**先做哪项：先密钥（P1），紧接着 -R（P2），然后 2FA（P3），
Agent（P4）最后且需求门控。** 排序逻辑是「先用低风险补丁
验证 fork 流水线，再攻高价值硬骨头」：P1/P2 只动 Citadel、
增量为主，能以最小代价跑通 fork 仓库、CI、版本锁定、
patch 清单与回归矩阵；等流水线可信后，再进入侵入
NIOSSH 状态机的 P3。若用户反馈显示 2FA 是当前最大
流失点，可把 P3 与 P2 对调，但不要跳过 P0/P1 直接
双 fork 开工。

- **P0 探针（2–3 人日）**：① 实测 Joannis 0.3.2 的
  global request / forwardedTCPIP 原语完整性（决定 P2
  是否连带 fork NIOSSH）；② 确认 Citadel RSA Storage
  对 CRT 参数的支持与现有 rsa-sha2 算法名行为；
  ③ 建 fork 仓库与 CI（iOS 14 编译、单测、sshd
  集成测试骨架）、patch 清单模板、版本规则；
  ④ 复查上游四项的最新状态。探针结论若与本文假设
  不符，先更新本文估算再立项。
- **P1 密钥格式（5–9 人日）**：RSA PEM 未加密 +
  ECDSA OpenSSH P-256 先行，P-384/521 与加密 PEM
  按反馈追加；同步更新导入校验、认证分发与禁用文案；
  完成后拆 PR 回 Citadel。
- **P2 远程转发 -R（4–7 人日）**：Citadel 暴露
  global request 与入站通道路由，App 复用转发
  管理器；默认回环绑定；含取消、断线失效、
  端口 0 分配回读的测试。
- **P3 键盘交互 2FA（8–13 人日）**：fork NIOSSH
  实现 RFC 4256（消息 60 上下文解码、部分成功、
  方法回退），Citadel 增 prompt 回调 API，App 做
  prompt UI 与安全标注；sshd+PAM/TOTP 矩阵回归
  为验收门槛。此期完成即解除「2FA 服务器登不上」
  的硬阻断，是本项目的主要收益点。
- **P4 Agent 转发（10–16 人日，门控）**：先以
  用户需求证据（反馈量、目标人群）决定是否立项；
  若做，安全设计（默认关、密钥勾选、会话提示、
  断开失效）先行评审，再动协议层。
- **持续项**：§4 的上游巡检与 cherry-pick 节奏自
  P1 起执行；每期结束更新 patch 清单与本文状态；
  Xcode 27 / iOS 下限决策点到来时，整体复评
  「继续 fork 旧线 vs 抬下限回上游」。

## 9. 结论

四项缺口的性质不同，不应打包成一个「双 fork 大项目」：
密钥格式与远程转发是 Citadel 封装层的问题，成本低、
收益确定、还能回馈上游；键盘交互 2FA 是唯一必须
深入 NIOSSH 状态机、且直接决定「能不能登录」的项，
值得为它 fork；Agent 转发成本与安全面最高、收益
最不确定，应需求门控、最后再议。

**立项建议：批准 P0–P3（约 19–32 人日），P4 另行
决策；同时批准 §4 的长期维护预算（年化 4–10 人日），
否则不要开工**——没有维护预算的 fork 会在两三年内
变成无法修补的安全负债，那时宁可维持现状的如实
禁用，也不要留一个无人跟踪的旧 SSH 栈。

## 附：资料来源

- 本地仓库：`project.yml`、`docs/architecture.md`、
  `docs/comparison.md`、`Freeshell/Core/Forwarding.swift`、
  `Freeshell/Core/SSHTransport.swift`、`NOTICE`、
  中英文 Localizable.strings（2026-12-29 核查）。
- Citadel 上游：<https://github.com/orlandos-nl/Citadel>
  （main 的 Package.swift 平台与依赖、README 功能面；
  ECDSA OpenSSH 诉求 Issue #115）。
- swift-nio-ssh 上游：<https://github.com/apple/swift-nio-ssh>
  （功能集、通道类型、global request 与 reverse 转发说明）；
  Joannis fork：<https://github.com/Joannis/swift-nio-ssh>。
- swift-crypto：<https://github.com/apple/swift-crypto>
  （Crypto / _CryptoExtras 双产品与 BoringSSL 打包说明）。
- 协议：RFC 4256（keyboard-interactive）、RFC 4254
  （连接协议，含 tcpip-forward 与 forwarded-tcpip）、
  RFC 8332（rsa-sha2 签名算法名）、RFC 9987
  （SSH Agent 协议，含 `auth-agent-req@openssh.com`）。
- 第三方 fork 先例（仅借工作量量级，不借代码）：
  新版 NIOSSH 上 vendored patch 补 RFC 4256 的公开
  记录（9 文件增量改动）、补 RSA 的公开记录（8 文件）。
