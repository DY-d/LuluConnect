import Foundation
import Network
import LuluCore

/// 一条 Direct 字节管道（docs/direct-v1.md §4）. 实现负责: 连接就绪 → `onOpen`; 收到一个 WebSocket 文本帧 →
/// `onFrame`(原始 UTF-8 字节); 关闭 / 失败 → `onClose`. `send` 返回 false 表示未就绪或已关闭. 回调线程不限,
/// `DirectConnection` 会串行化.
protocol DirectWire: AnyObject {
    var onOpen: (() -> Void)? { get set }
    var onFrame: ((Data) -> Void)? { get set }
    var onClose: ((DirectWireClose) -> Void)? { get set }
    @discardableResult func send(_ data: Data) -> Bool
    func close()
    /// 开始传输. 实现在回调 install 之后才启动, 否则 `.ready` / 关闭可能早于回调而丢失.
    func start()
}

extension DirectWire {
    func start() {}
}

/// 一条 DirectWire 的关闭原因: `local` 本端主动关闭, `remote` 对端关闭, `failed` 传输层错误.
enum DirectWireClose: Equatable {
    case local
    case remote
    case failed
}

/// `Network.framework` 的 WebSocket 实现（`ws://`）. 只搬运字节, 不解析帧.
final class NWWebSocket: DirectWire {
    var onOpen: (() -> Void)?
    var onFrame: ((Data) -> Void)?
    var onClose: ((DirectWireClose) -> Void)?

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "lulupet.direct.wire")
    private var ready = false
    private var closedByUs = false
    private var closeReported = false
    /// 主动拨号到 `ws://host:port`.
    init(host: String, port: UInt16) {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.skipHandshake = true
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port), using: params)
        connection.stateUpdateHandler = { [weak self] state in self?.handle(state) }
    }

    /// 采用 listener 接受的连接（WebSocket 协议栈由 listener 的 parameters 决定）.
    init(connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in self?.handle(state) }
    }

    func start() {
        connection.start(queue: queue)
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            ready = true
            onOpen?()
            receive()
        case .failed, .waiting:
            report(.failed)
        case .cancelled:
            report(closedByUs ? .local : .remote)
        default:
            break
        }
    }

    private func report(_ reason: DirectWireClose) {
        guard !closeReported else { return }
        closeReported = true
        onClose?(reason)
    }

    /// 串行读循环: 每读完一帧就继续要下一帧, 直到出错 / 对端关闭.
    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, context, isComplete, error in
            guard let self else { return }
            let hasData = (data?.count ?? 0) > 0
            if hasData, let context,
               context.protocolMetadata.contains(where: { $0 is NWProtocolWebSocket.Metadata }) {
                self.onFrame?(data ?? Data())
            }
            if error != nil {
                self.report(.failed)
                return
            }
            // `isComplete` 在一条 WebSocket 文本帧上也会是 true; 只有没有帧数据才是真正的关闭.
            if isComplete && !hasData {
                self.report(.remote)
                return
            }
            self.receive()
        }
    }

    @discardableResult func send(_ data: Data) -> Bool {
        guard ready, connection.state == .ready else { return false }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "lulupet.direct", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        return true
    }

    func close() {
        closedByUs = true
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        let context = NWConnection.ContentContext(identifier: "lulupet.direct.close", metadata: [metadata])
        connection.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        connection.cancel()
    }
}

/// `DirectConnection` 的失败分类: 帧层严格解析失败 / MAC 或 transcript 校验失败 / 握手失败 / 传输失败.
enum DirectConnectionFailure: Error, Equatable {
    case protocolFrame(String)
    case authentication
    case handshake(DirectHandshake.Failure)
    case transport
}

/// `DirectConnection` 对外的网络事件（docs/direct-v1.md §2）. 业务帧只透传, 不解密.
enum DirectConnectionEvent: Equatable {
    /// 四步握手完成, 对端身份已认证.
    case authenticated(peer: DirectConnection.PeerIdentity)
    /// 双方 ready 交换完成 → 可参与选举.
    case electable
    /// 业务帧（`msg` / `ack` / `presence` / `signoff`）, 未解密.
    case frame(DirectFrame)
    /// 对端广播的选举选择（MAC 与 transcript 已校验）.
    case select(epoch: Int64, gen: Int64, ck: DirectConnKey)
    case closed(DirectWireClose)
    case failed(DirectConnectionFailure)
}

/// 一条 Direct 连接（docs/direct-v1.md §2/§4/§6/§7）: 自己的 `DirectHandshakeSession`、串行读循环、发送队列;
/// 校验 `ready` / `select` / `selectAck` 的 MAC 与 transcript 绑定; 把网络事件翻成 `DirectConnectionEvent`;
/// **不处理业务 Message**. 所有状态变更都经 `schedule` 串行化（`queue` 为 nil 时同步执行, 供测试驱动）.
final class DirectConnection {
    enum Stage: Equatable { case handshaking, authenticated, electable, closed }

    struct PeerIdentity: Equatable {
        let device: String
        let app: String
        let seat: Role
    }

    /// 连接标识（选举 / 事件里代表这条连接）.
    let id = UUID()
    private let wire: DirectWire
    private let queue: DispatchQueue?
    private let keys: DirectLinkKeys
    private let seat: Role
    private let deviceID: String
    private let ownNonce: String
    private let direction: DirectHandshakeSession.Direction
    private let probe: Bool
    var onEvent: ((DirectConnectionEvent) -> Void)?

    private var session: DirectHandshakeSession
    private var stage: Stage = .handshaking
    var transcript = ""
    private var sentReady = false
    private var receivedReady = false
    private var wireOpen = false
    private var started = false
    private var outbox: [Data] = []

    init(wire: DirectWire, queue: DispatchQueue? = nil, keys: DirectLinkKeys, seat: Role, deviceID: String, appVersion: String,
         direction: DirectHandshakeSession.Direction, probe: Bool = false, nonce: String? = nil,
         nonceCache: DirectNonceCache = DirectNonceCache(),
         onEvent: @escaping (DirectConnectionEvent) -> Void) {
        self.wire = wire
        self.queue = queue
        self.keys = keys
        self.seat = seat
        self.deviceID = deviceID
        self.direction = direction
        self.probe = probe
        self.onEvent = onEvent
        let nonce = nonce ?? DirectHandshakeSession.randomNonce()
        self.ownNonce = nonce
        self.session = DirectHandshakeSession(direction: direction, seat: seat, route: keys.routingId, authKey: keys.authKey,
                                              deviceID: deviceID, appVersion: appVersion, probe: probe, nonce: ownNonce,
                                              cache: nonceCache)
    }

    /// 当前阶段（供 DirectLink 读取）.
    var currentState: Stage { stage }

    /// 是否为 probe 连接: 本端主动 probe, 或从 `dhello` 的 `probe` 字段识别出对端在 probe（docs/direct-v1.md §10）.
    var isProbe: Bool { probe || session.peerProbe }

    /// 连接选举键（docs/direct-v1.md §7）: `(initiatorDev, initiatorNonce)`. 发起方立即可知; 响应方收到 `dhello` 后可知.
    var connKey: DirectConnKey? {
        if direction == .initiator { return DirectConnKey(initiatorDev: deviceID, initiatorNonce: ownNonce) }
        guard let d = session.peerIdentity?.device, let n = session.peerNonce else { return nil }
        return DirectConnKey(initiatorDev: d, initiatorNonce: n)
    }

    private func schedule(_ work: @escaping () -> Void) {
        if let queue { queue.async(execute: work) } else { work() }
    }

    /// 挂上管道回调; 发起方立即发 `dhello`.
    func start() {
        schedule {
            guard !self.started else { return }
            self.started = true
            self.wire.onOpen = { [weak self] in self?.schedule { self?.handleOpen() } }
            self.wire.onFrame = { [weak self] data in self?.schedule { self?.handleInbound(data) } }
            self.wire.onClose = { [weak self] reason in self?.schedule { self?.handleClose(reason) } }
            self.wire.start()   // 回调已就位, 不会再漏掉 ready / 关闭
            guard self.direction == .initiator else { return }
            do { self.deliver(try self.session.begin()) }
            catch { self.fail(error) }
        }
    }

    /// 本端业务帧（`DirectLink` → 管道）.
    func send(_ frame: DirectFrame) {
        schedule {
            guard self.stage != .closed else { return }
            do { self.enqueue(try DirectFrames.encode(frame)) }
            catch { self.fail(error) }
        }
    }

    /// 在本连接上广播本端选举选择（MAC 绑定本连接 transcript）.
    func broadcastSelect(epoch: Int64, gen: Int64, ck: DirectConnKey) {
        schedule {
            guard self.stage != .closed, !self.transcript.isEmpty else { return }
            do {
                let frame = try DirectFrames.select(h: self.transcript, epoch: epoch, gen: gen, ck: ck, key: self.keys.authKey)
                self.enqueue(try DirectFrames.encode(frame))
            } catch { self.fail(error) }
        }
    }

    /// 本端主动关闭.
    func close() {
        schedule {
            guard self.stage != .closed else { return }
            self.wire.close()
        }
    }

    // MARK: - 入站

    private func handleInbound(_ data: Data) {
        guard stage != .closed else { return }
        if stage == .handshaking {
            do { deliver(try session.receive(data)) }
            catch { fail(error) }
            return
        }
        let frame: DirectFrame
        do { frame = try DirectFrames.decode(data) }
        catch { fail(DirectConnectionFailure.protocolFrame("\(error)")); return }
        handle(frame)
    }

    private func handle(_ frame: DirectFrame) {
        switch frame {
        case .ready(let h, _):
            guard h == transcript, DirectFrames.verify(frame, key: keys.authKey) else { fail(.authentication); return }
            receivedReady = true
            checkElectable()
        case .select(let h, let epoch, let gen, let ck, _):
            guard h == transcript, DirectFrames.verify(frame, key: keys.authKey) else { fail(.authentication); return }
            guard let connKey = DirectConnKey(wire: ck) else { fail(.protocolFrame("select ck")); return }
            emit(.select(epoch: epoch, gen: gen, ck: connKey))
        case .selectAck(let h, _, _, _, _):
            guard h == transcript, DirectFrames.verify(frame, key: keys.authKey) else { fail(.authentication); return }
            // 仅诊断回执, 不驱动状态（docs/direct-v1.md §7 决策 13）.
        case .msg, .ack, .presence, .signoff:
            emit(.frame(frame))
        }
    }

    private func deliver(_ outcome: DirectHandshakeSession.Outcome) {
        if let frame = outcome.frame { enqueue(frame) }
        if outcome.didAuthenticate { completeHandshake() }
    }

    private func completeHandshake() {
        transcript = session.transcript
        stage = .authenticated
        if let peer = session.peerIdentity {
            emit(.authenticated(peer: PeerIdentity(device: peer.device, app: peer.app, seat: session.peerSeat ?? seat)))
        }
        // probe 连接握手完成即关闭: 不发 ready、不进 electable（docs/direct-v1.md §7/§10）.
        // 发起方 probe 的 `.authenticated` 由 DirectLink 用来回报 probe 结果; 响应方 probe 的同一事件在 DirectLink 里被丢弃.
        guard !isProbe else {
            // probe 连接不发 ready、不进 electable. 关闭由发起方在握手完成后发起: 响应方先关会抢在
            // dhello4 之前到达, 让 probe 误报不可达.
            if probe { wire.close() }
            return
        }
        do {
            sentReady = true
            enqueue(try DirectFrames.encode(try DirectFrames.ready(h: transcript, key: keys.authKey)))
            checkElectable()
        } catch { fail(error) }
    }

    private func checkElectable() {
        guard stage == .authenticated, sentReady, receivedReady else { return }
        stage = .electable
        emit(.electable)
    }

    private func handleOpen() {
        wireOpen = true
        flush()
    }

    private func handleClose(_ reason: DirectWireClose) {
        guard stage != .closed else { return }
        stage = .closed
        wire.onOpen = nil
        wire.onFrame = nil
        wire.onClose = nil
        emit(.closed(reason))
    }

    // MARK: - 发送队列

    private func enqueue(_ data: Data) {
        outbox.append(data)
        flush()
    }

    private func flush() {
        guard wireOpen, stage != .closed else { return }
        while let first = outbox.first {
            guard wire.send(first) else { break }
            outbox.removeFirst()
        }
    }

    private func fail(_ failure: DirectConnectionFailure) {
        guard stage != .closed else { return }
        stage = .closed
        wire.onOpen = nil
        wire.onFrame = nil
        wire.onClose = nil
        wire.close()
        emit(.failed(failure))
    }

    private func fail(_ error: Error) {
        if let e = error as? DirectHandshake.Failure { fail(.handshake(e)) }
        else if let e = error as? DirectFrames.Failure { fail(.protocolFrame("\(e)")) }
        else { fail(.transport) }
    }

    private func emit(_ event: DirectConnectionEvent) { onEvent?(event) }
}
