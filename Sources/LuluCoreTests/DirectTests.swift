import CryptoKit
import Foundation
@testable import LuluCore

// V1 Direct（P2P）纯逻辑测试. 逐步补充: DirectPeer → DirectKeys → DirectFrames → DirectHandshake.
func runDirectCoreTests() throws {
    // MARK: DirectPeer
    check(DirectPeer.defaultPort == 12060, "direct default port 12060")

    for host in ["100.64.0.1", "100.64.0.10", "192.168.1.20", "localhost",
                 "foo.ts.net", "foo.bar.ts.net", "我的猫.ts.net",
                 "fd7a::1", "[fd7a::1]", "::1", "[::1]", "2001:db8::1"] {
        check(DirectPeer.isValidHost(host), "direct host valid: \(host)")
    }
    for host in ["", "   ", "a b", "a\tb", "http://100.64.0.1", "100.64.0.1:12060",
                 "a/b", "a\\b", "a@b", "a?b", "a#b", "-", ".", String(repeating: "a", count: 254)] {
        check(!DirectPeer.isValidHost(host), "direct host invalid: \(host.isEmpty ? "<empty>" : host)")
    }
    check(DirectPeer.isValidHost(String(repeating: "a", count: 253)), "direct host 253 chars ok")

    check(DirectPeer.normalizeHost("  foo.ts.net  ") == "foo.ts.net", "direct normalize trims")
    check(DirectPeer.normalizeHost("[fd7a::1]") == "fd7a::1", "direct normalize strips ipv6 brackets")
    check(DirectPeer.normalizeHost("FD7A::1") == "FD7A::1", "direct normalize keeps case")
    check(DirectPeer.normalizeHost("  100.64.0.1 ") == "100.64.0.1", "direct normalize ipv4")

    // MARK: DirectKeys (frozen HKDF salt/info, three key isolation, Direct Sealer)
    // Vectors are generated independently with Node crypto (see docs/direct-v1.md §5), not with this implementation.
    let dsecret = "ABCDEFGHJKLMNPQRSTUVWXYZ"
    let dk = DirectKeys(secret: dsecret)
    func hex(_ k: SymmetricKey) -> String { k.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() } }
    check(hex(dk.authKey) == "3b3278bcfbbbec4f93f94fde979f0af5347546016ba6e3095a1c4a5f795248e1", "direct K_auth vector")
    check(hex(dk.encryptKey) == "1e967b1cc084fb577f06a83de37608b39fdd924928b681e5fe95394284f702eb", "direct K_encrypt vector")
    check(hex(dk.routeKey) == "d16e0b1e73581c6512bb9ba0c814e7a5d62894f1", "direct K_route vector")
    check(dk.routingId == "2fxawhttlaogkev3toqmqfhhuxlcrfhr", "direct routing id vector (base32 of K_route)")
    check(hex(dk.authKey) != hex(dk.encryptKey) && hex(dk.encryptKey) != hex(dk.routeKey) && hex(dk.authKey) != hex(dk.routeKey),
          "direct three keys are distinct")
    check(!PairKeys(secret: dsecret).keyMatches(hex: hex(dk.encryptKey)), "direct K_encrypt is not the hosted key")

    // Direct Sealer: aadPrefix / routingId binding, fixed envelope vector, roundtrip, AAD path/routing binding.
    let sealer = dk.sealer()
    check(sealer.aadPrefix == "lulupet/direct-e2e/v1", "direct sealer aadPrefix")
    check(sealer.routingId == "2fxawhttlaogkev3toqmqfhhuxlcrfhr", "direct sealer routingId")
    let nonce = try AES.GCM.Nonce(data: Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]))
    let env = try sealer.sealLeaf(path: "messages/TESTID", value: ["from": "lulu", "ts": 1], nonce: nonce)
    check(env.count == 2 && env["n"] as? String == "AAECAwQFBgcICQoL", "direct leaf envelope has only n,c with the fixed nonce")
    check(env["c"] as? String == "3vAMEcxxTP_Pk5HdOIfKIIiZpUYO-PCEL_faLhfQ3kODTvJfpP7ss_teWTf5AkVNNxG201wcJusiYtecsFlwDpLiv3bI2Ic-6F8QGgB-XVTd9sFu8sQig1CHr7LfAP5_m31zB0jJ7b3CUO8aEh2FyPVijO0It-MV5yHeq8k3HjM2VywMkNG74FqWjCXE4Exk",
          "direct sealed envelope vector (aadPrefix + routingId + path + padding)")
    let opened = sealer.openLeaf(path: "messages/TESTID", value: env) as? [String: Any]
    check(opened?["from"] as? String == "lulu" && opened?["ts"] as? Int == 1, "direct seal/open roundtrip")
    check(sealer.openLeaf(path: "messages/OTHER", value: env) == nil, "direct AAD binds the path")
    let other = DirectKeys(secret: "ABCDEFGHJKLMNPQRSTUVWXY2").sealer()
    let envOther = try other.sealLeaf(path: "messages/TESTID", value: ["from": "lulu", "ts": 1], nonce: nonce)
    check(sealer.openLeaf(path: "messages/TESTID", value: envOther) == nil, "direct AAD binds routing id / key")
    var tampered = env
    tampered["c"] = "AAAA" + ((env["c"] as? String) ?? "").dropFirst(4)
    check(sealer.openLeaf(path: "messages/TESTID", value: tampered) == nil, "direct tampered ciphertext rejected")

    check(DirectKeys(code: "r1-ABCDEFGH-JKLMNPQR-STUVWXYZ")?.routingId == dk.routingId, "direct code parse: hosted")
    check(DirectKeys(code: dsecret)?.routingId == dk.routingId, "direct code parse: bare 24")
    check(DirectKeys(code: "nope") == nil, "direct code parse: invalid")

    // MARK: Message.directPayload (含 id, 不含 localId; docs/direct-v1.md §6)
    let dm = Message(id: "PUSHID123", from: .lulu, kind: .text, text: "嗨", ts: 1234, v: 1,
                     localId: "LOCAL1", extra: ["futureField": JSONValue.string("x")])
    let dp = try JSONSerialization.jsonObject(with: dm.directPayload()) as! [String: Any]
    check(dp["id"] as? String == "PUSHID123", "direct payload keeps the push id")
    check(dp["localId"] == nil, "direct payload drops localId")
    check(dp["from"] as? String == "lulu" && dp["kind"] as? String == "text", "direct payload keeps from/kind")
    check(dp["text"] as? String == "嗨" && dp["ts"] as? Int == 1234, "direct payload keeps text/ts")
    check(dp["futureField"] as? String == "x", "direct payload keeps unknown fields")
    let inner = try JSONDecoder().decode(Message.self, from: dm.directPayload())
    check(inner.id == "PUSHID123" && inner.localId == nil, "direct payload decodes with id, no localId")
    check(dm.directPayload() != dm.firebasePayload(), "direct payload differs from firebase payload")

    // MARK: DirectFrames (帧层严格; p 在此不透明, docs/direct-v1.md §6)
    let sealedP = ["n": "AAEC", "c": "xyz"]
    let msgFrame = "|" + String(data: try DirectFrames.encode(.msg(id: "-abc", payload: sealedP)), encoding: .utf8)! + "|"
    check(msgFrame == #"|{"id":"-abc","p":{"c":"xyz","n":"AAEC"},"t":"msg"}|"#, "msg frame wire bytes")
    let ackFrame = "|" + String(data: try DirectFrames.encode(.ack(id: "-abc")), encoding: .utf8)! + "|"
    check(ackFrame == #"|{"id":"-abc","t":"ack"}|"#, "ack frame wire bytes")
    let presenceFrame = "|" + String(data: try DirectFrames.encode(.presence(payload: sealedP)), encoding: .utf8)! + "|"
    check(presenceFrame == #"|{"p":{"c":"xyz","n":"AAEC"},"t":"presence"}|"#, "presence frame wire bytes")
    let signoffFrame = "|" + String(data: try DirectFrames.encode(.signoff(reason: "quit")), encoding: .utf8)! + "|"
    check(signoffFrame == #"|{"reason":"quit","t":"signoff"}|"#, "signoff frame wire bytes")

    let decodedMsg = try DirectFrames.decode(try DirectFrames.encode(.msg(id: "-abc", payload: sealedP)))
    check(decodedMsg == .msg(id: "-abc", payload: sealedP), "msg frame roundtrip")
    let decodedAck = try DirectFrames.decode(try DirectFrames.encode(.ack(id: "-abc")))
    check(decodedAck == .ack(id: "-abc"), "ack frame roundtrip")
    let decodedPresence = try DirectFrames.decode(try DirectFrames.encode(.presence(payload: ["n": "AAEC"])))
    check(decodedPresence == .presence(payload: ["n": "AAEC"]), "presence frame roundtrip")
    let decodedSignoff = try DirectFrames.decode(try DirectFrames.encode(.signoff(reason: "restart")))
    check(decodedSignoff == .signoff(reason: "restart"), "signoff frame roundtrip")

    check((try? DirectFrames.decode(Data(#"{"t":"nope"}"#.utf8))) == nil, "unknown frame type rejected")
    check((try? DirectFrames.decode(Data(#"[1,2]"#.utf8))) == nil, "non-object frame rejected")
    check((try? DirectFrames.decode(Data(#"{"t":"ack","id":"-a","x":1}"#.utf8))) == nil, "ack with unknown field rejected")
    check((try? DirectFrames.decode(Data(#"{"t":"ack"}"#.utf8))) == nil, "ack without id rejected")
    check((try? DirectFrames.decode(Data(#"{"t":"msg","id":"-a"}"#.utf8))) == nil, "msg without p rejected")
    check((try? DirectFrames.decode(Data(#"{"t":"signoff","reason":"other"}"#.utf8))) == nil, "bad signoff reason rejected")
    check((try? DirectFrames.decode(Data(#"{"id":"-a"}"#.utf8))) == nil, "missing t rejected")
    check(DirectFrames.maxFrameBytes == 64 * 1024, "direct frame limit 64 KB")
    let bigAck = #"{"t":"ack","id":"\#(String(repeating: "a", count: 70_000))"}"#
    check((try? DirectFrames.decode(Data(bigAck.utf8))) == nil, "oversize frame rejected")

    // MARK: DirectHandshake canonical / MAC / hash / transcript (docs/direct-v1.md §5)
    // 向量由 Node crypto 独立生成 (固定配对码 / nonce / 时间), 不用本实现产生.
    let naS = "AAECAwQFBgcICQoLDA0ODw", nbS = "EBESExQVFhcYGRobHB0eHw"
    let hts: Int64 = 1_700_000_000_000
    let routeHex = "2fxawhttlaogkev3toqmqfhhuxlcrfhr"
    let f1: [String: Any] = ["t": "dhello", "pv": 1, "seat": "lulu", "dev": "dev-A", "app": "0.24.1",
                             "nonce": naS, "ts": hts, "route": routeHex, "probe": false]
    let m1: [String: Any] = ["t": "dhello", "pv": 1, "seat": "lulu", "dev": "dev-A", "app": "0.24.1",
                             "nonce": naS, "ts": hts, "route": routeHex, "probe": false,
                             "proof": "001c13e135d6e4def072881700c215fdd0d26a30151d7c9a9eb836e3da3cd637"]
    let m2: [String: Any] = ["t": "dhello2", "pv": 1, "seat": "lumei", "dev": "dev-B", "app": "0.24.1",
                             "nonce": nbS, "ts": hts, "route": routeHex,
                             "h1": "74a702fd48c8e23d00d8c13166a07af364455bbd313003bbb0a78488085d9404",
                             "proof": "182b6f417e5d76ccf1bcdffd76d5ec173385124a5e2d0745614d37f22f0205f5"]
    let m3: [String: Any] = ["t": "dhello3",
                             "h1": "74a702fd48c8e23d00d8c13166a07af364455bbd313003bbb0a78488085d9404",
                             "h2": "5e89a0e0979212a0f7e78b95556c9efb56c086a57f20cf2153c9b0928a2b3aee",
                             "proof": "c6e06045a1d30ff44e7a9ec5819cf8543392ede541346fef137a3c61be560a73"]
    let m4: [String: Any] = ["t": "dhello4",
                             "h1": "74a702fd48c8e23d00d8c13166a07af364455bbd313003bbb0a78488085d9404",
                             "h2": "5e89a0e0979212a0f7e78b95556c9efb56c086a57f20cf2153c9b0928a2b3aee",
                             "proof": "8593a803ffd6f853f3a0f46d7b38202bc5dc95281483759776b23ffaa212aa1e"]
    check(DirectHandshake.canon(f1) == #"{"app":"0.24.1","dev":"dev-A","nonce":"AAECAwQFBgcICQoLDA0ODw","probe":false,"pv":1,"route":"2fxawhttlaogkev3toqmqfhhuxlcrfhr","seat":"lulu","t":"dhello","ts":1700000000000}"#,
          "handshake canon(dhello fields)")
    check(DirectHandshake.canon(m1) == #"{"app":"0.24.1","dev":"dev-A","nonce":"AAECAwQFBgcICQoLDA0ODw","probe":false,"proof":"001c13e135d6e4def072881700c215fdd0d26a30151d7c9a9eb836e3da3cd637","pv":1,"route":"2fxawhttlaogkev3toqmqfhhuxlcrfhr","seat":"lulu","t":"dhello","ts":1700000000000}"#,
          "handshake canon includes proof")
    check(DirectHandshake.mac(step: "dhello", fields: f1, key: dk.authKey) == "001c13e135d6e4def072881700c215fdd0d26a30151d7c9a9eb836e3da3cd637",
          "handshake mac(dhello)")
    check(DirectHandshake.mac(step: "dhello2", fields: f1, key: dk.authKey) != DirectHandshake.mac(step: "dhello", fields: f1, key: dk.authKey),
          "handshake MAC domain-separates the step")
    check(DirectHandshake.hash(m1) == "74a702fd48c8e23d00d8c13166a07af364455bbd313003bbb0a78488085d9404", "handshake h1 = SHA256(canon(dhello))")
    check(DirectHandshake.hash(m2) == "5e89a0e0979212a0f7e78b95556c9efb56c086a57f20cf2153c9b0928a2b3aee", "handshake h2 = SHA256(canon(dhello2))")
    let transcriptH = try DirectHandshake.transcript([m1, m2, m3, m4])
    check(transcriptH == "7b09ab9417d80e13c28637720e750efae59991a2fe35d787455b97475bbf6b0d", "handshake transcript H (0x00 separated)")
    check((try? DirectHandshake.transcript([m1, m2, m3])) == nil, "transcript needs exactly four messages")
    var tamperedM1 = m1
    tamperedM1["proof"] = "1" + ((m1["proof"] as? String) ?? "").dropFirst(1)
    check(DirectHandshake.hash(tamperedM1) != DirectHandshake.hash(m1), "handshake hash binds the proof")

    // MARK: DirectHandshakeSession 四步握手 (每连接状态机)
    let fixedClock = { hts }
    let cacheA = DirectNonceCache(clock: { Date(timeIntervalSince1970: 1_700_000_000) })
    let cacheB = DirectNonceCache(clock: { Date(timeIntervalSince1970: 1_700_000_000) })
    var a = DirectHandshakeSession(direction: .initiator, seat: .lulu, route: routeHex, authKey: dk.authKey,
                                   deviceID: "dev-A", appVersion: "0.24.1", nonce: naS, cache: cacheA, clock: fixedClock)
    var b = DirectHandshakeSession(direction: .responder, seat: .lumei, route: routeHex, authKey: dk.authKey,
                                   deviceID: "dev-B", appVersion: "0.24.1", nonce: nbS, cache: cacheB, clock: fixedClock)
    let d1 = (try a.begin()).frame!
    check(String(data: d1, encoding: .utf8)! == #"{"app":"0.24.1","dev":"dev-A","nonce":"AAECAwQFBgcICQoLDA0ODw","probe":false,"proof":"001c13e135d6e4def072881700c215fdd0d26a30151d7c9a9eb836e3da3cd637","pv":1,"route":"2fxawhttlaogkev3toqmqfhhuxlcrfhr","seat":"lulu","t":"dhello","ts":1700000000000}"#,
          "dhello wire bytes")
    let d2 = (try b.receive(d1)).frame!
    check(String(data: d2, encoding: .utf8)! == #"{"app":"0.24.1","dev":"dev-B","h1":"74a702fd48c8e23d00d8c13166a07af364455bbd313003bbb0a78488085d9404","nonce":"EBESExQVFhcYGRobHB0eHw","proof":"182b6f417e5d76ccf1bcdffd76d5ec173385124a5e2d0745614d37f22f0205f5","pv":1,"route":"2fxawhttlaogkev3toqmqfhhuxlcrfhr","seat":"lumei","t":"dhello2","ts":1700000000000}"#,
          "dhello2 wire bytes")
    let d3 = (try a.receive(d2)).frame!
    check(String(data: d3, encoding: .utf8)! == #"{"h1":"74a702fd48c8e23d00d8c13166a07af364455bbd313003bbb0a78488085d9404","h2":"5e89a0e0979212a0f7e78b95556c9efb56c086a57f20cf2153c9b0928a2b3aee","proof":"c6e06045a1d30ff44e7a9ec5819cf8543392ede541346fef137a3c61be560a73","t":"dhello3"}"#,
          "dhello3 wire bytes")
    let r4 = try b.receive(d3)
    check(r4.didAuthenticate, "responder authenticates after sending dhello4")
    let d4 = r4.frame!
    check(String(data: d4, encoding: .utf8)! == #"{"h1":"74a702fd48c8e23d00d8c13166a07af364455bbd313003bbb0a78488085d9404","h2":"5e89a0e0979212a0f7e78b95556c9efb56c086a57f20cf2153c9b0928a2b3aee","proof":"8593a803ffd6f853f3a0f46d7b38202bc5dc95281483759776b23ffaa212aa1e","t":"dhello4"}"#,
          "dhello4 wire bytes")
    check((try a.receive(d4)).didAuthenticate, "initiator authenticates after dhello4")
    check(a.stage == .authenticated && b.stage == .authenticated, "both sides authenticated")
    check(a.transcript == "7b09ab9417d80e13c28637720e750efae59991a2fe35d787455b97475bbf6b0d", "initiator transcript")
    check(b.transcript == a.transcript, "transcript agrees on both sides")
    check(b.peerIdentity?.device == "dev-A" && a.peerIdentity?.device == "dev-B", "authenticated peer device id")
    check(!b.peerProbe, "probe defaults to false")

    // 失败分类
    func expectHandshake(_ want: DirectHandshake.Failure, _ name: String, _ body: () throws -> Void) {
        do { try body(); check(false, "\(name) (no throw)") }
        catch let e as DirectHandshake.Failure { check(e == want, name) }
        catch { check(false, "\(name) (wrong error: \(error))") }
    }
    let cacheC = DirectNonceCache(clock: { Date(timeIntervalSince1970: 1_700_000_000) })
    var c = DirectHandshakeSession(direction: .responder, seat: .lumei, route: routeHex, authKey: dk.authKey,
                                  deviceID: "dev-B", appVersion: "0.24.1", nonce: nbS, cache: cacheC, clock: fixedClock)
    var badProofFrame = f1
    badProofFrame["proof"] = "00"
    expectHandshake(.badProof, "bad HMAC proof → badProof") { _ = try c.receive(try DirectHandshake.encode(badProofFrame)) }
    expectHandshake(.badVersion, "unsupported pv → badVersion") {
        var f = f1; f["pv"] = 2
        _ = try c.receive(try DirectHandshake.encode(DirectHandshakeSession.signed(f, step: "dhello", key: dk.authKey)))
    }
    expectHandshake(.badSeat, "same seat → badSeat") {
        var sameSeat = DirectHandshakeSession(direction: .responder, seat: .lulu, route: routeHex, authKey: dk.authKey,
                                              deviceID: "dev-B", appVersion: "0.24.1", nonce: nbS, cache: cacheC, clock: fixedClock)
        _ = try sameSeat.receive(d1)
    }
    expectHandshake(.badRoute, "route mismatch → badRoute") {
        let other = DirectKeys(secret: "ABCDEFGHJKLMNPQRSTUVWXY2")
        var wrongRoute = DirectHandshakeSession(direction: .responder, seat: .lumei, route: other.routingId, authKey: dk.authKey,
                                               deviceID: "dev-B", appVersion: "0.24.1", nonce: nbS, cache: cacheC, clock: fixedClock)
        _ = try wrongRoute.receive(d1)
    }
    expectHandshake(.staleTimestamp, "stale ts → staleTimestamp") {
        var f = f1; f["ts"] = hts - 400_000
        _ = try c.receive(try DirectHandshake.encode(DirectHandshakeSession.signed(f, step: "dhello", key: dk.authKey)))
    }
    expectHandshake(.malformed, "unknown field → malformed") {
        var f = f1; f["extra"] = 1
        _ = try c.receive(try DirectHandshake.encode(DirectHandshakeSession.signed(f, step: "dhello", key: dk.authKey)))
    }
    expectHandshake(.badType("ts"), "bool given where int expected → badType") {
        var f = f1; f["ts"] = true
        _ = try c.receive(try DirectHandshake.encode(DirectHandshakeSession.signed(f, step: "dhello", key: dk.authKey)))
    }
    // 重放: 同一 nonce 的 dhello 在共享缓存下被拒
    let sharedCache = DirectNonceCache(clock: { Date(timeIntervalSince1970: 1_700_000_000) })
    var b1 = DirectHandshakeSession(direction: .responder, seat: .lumei, route: routeHex, authKey: dk.authKey,
                                    deviceID: "dev-B", appVersion: "0.24.1", nonce: nbS, cache: sharedCache, clock: fixedClock)
    _ = try b1.receive(d1)
    var b2 = DirectHandshakeSession(direction: .responder, seat: .lumei, route: routeHex, authKey: dk.authKey,
                                    deviceID: "dev-B", appVersion: "0.24.1", nonce: nbS, cache: sharedCache, clock: fixedClock)
    expectHandshake(.replayedNonce, "replayed dhello nonce → replayedNonce") { _ = try b2.receive(d1) }
    // dhello2 的 h1 绑定: 伪造 h1 → badHash
    expectHandshake(.badHash, "dhello2 with wrong h1 → badHash") {
        let f2bad: [String: Any] = ["t": "dhello2", "pv": 1, "seat": "lumei", "dev": "dev-B", "app": "0.24.1",
                                    "nonce": nbS, "ts": hts, "route": routeHex, "h1": String(repeating: "0", count: 64)]
        var a2 = DirectHandshakeSession(direction: .initiator, seat: .lulu, route: routeHex, authKey: dk.authKey,
                                       deviceID: "dev-A", appVersion: "0.24.1", nonce: naS, cache: cacheA, clock: fixedClock)
        _ = try a2.begin()
        _ = try a2.receive(try DirectHandshake.encode(DirectHandshakeSession.signed(f2bad, step: "dhello2", key: dk.authKey)))
    }
    // dhello4 proof 错误 → badProof
    expectHandshake(.badProof, "dhello4 with wrong proof → badProof") {
        let cacheD = DirectNonceCache(clock: { Date(timeIntervalSince1970: 1_700_000_000) })
        var a3 = DirectHandshakeSession(direction: .initiator, seat: .lulu, route: routeHex, authKey: dk.authKey,
                                       deviceID: "dev-A", appVersion: "0.24.1", nonce: naS, cache: cacheD, clock: fixedClock)
        _ = try a3.begin()
        _ = try a3.receive(d2)
        var bad4 = m4
        bad4["proof"] = "00"
        _ = try a3.receive(try DirectHandshake.encode(bad4))
    }
    // probe: 响应方记录对端 probe, 且 probe 连接不发 ready 由上层处理
    let cacheP = DirectNonceCache(clock: { Date(timeIntervalSince1970: 1_700_000_000) })
    var pa = DirectHandshakeSession(direction: .initiator, seat: .lulu, route: routeHex, authKey: dk.authKey,
                                    deviceID: "dev-A", appVersion: "0.24.1", probe: true, nonce: naS, cache: cacheP, clock: fixedClock)
    var pb = DirectHandshakeSession(direction: .responder, seat: .lumei, route: routeHex, authKey: dk.authKey,
                                    deviceID: "dev-B", appVersion: "0.24.1", nonce: nbS, cache: cacheP, clock: fixedClock)
    let pd1 = (try pa.begin()).frame!
    _ = try pb.receive(pd1)
    check(pb.peerProbe, "responder records the probe flag")

    // 重放缓存: 首次新鲜, 重复拒绝, 过 TTL 后重新新鲜
    var now = Date(timeIntervalSince1970: 1_700_000_000)
    let liveCache = DirectNonceCache(clock: { now })
    check(liveCache.isFresh("n1"), "nonce cache: first sighting fresh")
    check(!liveCache.isFresh("n1"), "nonce cache: repeat rejected")
    now = now.addingTimeInterval(301)
    check(liveCache.isFresh("n1"), "nonce cache: fresh again after TTL")

    // MARK: DirectInboxStore (pendingAcks 独立持久化; docs/direct-v1.md §8)
    let inboxDir = FileManager.default.temporaryDirectory.appendingPathComponent("lulu-direct-inbox-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: inboxDir) }
    let pairR1 = "r1-ABCDEFGH-JKLMNPQR-STUVWXYZ"
    let inbox = DirectInboxStore(directory: inboxDir)
    check(inbox.fileURL.lastPathComponent == "directInbox.json", "directInbox file name")
    check(inbox.load(pairCode: pairR1).pendingAcks.isEmpty, "inbox: 缺失文件 → 空")
    inbox.save(DirectInboxStore.Snapshot(pendingAcks: ["a", "b", "c"]), pairCode: pairR1)
    check(inbox.load(pairCode: pairR1).pendingAcks == ["a", "b", "c"], "inbox: 往返保持 FIFO 顺序")
    check(FileManager.default.fileExists(atPath: inbox.fileURL.path), "inbox: 非空时落盘")
    check(DirectInboxStore(directory: inboxDir).load(pairCode: "r1-23456789-ABCDEF-GHIJKLMN").pendingAcks.isEmpty,
          "inbox: 不同配对码 → 空（不串配对）")
    inbox.save(DirectInboxStore.Snapshot(pendingAcks: ["d"]), pairCode: pairR1)
    check(inbox.load(pairCode: pairR1).pendingAcks == ["d"], "inbox: 保存是覆盖而非追加")
    inbox.save(DirectInboxStore.Snapshot(), pairCode: pairR1)
    check(!FileManager.default.fileExists(atPath: inbox.fileURL.path), "inbox: 空快照删除文件")
    FileManager.default.createFile(atPath: inbox.fileURL.path, contents: Data("{not json".utf8))
    check(inbox.load(pairCode: pairR1).pendingAcks.isEmpty, "inbox: 损坏文件 → 空")

    // 启动恢复: outbox 有、history 缺的消息补入 history（保持 outbox 顺序, 去重）
    func mkInboxMsg(_ id: String) -> Message {
        Message(id: id, from: .lulu, kind: .text, text: id, ts: 1, v: 1)
    }
    check(DirectRecovery.historyGaps(outbox: [mkInboxMsg("m1"), mkInboxMsg("m2"), mkInboxMsg("m3")], history: [mkInboxMsg("m2")]).map(\.id) == ["m1", "m3"],
          "recovery: outbox 有 history 缺 → 按 outbox 顺序补入")
    check(DirectRecovery.historyGaps(outbox: [], history: [mkInboxMsg("m1")]).isEmpty, "recovery: outbox 空 → 无补入")
    check(DirectRecovery.historyGaps(outbox: [mkInboxMsg("m1")], history: [mkInboxMsg("m1")]).isEmpty, "recovery: history 已有 → 不补入")
    check(DirectRecovery.historyGaps(outbox: [mkInboxMsg("m1"), mkInboxMsg("m1")], history: []).map(\.id) == ["m1"],
          "recovery: outbox 内部重复 id 只补一次")

    // MARK: DirectConnKey + ready/select/selectAck 帧 (docs/direct-v1.md §6/§7; 向量由 Node crypto 独立生成)
    let ckA = DirectConnKey(initiatorDev: "dev-A", initiatorNonce: naS)
    let ckB = DirectConnKey(initiatorDev: "dev-B", initiatorNonce: nbS)
    check(ckA.raw == Data("dev-A\u{0}\(naS)".utf8), "connKey raw = dev || 0x00 || nonce")
    check(ckA.wire == "dev-A:\(naS)", "connKey wire 编码")
    check(DirectConnKey(wire: ckA.wire) == ckA, "connKey wire 往返")
    check(DirectConnKey(wire: "no-colon") == nil, "connKey wire 无分隔符 → nil")
    check(ckA < ckB, "connKey 按原始字节字典序")
    check(min(ckA, ckB) == ckA, "connKey min 胜")
    let connH = "7b09ab9417d80e13c28637720e750efae59991a2fe35d787455b97475bbf6b0d"
    let readyF = try DirectFrames.encode(try DirectFrames.ready(h: connH, key: dk.authKey))
    check(String(data: readyF, encoding: .utf8)! == #"{"h":"7b09ab9417d80e13c28637720e750efae59991a2fe35d787455b97475bbf6b0d","mac":"571fc121c35715f7dee65f33f60c7bdd3a3e5909a8f6dc8722e1058d6ed214be","t":"ready"}"#,
          "ready wire bytes")
    let selectF = try DirectFrames.encode(try DirectFrames.select(h: connH, epoch: 7, gen: 3, ck: ckA, key: dk.authKey))
    check(String(data: selectF, encoding: .utf8)! == #"{"ck":"dev-A:AAECAwQFBgcICQoLDA0ODw","epoch":7,"gen":3,"h":"7b09ab9417d80e13c28637720e750efae59991a2fe35d787455b97475bbf6b0d","mac":"ddc898ead6c76ededbf23f73a68edeebda1e5c518db46a67e49db0a4f17b64eb","t":"select"}"#,
          "select wire bytes")
    let selectAckF = try DirectFrames.encode(try DirectFrames.selectAck(h: connH, epoch: 7, gen: 3, ck: ckA, key: dk.authKey))
    check(String(data: selectAckF, encoding: .utf8)! == #"{"ck":"dev-A:AAECAwQFBgcICQoLDA0ODw","epoch":7,"gen":3,"h":"7b09ab9417d80e13c28637720e750efae59991a2fe35d787455b97475bbf6b0d","mac":"7e5baafc54fa28754ed2ef66791ae9903ad8ac3ec7b9261a7defa565f5674364","t":"selectAck"}"#,
          "selectAck wire bytes")
    check(DirectFrames.verify(try DirectFrames.decode(readyF), key: dk.authKey), "ready MAC 校验通过")
    var badReady = try DirectFrames.decode(readyF)
    if case .ready(_, let mac) = badReady { badReady = .ready(h: String(repeating: "0", count: 64), mac: mac) }
    check(!DirectFrames.verify(badReady, key: dk.authKey), "ready 篡改 h → MAC 失败")
    let decodedSelectAck = try DirectFrames.decode(try DirectFrames.encode(try DirectFrames.selectAck(h: connH, epoch: 7, gen: 3, ck: ckA, key: dk.authKey)))
    let decodedSelectAck2 = try DirectFrames.decode(selectAckF)
    check(decodedSelectAck == decodedSelectAck2, "selectAck 帧往返")
    check((try? DirectFrames.decode(Data(#"{"t":"ready","h":"x","mac":"y","extra":1}"#.utf8))) == nil, "ready 未知字段拒绝")
    check((try? DirectFrames.decode(Data(#"{"t":"select","h":"x","epoch":1,"gen":1,"ck":"a:b"}"#.utf8))) == nil, "select 缺 mac 拒绝")
    check((try? DirectFrames.decode(Data(#"{"t":"selectAck","h":"x","epoch":true,"gen":1,"ck":"a:b","mac":"y"}"#.utf8))) == nil,
          "selectAck epoch 类型不符拒绝")

    // MARK: AppConfig / GroupConfig / ConfigStore 接入 Direct (docs/direct-v1.md §3; additive-only)
    try runDirectConfigTests()
}

func runDirectConfigTests() throws {
    let code = PairCode.generate()
    let r1 = HostedCode.generate()
    let old = AppConfig(role: .lulu, pairCode: code, databaseURL: "https://x")
    let decodedOld = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(old))
    check(decodedOld.directPeerHost == nil && decodedOld.directListenPort == nil && decodedOld.directPeerPort == nil
          && decodedOld.effectiveServer == .firebase,
          "direct config: 旧配置没有 direct 字段也照常解码, 服务器不变")

    let good = AppConfig(role: .lulu, pairCode: r1, databaseURL: "", server: .direct,
                         directPeerHost: "100.64.0.1", directListenPort: 12060, directPeerPort: 12060)
    check(good.effectiveServer == .direct && !good.isHosted && good.isComplete,
          "direct config: R1- 配对码 + 对端地址 + 两个端口即完整")
    check(AppConfig(role: .lulu, pairCode: code, databaseURL: "", server: .direct,
                    directPeerHost: "foo.ts.net", directListenPort: 1, directPeerPort: 65_535).isComplete,
          "direct config: 24 位配对码 + 端口上下界也完整（不需要 databaseURL）")
    check(!AppConfig(role: .lulu, pairCode: r1, databaseURL: "", server: .direct,
                     directPeerHost: nil, directListenPort: 12060, directPeerPort: 12060).isComplete,
          "direct config: 缺对端地址不完整")
    check(!AppConfig(role: .lulu, pairCode: r1, databaseURL: "", server: .direct,
                     directPeerHost: "100.64.0.1", directListenPort: 0, directPeerPort: 12060).isComplete,
          "direct config: 监听端口越界不完整")
    check(!AppConfig(role: .lulu, pairCode: r1, databaseURL: "", server: .direct,
                     directPeerHost: "100.64.0.1", directListenPort: 12060, directPeerPort: 65_536).isComplete,
          "direct config: 对端端口越界不完整")
    check(!AppConfig(role: .lulu, pairCode: "short", databaseURL: "", server: .direct,
                     directPeerHost: "100.64.0.1", directListenPort: 12060, directPeerPort: 12060).isComplete,
          "direct config: 配对码无效不完整")
    check(try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(good)) == good,
          "direct config: direct 字段往返保存")

    // 群不支持直连 (docs/direct-v1.md §3)
    let group = GroupConfig(code: GroupCode.generate(), server: .direct, slot: "m3", k: GroupSlot.newClaimKey(),
                            joinedAt: 0, profile: GroupProfile(nick: "小王", character: .lulu, color: 3))
    check(!group.isComplete, "direct config: 群拒绝 .direct")

    let store = ConfigStore(profile: "test-direct-epoch-\(UUID().uuidString)")
    defer { store.wipe() }
    check(store.directEpoch == 0, "direct config: epoch 从 0 开始")
    store.directEpoch = 7
    check(store.directEpoch == 7, "direct config: epoch 持久化递增")
}
