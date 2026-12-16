import Foundation
import LuluCore

/// `DirectLink` 对 `DirectPairChannel` 暴露的最小抽象（docs/direct-v1.md §2/§8）: 事件入口 + 发送 + 生命周期 +
/// probe. 生产实现是 `DirectLink`; 测试注入假 link 覆盖 outbox / ACK / 补送 / 上限.
protocol DirectLinkProtocol: AnyObject {
    var onEvent: ((DirectEvent) -> Void)? { get set }
    func start()
    func stop()
    @discardableResult func send(_ frame: DirectFrame) -> Bool
    func probe(host: String, port: UInt16)
}

extension DirectLink: DirectLinkProtocol {}

/// V1 Direct（P2P）的 app 侧配对通道（docs/direct-v1.md §2/§8/§9）. `@MainActor`, 符合 `PairChannelProtocol`.
/// 持有 Direct Sealer、outbox、history、presence 与 `pendingAcks`; 消费 `DirectEvent` 驱动协议回调;
/// **不接触 NWConnection** — 只通过 `DirectLinkProtocol` 发送帧.
@MainActor
public final class DirectPairChannel: PairChannelProtocol {
    /// outbox 上限（docs/direct-v1.md §8）: 达到则明确拒绝, 不静默丢弃.
    public static let outboxCap = 500

    public let seat: Role
    public let deviceID: String
    private let pairCode: String
    private let sealer: Sealer?
    private let link: DirectLinkProtocol
    private let history: HistoryStore?
    private let outboxStore: OutboxStore?
    private let inboxStore: DirectInboxStore?
    private let store: ConfigStore?
    /// 与选举共用同一次启动递增的 `directEpoch`（docs/direct-v1.md §9）.
    private let epoch: Int64
    private let peerHost: String?
    private let peerPort: UInt16?

    // MARK: 回调（PairChannelProtocol）

    public var onMessage: ((_ message: Message, _ live: Bool) -> Void)?
    public var onPartnerOnline: ((Bool) -> Void)?
    public var onConnection: ((PairChannel.ConnectionState) -> Void)?
    public var onPartnerDND: ((DNDStatus?) -> Void)?
    public var onPartnerFocus: ((FocusStatus?) -> Void)?
    public var onPartnerPresence: ((PresenceInfo?) -> Void)?
    public var onPartnerIdentity: ((PartnerIdentity) -> Void)?
    public var onSeatClash: ((Bool) -> Void)?
    public var onSendFailed: ((Message) -> Void)?
    public var onMessagesFolded: ((_ count: Int) -> Void)?

    // MARK: 我的状态（发布给对端）

    public var dnd: DNDStatus? {
        didSet { if dnd != oldValue { heartbeatNow() } }
    }
    /// v0.10: my pomodoro round, published with every presence.
    public private(set) var focus: FocusStatus?
    /// v0.11: who I am, published with every presence.
    public private(set) var identity: PresenceIdentity?
    /// v0.12: my city.
    public private(set) var place: WeatherPlace?
    /// v0.14.2: how my pet looks.
    public private(set) var look: PresenceLook?
    public private(set) var appVersion: String?

    // MARK: 只读状态

    public private(set) var connectionState: PairChannel.ConnectionState = .offline
    public private(set) var partnerPresence: PresenceInfo?
    public private(set) var partnerDND: DNDStatus?
    public private(set) var partnerFocus: FocusStatus?
    /// True while the partner has never sent presence for this pair code.
    public private(set) var partnerNeverSeen = false
    /// 收到的消息（用于 partner identity 解析与去重）.
    public private(set) var outbox: [Message] = []
    public private(set) var failedIds: [String] = []
    public var partnerIdentity: PartnerIdentity {
        PartnerIdentity.resolve(partnerSeat: seat.partner, presence: partnerPresence, lastMessageCharacter: lastPartnerCharacter)
    }

    public var presenceThresholdMs: Int64 = Presence.thresholdMs

    // MARK: 私有状态

    private var started = false
    private var stopped = true
    private var signedOff = false
    /// 已入 outbox 但尚未成功发出的消息 id（FIFO 补送用）.
    private var unsent: Set<String> = []
    /// 已持久化、但 ACK 还没发出去的对端消息 id（docs/direct-v1.md §8）.
    private var pendingAcks: [String] = []
    private var lastSentTs: Int64 = 0
    private var lastPartnerCharacter: PetCharacter?
    private var lastReportedIdentity: PartnerIdentity?
    private var partnerOnline: Bool?
    private var activeConnection: ObjectIdentifier?
    private var presenceSeq: Int64 = 0
    private var lastAppliedPresence: (epoch: Int64, seq: Int64)?
    private var presenceTask: Task<Void, Never>?

    private typealias Snapshot = OutboxStore.Snapshot

    /// 生产入口: 从配置构造 `DirectLink`（Network.framework 传输）与存储. `epoch` 由调用方递增后传入
    /// （每次应用启动一次, docs/direct-v1.md §9）.
    public convenience init(config: AppConfig, store: ConfigStore, history: HistoryStore?, appVersion: String?, epoch: Int64) {
        guard let keys = DirectLinkKeys.from(pairCode: config.pairCode) else {
            fatalError("DirectPairChannel: invalid Direct pair code")
        }
        let peerHost = DirectPeer.normalizeHost(config.directPeerHost ?? "")
        let peerPort = UInt16(config.directPeerPort ?? DirectPeer.defaultPort)
        let listenPort = UInt16(config.directListenPort ?? DirectPeer.defaultPort)
        let queue = DispatchQueue(label: "lulupet.direct.link.\(config.role.rawValue)")
        let transport = NWDirectTransport(keys: keys, seat: config.role, deviceID: store.deviceId,
                                         appVersion: appVersion ?? "", nonceCache: DirectNonceCache(), queue: queue)
        let link = DirectLink(keys: keys, seat: config.role, deviceID: store.deviceId, appVersion: appVersion ?? "",
                              epoch: epoch, peerHost: peerHost, peerPort: peerPort, listenPort: listenPort,
                              queue: queue, transport: transport)
        self.init(pairCode: config.pairCode, seat: config.role, deviceID: store.deviceId, appVersion: appVersion,
                  epoch: epoch, peerHost: peerHost.isEmpty ? nil : peerHost, peerPort: peerPort,
                  link: link, store: store, history: history)
    }

    /// 注入 link 与存储的内部初始化（测试用）; 生产入口由 AppDelegate 构造 `DirectLink` 后调用.
    init(pairCode: String, seat: Role, deviceID: String, appVersion: String?, epoch: Int64,
         peerHost: String? = nil, peerPort: UInt16? = nil,
         link: DirectLinkProtocol, store: ConfigStore? = nil, history: HistoryStore? = nil,
         outboxStore: OutboxStore? = nil, inboxStore: DirectInboxStore? = nil) {
        self.pairCode = pairCode
        self.seat = seat
        self.deviceID = deviceID
        self.appVersion = appVersion
        self.epoch = epoch
        self.peerHost = peerHost
        self.peerPort = peerPort
        self.sealer = Sealer.direct(pairCode: pairCode)
        self.link = link
        self.store = store
        self.history = history
        let dir = history?.fileURL.deletingLastPathComponent()
        self.outboxStore = outboxStore ?? dir.map { OutboxStore(directory: $0) }
        self.inboxStore = inboxStore ?? dir.map { DirectInboxStore(directory: $0) }
        // 启动恢复（docs/direct-v1.md §8）: outbox 有而 history 缺的补入 history; pendingAcks 载入内存.
        if let outboxStore {
            let snap = outboxStore.load(pairCode: pairCode, role: seat)
            outbox = snap.pending
            failedIds = snap.failed
            lastSentTs = snap.pending.map(\.ts).max() ?? 0
            unsent = Set(snap.pending.map(\.id))
            if !snap.pending.isEmpty { history?.merge(snap.pending) }
        }
        if let inboxStore {
            pendingAcks = inboxStore.load(pairCode: pairCode).pendingAcks
        }
    }

    // MARK: 生命周期

    public func start() {
        stop()
        stopped = false
        started = true
        signedOff = false
        link.onEvent = { [weak self] event in
            guard let self else { return }
            // DirectLink 在内部串行队列发事件; 回调需落在主 actor. 已在主线程时同步处理（测试假 link
            // 直接emit）, 否则 hop 到主 actor.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.handle(event) }
            } else {
                Task { @MainActor in self.handle(event) }
            }
        }
        link.start()
        startPresenceLoop()
        flushOutbox()
    }

    public func stop() {
        stopped = true
        started = false
        presenceTask?.cancel()
        presenceTask = nil
        link.onEvent = nil
        link.stop()
    }

    public func signOffBlocking(timeout: TimeInterval = 1.5) {
        signedOff = true
        link.send(.signoff(reason: "quit"))
    }

    public func resumeAfterSignOff() {
        signedOff = false
        guard started, !stopped else { return }
        heartbeatNow()
    }

    // MARK: 事件

    private func handle(_ event: DirectEvent) {
        guard !stopped else { return }
        switch event {
        case .state(let state): apply(state)
        case .active(let connection): handleActive(connection)
        case .frame(let frame, let connection): handle(frame, from: connection)
        case .authenticated(_, let peer): handleAuthenticated(peer)
        case .probe: break   // 连接测试结果由 `refreshPartnerPresence` 的语义承载; V1 不单独回调
        }
    }

    private func apply(_ state: PairChannel.ConnectionState) {
        connectionState = state
        onConnection?(state)
    }

    private func handleActive(_ connection: DirectConnection) {
        let id = ObjectIdentifier(connection)
        guard id != activeConnection else { return }
        activeConnection = id
        // 新链路就绪: 先补发积压 ACK, 再按 FIFO 补送整个 outbox（幂等, 接收端去重）.
        flushPendingAcks()
        unsent.formUnion(outbox.map(\.id))
        flushOutbox()
    }

    private func handle(_ frame: DirectFrame, from connection: DirectConnection) {
        switch frame {
        case .msg(let id, let payload): handleMessage(id: id, payload: payload)
        case .ack(let id): handleAck(id)
        case .presence(let payload): handlePresence(payload)
        case .signoff: partnerWentOffline()
        case .ready, .select, .selectAck: break   // 选举帧, 不属于业务层
        }
    }

    // MARK: 入站消息（docs/direct-v1.md §8）

    /// 严格顺序: 开密封 → 校验 `inner.id == 帧 id` → decode → 去重 → 追加 history → 写 `pendingAcks` →
    /// 在 active 上发 ACK → 发送成功后移除并持久化 → 回调. 重复消息不重复入库但仍 ACK.
    private func handleMessage(id: String, payload: [String: Any]) {
        guard let sealer else { return }
        let inner: [String: Any]
        do {
            let data = try sealer.openBytes(path: "messages/\(id)", envelope: payload)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let innerId = obj["id"] as? String, innerId == id else { return }
            inner = obj
        } catch { return }
        guard let message = Message.decode(firebaseKey: id, value: inner) else { return }

        let duplicate = (history?.contains(id: id) ?? false) || outbox.contains { $0.id == id }
        // 先持久化: history 先于 ACK.
        if !duplicate, let history { history.append(message) }
        addPendingAck(id)
        sendAck(id)

        if !duplicate {
            lastPartnerCharacter = message.character ?? lastPartnerCharacter
            onMessage?(message, activeConnection != nil)
            reportIdentity()
        }
    }

    private func handleAck(_ id: String) {
        guard outbox.contains(where: { $0.id == id }) else { return }
        outbox.removeAll { $0.id == id }
        unsent.remove(id)
        persistOutbox()
    }

    private func partnerWentOffline() {
        report(online: false)
    }

    // MARK: 出站消息

    @discardableResult
    public func send(_ message: Message) -> Message {
        var m = message
        m.ts = max(m.ts, lastSentTs + 1)
        lastSentTs = m.ts
        if !PushKey.isValid(m.id) { m.id = PushKey.generate(at: m.ts) }
        m.localId = nil
        guard outbox.count < Self.outboxCap else {
            onSendFailed?(m)   // 明确拒绝, 不静默丢弃
            return m
        }
        outbox.append(m)
        unsent.insert(m.id)
        history?.append(m)
        persistOutbox()
        flushOutbox()
        return m
    }

    /// 按 FIFO 补送 `unsent` 中的消息; 无 active 时 `send` 返回 false, 留在 outbox 等下次.
    private func flushOutbox() {
        guard !stopped, started else { return }
        for m in outbox where unsent.contains(m.id) {
            guard let frame = makeMessageFrame(m) else { continue }
            if link.send(frame) { unsent.remove(m.id) } else { break }
        }
    }

    private func makeMessageFrame(_ m: Message) -> DirectFrame? {
        guard let sealer else { return nil }
        let outer: [String: OuterValue] = ["from": .string(m.from.rawValue), "ts": .int(m.ts),
                                           "kind": .string("sealed"), "v": .int(2)]
        guard let env = try? sealer.seal(path: "messages/\(m.id)", outer: outer, plaintext: m.directPayload()) else { return nil }
        return .msg(id: m.id, payload: env)
    }

    // MARK: ACK 队列

    private func addPendingAck(_ id: String) {
        guard !pendingAcks.contains(id) else { return }
        pendingAcks.append(id)
        persistInbox()
    }

    private func removePendingAck(_ id: String) {
        guard pendingAcks.contains(id) else { return }
        pendingAcks.removeAll { $0 == id }
        persistInbox()
    }

    private func persistInbox() {
        inboxStore?.save(DirectInboxStore.Snapshot(pendingAcks: pendingAcks), pairCode: pairCode)
    }

    /// 在 active 上发 ACK; 发送成功后才从 `pendingAcks` 移除（无 active → 保留, 重连补发）.
    @discardableResult
    private func sendAck(_ id: String) -> Bool {
        let ok = link.send(.ack(id: id))
        if ok { removePendingAck(id) }
        return ok
    }

    /// 重连后按 FIFO 补发所有 `pendingAcks`（幂等, 接收端去重）.
    private func flushPendingAcks() {
        guard !stopped else { return }
        for id in pendingAcks { _ = sendAck(id) }
    }

    // MARK: Presence（docs/direct-v1.md §9）

    private func startPresenceLoop() {
        presenceTask?.cancel()
        presenceTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Presence.heartbeatInterval))
                guard !Task.isCancelled, self.started, !self.stopped else { return }
                self.sendPresence()
            }
        }
    }

    private var publishedFocus: FocusStatus? { focus.flatMap { $0.isActive(nowMs: nowMs()) ? $0 : nil } }

    private func sendPresence() {
        guard let sealer, !signedOff else { return }
        presenceSeq += 1
        var payload = PresenceInfo.payload(lastSeen: nowMs(), dnd: dnd, focus: publishedFocus,
                                           character: identity?.character, mode: identity?.mode,
                                           device: identity?.device, app: appVersion, place: place, look: look)
        payload["epoch"] = epoch
        payload["seq"] = presenceSeq
        let outer: [String: OuterValue] = ["from": .string(seat.rawValue), "ts": .int(nowMs()),
                                           "kind": .string("sealed"), "v": .int(2)]
        guard let plaintext = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let env = try? sealer.seal(path: "presence/\(seat.rawValue)", outer: outer, plaintext: plaintext) else { return }
        link.send(.presence(payload: env))
    }

    private func handlePresence(_ payload: [String: Any]) {
        guard let sealer,
              let data = try? sealer.openBytes(path: "presence/\(seat.partner.rawValue)", envelope: payload),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let version = ((obj["epoch"] as? NSNumber)?.int64Value ?? 0, (obj["seq"] as? NSNumber)?.int64Value ?? 0)
        // 严格字典序更大才应用: 旧连接迟到的低版本 presence 不覆盖新状态.
        if let last = lastAppliedPresence, !(version > last) { return }
        lastAppliedPresence = version
        apply(PresenceInfo.decode(data))
    }

    private func apply(_ info: PresenceInfo?) {
        let changed = info != partnerPresence
        partnerPresence = info
        partnerNeverSeen = info?.lastSeen == nil && info?.dnd == nil
        report(online: Presence.isOnline(lastSeen: info?.lastSeen, now: nowMs(), thresholdMs: presenceThresholdMs))
        let d = info?.dnd.flatMap { $0.isActive(nowMs: nowMs()) ? $0 : nil }
        if d != partnerDND {
            partnerDND = d
            onPartnerDND?(d)
        }
        let f = info?.focus.flatMap { $0.isActive(nowMs: nowMs()) ? $0 : nil }
        if f != partnerFocus {
            partnerFocus = f
            onPartnerFocus?(f)
        }
        if changed { onPartnerPresence?(info) }
        reportIdentity()
    }

    private func handleAuthenticated(_ peer: DirectConnection.PeerIdentity) {
        guard peer.seat == seat, peer.device != deviceID else { return }
        // Direct 只有两台 Mac; 同一 seat 且不同 device 才有 SeatClash 意义.
        onSeatClash?(true)
    }

    private func heartbeatNow() {
        guard started, !stopped, !signedOff else { return }
        sendPresence()
    }

    // MARK: 动作

    public func markRead(_ message: Message) {
        // Direct V1: 只更新本地已读游标, 不同步对端（docs/direct-v1.md §11）.
        guard let store else { return }
        store.lastReadTs = max(store.lastReadTs, message.ts)
    }

    public func partnerReach(connected: Bool) -> PartnerReach {
        Presence.reach(connected: connected, info: partnerPresence, nowMs: nowMs(), thresholdMs: presenceThresholdMs)
    }

    /// 连接测试（docs/direct-v1.md §3/§10）: Direct 下触发一次 probe, 返回最近已知在线状态.
    public func refreshPartnerPresence(timeout: TimeInterval = 1.5) async -> Bool? {
        if let peerHost, let peerPort { link.probe(host: peerHost, port: peerPort) }
        return Presence.isOnline(lastSeen: partnerPresence?.lastSeen, now: nowMs(), thresholdMs: presenceThresholdMs)
    }

    public func refreshPartnerPresenceNow(timeout: TimeInterval = 2, completion: @escaping @MainActor (Bool?) -> Void) {
        Task { @MainActor [weak self] in
            let online = await self?.refreshPartnerPresence(timeout: timeout)
            completion(online)
        }
    }

    /// 连接测试的 probe 结果（docs/direct-v1.md §10）: 等 `DirectLink` 的三分类结果, 5s 整体超时由 probe 内部兜底.
    public func probeResult(host: String, port: UInt16) async -> DirectProbeResult {
        await withCheckedContinuation { (cont: CheckedContinuation<DirectProbeResult, Never>) in
            // 包装原回调, 只截取 probe 事件; 结果到达后恢复原回调（常开通道）.
            let previous = link.onEvent
            link.onEvent = { [weak self] event in
                previous?(event)
                guard case .probe(let result) = event else { return }
                self?.link.onEvent = previous
                cont.resume(returning: result)
            }
            link.probe(host: host, port: port)
        }
    }

    // MARK: 发布我的状态

    public func setIdentity(character: PetCharacter, mode: PairMode, device: String) {
        let new = PresenceIdentity(character: character, mode: mode, device: device)
        guard new != identity else { return }
        identity = new
        heartbeatNow()
    }

    public func setAppVersion(_ version: String?) {
        guard version != appVersion else { return }
        appVersion = version
        heartbeatNow()
    }

    public func setPlace(_ place: WeatherPlace?) {
        guard place != self.place else { return }
        self.place = place
        heartbeatNow()
    }

    public func setLook(_ look: PresenceLook?) {
        guard look != self.look else { return }
        self.look = look
        heartbeatNow()
    }

    public func setFocus(_ focus: FocusStatus?) {
        guard focus != self.focus else { return }
        self.focus = focus
        heartbeatNow()
    }

    // MARK: 持久化

    private func persistOutbox() {
        guard !stopped, let outboxStore else { return }
        outboxStore.save(Snapshot(pending: outbox, failed: failedIds), pairCode: pairCode, role: seat)
    }

    // MARK: 报告

    private func report(online: Bool) {
        guard online != partnerOnline else { return }
        partnerOnline = online
        onPartnerOnline?(online)
    }

    private func reportIdentity() {
        let id = partnerIdentity
        guard id != lastReportedIdentity else { return }
        lastReportedIdentity = id
        onPartnerIdentity?(id)
    }
}
