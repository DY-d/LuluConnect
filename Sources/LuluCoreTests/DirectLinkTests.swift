import Foundation
import LuluCore
@testable import LuluSync

// V1 Direct 协调层（LuluSync）: DirectLink 的选举 / 重连 / probe. 用合成 wire 驱动, 不碰真实网络
// (docs/direct-v1.md §4/§7/§10). 覆盖 TC1–TC13.

private struct LinkedPair {
    let a: DirectConnection
    let b: DirectConnection
    let wa: FakeWire
    let wb: FakeWire
}

/// 测试用传输: 记录拨号, 由 `factory` 提供连接.
private final class FakeDirectTransport: DirectLinkTransport {
    var dialed: [(host: String, port: UInt16)] = []
    var factory: ((String, UInt16) -> DirectConnection?)?
    func dial(host: String, port: UInt16) -> DirectConnection? {
        dialed.append((host, port))
        return factory?(host, port)
    }
    func listen(port: UInt16, onAccept: @escaping (DirectConnection) -> Void, onState: @escaping (DirectListenerState) -> Void) {
        onState(.ready)
    }
    func makeProbeConnection(host: String, port: UInt16) -> DirectConnection? {
        dialed.append((host, port))
        return factory?(host, port)
    }
    func stop() {}
}

private final class LinkHarness {
    let linkA: DirectLink
    let linkB: DirectLink
    let schedA: ManualDirectScheduling
    let schedB: ManualDirectScheduling
    var eventsA: [DirectEvent] = []
    var eventsB: [DirectEvent] = []
    private let keys: DirectLinkKeys
    var pairs: [LinkedPair] = []
    /// 最近一次经 transport 工厂建立的 probe 连接下标（供测试在 probe 启动后开线）.
    var lastProbeIdx: Int?

    init(epochA: Int64 = 1, epochB: Int64 = 1, pairCode: String = "ABCDEFGHJKLMNPQRSTUVWXYZ",
         transportA: FakeDirectTransport? = nil, transportB: FakeDirectTransport? = nil) {
        keys = DirectLinkKeys.from(pairCode: pairCode)!
        schedA = ManualDirectScheduling()
        schedB = ManualDirectScheduling()
        linkA = DirectLink(keys: keys, seat: .lulu, deviceID: "dev-A", appVersion: "0.24.1", epoch: epochA,
                           peerHost: "100.0.0.2", peerPort: 12060, listenPort: 12060,
                           scheduling: schedA, transport: transportA, onEvent: nil)
        linkB = DirectLink(keys: keys, seat: .lumei, deviceID: "dev-B", appVersion: "0.24.1", epoch: epochB,
                           peerHost: "100.0.0.1", peerPort: 12060, listenPort: 12060,
                           scheduling: schedB, transport: transportB, onEvent: nil)
        linkA.onEvent = { [weak self] in self?.eventsA.append($0) }
        linkB.onEvent = { [weak self] in self?.eventsB.append($0) }
    }

    /// 建立一条 A/B 相连的连接; `aInitiates` 决定发起方（决定 connKey）.
    @discardableResult
    func makePair(aInitiates: Bool, nonceA: String? = nil, nonceB: String? = nil) -> Int {
        let wa = FakeWire()
        let wb = FakeWire()
        wa.propagate = { _ in wb.remoteClose() }
        wb.propagate = { _ in wa.remoteClose() }
        let a = DirectConnection(wire: wa, keys: keys, seat: .lulu, deviceID: "dev-A", appVersion: "0.24.1",
                                 direction: aInitiates ? .initiator : .responder, nonce: nonceA, onEvent: { _ in })
        let b = DirectConnection(wire: wb, keys: keys, seat: .lumei, deviceID: "dev-B", appVersion: "0.24.1",
                                 direction: aInitiates ? .responder : .initiator, nonce: nonceB, onEvent: { _ in })
        let idx = pairs.count
        pairs.append(LinkedPair(a: a, b: b, wa: wa, wb: wb))
        linkA.addDialed(a)
        linkB.addDialed(b)
        wa.open()
        wb.open()
        return idx
    }

    /// 建立一条 probe 连接（A 发起, probe = true）.
    @discardableResult
    func makeProbePair() -> Int {
        let wa = FakeWire()
        let wb = FakeWire()
        wa.propagate = { _ in wb.remoteClose() }
        wb.propagate = { _ in wa.remoteClose() }
        let a = DirectConnection(wire: wa, keys: keys, seat: .lulu, deviceID: "dev-A", appVersion: "0.24.1",
                                 direction: .initiator, probe: true, onEvent: { _ in })
        let b = DirectConnection(wire: wb, keys: keys, seat: .lumei, deviceID: "dev-B", appVersion: "0.24.1",
                                 direction: .responder, onEvent: { _ in })
        let idx = pairs.count
        pairs.append(LinkedPair(a: a, b: b, wa: wa, wb: wb))
        return idx
    }

    func pump() {
        var progress = true
        while progress {
            progress = false
            for p in pairs {
                if let f = p.wa.sent.first { p.wa.sent.removeFirst(); p.wb.deliver(f); p.wa.flushRemoteClose(); progress = true }
                if let f = p.wb.sent.first { p.wb.sent.removeFirst(); p.wa.deliver(f); p.wb.flushRemoteClose(); progress = true }
            }
        }
    }

    /// 单向泵: 只把 A→B（或 B→A）的帧送完, 用于制造时序错开.
    func pumpA2B(_ idx: Int) {
        while let f = pairs[idx].wa.sent.first {
            pairs[idx].wa.sent.removeFirst()
            pairs[idx].wb.deliver(f)
            pairs[idx].wa.flushRemoteClose()
        }
    }
    func pumpB2A(_ idx: Int) {
        while let f = pairs[idx].wb.sent.first {
            pairs[idx].wb.sent.removeFirst()
            pairs[idx].wa.deliver(f)
            pairs[idx].wb.flushRemoteClose()
        }
    }

    func advance(_ t: TimeInterval) {
        schedA.advance(t)
        schedB.advance(t)
        pump()
    }

    func stateEventsA() -> [PairChannel.ConnectionState] {
        eventsA.compactMap { if case .state(let s) = $0 { return s } else { return nil } }
    }
    func stateEventsB() -> [PairChannel.ConnectionState] {
        eventsB.compactMap { if case .state(let s) = $0 { return s } else { return nil } }
    }
    /// 从 wire 日志里取出 select 帧.
    func selectFrames(_ wire: FakeWire) -> [Data] {
        wire.log.filter { data in
            guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
            return o["t"] as? String == "select"
        }
    }
}

func runDirectLinkTests() throws {
    // TC1 双方同时拨号, connKey A<B → 收敛 A 发起的连接
    do {
        let h = LinkHarness()
        let p1 = h.makePair(aInitiates: true)   // connKey (dev-A, …) 更优
        let p2 = h.makePair(aInitiates: false)  // connKey (dev-B, …)
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC1: A 的 active 是 A 发起的连接")
        check(h.linkB.activeConnection === h.pairs[p1].b, "TC1: B 的 active 是 A 发起的连接")
        check(h.stateEventsA().last == .connected, "TC1: A connected（实际 \(h.stateEventsA().last ?? .offline)）")
        check(h.stateEventsB().last == .connected, "TC1: B connected（实际 \(h.stateEventsB().last ?? .offline)）")
        check(h.linkA.candidateCount == 1, "TC1: A 只保留一条候选（实际 \(h.linkA.candidateCount)）")
        check(h.pairs[p2].a.currentState == .closed && h.pairs[p2].b.currentState == .closed,
              "TC1: 败者连接已关闭")
    }

    // TC2 握手完成顺序错开 → 收敛
    do {
        let h = LinkHarness()
        let p1 = h.makePair(aInitiates: true)
        h.makePair(aInitiates: false)   // 另一条候选先不握手（乱序）
        h.pumpA2B(p1); h.pumpB2A(p1)   // 先只让 p1 完成握手
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC2: 乱序握手后 A 收敛到更优的 p1")
        check(h.linkB.activeConnection === h.pairs[p1].b, "TC2: 乱序握手后 B 收敛到更优的 p1")
    }

    // TC3 A confirmed P、B 仍 active Q → A 清理 Q → B 立即提升 P, 无 offline
    do {
        let h = LinkHarness()
        let q = h.makePair(aInitiates: false)  // Q: B 发起, 先成为 active
        h.pump()
        check(h.linkA.activeConnection === h.pairs[q].a, "TC3: 初始 active 是 Q")
        let p = h.makePair(aInitiates: true)   // P: A 发起, 更优
        // B→A 全部送达（A 据此确认 P 并提升）; A→B 只走 Q（B 的 P 保持未确认, active 仍为 Q）
        h.pumpB2A(p); h.pumpB2A(q)
        h.pumpA2B(q)
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p].a, "TC3: A 提升更优的 P")
        check(h.linkB.activeConnection === h.pairs[p].b, "TC3: B 立即提升 P")
        check(!h.stateEventsB().contains(.offline), "TC3: B 未报 offline（实际 \(h.stateEventsB())）")
        check(h.stateEventsB().last == .connected, "TC3: B 仍 connected")
    }

    // TC4 active 丢且无候选 → 30s 宽限不报 offline; 新链路就绪后提升
    do {
        let h = LinkHarness()
        let p1 = h.makePair(aInitiates: true)
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC4: 初始 active")
        h.pairs[p1].wa.remoteClose()
        h.pairs[p1].wb.remoteClose()
        h.pump()
        h.advance(5)
        check(!h.stateEventsB().contains(.offline), "TC4: 宽限内不报 offline（实际 \(h.stateEventsB())）")
        check(h.linkB.pendingGrace, "TC4: B 处于宽限期")
        let p2 = h.makePair(aInitiates: true)   // 新链路
        h.pump()
        check(h.linkB.activeConnection === h.pairs[p2].b, "TC4: 新链路就绪后提升")
        check(h.stateEventsB().last == .connected, "TC4: B connected")
        check(!h.stateEventsB().contains(.offline), "TC4: 全程未报 offline")
    }

    // TC5 active 断开有候选 → 立即提升, 不退避
    do {
        let h = LinkHarness()
        let p1 = h.makePair(aInitiates: true)
        h.pump()
        let p2 = h.makePair(aInitiates: false)  // 备用候选（未确认, 但 electable）
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC5: 初始 active 是 p1")
        check(h.linkA.candidateCount == 2, "TC5: 存在备用候选（实际 \(h.linkA.candidateCount)）")
        h.pairs[p1].wa.remoteClose()
        h.pairs[p1].wb.remoteClose()
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p2].a, "TC5: active 断开后立即提升备用候选")
        check(h.linkB.activeConnection === h.pairs[p2].b, "TC5: 对端也提升备用候选")
        check(h.linkA.currentBackoff == 1, "TC5: 未退避（实际 \(h.linkA.currentBackoff)）")
        check(!h.stateEventsA().contains(.offline), "TC5: 未报 offline")
    }

    // TC6 active 断开无候选 → 退避
    do {
        let tA = FakeDirectTransport()
        let tB = FakeDirectTransport()
        let h = LinkHarness(transportA: tA, transportB: tB)
        h.linkA.start()
        h.linkB.start()
        h.advance(1)
        check(tA.dialed.count == 1, "TC6: 第 1 次拨号（实际 \(tA.dialed.count)）")
        h.advance(2)
        check(tA.dialed.count == 2, "TC6: 第 2 次拨号（实际 \(tA.dialed.count)）")
        check(h.linkA.currentBackoff == 4, "TC6: 退避翻倍（实际 \(h.linkA.currentBackoff)）")
    }

    // TC7 更优候选出现 → 旧确认（旧 gen）失效, 重新协商
    do {
        let h = LinkHarness()
        let q = h.makePair(aInitiates: false)  // Q: B 发起, 先成为 active
        h.pump()
        check(h.linkA.activeConnection === h.pairs[q].a, "TC7: 初始 active 是 Q")
        let gen0 = h.linkA.localGeneration
        let p = h.makePair(aInitiates: true)   // P: A 发起, 更优
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p].a, "TC7: 更优候选 P 成为 active")
        check(h.linkB.activeConnection === h.pairs[p].b, "TC7: 对端也收敛到 P")
        check(h.linkA.localGeneration > gen0, "TC7: generation 自增（\(gen0) → \(h.linkA.localGeneration)）")
        check(h.linkA.choice == h.pairs[p].a.connKey, "TC7: myChoice 更新为更优 connKey")
    }

    // TC8 对端 epoch 变化（重启）→ 旧 select 丢弃, 清空未完成确认
    do {
        let h = LinkHarness()
        let p1 = h.makePair(aInitiates: true)
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC8: 初始 active")
        let stale = h.selectFrames(h.pairs[p1].wa)
        check(!stale.isEmpty, "TC8: 捕获到 A 的 select 帧")
        h.linkA.epoch = 2                   // A 重启, epoch 递增
        h.advance(2)                        // settle 重发 epoch=2 的 select
        h.pump()
        check(h.linkB.lastPeerEpoch == 2, "TC8: B 记录对端新 epoch（实际 \(String(describing: h.linkB.lastPeerEpoch))）")
        // 旧的 epoch=1 select 到达 B → 丢弃
        for data in stale { h.pairs[p1].wb.deliver(data) }
        check(h.linkB.lastPeerEpoch == 2, "TC8: 旧 select 被丢弃, peerEpoch 不变")
        check(h.linkB.activeConnection === h.pairs[p1].b, "TC8: active 不变")
    }

    // TC9 重复 connKey → 拒绝候选
    do {
        let h = LinkHarness()
        let nonce = "AAECAwQFBgcICQoLDA0ODw"
        h.makePair(aInitiates: true, nonceA: nonce)
        h.pump()
        let count = h.linkA.candidateCount
        let p2 = h.makePair(aInitiates: true, nonceA: nonce)   // 相同 connKey
        h.pump()
        check(h.linkA.candidateCount == count, "TC9: 重复 connKey 未加入候选（实际 \(h.linkA.candidateCount)）")
        check(h.pairs[p2].a.currentState == .closed, "TC9: 重复候选已关闭")
    }

    // TC10 probe 连接不影响 active / 选举
    do {
        let tA = FakeDirectTransport()
        let h = LinkHarness(transportA: tA)
        let p1 = h.makePair(aInitiates: true)
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC10: 初始 active")
        tA.factory = { [weak h] _, _ in
            guard let h else { return nil }
            let idx = h.makeProbePair()
            h.lastProbeIdx = idx
            h.linkB.addDialed(h.pairs[idx].b)
            return h.pairs[idx].a
        }
        h.linkA.probe(host: "100.0.0.2", port: 12060)
        // probe 连接在工厂里不能开线（会早于本端 start 触发 onOpen）; 这里补开.
        if let idx = h.lastProbeIdx {
            h.pairs[idx].wa.open()
            h.pairs[idx].wb.open()
        }
        h.pump()
        check(h.eventsA.contains(.probe(.ok)), "TC10: probe 成功事件（实际 \(h.eventsA)）")
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC10: probe 不影响 active")
        check(h.linkA.candidateCount == 1, "TC10: probe 不加入候选（实际 \(h.linkA.candidateCount)）")
    }

    // TC11 败者断开不触发 partnerOffline
    do {
        let h = LinkHarness()
        let p1 = h.makePair(aInitiates: true)
        h.pump()
        let p2 = h.makePair(aInitiates: false)   // 备用候选（未败者, 但未 active）
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC11: active 是 p1")
        h.pairs[p2].wa.remoteClose()
        h.pairs[p2].wb.remoteClose()
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC11: 败者断开不影响 active")
        check(!h.stateEventsA().contains(.offline), "TC11: A 未触发 offline")
        check(!h.stateEventsB().contains(.offline), "TC11: B 未触发 offline")
    }

    // TC12 `send` 的返回值必须同步可用（生产 DirectLink 走异步串行队列, 不能靠闭包回写）
    do {
        let h = LinkHarness()
        check(!h.linkA.send(.signoff(reason: "quit")), "TC12: 无 active 时 send 返回 false")
        let p1 = h.makePair(aInitiates: true)
        h.pump()
        check(h.linkA.activeConnection === h.pairs[p1].a, "TC12: 已收敛出 active")
        check(h.linkA.send(.signoff(reason: "quit")), "TC12: 有 active 时 send 返回 true")
    }

    // TC13 响应方从 `dhello.probe` 识别 probe: 不发 ready/select、不进候选 / 不选举 / 不 emit authenticated,
    // 连接由发起方在握手完成后关闭.
    do {
        let h = LinkHarness()
        let p1 = h.makePair(aInitiates: true)
        h.pump()
        check(h.linkB.activeConnection === h.pairs[p1].b, "TC13: 初始 active")
        let idx = h.makeProbePair()                    // a: A 发起 probe; b: B 侧入站连接
        h.pairs[idx].a.start()
        h.linkB.accept(h.pairs[idx].b)                 // 响应方连接走 listener 的 accept 路径
        h.pairs[idx].wa.open()
        h.pairs[idx].wb.open()
        h.pump()
        check(h.pairs[idx].b.currentState == .closed, "TC13: 响应方 probe 握手完成即关闭（实际 \(h.pairs[idx].b.currentState)）")
        check(h.linkB.candidateCount == 1, "TC13: 响应方 probe 未留在候选（实际 \(h.linkB.candidateCount)）")
        check(h.linkB.activeConnection === h.pairs[p1].b, "TC13: active 不受响应方 probe 影响")
        let probeTypes: [String] = h.pairs[idx].wb.log.compactMap { data in
            ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["t"] as? String
        }
        check(!probeTypes.contains("ready") && !probeTypes.contains("select"),
              "TC13: 响应方 probe 不发 ready/select（实际 \(probeTypes)）")
        check(!h.eventsB.contains(where: { if case .authenticated(let conn, _) = $0, conn === h.pairs[idx].b { return true } else { return false } }),
              "TC13: 响应方 probe 不产生 authenticated 事件（实际 \(h.eventsB)）")
    }
}
