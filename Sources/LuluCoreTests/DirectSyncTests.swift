import Foundation
import LuluCore
@testable import LuluSync

// V1 Direct 传输 / 连接层（LuluSync）: DirectWire 抽象 + DirectConnection 的握手、ready/select/selectAck MAC、
// 帧透传、发送队列与关闭传播. 全部用合成 wire 驱动, 不碰真实网络（docs/direct-v1.md §2/§4/§6/§7）.

final class FakeWire: DirectWire {
    var onOpen: (() -> Void)?
    var onFrame: ((Data) -> Void)?
    var onClose: ((DirectWireClose) -> Void)?
    /// 本端关闭时通知对端（模拟真实 TCP: 已发送的帧先送达, 然后对端才观察到关闭）.
    var propagate: ((DirectWireClose) -> Void)?
    var sent: [Data] = []
    var log: [Data] = []
    var isOpen = false
    var isClosed = false
    private var pendingRemoteClose = false

    func open() {
        guard !isOpen else { return }
        isOpen = true
        onOpen?()
    }
    func deliver(_ data: Data) { onFrame?(data) }
    func remoteClose() { onClose?(.remote) }
    @discardableResult func send(_ data: Data) -> Bool {
        guard isOpen, !isClosed else { return false }
        sent.append(data)
        log.append(data)
        return true
    }
    func close() {
        guard !isClosed else { return }
        isClosed = true
        onClose?(.local)
        pendingRemoteClose = true
        flushRemoteClose()
    }

    /// 本端在途帧全部送达后, 对端才看到关闭（TCP 顺序）.
    func flushRemoteClose() {
        guard pendingRemoteClose, sent.isEmpty else { return }
        pendingRemoteClose = false
        propagate?(.remote)
    }
}

private final class Sink {
    var events: [DirectConnectionEvent] = []
}

private func frameTypes(_ sent: [Data]) -> [String] {
    sent.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }.compactMap { $0["t"] as? String }
}

private func firstFrame(_ sent: [Data], _ t: String) -> DirectFrame? {
    for data in sent {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], o["t"] as? String == t,
              let frame = try? DirectFrames.decode(data) else { continue }
        return frame
    }
    return nil
}

/// 一对经合成 wire 相连的 DirectConnection（A 发起方 / B 响应方）.
private struct DirectPair {
    let a: DirectConnection
    let b: DirectConnection
    let wa = FakeWire()
    let wb = FakeWire()
    let sinkA: Sink
    let sinkB: Sink
    let keys: DirectLinkKeys

    init(pairCode: String = "ABCDEFGHJKLMNPQRSTUVWXYZ", probe: Bool = false) {
        let sinkA = Sink()
        let sinkB = Sink()
        let keys = DirectLinkKeys.from(pairCode: pairCode)!
        self.keys = keys
        self.sinkA = sinkA
        self.sinkB = sinkB
        a = DirectConnection(wire: wa, queue: nil, keys: keys, seat: .lulu, deviceID: "dev-A", appVersion: "0.24.1",
                             direction: .initiator, probe: probe, onEvent: { sinkA.events.append($0) })
        b = DirectConnection(wire: wb, queue: nil, keys: keys, seat: .lumei, deviceID: "dev-B", appVersion: "0.24.1",
                             direction: .responder, onEvent: { sinkB.events.append($0) })
    }

    func startAndPump() {
        a.start()
        b.start()
        wa.open()
        wb.open()
        pump()
    }

    /// 把双方已发送的帧互相投递, 直到没有新帧.
    func pump() {
        var progress = true
        while progress {
            progress = false
            if let f = wa.sent.first { wa.sent.removeFirst(); wb.deliver(f); wa.flushRemoteClose(); progress = true }
            if let f = wb.sent.first { wb.sent.removeFirst(); wa.deliver(f); wb.flushRemoteClose(); progress = true }
        }
    }

    var failedA: [DirectConnectionFailure] {
        sinkA.events.compactMap { if case .failed(let f) = $0 { return f } else { return nil } }
    }
    var failedB: [DirectConnectionFailure] {
        sinkB.events.compactMap { if case .failed(let f) = $0 { return f } else { return nil } }
    }
}

func runDirectSyncTests() throws {
    // MARK: 四步握手 + ready → electable
    do {
        let p = DirectPair()
        p.startAndPump()
        check(p.a.currentState == .electable && p.b.currentState == .electable, "direct: 双方 ready 交换后 electable")
        check(p.sinkA.events.contains(.authenticated(peer: .init(device: "dev-B", app: "0.24.1", seat: .lumei))),
              "direct: A 认证对端 B 身份")
        check(p.sinkB.events.contains(.authenticated(peer: .init(device: "dev-A", app: "0.24.1", seat: .lulu))),
              "direct: B 认证对端 A 身份")
        check(p.sinkA.events.contains(.electable) && p.sinkB.events.contains(.electable), "direct: 双方收到 electable 事件")

        check(frameTypes(p.wa.log) == ["dhello", "dhello3", "ready"], "direct: A 发 dhello/dhello3/ready（实际 \(frameTypes(p.wa.log))）")
        check(frameTypes(p.wb.log) == ["dhello2", "dhello4", "ready"], "direct: B 发 dhello2/dhello4/ready（实际 \(frameTypes(p.wb.log))）")
        if let readyA = firstFrame(p.wa.log, "ready"), let readyB = firstFrame(p.wb.log, "ready"),
           case .ready(let hA, _) = readyA, case .ready(let hB, _) = readyB {
            check(hA == p.a.transcript && hB == p.b.transcript, "direct: ready 的 h 绑定本连接 transcript")
            check(DirectFrames.verify(readyA, key: p.keys.authKey) && DirectFrames.verify(readyB, key: p.keys.authKey),
                  "direct: ready MAC 由 K_auth 校验通过")
        } else {
            check(false, "direct: 双方都发出 ready")
        }
    }

    // MARK: select / selectAck
    do {
        let p = DirectPair()
        p.startAndPump()
        let ck = DirectConnKey(initiatorDev: "dev-A", initiatorNonce: "AAECAwQFBgcICQoLDA0ODw")
        p.a.broadcastSelect(epoch: 1, gen: 1, ck: ck)
        p.pump()
        check(p.sinkB.events.contains(.select(epoch: 1, gen: 1, ck: ck)), "direct: B 收到 A 的 select（MAC 已校验）")

        // selectAck 仅诊断, 不产生事件; 但 MAC 仍须合法.
        let ack = try DirectFrames.selectAck(h: p.b.transcript, epoch: 1, gen: 1, ck: ck, key: p.keys.authKey)
        p.wa.deliver(try DirectFrames.encode(ack))
        check(!p.sinkA.events.contains(.select(epoch: 1, gen: 1, ck: ck)), "direct: selectAck 不驱动选举状态")

        // h 与本连接 transcript 不符 → 认证失败.
        let wrongH = try DirectFrames.select(h: String(repeating: "0", count: 64), epoch: 1, gen: 1, ck: ck, key: p.keys.authKey)
        p.wa.deliver(try DirectFrames.encode(wrongH))
        check(p.failedA.contains(.authentication), "direct: select h 不符 → authentication")
        check(p.a.currentState == .closed, "direct: 认证失败后连接关闭")
    }

    // MARK: 业务帧透传
    do {
        let p = DirectPair()
        p.startAndPump()
        p.a.send(.msg(id: "-m1", payload: ["n": "AAEC", "c": "xyz"]))
        p.a.send(.presence(payload: ["n": "AAEC", "c": "p"]))
        p.a.send(.signoff(reason: "quit"))
        p.pump()
        check(p.sinkB.events.contains(.frame(.msg(id: "-m1", payload: ["n": "AAEC", "c": "xyz"]))), "direct: msg 帧原样透传")
        check(p.sinkB.events.contains(.frame(.presence(payload: ["n": "AAEC", "c": "p"]))), "direct: presence 帧原样透传")
        check(p.sinkB.events.contains(.frame(.signoff(reason: "quit"))), "direct: signoff 帧原样透传")
    }

    // MARK: 帧层严格（未知类型 / 超长）
    do {
        let p = DirectPair()
        p.startAndPump()
        p.wa.deliver(Data(#"{"t":"nope"}"#.utf8))
        check(p.failedA.contains { if case .protocolFrame = $0 { return true } else { return false } }, "direct: 未知帧类型 → protocolFrame")
    }
    do {
        let p = DirectPair()
        p.startAndPump()
        p.wa.deliver(Data(repeating: 0x61, count: 70_000))
        check(p.failedA.contains { if case .protocolFrame = $0 { return true } else { return false } }, "direct: 超长帧 → protocolFrame")
    }

    // MARK: 握手期间的非握手帧 → 握手失败
    do {
        let q = DirectPair()
        q.a.start(); q.b.start(); q.wa.open(); q.wb.open()
        q.wa.deliver(try DirectFrames.encode(.ack(id: "-early")))
        check(q.failedA.contains(.handshake(.malformed)), "direct: 握手期间业务帧 → handshake malformed")
    }

    // MARK: probe 连接: 握手完成即关闭, 不发 ready / 不进 electable
    do {
        let p = DirectPair(probe: true)
        p.startAndPump()
        check(!p.sinkA.events.contains(.electable), "direct: probe 连接不进 electable")
        check(frameTypes(p.wa.log) == ["dhello", "dhello3"], "direct: probe 连接不发 ready（实际 \(frameTypes(p.wa.log))）")
        check(p.sinkA.events.contains(.authenticated(peer: .init(device: "dev-B", app: "0.24.1", seat: .lumei))),
              "direct: probe 仍完成握手认证")
        check(p.sinkA.events.contains(.closed(.local)), "direct: probe 握手后本端关闭")
        check(p.sinkB.events.contains(.authenticated(peer: .init(device: "dev-A", app: "0.24.1", seat: .lulu))),
              "direct: 对端记录 probe 认证")
    }

    // MARK: 发送队列: 未 open 时 FIFO 缓存, open 后按序发出
    do {
        let p = DirectPair()
        p.a.start()   // dhello 入队
        p.a.send(.ack(id: "-1"))
        p.a.send(.ack(id: "-2"))
        check(p.wa.sent.isEmpty, "direct: wire 未就绪时帧留在队列")
        p.wa.open()
        check(frameTypes(p.wa.log) == ["dhello", "ack", "ack"], "direct: open 后队列按 FIFO 全部发出（实际 \(frameTypes(p.wa.log))）")
    }

    // MARK: 关闭传播
    do {
        let p = DirectPair()
        p.startAndPump()
        p.wb.remoteClose()
        check(p.sinkB.events.contains(.closed(.remote)), "direct: 对端关闭 → closed(remote)")
        check(p.b.currentState == .closed, "direct: 关闭后 stage = closed")
    }
    do {
        let p = DirectPair()
        p.startAndPump()
        p.a.close()
        check(p.sinkA.events.contains(.closed(.local)), "direct: 本端关闭 → closed(local)")
    }
}
