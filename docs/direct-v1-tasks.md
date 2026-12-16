# V1 Direct 实现任务清单

> 冻结规格见 `docs/direct-v1.md`（不得因任务清单而改动）。本文件只记录实现任务的目标、验收标准、依赖与状态。
> 维护规则：每完成一个 Task 就更新「状态」与「测试结果」；状态取 `Todo` / `In Progress` / `Done`。
> 测试基线：Direct 动工前 `swift run LuluCoreTests` = 3286 passed / 0 failed；`swift build` 无 Direct 相关新警告。

---

## Task 1 — DirectPeer（端点配置纯逻辑）

- **目标**：LuluCore 新增 `DirectPeer`：`defaultPort = 12060`、`isValidHost` / `normalizeHost` / `isIPv6`。
- **验收标准**：合法 host（IPv4 / IPv6 含括号 / 域名 / `*.ts.net`）通过；非法 host（空、空白、`://`、带端口、`/`、`\`、`@`、`?`、`#`、单字符、超长）拒绝；`normalizeHost` 去空白、去 IPv6 外层括号、保留大小写；默认端口 12060。
- **前置依赖**：无。
- **状态**：Done
- **测试结果**：3286 → 3318 passed / 0 failed。

## Task 2 — DirectKeys + Direct Sealer

- **目标**：`DirectKeys` 从配对码派生 `K_auth` / `K_encrypt` / `K_route`（HKDF-SHA256，salt `lulupet-direct-v1`，info `lulupet/direct-auth/v1`、`…/encrypt/v1`、`…/route/v1`）；`routingId = Base32.lower(K_route)`；Direct 版 `Sealer`（`aadPrefix = "lulupet/direct-e2e/v1"`）。跨目标入口 `Sealer.direct(pairCode:)`。
- **验收标准**：Node 独立生成的固定 HKDF 向量通过；三密钥互不相同且与 Hosted 密钥隔离；seal/open 往返；AAD 绑定 path 与 routingId/key；篡改密文拒绝；配对码解析（`R1-…` / 裸 24 位 / 非法）。
- **前置依赖**：Task 1。
- **状态**：Done
- **测试结果**：3318 → 3335 passed / 0 failed。

## Task 3 — Message.directPayload() + DirectFrames

- **目标**：`Message.directPayload()` 编码**含 `id`**、**不含 `localId`** 的完整消息 JSON；`DirectFrames` 严格帧层（`msg` / `ack` / `presence` / `signoff`），单帧上限 64 KB。
- **验收标准**：`directPayload()` 解码往返保留未知字段、与 `firebasePayload()` 不同；四种帧的线字节固定向量；严格拒绝未知 `t` / 未知字段 / 类型不符 / 非对象 / 超长；`signoff` reason 白名单。
- **前置依赖**：Task 2。
- **状态**：Done
- **测试结果**：3335 → 3359 passed / 0 failed。

## Task 4 — DirectHandshake（四步握手）

- **目标**：canonical 编码、逐消息 HMAC、单消息哈希、transcript，以及每连接四步状态机（`dhello → dhello2 → dhello3 → dhello4`）、nonce 重放缓存与 `ts` 窗口。
- **验收标准**：Node 独立向量钉住 `canon` / `m1..m4` 线字节 / `H`；双侧认证后 stage 与 transcript 一致；失败分类正确（`badProof` / `badVersion` / `badSeat` / `badRoute` / `staleTimestamp` / `replayedNonce` / `badHash` / `badType` / `malformed`）；probe 被对端记录；重放缓存 TTL 行为正确。
- **前置依赖**：Task 3。
- **状态**：Done
- **测试结果**：3359 → 3368（4a）→ 3393 passed / 0 failed。

## Task 5 — DirectInboxStore + 启动恢复

- **目标**：`DirectInboxStore` 把 `pendingAcks` 持久化在 `directInbox.json`（按配对码隔离、临时文件 + rename 原子写）；`DirectRecovery.historyGaps` 计算 outbox 有而 history 缺的消息。
- **验收标准**：往返保持 FIFO 顺序；保存是覆盖而非追加；空快照删除文件；损坏文件 → 空；不同配对码 → 空；`historyGaps` 按 outbox 顺序、按 id 去重、空 outbox 无补入。
- **前置依赖**：Task 2 / Task 3。
- **状态**：Done
- **测试结果**：3393 → 3405 passed / 0 failed。

## Task 6 — 抽取 PairChannelProtocol

- **目标**：新增 `@MainActor PairChannelProtocol`（成员列表见 Spec §3），`PairChannel` 符合；UI 只依赖协议；新增 `hosted` 计算属性承载 Hosted 专有入口（云统计 / 回执清理 / 调优间隔）。
- **验收标准**：`swift build` 无新警告；全部测试通过；Hosted / Firebase 行为不变。
- **前置依赖**：无（需在 Task 9 之前完成，使 `DirectPairChannel` 有协议可符合）。
- **状态**：Done
- **测试结果**：3405 passed / 0 failed（纯重构，无新增用例）。

## Task 7 — DirectConnection（Network.framework）

- **目标**：`DirectWire` 传输抽象（字节管道）+ NWWebSocket 实现 + `DirectConnection`：持有自己的 `DirectHandshake` 状态、串行读循环、发送队列；处理 `ready` / `select` / `selectAck` 的 MAC；把网络事件翻成 `DirectConnectionEvent`；**不处理业务 Message**。
- **验收标准**：用合成 wire 跑通四步握手与 `ready` / `select` / `selectAck`；MAC 由 Node 独立向量钉住；帧解析严格（未知字段/类型拒绝）；事件（认证完成 / 收到业务帧 / 关闭 / 错误）正确；传输层可注入，逻辑不依赖真实网络。
- **前置依赖**：Task 4、Task 5。
- **状态**：Done
- **测试结果**：3405 → 3448 passed / 0 failed。合成 wire 跑通四步握手 + 双方 `ready` → `electable`；`select` 转发、`selectAck` 仅诊断；`ready`/`select` MAC 与 transcript 绑定校验（不符 → 认证失败）；业务帧（`msg`/`presence`/`signoff`）原样透传；未知帧 / 超长 → `protocolFrame`；握手期间业务帧 → `handshake(.malformed)`；probe 握手完成即关闭、不发 ready / 不进 electable；发送队列未就绪时 FIFO 缓存、就绪后按序发出；本地 / 对端关闭传播。传输层 `DirectWire` 可注入（`NWWebSocket` 为 Network.framework 实现）。

## Task 8 — DirectLink + TC1–TC11

- **目标**：唯一连接协调器：常开 `NWListener` + 主动拨号 + 候选 `DirectConnection` 集合；选举、重连退避、listener 端口占用上报；向外发 `DirectEvent`；不持 Sealer / K_auth、不解密。
- **验收标准**：TC1–TC11 全部通过（同时拨号收敛、握手乱序、confirmed 清理、30s 宽限、active 断开提升/退避、更优候选、epoch 过期、重复 connKey、probe 不影响、败者断开不触发 offline）。
- **前置依赖**：Task 7。
- **状态**：Done
- **测试结果**：3448 → 3496 passed / 0 failed。`DirectLink` 用注入的 `DirectConnection` + `ManualDirectScheduling` 驱动，覆盖 TC1–TC11：同时拨号收敛 min connKey（败者关闭）、握手乱序收敛、A 确认 P / B 仍 active Q 时 A 清理 Q 后 B 立即提升 P 无 offline、active 丢无候选 30s 宽限不报 offline、active 丢有候选立即提升不退避、无候选退避翻倍、更优候选 generation 自增并重新收敛、对端 epoch 变化丢弃旧 select、重复 connKey 拒绝候选、probe 不影响 active / 选举、败者断开不触发 offline。关键实现：`confirmed ≡ peerAgrees` 按**每条连接**去重（同一 `(epoch,gen)` 的 select 在所有 electable 连接上分别确认，否则广播确认失效）；active 丢失时从最优 electable 立即提升；无 electable 才进 30s 宽限；拨号失败按 `1/2/4/8/16/30s` 自动重试；`listener` 的 `EADDRINUSE` 立即 `misconfigured` 且不走退避。`DirectLink` 不持 Sealer / K_auth、不解密；传输层 `DirectLinkTransport` 可注入（`NWDirectTransport` 为 Network.framework 实现）。

## Task 9 — DirectPairChannel

- **目标**：`@MainActor`，符合 `PairChannelProtocol`；持有 Direct Sealer、outbox、history、presence、`pendingAcks`；消费 `DirectEvent` 驱动协议回调；不接触 NWConnection。
- **验收标准**：假 link 下验证「先持久化后 ACK」「切换后 FIFO 补送」「outbox 500 上限明确拒绝」「无 active 暂不 ACK」「重复消息仍 ACK」「markRead 仅本地」。
- **前置依赖**：Task 6、Task 8。
- **状态**：Done
- **测试结果**：3496 → 3518 passed / 0 failed。新增 `DirectLinkProtocol` 抽象（`DirectLink` 天然符合）与 `DirectPairChannel`（`@MainActor`，符合 `PairChannelProtocol`，不接触 NWConnection）；假 link（`DirectPairChannelTests.swift`）覆盖验收六项：「先持久化后 ACK」（ACK 发出瞬间 history 已含该 id）、「切换后 FIFO 补送」（无 active 时 send 留在 outbox，`.active` 事件按 outbox 顺序补送）、「outbox 500 上限明确拒绝」（第 501 条经 `onSendFailed` 拒绝，outbox/history 不增长）、「无 active 暂不 ACK」（ACK 留在 `directInbox.json`，链路恢复后补发并清空）、「重复消息仍 ACK」（不重复入库但再发一次 ACK）、「markRead 仅本地」（本地游标前进且不发帧）。实现要点：入站严格顺序 `openBytes → inner.id==帧 id → Message.decode → 去重(history/outbox) → history → pendingAcks → active 上 ACK → 成功后移除`；出站 `PushKey` id + `ts` 单调 + 先 outbox 后 history + `unsent` FIFO 补送；presence 用 `PresenceVersion(epoch, seq)` 严格字典序单调（旧连接迟到低版本不覆盖）；事件回调按 `Thread.isMainThread` 同步 / 否则 hop 到 `@MainActor`。`swift build` 无新警告。

## Task 10 — Config / UI 接入 Direct

- **目标**：`ServerKind.direct`（raw `"direct"`）；`AppConfig` 新增 `directPeerHost` / `directListenPort` / `directPeerPort`（additive）；`PairingDraft` 相应字段与 `isDirect`；`apply(_:)` 按 `effectiveServer` 分支构造通道；配对/设置三选一 UI；群隔离；眼动 `localOnly`。
- **验收标准**：编译 + 测试全绿；选 Direct 时不显示 `databaseURL`、显示对端地址与端口与 deviceID 与「测试」按钮；`GroupConfig` 拒绝 `.direct`；`markRead` 仅本地。
- **前置依赖**：Task 9。
- **状态**：Done
- **测试结果**：3518 → 3529 passed / 0 failed。新增 `runDirectConfigTests()`（DirectTests.swift）覆盖：旧配置无 direct 字段照常解码且服务器不变；Direct `isComplete`（`R1-`/24 位 + 对端地址 + 两个端口，不需 `databaseURL`，端口越界 / 缺地址 / 无效码均不完整）；显式 `.direct` 胜过 `R1-` 码的 hosted 推断；direct 字段往返保存；`GroupConfig` 拒绝 `.direct`；`ConfigStore.directEpoch` 从 0 开始并持久化。实现：`ServerKind.direct`（raw `"direct"`）；`AppConfig` 新增 `directPeerHost`/`directListenPort`/`directPeerPort`（additive，旧配置解码为 nil）；`PairingDraft` 新增 direct 字段 / `isDirect` / `normalizedCode` / `config`（仅 Direct 写地址端口，切换服务器保留）/ `runTest`；配对/设置三项单选，选 Direct 时显示配对码 + 对端地址 + 本机监听端口 + 对端端口 + 本机 deviceID（只读）+「测试」，不显示 `databaseURL`；「测试」经 `testHandler`（设置页用现有 channel、欢迎页用一次性 `DirectPairChannel`）调用 `refreshPartnerPresenceNow`；`GroupSettingsPage` 不显示 direct（`GroupConfig.isComplete` 拒绝）；眼动 `localOnly`；`apply(_:)` 按 `effectiveServer` 构造 `DirectPairChannel`（epoch 持久化递增）。`swift build` 无新警告（并清掉了 Direct 测试文件里 3 处既有未用值警告）。

## Task 11 — 端到端集成验证

- **目标**：两个 `--profile` 实例经回环 / Tailscale 互发，覆盖离线补送、presence 单调、连接测试。
- **验收标准**：端到端脚本跑通；`swift build` 无新警告、`swift run LuluCoreTests` 全绿；回归 Hosted / Firebase 线格式不变。
- **前置依赖**：Task 10。
- **状态**：Done
- **测试结果**：3529 → 3538 passed / 0 failed（新增 TC12 / TC13，见下）。`swift build` 无新警告。新增 `scripts/test_direct_pair.sh`（start / stop / reset / check）在本机回环上跑两台 `--profile` 实例：先开 B（dtest-b，监听 12062），再开 A（dtest-a，监听 12061），A 自动触发「测试」与一条自动消息；实测输出「已测试：连接正常 ✓」（B 在线时进一步报「TA 最近在线 ✓」）、「B 已收到消息」，两侧 `history.jsonl` 逐字段一致（`check` 通过）。Hosted / Firebase 线格式回归由 `WebVectors.swift` / `HostedWebVectors.swift` 钉住的向量与 `relay` / `web` 测试承担，本轮 `swift run LuluCoreTests` 全绿即覆盖。
- **实现期修复**（均由端到端实测发现）：
  - `DirectWire` 增加 `start()`：`NWWebSocket.init` 不再自行 `connection.start`，由 `DirectConnection.start()` 在 `onOpen` / `onFrame` / `onClose` 就位后才启动，避免 `.ready` / 关闭早于回调而丢失（probe 超时的主因）。
  - `NWDirectTransport` 的三处 `DirectConnection` 构造统一传入共享串行 `queue`；此前 listener 侧连接缺少 `queue`，`outbox` 被两个队列并发修改导致 `B` 崩溃（`Can't remove first element from an empty collection`）。
  - `DirectConnection.isProbe`（`probe || session.peerProbe`）：响应方从 `dhello.probe` 识别 probe，握手完成后**不发 `ready`、不进 `electable`、不 emit `.authenticated` 给 `DirectLink`**（`DirectLink.handle(.authenticated)` 对 probe 只清理候选）。`completeHandshake` 仅由**发起方** probe 主动关闭（响应方先关会抢在 `dhello4` 之前到达，让 probe 误报不可达）。
  - 新增 TC12 / TC13：TC12 覆盖 `DirectLink.send` 的返回值必须同步可用（生产走异步串行队列，不能靠闭包回写）；TC13 覆盖响应方从 `dhello.probe` 识别 probe（握手完成即关闭、不发 `ready` / `select`、不留候选、不影响 active、不产生 `.authenticated` 事件）。
- **Open Questions**（与冻结规格冲突或需确认，见下节）：
  1. §4 `new_connection_limit(1)` 与 §10「probe 与 active 并存」冲突；实测 1 会让 listener 拒绝 probe，现取 2。
  2. §7 / §10「对端识别 probe 后完成握手即关闭」与实测竞态冲突：响应方先关会抢在 `dhello4` 前到达，probe 误报不可达；现由发起方单独关闭。
  3. §4 的 limit=2 无余量：任何滞留连接（如未及时关闭的入站连接）都会让 probe 静默不被投递（实测中用 `nc` 探测端口即触发）。是否需要调大（如 4）或改为「probe 优先」？

## Open Questions

1. **`nw_listener_set_new_connection_limit(1)`（§4）vs probe 并发（§10）**：spec §4 写 1，但 1 意味着 listener 同时只能处理一条连接；正常连接占用唯一名额时 probe 根本不会被投递（实测 B 接受了 TCP 但 `newConnectionHandler` 不触发）。现实现取满足 §10 的最小值 **2**（active + probe）。若希望留余量（应对滞留连接 / 双方向同时 probe），可取 4；这属于规格改动，需确认。
2. **probe 的关闭方（§7「probe 连接握手完成后直接关闭」）**：字面理解是「对端识别 probe 后完成握手即关闭」，但实测响应方先关会让 `dhello4` 晚于关闭到达发起方，probe 直接超时（`已测试：连不上`）。现实现为**仅发起方 probe 在握手完成后主动关闭**，响应方 probe 不发 `ready` / 不选举 / 不触发业务，连接自然结束。语义与 §10「不影响 active」一致，但与 §7 措辞不同，需确认。
3. **probe 静默丢失**：`newConnectionLimit` 按 listener 当前连接计数；若有连接滞留（未关闭的入站连接），probe 会被静默丢弃（TCP 可连上但永不投递），表现为「连不上」假阴性。是否需要给 probe 单独的重试或更明确的诊断？
