# V1 Direct：两台 Mac 经 Tailscale P2P 直连

> 状态：V1 技术 Spec（冻结）。本文件是 Q1–Q15 设计讨论 + 17 项最终决策的合并版，作为后续源码对照审查、任务拆分与 TDD 实现的依据。
> 硬约束：不修改 Hosted / Firebase 现有协议与行为；不做与 V1 Direct 无关的重构；每个任务完成后运行对应测试；保持现有测试通过；发现与冻结决策冲突时先报告，不擅自改变架构。

## Problem Statement

噜噜桌宠目前只能经 Firebase 或公共中转（噜噜中转）通信：要么自建 Firebase，要么依赖作者的公共 Relay。对于只想让两台 Mac 在私有网络里互动的用户，这既多余又需要公网服务。用户希望两台 Mac 通过 Tailscale 私有网络**直接对话**，不依赖任何公共通信服务，同时保留现有配对、加密与消息体验。

## Solution

新增「直连（Direct）」模式：两台 Mac 在 Tailscale 上通过 WebSocket 全双工直连，做四步认证握手 + AES-256-GCM 端到端加密，消息带应用层 ACK、本地持久化 outbox 与断线补送。配对码沿用，无需新配对流程；对端地址手动填写（Tailscale IP 或 MagicDNS）。群（噜噜客厅）与眼动同步按既有方案处理，不纳入 P2P。

## User Stories

1. 作为用户，我想在两台 Mac 上选择「直连」模式，以便不依赖 Firebase/公共中转。
2. 作为用户，我想手动填写对端的 Tailscale IP 或 MagicDNS 地址，以便无 Bonjour/CLI 也能连接。
3. 作为用户，我想分别设置本机监听端口与对端端口（默认 12060），以便按需调整。
4. 作为用户，当本机端口被占用时，我想看到明确提示，以便更换端口而不是被静默切换。
5. 作为用户，修改本机监听端口时我想被提示同步改对端端口，以便两端一致。
6. 作为用户，我想看到连接状态（离线/连接中/已连接/配置错误），以便了解链路。
7. 作为用户，我想点击「测试连接」验证地址可达且配对码正确，以便排查配置。
8. 作为用户，测试连接不应影响正常连接，以便边用边测。
9. 作为用户，对端离线时发送的消息我想本地排队、上线后补送，以便沟通不中断。
10. 作为用户，崩溃/退出/升级后未发送的消息不丢失，以便可靠沟通。
11. 作为用户，断线后自动重连且频率逐渐退避，以便网络恢复后自动恢复。
12. 作为用户，双方同时主动连接时系统自动只保留一条连接，以便不重复。
13. 作为用户，切换连接时不丢失待发送消息，以便切换平滑。
14. 作为用户，内部连接切换不会让桌宠误显示对方离线，以便状态稳定。
15. 作为用户，presence（在线/勿扰/专注/位置等）通过直连同步，以便看到对方状态。
16. 作为用户，直连消息与 Hosted 一样端到端加密，以便内容不被链路上他人读取。
17. 作为用户，直连保留现有配对码与设备身份，以便无需重新配对。
18. 作为用户，直连模式下群仍可使用，以便群功能不受影响。
19. 作为用户，直连模式下眼动设置只在本机，以便不同步个人设置。
20. 作为用户，直连模式明确标注「两人互动走 P2P，群仍需服务器」，以便不误解为零服务器。
21. 作为用户，对端版本过旧不支持直连时我想得到升级提示，以便知道原因。
22. 作为用户，直连消息在历史里与 Hosted 消息一致展示，以便体验统一。
23. 作为用户，重复消息不会重复显示，以便历史干净。
24. 作为用户，未送达消息有上限并明确提示，以便不无声丢失。
25. 作为用户，地址非法/不可达/认证失败给出不同提示，以便对症排查。
26. 作为用户，升级后历史与配置不丢失，以便平滑升级。
27. 作为用户，配对码、密钥永不进入日志，以便安全。
28. 作为用户，两端默认配置相同（12060），以便零配置开箱即用。
29. 作为用户，当对端协议版本与我不兼容时，我想看到明确的「版本不兼容」提示，而不是笼统的认证失败。
30. 作为用户，当配对码强度过低时，我想收到一次提醒，但不必被强制阻止使用自己的码。

## Implementation Decisions

### 1. 范围与取舍

- 纯 P2P、零服务器（仅 pair）；对称两 Mac；离线消息本地排队、上线补送；无云端历史回填；无多设备；待发消息不丢。
- 群（噜噜客厅）与眼动同步按既有方案处理，不纳入 P2P。
- 保留应用层设备配对与身份验证，**不能只依赖 Tailscale 网络权限**。

### 2. 分层与组件

**LuluCore（纯逻辑，不 import Network）**
- `DirectPeer`：端点配置（host / peerPort / listenPort）、`isValidHost` / `normalizeHost` / `defaultPort = 12060`。
- `DirectKeys`：从配对码派生 `K_auth` / `K_encrypt` / `K_route`（HKDF，salt/info 与 Hosted 隔离），并提供 direct 版 `Sealer` 工厂。
- `DirectHandshake`：四步握手的帧编解码 + canonical + transcript hash + HMAC + 每连接状态机 + 重放/时间窗口。纯逻辑，输入/输出 `Data`/枚举，完全可单测。
- `DirectFrames`：`hello*` / `ready` / `select` / `selectAck` / `msg` / `ack` / `presence` / `signoff` 的帧类型与解析。只解析信封，不解密。
- Direct 版 `Sealer`（`aadPrefix = "lulupet/direct-e2e/v1"`，`routingId = K_route`）。

**LuluSync（Network + 编排）**
- `DirectConnection`：一条 `NWConnection` + `NWProtocolWebSocket`；持有自己的握手状态（`DirectHandshake`）、串行读循环、发送队列；把网络事件翻成 `DirectConnectionEvent`；**不处理业务 Message**。
- `DirectLink`：**唯一连接协调器**，一个进程一个。持有 `NWListener`（常开）+ 拨号任务 + 候选 `DirectConnection` 集合；负责选举、重连退避、listener 端口占用上报；向外发 `DirectEvent`；**不持 Sealer / K_auth、不解密**。
- `DirectPairChannel`：`@MainActor`，符合 `PairChannelProtocol`；持有 Direct Sealer、outbox、history、presence、`pendingAcks`；消费 `DirectEvent`，驱动协议回调；**不接触 NWConnection**。

**不变**：`FirebaseClient`、`SealedRoom`、`ToolsSync`。

### 3. 配置与 UI

- `ServerKind` 新增 `.direct`（raw value `"direct"`）；`AppConfig.server` 显式保存；`effectiveServer` 优先返回它；`ConfigStore.deviceId` 复用（已是持久化 UUID，不进 `AppConfig`）；direct `isComplete` 不要求 `databaseURL`。
- `AppConfig` 新增可选字段（additive、`encodeIfPresent`）：`directPeerHost: String?`、`directListenPort: Int?`、`directPeerPort: Int?`（默认 12060，独立持久化）。
- `PairingDraft` 新增 `directPeerHost` / `directListenPort` / `directPeerPort`，`isDirect = server == .direct`；码复用 `hostedCode`/`pairCode`（`R1-` 放 hostedCode，24 位放 pairCode），`directNormalizedCode = HostedCode.normalize(hostedCode) ?? PairCode.normalize(pairCode)`。
- 配对/设置服务器单选从两项变三项：噜噜中转 / 自己的 Firebase / **直连（Tailscale，不用服务器）**。选 Direct 时显示：配对码 + 对端地址 + 本机监听端口 + 对端端口 + 本机 deviceID（只读）+ 「测试」按钮；不显示 `databaseURL`。
- `DirectPeer.isValidHost` 只做轻量校验（非空、无 `://`、无 `/`、无空白、长度上限），IPv4/IPv6/域名的真正解析交给建连时的 `NWEndpoint.host`，失败即 `.misconfigured`；`normalizeHost` 去空白、去 IPv6 外层 `[ ]`。
- 端口占用立即提示、不静默切换；改本机端口提示同步改对端端口。
- 群隔离：`GroupConfig` 拒绝 `.direct`；`GroupClient.url` 显式处理；群设置页不显示 direct。
- 眼动：Direct 下 `sync = nil`、`syncState = .localOnly`、文案「只在这台 Mac（直连模式）」；`syncKey` 含 `effectiveServer.rawValue`。
- AppDelegate：`apply(_:)` 按 `effectiveServer` 分支；`channel: (any PairChannelProtocol)?` 是唯一生命周期入口；`hosted: PairChannel?` 仅 Hosted 模式非 nil（云统计、回执清理、调优间隔）。
- `PairChannelProtocol`（`@MainActor`）成员：生命周期（`start`/`stop`/`signOffBlocking`/`resumeAfterSignOff`）、公共回调（`onMessage`/`onPartnerOnline`/`onConnection`/`onPartnerDND`/`onPartnerFocus`/`onPartnerPresence`/`onPartnerIdentity`/`onSeatClash`/`onSendFailed`/`onMessagesFolded`）、公共 setter（`setIdentity`/`setAppVersion`/`setPlace`/`setLook`/`setFocus`/`dnd`）、公共读（`connectionState`/`partnerPresence`/`partnerNeverSeen`/`partnerFocus`/`partnerIdentity`/`partnerReach(connected:)`）、动作（`send`/`markRead`/`refreshPartnerPresence`/`refreshPartnerPresenceNow`）。不含 `heartbeatNow`、`outbox`、`failedIds`、`partnerOnline`/`partnerDND` 属性、调优间隔、Hosted 专有成员。
- 连接测试 UI：配对/设置页连接状态旁增加「测试」按钮，调用 `refreshPartnerPresence`（Direct 下承担测试语义）。
- 弱熵配对码：V1 仅 UI 提示，不强制拒绝，不引入复杂熵计算系统。

### 4. 传输

- WebSocket（`NWProtocolWebSocket`）全双工，`ws://`，依赖 Tailscale 网络加密 + 应用层认证与 E2E。
- 双方常开监听 + 主动拨号；`nw_listener_set_new_connection_limit(1)` 辅助。
- listener `EADDRINUSE`（`NWError.posix`）→ 立即 `misconfigured`，不进 60s 退避、不换端口；dialer 继续拨号；listener 仅在改端口/重启时重建。
- listener 状态独立于 dialer/active；已有 active 时 listener 失败仍报 `connected` 并保留告警；恢复不断开活动连接。**listener 失败不等于整个 DirectLink 不可用**。
- 对外仅映射 `ConnectionState` 四态（`offline`/`connecting`/`connected`/`misconfigured`）；仅选举收敛、唯一 active 后才 `connected`。
- 线程：`DirectLink` 内部串行队列（非 `@MainActor`）处理网络与选举状态；所有对 `DirectPairChannel` 的回调 hop 到 `@MainActor`；`DirectPairChannel` → `DirectLink` 的发送调用 enqueue 到串行队列。网络处理不阻塞主线程。

### 5. 密钥与握手

- 复用配对码（`R1-…` 或 24 位码）；HKDF-SHA256，salt `lulupet-direct-v1`，info `lulupet/direct-auth/v1`（K_auth）、`lulupet/direct-encrypt/v1`（K_encrypt）、`lulupet/direct-route/v1`（K_route）。与 Hosted 的 salt/info 完全隔离。
- 四步握手 `dhello → dhello2 → dhello3 → dhello4`，明文帧 + HMAC 防篡改。
- 字段（dhello）：`pv`（Direct 协议版本，整数，当前 `1`）、`app`（应用版本字符串）、`dev`（deviceID）、`seat`（role）、`nonce`、`ts`、`route`、`probe`（缺省 false）、`proof`。
  - `pv`/`app` 为本次新增（additive）；Q10 草案中的 `v` 即协议版本概念，现明确命名为 `pv`（Direct 尚无已发布客户端，无 wire 兼容负担）。
  - `pv` 不兼容 → 配置错误 + 明确「版本不兼容」提示；`app` 用于「叫 TA 升级」类提示。
  - 四步字段集（实现期已确认，见「实现期澄清」）：`dhello {t,pv,seat,dev,app,nonce,ts,route,probe,proof}`、`dhello2 {t,pv,seat,dev,app,nonce,ts,route,h1,proof}`、`dhello3 {t,h1,h2,proof}`、`dhello4 {t,h1,h2,proof}`；每步的 `nonce` 是该步发送方自己的 nonce，`h1`/`h2` 绑定前序消息故无需回显。
- 逐消息 MAC：`mac(step, fields) = HMAC-SHA256(K_auth, "lulupet/direct/handshake/v1\n" + step + "\n" + canon(fields))`。
- **Transcript（冻结定义）**：`canon(m)` = 对消息 `m` 的 UTF-8 JSON 规范化编码（键按原始 UTF-8 字节字典序排序、无空白字符、数字/布尔用 JSON 形式、包含消息上存在的全部字段含 `proof`/`mac`）。本连接 transcript：
  `H = SHA256( canon(dhello) || 0x00 || canon(dhello2) || 0x00 || canon(dhello3) || 0x00 || canon(dhello4) )`
  其中 `||` 为字节拼接，单个 `0x00` 为分隔符；四条消息按发送/接收顺序固定。`ready`/`select`/`selectAck` 中的 `h` = `H` 的小写 hex（64 字符）。每条 canon 消息 ≤ 8 KB，transcript 输入 ≤ 32 KB。
- 固定测试向量：在 `LuluCoreTests` 新增 Direct 握手向量（固定配对码、固定 nonce、固定时间、固定字段顺序），断言 `canon`、`H`、逐消息 MAC 与 `ready` 的 `h`/`mac`，防止 canonical 编码歧义。
- 每连接独立握手状态；CSPRNG nonce；重放缓存 TTL 5min / 1024 条；`ts` 窗口 ±300s；`sessionKey = K_encrypt`（暂不 X25519，保留抽象）。
- 认证前不处理业务帧；帧串行处理；`dhello4` 验证成功前不收发业务帧。
- 错误分类：配对码不一致 / HMAC 失败 → 认证失败（配置错误 + 频率限制）；非法协议帧 → 协议错误；网络故障 → 退避。

### 6. 线协议（Q10 冻结 + 最终决策）

- WebSocket 文本帧 = 一个 UTF-8 JSON 对象；单帧上限 **64 KB**，先按字节数拒收再解析；`t` 不必在第一字段。
- 帧类型：`dhello` / `dhello2` / `dhello3` / `dhello4`、`ready`、`select`、`selectAck`、`msg`、`ack`、`presence`、`signoff`。
- `msg = {"t":"msg","id":<id>,"p":{…}}`；`p = {from, ts, kind:"sealed", v:2, n, c}`（实现期已确认，见「实现期澄清」），其中 `n`/`c` 是 Direct Sealer 的密封输出，其余字段是 AAD 需要的 outer。
- `p` 的 AAD 路径为 `messages/<id>`，outer 为 `{from, ts, kind:"sealed", v:2}`；接收端从 `p` 去掉 `n`/`c` 得到 outer 后构造 AAD 再解密。
- `Message.directPayload()`（additive，LuluCore 内部可见）：编码**含 `id`**、不含 `localId` 的完整消息 JSON；`firebasePayload()` 与 Hosted 格式完全不变。
- 接收端：用帧 `id` 开 `messages/<id>` → 得到含 `id` 的 inner → `Message.decode` → **校验 `inner.id == 帧 id`** → 持久化 → 回 `{"t":"ack","id":<id>}`；重复消息不重复入库但仍回 ACK。
- `ack = {"t":"ack","id"}`；`signoff` reason 仅 `quit` / `restart` / `configChange`（≤32 ASCII）；`electedOut` **仅内部关闭原因，永不上线**。
- `probe` 在 `dhello`（缺省 false），参与 canonical/HMAC；probe 连接不参与选举与业务。
- 帧层严格（未知 `t`/字段/类型、密封失败、超长 → 协议错误并关闭）；Message 内层容忍（未知字段进 `extra`，遵守 `docs/upgrade-compat.md`）。
- `ready = {"t":"ready","h":H,"mac":...}`；`select = {"t":"select","h":H,"epoch":e,"gen":g,"ck":K,"mac":...}`；`selectAck = {"t":"selectAck","h":H,"epoch":e,"gen":g,"ck":K,"mac":...}`。三者 MAC 均由 `DirectConnection` 用 `K_auth` + 独立 domain separator（`lulupet/direct/ready/v1`、`…/select/v1`、`…/selectAck/v1`）计算/校验，绑定本连接 transcript `H`；校验失败 = 认证失败。

### 7. 就绪与选举（Q13 冻结 + 最终决策）

- 连接阶段：`handshaking → authenticated → electable →（active / retiring）`。
- 握手完成 → `authenticated`，立即发 `ready`；已发 `ready` 且收到对端 `ready` → `electable`；probe 连接握手完成后直接关闭，不发 ready、不进 electable。
- `connKey = (initiatorDev, initiatorNonce)`，**原始字节字典序**比较，min 胜；完全相同的 connKey 视为重复连接 / 协议异常 → 拒绝候选（不加 seat 等任何额外排序）。
- `epoch`（`directEpoch`，每次应用启动持久化递增一次）；`localGeneration` 随 `elect()` 结果变化自增；`peerEpoch` / `peerGeneration` 独立维护，只用于判断对端消息是否过期；同一 `(peerEpoch, gen)` 重复相同 connKey → 幂等；同一 `(peerEpoch, gen)` 出现不同 connKey → 协议状态冲突，丢弃并告警，不清理任何连接。
- 本端在**所有 electable 连接**上广播 `select(myChoice, epoch, localGeneration)`，按 `T_settle` 周期重发。
- **`confirmed ≡ peerAgrees`**：收到对端 `select`，其 `(epoch, gen)` 有效且 `ck == myChoice` → 该连接 `confirmed`。**不要求对端已完成 active 切换**，也不机械限定必须在当前 active 连接上确认；允许在任何已认证 electable 连接上交换 select。
- 收到 `selectAck` 只更新诊断状态，**不作为清理或选举成功的必要条件**。
- 收敛与清理：`confirmed` 后，把 connKey == `myChoice` 的连接提升为 `active`，取消其他 electable 非 active 连接（内部 `.electedOut`，不上线、不发 signoff、不触发 `partnerOffline`）。确认超时只重试 `select`，不关闭唯一可用连接。出现更优候选 → `elect()` 重算、`localGeneration` 自增 → 旧确认失效，重新协商。`active` 断开 → 优先从 electable 提升（不退避）；无候选才保留握手候选 / 退避拨号。
- 最终一致性：双方从同一组已建立连接上算出同一 connKey 序；`select` 周期重发保证对端最终收到；若对端 active 暂时不同，30s 宽限期兜底，不误报离线；一旦确认，双方 active 收敛到同一 connKey。
- 败者取消用内部原因 `.electedOut`：不上线、不发 signoff、不触发 `partnerOffline`；对端若仍以其为 active，须立即提升共同选择的连接；若尚未确认，由 30s 宽限期兜底。

### 8. 消息投递与持久化（Q5/Q15 冻结 + 最终决策）

- 应用层 ACK + 按 id 去重 + outbox FIFO 幂等补送；ACK 只在消息持久化成功后发送；重复消息不重复入库但仍 ACK。
- 出站 `send()`：先检查 outbox 上限 500，达到则明确拒绝并提示（不静默丢弃）→ `PushKey.generate` 生成 id → 构造 Message → 写 outbox（原子）→ 追加 history → 若有 active 则密封后经 DirectLink 发送；无 active 则留在 outbox。
- 入站 `didReceiveMessageFrame(id, sealed)` 严格按顺序：开密封 → 校验 `inner.id == 帧 id` → `Message.decode`（容忍）→ 去重（id 已在 history/outbox 则不重复入库）→ 追加 history → 写 `pendingAcks` → 在 **active** 上发 `ack` → ACK 发送完成后从 `pendingAcks` 移除并持久化 → 触发 incoming 回调。
- `pendingAcks` 独立持久化（新文件 `directInbox.json`），与去重状态分离；重连后补发其中所有 ACK；重复消息仍然 ACK。
- `receivedMessageIDs` 只记录已成功接收并持久化的对端消息 id，**可从 history 重建**（`from == 对端` 的 id），不单独持久化。
- 启动恢复：加载 outbox 与 history；outbox 中存在但 history 缺失的消息补入 history（避免「已发送但 UI 历史丢失」）。
- 原子持久化：所有状态文件采用「临时文件写入 + rename」原子替换；`history.jsonl` 为 append-only 日志，每条记录单次 `write` 追加（APFS 追加语义），启动时校验最后一行、损坏则截断。提交顺序固定：
  - 出站：**先 outbox，后 history**。崩溃窗口 → outbox 有、history 无 → 启动补入 history。消息不丢。
  - 入站：**先 history，后 pendingAcks**。崩溃窗口 → history 有、pendingAcks 无 → 对端未收到 ACK 会重发，本端由 history 重建去重并再 ACK。消息不丢，最多重复 ACK。
  - ACK 发送后移除 pendingAcks：崩溃窗口 → pendingAcks 仍在 → 重连后补发 ACK（幂等）。
- 切换 / 重连：不清空 outbox；新链路就绪（选举收敛、active 确定）后立即按 FIFO 在 active 上补送；切换期间允许重复发送，接收端去重。
- 接收可来自所有 electable；发送与 ACK 只走 active。
- 每发送方 `ts` 严格递增（`max(m.ts, lastSentTs + 1)`），展示按 ts 排序。

### 9. Presence（Q6/Q13/Q15 冻结 + 最终决策）

- 发送调度 20s（充电）/ 30s（电池）；收到即更新最后活跃；90s 无帧判死；viability / state 快速路径。
- `PresenceVersion = (epoch, seq)`，与选举 `epoch` 共用同一个持久化 `directEpoch`：
  - `epoch`：每次启动持久化递增一次（磁盘持久化，重启/升级保留，append/monotonic）。
  - `seq`：本次运行期内存递增，每发一次 presence +1，不每次写盘。
- 接收端按对端 seat/device 记录已应用的最大 `(epoch, seq)`，严格字典序更大才应用；旧连接迟到的低版本 presence 不覆盖新状态。
- `epoch` 持久化失败 →停止发送 presence（避免版本倒退覆盖新状态），并阻止 Direct 启动（见 §11.7）。

### 10. 重连与连接测试（Q14 冻结 + 最终决策）

- 退避：有 electable 候选立即提升；只有 handshake 候选则等待；无候选才 `1/2/4/8/16/30s ±20%`；连接稳定 ≥30s 才重置（复用 `StreamBackoff.stableAfter`）；认证失败 60s 长退避；listener 失败不阻断 dialer。
- probe：独立连接，5s 整体超时（发起到四步握手完成）；不进 `candidates`/`electable`、不影响 active；对端识别后完成握手即关闭，不发 ready/select、不触发业务/presence/正常连接状态；结果三分类（地址不可达/超时、认证失败、地址非法）。
- 认证失败限流：按 Tailscale 源 IP 限流，初始每 IP 每分钟 10 次，超限丢弃 + 长退避；deviceID 完全相同的重复失败同样限流。deviceID 未认证时可伪造，故不作为主维度。

### 11. 兼容性（硬约束）与本次合并的最终决策

**兼容性**
- 新增字段 additive-only；解码容忍；history append-only 永不重写；不记录配对码/密钥（`Redact`）。
- Hosted 线格式、`Sealer` Hosted 路径、`firebasePayload()`、`FirebaseClient`/`SealedRoom`/`ToolsSync` 不变。
- 版本只改 `VERSION`；CHANGELOG/README 由工具重新生成。
- `markRead` 在 Direct 下仅更新本地已读状态，不同步对端（V1 无共享 read cursor）。
- `SeatClash` 沿用现有同 seat 检测机制，但只在 Direct 语义适用时触发（Direct 仅两 Mac，双方 seat 填成相同时才有意义）。

**本次合并的 17 项最终决策（冻结）**
1. **Transcript**：SHA256 计算四步握手 transcript，包含四条握手消息及其 proof；明确字节编码（canon UTF-8、键排序、无空白）、长度边界（单条 ≤8 KB、transcript ≤32 KB）与计算顺序（dhello→4，`0x00` 分隔），并以固定测试向量验证。
2. **Confirmed**：保留 Q13 `peerAgrees` 语义；允许在任何已认证 electable 连接上交换 select；双方选择一致且 epoch/generation 有效即收敛；保证双方 active 最终一致。
3. **pendingAcks**：持久化 `pendingAcks`；接收端先持久化消息，再发送 ACK；ACK 发送完成后移除；重复消息仍然 ACK。
4. **出站恢复**：启动时检查 outbox 与 history，outbox 有而 history 缺失的消息补入 history。
5. **原子持久化**：临时文件 + rename；出站先 outbox 后 history；入站先 history 后 pendingAcks；receivedIDs 从 history 重建；明确每个崩溃窗口的恢复行为。
6. **Actor/线程**：方案 A——`DirectLink` 内部串行队列处理网络与选举状态，回调切到 `@MainActor` 更新 `DirectPairChannel`；不阻塞主线程。
7. **Epoch**：共用持久化 `directEpoch`，每次启动递增并写入；写入失败时 Direct 不启动，避免 epoch 倒退。
8. **弱熵配对码**：V1 只提示，不强制拒绝，不引入复杂熵计算系统。
9. **认证失败限流**：按 Tailscale 源 IP 限流，初始每 IP 每分钟 10 次，后续可调整。
10. **版本兼容**：握手增加明确的 Direct 协议版本字段（`pv`）用于兼容性判断；应用版本字段（`app`）用于提示；不只依赖应用版本。
11. **SeatClash**：沿用现有机制，确保只在 Direct 语义适用时触发。
12. **markRead**：Direct 下仅本地，不同步对端。
13. **selectAck**：保留诊断回执，不作为连接清理的必要条件。
14. **连接测试 UI**：配对/设置页连接状态旁增加「测试」按钮。
15. **可见性**：Direct 专用工厂与 `directPayload()` 使用 LuluCore 内部可见性，不扩大 public API。
16. **选举测试**：保留 TC1–TC11 作为必须覆盖的测试用例。
17. **帧大小**：V1 保留 64 KB 限制，不扩大。

## 实现期澄清（已确认）

实现期发现冻结 Spec 的三处不明确/内部矛盾，已确认为下述读法，作为 Spec 的一部分：

1. **四步握手字段集**（§5 未列全；Q7 草案的 `na`/`nb` 命名以 Spec 的 `nonce`/`proof` 为准）：
   - `dhello  : {t, pv, seat, dev, app, nonce, ts, route, probe, proof}`
   - `dhello2 : {t, pv, seat, dev, app, nonce, ts, route, h1, proof}`
   - `dhello3 : {t, h1, h2, proof}`
   - `dhello4 : {t, h1, h2, proof}`
   - 每一步的 `nonce` 是该步发送方自己的 nonce；`h1 = H(dhello)` 已绑定整个 `dhello`（含其 nonce），故无需回显；`proof = HMAC-SHA256(K_auth, "lulupet/direct/handshake/v1\n" + step + "\n" + canon(fields))`。
2. **`h1`/`h2` 编码**：小写 hex（64 字符），与 transcript `H` 一致（不用 base64url）。
3. **`msg`/`presence` 的 `p` 形状**：`p = {from, ts, kind:"sealed", v:2, n, c}`。Spec 原写「`p` 为密封的 `{n,c}`」与「AAD outer 为 `{from,ts,kind,v}`」存在循环依赖（接收端须先有 outer 才能构造 AAD 解密）。确认 `p` 自带 outer 字段，与 Hosted `sealMessage` 同构：接收端从 `p` 去掉 `n`/`c` 得到 outer，构造 AAD（`aadPrefix + routingId + 路径 + canon(outer)`）后解密 `c`。

## Testing Decisions

**什么是好测试**：只测外部行为（给定帧序列 / 事件 → 断言对外回调、outbox/history 状态、连接状态），不测内部实现细节。

**接缝**
- 接缝 A：`DirectPairChannel` 依赖抽象 link（发送 + 事件），用假 link 覆盖 outbox/ACK/history/presence/切换补送/上限。
- 接缝 B：`DirectLink` 经传输抽象拿到连接，用合成帧覆盖双端拨号、握手乱序、断线、选举确认、败者清理。
- 纯 Core：`DirectKeys` / `DirectHandshake` / `DirectFrames` / `DirectPeer` 直测。

**模块与用例**
- LuluCore：KDF 向量（与 relay/spec 风格一致）；四步握手字段/HMAC/transcript/重放/时间窗口；帧解析严格性与 Message 容忍；选举确认状态机表驱动（双方时序错开、确认超时、更优候选、active 断开、epoch/generation 过期）。
- LuluSync：DirectLink 假连接模拟；DirectPairChannel 假 link 验证「先持久化后 ACK」「切换后 FIFO 补送」「500 上限明确拒绝」「无 active 暂不 ACK」。
- 选举用例 TC1–TC11（必须覆盖）：
  - TC1 双方同时拨号、connKey A<B → 收敛 A 发起的连接。
  - TC2 握手完成顺序错开 → 收敛。
  - TC3 A confirmed P、B 仍 active Q → A 清理 Q → B 立即提升 P，无 offline。
  - TC4 B 未收到 A 的 select → A 清理 Q → B active 丢 → 30s 宽限内收到后提升，不报 offline。
  - TC5 active 断开有候选 → 立即提升，不退避。
  - TC6 active 断开无候选 → 退避。
  - TC7 更优候选出现 → 旧确认（旧 gen）失效，重新协商。
  - TC8 对端 epoch 变化（重启）→ 旧 select 丢弃，清空未完成确认。
  - TC9 重复 connKey → 拒绝候选。
  - TC10 probe 连接不影响 active/选举。
  - TC11 败者断开不触发 partnerOffline。
- 端到端：两个 `--profile` 实例经 Tailscale / 回环互发，覆盖离线补送、presence 单调、连接测试。
- 回归：`swift build` 无新警告，`swift run LuluCoreTests` 全绿；Hosted/Firebase 行为不变。

**Prior art**：`check()` 手搓 runner；`HostedWire.swift` / `SelfHostedWire.swift` / `WebVectors.swift` / `HostedWebVectors.swift` 固定线格式；`HostedSyncTests.swift` / `GroupSyncTests.swift` 用 stub 驱动 `PairChannel` / `FirebaseClient`；`NWSClient(fetch:)` 注入闭包。新测试沿用同一风格，不引入 XCTest。

## Out of Scope

- Bonjour / 零配置发现、Tailscale CLI 集成、配对码携带地址。
- 云端历史回填、多设备（手机/网页/Windows）共享存储。
- 群消息走 P2P（群仍用 Hosted / 自建 Firebase）。
- 直连模式下的眼动设置跨设备同步。
- TLS（V1 用 `ws://`，依赖 Tailscale 网络加密）。
- X25519 前向保密（保留 `sessionKey` 抽象，后续再说）。
- 公共 Relay 上的 Direct。

## Open Questions

无阻断性未决项。17 项最终决策已覆盖此前全部 Open Questions。实现期若发现与冻结决策冲突，先报告，不擅自改变架构。

## Further Notes

- 本 Spec 是 Q1–Q15 与 17 项最终决策的合并版；如与源码冲突，以本 Spec 为准并回写决策。
- 下一阶段顺序：源码对照审查 → 任务拆分（按依赖排序）→ TDD 实现。
- 帧余量：消息内层 ≤4096（`WireLimits`），密封 + base64 膨胀后约 5.6 KB；presence <1 KB；握手/select 更小；相对 64 KB 余量 >10×，V1 不放宽。
