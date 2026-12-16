@testable import LuluCore
@testable import LuluSync
import Foundation

/// Task 9: `DirectPairChannel` 用假 link 覆盖冻结验收（docs/direct-v1.md §8, docs/direct-v1-tasks.md Task 9）:
/// 先持久化后 ACK / 切换后 FIFO 补送 / outbox 500 上限明确拒绝 / 无 active 暂不 ACK / 重复消息仍 ACK /
/// markRead 仅本地. 只观察对外行为: 回调、history / outbox / inbox 状态、link 发出的帧.
private final class FakeLink: DirectLinkProtocol {
    var onEvent: ((DirectEvent) -> Void)?
    var sent: [DirectFrame] = []
    var hasActive = false
    var onSend: ((DirectFrame) -> Bool)?
    var started = false
    var stopped = false
    var probeCalls: [(String, UInt16)] = []

    func start() { started = true }
    func stop() { stopped = true }
    @discardableResult func send(_ frame: DirectFrame) -> Bool {
        // 无 active → 不记录（真实 DirectLink 不会把帧发出去）.
        if let onSend {
            guard onSend(frame) else { return false }
            sent.append(frame)
            return true
        }
        guard hasActive else { return false }
        sent.append(frame)
        return true
    }
    func probe(host: String, port: UInt16) { probeCalls.append((host, port)) }
    func emit(_ event: DirectEvent) { onEvent?(event) }
}

private final class ChannelHarness {
    static let pairCode = "ABCDEFGHJKLMNPQRSTUVWXYZ"

    let link = FakeLink()
    let directory: URL
    let history: HistoryStore
    let outbox: OutboxStore
    let inbox: DirectInboxStore
    let store: ConfigStore
    let keys: DirectLinkKeys
    let sealer: Sealer
    let channel: DirectPairChannel
    let conn: DirectConnection
    var received: [(Message, Bool)] = []

    @MainActor
    init() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("dpc-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        history = HistoryStore(directory: directory)
        outbox = OutboxStore(directory: directory)
        inbox = DirectInboxStore(directory: directory)
        store = ConfigStore(profile: "test-direct-\(UUID().uuidString)")
        keys = DirectLinkKeys.from(pairCode: Self.pairCode)!
        sealer = keys.sealer
        channel = DirectPairChannel(pairCode: Self.pairCode, seat: .lulu, deviceID: "dev-A", appVersion: "0.24.1",
                                    epoch: 1, link: link, store: store, history: history,
                                    outboxStore: outbox, inboxStore: inbox)
        conn = DirectConnection(wire: FakeWire(), keys: keys, seat: .lulu, deviceID: "dev-A", appVersion: "0.24.1",
                                direction: .initiator, onEvent: { _ in })
        channel.onMessage = { [weak channel] message, live in
            guard channel != nil else { return }
            self.received.append((message, live))
        }
    }

    func inbound(_ message: Message) -> DirectFrame {
        let outer: [String: OuterValue] = ["from": .string(message.from.rawValue), "ts": .int(message.ts),
                                           "kind": .string("sealed"), "v": .int(2)]
        let env = try! sealer.seal(path: "messages/\(message.id)", outer: outer, plaintext: message.directPayload())
        return .msg(id: message.id, payload: env)
    }

    func msgFrames() -> [String] {
        link.sent.compactMap { if case .msg(let id, _) = $0 { return id } else { return nil } }
    }
    func ackFrames() -> [String] {
        link.sent.compactMap { if case .ack(let id) = $0 { return id } else { return nil } }
    }
    func pendingAcks() -> [String] { inbox.load(pairCode: Self.pairCode).pendingAcks }
}

@MainActor
func runDirectPairChannelTests() {
    // MARK: 先持久化后 ACK
    do {
        let h = ChannelHarness()
        h.channel.start()
        h.link.hasActive = true
        h.link.onSend = { frame in
            if case .ack(let id) = frame {
                // ACK 发出的那一刻, 消息必须已经持久化在 history（冻结顺序: 先 history, 后 ACK）.
                check(h.history.contains(id: id), "ACK 发出时消息已在 history 持久化")
            }
            return true
        }
        let m = Message.text("你好", from: .lumei, ts: 100)
        h.link.emit(.frame(h.inbound(m), h.conn))
        check(h.history.contains(id: m.id), "入站消息已入 history")
        check(h.ackFrames() == [m.id], "已发 ACK")
        check(h.pendingAcks().isEmpty, "ACK 成功后 pendingAcks 已清空")
        check(h.received.count == 1 && h.received[0].0.id == m.id, "onMessage 回调一次")
    }

    // MARK: 切换后 FIFO 补送
    do {
        let h = ChannelHarness()
        h.channel.start()
        h.link.hasActive = false
        let a = h.channel.send(Message.text("a", from: .lulu, ts: 1))
        let b = h.channel.send(Message.text("b", from: .lulu, ts: 2))
        check(h.msgFrames().isEmpty, "无 active 时消息不发, 留在 outbox")
        check(h.channel.outbox.map(\.id) == [a.id, b.id], "outbox FIFO 保持顺序")
        h.link.hasActive = true
        h.link.emit(.active(h.conn))
        check(h.msgFrames() == [a.id, b.id], "切换后按 FIFO 补送")
    }

    // MARK: outbox 500 上限明确拒绝
    do {
        let h = ChannelHarness()
        h.channel.start()
        h.link.hasActive = true
        var last = Message.text("", from: .lulu, ts: 0)
        for i in 0..<DirectPairChannel.outboxCap {
            last = h.channel.send(Message.text("m\(i)", from: .lulu, ts: Int64(i + 1)))
        }
        check(h.channel.outbox.count == DirectPairChannel.outboxCap, "outbox 达到上限 500")
        check(h.history.count == DirectPairChannel.outboxCap, "history 同步 500")
        var failed: [Message] = []
        h.channel.onSendFailed = { failed.append($0) }
        let extra = Message.text("溢出", from: .lulu, ts: Int64(DirectPairChannel.outboxCap + 1))
        h.channel.send(extra)
        check(failed.count == 1 && failed[0].text == "溢出", "第 501 条经 onSendFailed 明确拒绝")
        check(h.channel.outbox.count == DirectPairChannel.outboxCap, "拒绝后 outbox 仍 500")
        check(h.channel.outbox.last?.id == last.id, "最后一条未被挤出")
    }

    // MARK: 无 active 暂不 ACK
    do {
        let h = ChannelHarness()
        h.channel.start()
        h.link.hasActive = false
        let m = Message.text("在吗", from: .lumei, ts: 100)
        h.link.emit(.frame(h.inbound(m), h.conn))
        check(h.history.contains(id: m.id), "无 active 仍先持久化")
        check(h.pendingAcks() == [m.id], "无 active 时 ACK 留在 pendingAcks")
        check(h.ackFrames().isEmpty, "无 active 未发 ACK")
        h.link.hasActive = true
        h.link.emit(.active(h.conn))
        check(h.pendingAcks().isEmpty, "链路恢复后补发并清空 pendingAcks")
        check(h.ackFrames() == [m.id], "链路恢复后补发 ACK")
    }

    // MARK: 重复消息仍 ACK
    do {
        let h = ChannelHarness()
        h.channel.start()
        h.link.hasActive = true
        let m = Message.text("重复", from: .lumei, ts: 100)
        h.link.emit(.frame(h.inbound(m), h.conn))
        let countAfterFirst = h.history.count
        var acks = 0
        h.link.onSend = { frame in
            if case .ack = frame { acks += 1 }
            return true
        }
        h.link.emit(.frame(h.inbound(m), h.conn))
        check(h.history.count == countAfterFirst, "重复消息不重复入库")
        check(acks == 1, "重复消息仍 ACK")
    }

    // MARK: markRead 仅本地
    do {
        let h = ChannelHarness()
        h.channel.start()
        h.link.hasActive = true
        let sentBefore = h.link.sent.count
        let m = Message(from: .lumei, kind: .text, text: "已读", ts: 4321)
        h.channel.markRead(m)
        check(h.store.lastReadTs >= 4321, "markRead 更新本地已读游标")
        check(h.link.sent.count == sentBefore, "markRead 不发送任何帧")
    }
}
