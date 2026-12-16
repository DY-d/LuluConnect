import Foundation
import Network
import LuluCore

/// `DirectLink` 对外的协调事件（docs/direct-v1.md §2）: 连接状态、选举出的 active、收到的业务帧、probe 结果.
enum DirectEvent: Equatable {
    case state(PairChannel.ConnectionState)
    case active(DirectConnection)
    case frame(DirectFrame, DirectConnection)
    case authenticated(DirectConnection, DirectConnection.PeerIdentity)
    case probe(DirectProbeResult)
}

extension DirectEvent {
    static func == (lhs: DirectEvent, rhs: DirectEvent) -> Bool {
        switch (lhs, rhs) {
        case (.state(let a), .state(let b)): return a == b
        case (.active(let a), .active(let b)): return a === b
        case (.frame(let f1, let a), .frame(let f2, let b)): return f1 == f2 && a === b
        case (.authenticated(let a, let p1), .authenticated(let b, let p2)): return a === b && p1 == p2
        case (.probe(let a), .probe(let b)): return a == b
        default: return false
        }
    }
}

/// 连接测试（probe）结果（docs/direct-v1.md §10）: 三分类失败 + 成功.
public enum DirectProbeResult: Equatable {
    case ok
    /// 地址不可达 / 超时.
    case unreachable
    /// 配对码不一致 / HMAC 失败.
    case authenticationFailed
    /// 地址非法.
    case invalidAddress
}

/// `DirectLink` 的定时器抽象: 生产用 GCD, 测试用手动时钟推进.
protocol DirectScheduling {
    var now: Date { get }
    func after(_ seconds: TimeInterval, _ work: @escaping () -> Void)
}

final class GCDDirectScheduling: DirectScheduling {
    private let queue: DispatchQueue
    init(queue: DispatchQueue) { self.queue = queue }
    var now: Date { Date() }
    func after(_ seconds: TimeInterval, _ work: @escaping () -> Void) {
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

/// 测试用: `advance` 触发到期任务.
final class ManualDirectScheduling: DirectScheduling {
    private(set) var now = Date(timeIntervalSince1970: 1_700_000_000)
    private var jobs: [(due: Date, work: () -> Void)] = []
    func after(_ seconds: TimeInterval, _ work: @escaping () -> Void) {
        jobs.append((now.addingTimeInterval(seconds), work))
    }
    func advance(_ seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        let due = jobs.filter { $0.due <= now }
        jobs.removeAll { $0.due <= now }
        for job in due { job.work() }
    }
}

/// listener 状态（docs/direct-v1.md §4）.
enum DirectListenerState: Equatable {
    case ready
    case portInUse
    case failed
}

/// `DirectLink` 的传输抽象（拨号 / 监听）. 生产实现是 `NWDirectTransport`; 测试直接注入连接.
protocol DirectLinkTransport: AnyObject {
    /// 主动拨号（发起方连接, 已 `start`）; 失败返回 nil.
    func dial(host: String, port: UInt16) -> DirectConnection?
    /// 常驻监听; 接受到的连接经 `onAccept` 交回, 状态经 `onState` 上报.
    func listen(port: UInt16, onAccept: @escaping (DirectConnection) -> Void, onState: @escaping (DirectListenerState) -> Void)
    /// 造一条 probe 连接（发起方, `probe = true`）.
    func makeProbeConnection(host: String, port: UInt16) -> DirectConnection?
    func stop()
}

/// `Network.framework` 传输: `NWConnection` + `NWProtocolWebSocket` 拨号, `NWListener` 常开监听.
final class NWDirectTransport: DirectLinkTransport {
    private let keys: DirectLinkKeys
    private let seat: Role
    private let deviceID: String
    private let appVersion: String
    private let nonceCache: DirectNonceCache
    private let queue: DispatchQueue
    private var listener: NWListener?
    private var sockets: [NWWebSocket] = []

    init(keys: DirectLinkKeys, seat: Role, deviceID: String, appVersion: String, nonceCache: DirectNonceCache, queue: DispatchQueue) {
        self.keys = keys
        self.seat = seat
        self.deviceID = deviceID
        self.appVersion = appVersion
        self.nonceCache = nonceCache
        self.queue = queue
    }

    func dial(host: String, port: UInt16) -> DirectConnection? {
        let wire = NWWebSocket(host: host, port: port)
        sockets.append(wire)
        return DirectConnection(wire: wire, queue: queue, keys: keys, seat: seat, deviceID: deviceID, appVersion: appVersion,
                                direction: .initiator, nonceCache: nonceCache, onEvent: { _ in })
    }

    func makeProbeConnection(host: String, port: UInt16) -> DirectConnection? {
        let wire = NWWebSocket(host: host, port: port)
        sockets.append(wire)
        return DirectConnection(wire: wire, queue: queue, keys: keys, seat: seat, deviceID: deviceID, appVersion: appVersion,
                                direction: .initiator, probe: true, nonceCache: nonceCache, onEvent: { _ in })
    }

    func listen(port: UInt16, onAccept: @escaping (DirectConnection) -> Void, onState: @escaping (DirectListenerState) -> Void) {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.skipHandshake = true
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params, on: NWEndpoint.Port(integerLiteral: port)) else {
            onState(.failed)
            return
        }
        // spec §4 写的是 `new_connection_limit(1)`; 但 1 会让 listener 在正常连接占用唯一名额时拒绝 probe
        // （§10 要求 probe 与 active 并存）, 这里取满足 §10 的最小值 2. 见 docs/direct-v1-tasks.md 的 Open Questions.
        listener.newConnectionLimit = 2
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: onState(.ready)
            case .failed(let error):
                if case .posix(let code) = error, code == .EADDRINUSE { onState(.portInUse) }
                else { onState(.failed) }
                self?.listener = nil
            case .cancelled:
                self?.listener = nil
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] nwConnection in
            guard let self else { return }
            let conn = DirectConnection(wire: NWWebSocket(connection: nwConnection), queue: self.queue, keys: self.keys,
                                        seat: self.seat, deviceID: self.deviceID, appVersion: self.appVersion,
                                        direction: .responder, nonceCache: self.nonceCache, onEvent: { _ in })
            onAccept(conn)
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        sockets.forEach { $0.close() }
        sockets.removeAll()
    }
}

/// Direct 连接协调器（docs/direct-v1.md §2/§4/§7）: 一个进程一个. 持有候选 `DirectConnection` 集合、listener、
/// 拨号退避与选举状态; 向外发 `DirectEvent`; **不持 Sealer / K_auth、不解密**. 所有状态经内部串行队列处理.
final class DirectLink {
    /// 一条候选连接及其选举状态.
    private struct Candidate {
        let connection: DirectConnection
        var confirmed = false
        var retired = false
        var connKey: DirectConnKey? { connection.connKey }
    }

    let keys: DirectLinkKeys
    let seat: Role
    let deviceID: String
    /// 每次应用启动持久化递增一次（docs/direct-v1.md §9）; 测试可模拟对端重启.
    var epoch: Int64
    let peerHost: String
    let peerPort: UInt16
    let listenPort: UInt16

    var onEvent: ((DirectEvent) -> Void)?

    private let queue: DispatchQueue?
    private let scheduling: DirectScheduling
    private let transport: DirectLinkTransport?
    private let settleInterval: TimeInterval
    private let graceInterval: TimeInterval
    private let authBackoff: TimeInterval

    private var candidates: [Candidate] = []
    private var active: DirectConnection?
    private var generation: Int64 = 0
    private var myChoice: DirectConnKey?
    private var peerEpoch: Int64?
    private var peerGeneration: Int64?
    /// 每条连接已处理的最近一次对端 select（用于同连接幂等 / 冲突检测）.
    private var seenPeerSelect: [ObjectIdentifier: (epoch: Int64, gen: Int64, ck: DirectConnKey)] = [:]
    private var backoff: TimeInterval = 1
    private var dialing = false
    private var dialAttempts = 0
    private var listenerWarning: String?
    private var lastError: String?
    private var graceDeadline: Date?
    private var started = false
    private var probes: [DirectConnection] = []

    init(keys: DirectLinkKeys, seat: Role, deviceID: String, appVersion: String, epoch: Int64,
         peerHost: String, peerPort: UInt16, listenPort: UInt16,
         queue: DispatchQueue? = nil, scheduling: DirectScheduling? = nil, transport: DirectLinkTransport? = nil,
         settleInterval: TimeInterval = 2, graceInterval: TimeInterval = 30, authBackoff: TimeInterval = 60,
         onEvent: ((DirectEvent) -> Void)? = nil) {
        self.keys = keys
        self.seat = seat
        self.deviceID = deviceID
        self.epoch = epoch
        self.peerHost = peerHost
        self.peerPort = peerPort
        self.listenPort = listenPort
        self.queue = queue
        self.scheduling = scheduling ?? GCDDirectScheduling(queue: queue ?? DispatchQueue(label: "lulupet.direct.link"))
        self.transport = transport
        self.settleInterval = settleInterval
        self.graceInterval = graceInterval
        self.authBackoff = authBackoff
        self.onEvent = onEvent
    }

    private func schedule(_ work: @escaping () -> Void) {
        if let queue { queue.async(execute: work) } else { work() }
    }

    var activeConnection: DirectConnection? { active }
    var candidateCount: Int { candidates.count }
    var dialAttemptCount: Int { dialAttempts }
    var currentBackoff: TimeInterval { backoff }
    /// 以下供选举测试断言（@testable）.
    var localGeneration: Int64 { generation }
    var choice: DirectConnKey? { myChoice }
    var lastPeerEpoch: Int64? { peerEpoch }
    var pendingGrace: Bool { graceDeadline != nil }
    var confirmedCount: Int { candidates.filter { !$0.retired && $0.confirmed }.count }

    // MARK: - 生命周期

    func start() {
        schedule {
            guard !self.started else { return }
            self.started = true
            self.transport?.listen(port: self.listenPort, onAccept: { [weak self] conn in self?.accept(conn) },
                                   onState: { [weak self] state in self?.handleListener(state) })
            self.scheduleDial()
        }
    }

    func stop() {
        schedule {
            self.started = false
            self.transport?.stop()
            self.candidates.forEach { $0.connection.close() }
            self.candidates.removeAll()
            self.probes.forEach { $0.close() }
            self.probes.removeAll()
            self.active = nil
            self.myChoice = nil
            self.graceDeadline = nil
            self.emit(.state(.offline))
        }
    }

    /// 接受 listener 给出的连接（响应方）.
    func accept(_ connection: DirectConnection) {
        schedule {
            connection.onEvent = { [weak self] event in self?.handle(event, from: connection) }
            connection.start()
            self.adopt(connection)
        }
    }

    /// 拨号成功（发起方）.
    func addDialed(_ connection: DirectConnection) {
        schedule {
            connection.onEvent = { [weak self] event in self?.handle(event, from: connection) }
            connection.start()
            self.adopt(connection)
        }
    }

    /// 经 active 连接发送业务帧（无 active 时返回 false, 由调用方留在 outbox）.
    /// 返回值必须同步可用: `schedule` 是异步的, 不能靠闭包回写.
    @discardableResult func send(_ frame: DirectFrame) -> Bool {
        guard let active, active.currentState == .electable else { return false }
        schedule { [weak self] in
            guard let self, self.active === active, active.currentState == .electable else { return }
            active.send(frame)
        }
        return true
    }

    /// 连接测试（docs/direct-v1.md §10）: 独立 probe 连接, 5s 整体超时, 不影响 active / 选举.
    func probe(host: String, port: UInt16) {
        schedule {
            guard let conn = self.transport?.makeProbeConnection(host: host, port: port) else {
                self.emit(.probe(.invalidAddress))
                return
            }
            self.probes.append(conn)
            conn.onEvent = { [weak self] event in
                self?.schedule { self?.handleProbeEvent(event, from: conn, host: host) }
            }
            conn.start()
            self.scheduling.after(5) { [weak self] in
                self?.schedule {
                    guard let self, self.probes.contains(where: { $0 === conn }) else { return }
                    self.finishProbe(conn, .unreachable)
                }
            }
        }
    }

    // MARK: - 选举

    private func adopt(_ connection: DirectConnection) {
        if let key = connection.connKey, candidates.contains(where: { $0.connKey == key }) {
            connection.close()   // 重复 connKey → 拒绝候选（TC9）
            return
        }
        candidates.append(Candidate(connection: connection))
        elect()
    }

    /// 收到 `ready` 双方交换完成 → 该连接可参与选举.
    private func elect() {
        let electable = candidates.filter { !$0.retired && $0.connection.currentState == .electable }
        guard let choice = electable.compactMap(\.connKey).min() else { return }
        if choice != myChoice {
            myChoice = choice
            generation += 1
            candidates.indices.forEach { candidates[$0].confirmed = false }
            seenPeerSelect.removeAll()
        }
        broadcastSelect()
        scheduleSettle()
    }

    private func broadcastSelect() {
        guard let choice = myChoice else { return }
        for c in candidates where !c.retired && c.connection.currentState == .electable {
            c.connection.broadcastSelect(epoch: epoch, gen: generation, ck: choice)
        }
    }

    /// `T_settle` 周期重发 select（docs/direct-v1.md §7）.
    private func scheduleSettle() {
        scheduling.after(settleInterval) { [weak self] in
            self?.schedule {
                guard let self, self.active == nil || self.candidates.contains(where: { !$0.retired && $0.confirmed }) else { return }
                self.broadcastSelect()
                self.scheduleSettle()
            }
        }
    }

    private func handleSelect(_ connection: DirectConnection, epoch: Int64, gen: Int64, ck: DirectConnKey) {
        // 对端 epoch 过期 → 丢弃（TC8）
        if let pe = peerEpoch, epoch < pe { return }
        if epoch == peerEpoch, gen < (peerGeneration ?? -1) { return }
        if epoch > (peerEpoch ?? -1) {
            // 对端重启: 旧 select 丢弃, 清空未完成确认（TC8）
            peerEpoch = epoch
            peerGeneration = gen
            candidates.indices.forEach { candidates[$0].confirmed = false }
            seenPeerSelect.removeAll()
        }
        let connID = ObjectIdentifier(connection)
        if let last = seenPeerSelect[connID], last.epoch == epoch, last.gen == gen {
            // 同一连接同一 (epoch, gen): 相同 ck 幂等; 不同 ck 协议冲突 → 丢弃并告警, 不清理任何连接.
            return
        }
        seenPeerSelect[connID] = (epoch, gen, ck)
        peerGeneration = max(peerGeneration ?? -1, gen)
        if ck == myChoice, let i = candidates.firstIndex(where: { $0.connection === connection }) {
            candidates[i].confirmed = true
            converge()
        }
    }

    /// `confirmed` 后: 把 connKey == myChoice 的连接提升为 active.
    private func converge() {
        guard let choice = myChoice else { return }
        guard let winner = candidates.first(where: { !$0.retired && $0.confirmed && $0.connKey == choice }) else { return }
        promote(winner.connection)
    }

    /// 提升 `connection` 为唯一 active, 取消其他 electable 非 active 连接（内部 `.electedOut`）.
    private func promote(_ connection: DirectConnection) {
        guard active !== connection else { return }
        let previous = active
        active = connection
        if let previous, previous !== connection {
            retire(previous)
        }
        for c in candidates where c.connection !== connection && !c.retired && c.connection.currentState == .electable {
            retire(c.connection)
        }
        graceDeadline = nil
        lastError = nil
        broadcastSelect()
        emit(.active(connection))
        updateState()
    }

    private func retire(_ connection: DirectConnection) {
        if let i = candidates.firstIndex(where: { $0.connection === connection }) { candidates[i].retired = true }
        connection.close()   // 内部 .electedOut: 不上线、不发 signoff、不触发 partnerOffline
    }

    // MARK: - 事件

    private func handle(_ event: DirectConnectionEvent, from connection: DirectConnection) {
        switch event {
        case .authenticated(let peer):
            // 响应方 probe: 不进候选 / 不选举 / 不触发业务与连接状态（docs/direct-v1.md §10）.
            guard !connection.isProbe else {
                candidates.removeAll { $0.connection === connection }
                updateState()
                return
            }
            emit(.authenticated(connection, peer))
            elect()
        case .electable:
            elect()
        case .select(let epoch, let gen, let ck):
            handleSelect(connection, epoch: epoch, gen: gen, ck: ck)
        case .frame(let frame):
            emit(.frame(frame, connection))
        case .failed(let failure):
            handleFailed(connection, failure)
        case .closed(let reason):
            handleClosed(connection, reason: reason)
        }
    }

    private func handleClosed(_ connection: DirectConnection, reason: DirectWireClose) {
        let wasActive = connection === active
        let wasRetired = candidates.first(where: { $0.connection === connection })?.retired ?? false
        candidates.removeAll { $0.connection === connection }
        if let i = probes.firstIndex(where: { $0 === connection }) {
            probes.remove(at: i)
            return
        }
        guard wasActive else {
            // 败者 / 普通候选断开: 不影响 active 与状态（TC11: 败者断开不触发 offline）
            _ = wasRetired
            return
        }
        handleActiveLost()
    }

    /// active 丢失: 优先从 electable 候选立即提升（不退避, TC3/TC5）; 无候选则 30s 宽限不报 offline（TC4）.
    private func handleActiveLost() {
        active = nil
        graceDeadline = nil
        if let best = bestElectableKey(), let winner = candidates.first(where: { !$0.retired && $0.connKey == best }) {
            if let i = candidates.firstIndex(where: { $0.connection === winner.connection }) { candidates[i].confirmed = true }
            promote(winner.connection)
            return
        }
        graceDeadline = scheduling.now.addingTimeInterval(graceInterval)
        scheduling.after(graceInterval) { [weak self] in self?.schedule { self?.resolveGrace() } }
        updateState()
    }

    private func bestElectableKey() -> DirectConnKey? {
        candidates.filter({ !$0.retired && $0.connection.currentState == .electable }).compactMap(\.connKey).min()
    }

    private func resolveGrace() {
        guard active == nil, let deadline = graceDeadline, scheduling.now >= deadline else { return }
        graceDeadline = nil
        if let best = bestElectableKey(), let winner = candidates.first(where: { !$0.retired && $0.connKey == best }) {
            if let i = candidates.firstIndex(where: { $0.connection === winner.connection }) { candidates[i].confirmed = true }
            promote(winner.connection)
        } else {
            updateState()
            scheduleDial()
        }
    }

    private func handleFailed(_ connection: DirectConnection, _ failure: DirectConnectionFailure) {
        let wasActive = connection === active
        candidates.removeAll { $0.connection === connection }
        if let i = probes.firstIndex(where: { $0 === connection }) {
            probes.remove(at: i)
            return
        }
        switch failure {
        case .authentication, .handshake:
            lastError = "认证失败"
            scheduling.after(authBackoff) { [weak self] in self?.schedule { self?.scheduleDial() } }
        default:
            break
        }
        if wasActive {
            handleActiveLost()
        } else {
            updateState()
        }
    }

    private func handleListener(_ state: DirectListenerState) {
        switch state {
        case .ready:
            listenerWarning = nil
        case .portInUse:
            listenerWarning = "监听端口被占用"
            lastError = listenerWarning
        case .failed:
            listenerWarning = "监听失败"
        }
        updateState()
    }

    private func handleProbeEvent(_ event: DirectConnectionEvent, from connection: DirectConnection, host: String) {
        switch event {
        case .authenticated:
            finishProbe(connection, .ok)
        case .failed(let failure):
            switch failure {
            case .authentication, .handshake: finishProbe(connection, .authenticationFailed)
            case .protocolFrame: finishProbe(connection, .invalidAddress)
            case .transport: finishProbe(connection, .unreachable)
            }
        case .closed:
            finishProbe(connection, .unreachable)
        default:
            break
        }
    }

    private func finishProbe(_ connection: DirectConnection, _ result: DirectProbeResult) {
        guard let i = probes.firstIndex(where: { $0 === connection }) else { return }
        probes.remove(at: i)
        connection.close()
        emit(.probe(result))
    }

    // MARK: - 拨号

    private func scheduleDial() {
        guard started, let transport, active == nil, !dialing else { return }
        dialing = true
        scheduling.after(backoff) { [weak self] in
            guard let self, self.started, self.active == nil else { self?.dialing = false; return }
            self.dialAttempts += 1
            if let conn = transport.dial(host: self.peerHost, port: self.peerPort) {
                self.backoff = 1
                self.addDialed(conn)
            } else {
                self.backoff = min(max(self.backoff * 2, 1), 30)
                self.dialing = false
                self.scheduleDial()   // 失败按新退避继续重试
                return
            }
            self.dialing = false
        }
    }

    /// 连接稳定 ≥30s 才重置退避（复用 `StreamBackoff.stableAfter`）.
    private func noteStableConnection() {
        backoff = StreamBackoff.afterConnection(current: backoff, livedFor: graceInterval)
    }

    // MARK: - 状态

    private func updateState() {
        let state: PairChannel.ConnectionState
        if active != nil {
            state = .connected
        } else if let error = lastError {
            state = .misconfigured(error)
        } else if candidates.contains(where: { !$0.retired }) || dialing || graceDeadline != nil {
            state = .connecting
        } else {
            state = .offline
        }
        emit(.state(state))
    }

    private func emit(_ event: DirectEvent) { onEvent?(event) }
}
