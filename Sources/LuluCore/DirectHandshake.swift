import CryptoKit
import Foundation

/// V1 Direct 四步握手的纯逻辑（docs/direct-v1.md §5）: canonical 编码、逐消息 HMAC、单消息哈希与 transcript.
/// 每连接状态机见 `DirectHandshakeSession`; 这里只固定字节编码, 由 Node crypto 独立生成的向量钉住.
public enum DirectHandshake {
    static let domain = "lulupet/direct/handshake/v1"
    static let maxMessageBytes = 8 * 1024
    static let maxTranscriptBytes = 32 * 1024
    static let tsWindowSeconds: Int64 = 300
    static let replayTTLSeconds: TimeInterval = 300
    static let replayCapacity = 1024
    static let protocolVersion = 1

    public enum Failure: Error, Equatable {
        case tooLarge
        case malformed
        case unexpectedField(String)
        case badType(String)
        case badProof
        case badVersion
        case badSeat
        case badRoute
        case staleTimestamp
        case replayedNonce
        case badHash
        case badTranscript
    }

    /// 规范化 JSON: 键按 UTF-8 字节字典序, 无空白, 字符串按 JSON 转义, 整数/布尔用 JSON 形式.
    static func canon(_ value: Any) -> String {
        // NSNumber 必须整体先处理: `NSNumber(1) as? Bool` 会桥接成 true, 落在后面的 `as? Bool` 分支就会把
        // JSON 往返后的整数 1 误写成 `true`. 布尔用 CF 类型判定, 其余按整数/浮点输出.
        if let n = value as? NSNumber {
            guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return n.boolValue ? "true" : "false" }
            let t = String(cString: n.objCType)
            if t == "d" || t == "f" {
                let d = n.doubleValue
                return d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)
            }
            return String(n.int64Value)
        }
        switch value {
        case let s as String: return escape(s)
        case let dict as [String: Any]:
            let keys = dict.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            return "{" + keys.map { escape($0) + ":" + canon(dict[$0]!) }.joined(separator: ",") + "}"
        case let arr as [Any]:
            return "[" + arr.map(canon).joined(separator: ",") + "]"
        default:
            return "null"
        }
    }

    static func mac(step: String, fields: [String: Any], key: SymmetricKey) -> String {
        hmac(domain + "\n" + step + "\n" + canon(fields), key: key)
    }

    /// HMAC-SHA256 的小写 hex; `ready` / `select` / `selectAck` 的 MAC 也复用它（docs/direct-v1.md §6）.
    static func hmac(_ message: String, key: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key).map { String(format: "%02x", $0) }.joined()
    }

    /// `H(m) = SHA256(canon(m))`, m 含其 `proof` 字段; 小写 hex.
    static func hash(_ message: [String: Any]) -> String {
        SHA256.hash(data: Data(canon(message).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// `H = SHA256(canon(dhello) || 0x00 || canon(dhello2) || 0x00 || canon(dhello3) || 0x00 || canon(dhello4))`.
    static func transcript(_ messages: [[String: Any]]) throws -> String {
        guard messages.count == 4 else { throw Failure.badTranscript }
        var input = Data()
        for (i, m) in messages.enumerated() {
            let c = Data(canon(m).utf8)
            guard c.count <= maxMessageBytes else { throw Failure.tooLarge }
            if i > 0 { input.append(0) }
            input.append(c)
        }
        guard input.count <= maxTranscriptBytes else { throw Failure.tooLarge }
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    static func escape(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    // MARK: 严格解码

    static let dhelloKeys: Set<String> = ["t", "pv", "seat", "dev", "app", "nonce", "ts", "route", "probe", "proof"]
    static let dhello2Keys: Set<String> = ["t", "pv", "seat", "dev", "app", "nonce", "ts", "route", "h1", "proof"]
    static let dhello3Keys: Set<String> = ["t", "h1", "h2", "proof"]
    static let dhello4Keys: Set<String> = ["t", "h1", "h2", "proof"]

    static func isBool(_ v: Any) -> Bool {
        guard let n = v as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    static func fields(_ data: Data, _ expected: Set<String>, _ t: String) throws -> [String: Any] {
        guard data.count <= maxMessageBytes else { throw Failure.tooLarge }
        guard let obj = try? JSONSerialization.jsonObject(with: data), let o = obj as? [String: Any],
              o["t"] as? String == t, o.count == expected.count, Set(o.keys) == expected else { throw Failure.malformed }
        return o
    }

    static func string(_ o: [String: Any], _ k: String) throws -> String {
        guard let s = o[k] as? String else { throw Failure.badType(k) }
        return s
    }

    static func int(_ o: [String: Any], _ k: String) throws -> Int64 {
        guard let v = o[k], !isBool(v), let n = v as? NSNumber else { throw Failure.badType(k) }
        return n.int64Value
    }

    static func bool(_ o: [String: Any], _ k: String) throws -> Bool {
        guard let v = o[k], isBool(v), let b = v as? Bool else { throw Failure.badType(k) }
        return b
    }

    static func proof(of message: [String: Any]) throws -> (fields: [String: Any], proof: String) {
        guard let p = message["proof"] as? String else { throw Failure.badType("proof") }
        var f = message
        f.removeValue(forKey: "proof")
        return (f, p)
    }

    static func encode(_ message: [String: Any]) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        guard data.count <= maxMessageBytes else { throw Failure.tooLarge }
        return data
    }
}

/// 每 peer 一个的 nonce 重放缓存（ docs/direct-v1.md §5）: 只存 nonce 值, 不存握手进度; TTL 5min / 上限 1024.
public final class DirectNonceCache {
    private var entries: [String: Date] = [:]
    private let ttl: TimeInterval
    private let capacity: Int
    private let clock: () -> Date

    /// 默认 TTL 5min / 上限 1024（docs/direct-v1.md §5）.
    public convenience init() {
        self.init(ttl: 300, capacity: 1024, clock: { Date() })
    }

    init(ttl: TimeInterval, capacity: Int, clock: @escaping () -> Date) {
        self.ttl = ttl
        self.capacity = capacity
        self.clock = clock
    }

    /// 测试用: 固定时钟, 其余默认.
    convenience init(clock: @escaping () -> Date) {
        self.init(ttl: 300, capacity: 1024, clock: clock)
    }

    /// false = 重放（已见过）; true = 首次出现, 已记入.
    public func isFresh(_ nonce: String) -> Bool {
        prune()
        guard entries[nonce] == nil else { return false }
        entries[nonce] = clock()
        if entries.count > capacity, let oldest = entries.min(by: { $0.value < $1.value })?.key {
            entries.removeValue(forKey: oldest)
        }
        return true
    }

    private func prune() {
        let now = clock()
        entries = entries.filter { now.timeIntervalSince($0.value) <= ttl }
    }
}

/// 一条连接的握手状态（docs/direct-v1.md §5）. 每连接独立, 绝不共享 nonce; 输入/输出都是 `Data` 帧.
public struct DirectHandshakeSession {
    public enum Direction { case initiator, responder }
    public enum Stage: Equatable { case initial, waitD2, waitD3, waitD4, authenticated, failed }
    public enum Outcome: Equatable {
        /// 发送该帧, 继续握手.
        case progress(Data)
        /// 认证完成, 无帧要发.
        case authenticated
        /// 发送该帧, 发完即认证完成（响应方发 dhello4）.
        case authenticatedSend(Data)

        public var frame: Data? {
            switch self {
            case .progress(let d), .authenticatedSend(let d): return d
            case .authenticated: return nil
            }
        }

        public var didAuthenticate: Bool {
            switch self {
            case .authenticated, .authenticatedSend: return true
            case .progress: return false
            }
        }
    }

    public private(set) var stage: Stage = .initial
    public private(set) var peerProbe = false
    public private(set) var transcript = ""
    public private(set) var peerSeat: Role?

    private let direction: Direction
    private let ownSeat: Role
    private let route: String
    private let authKey: SymmetricKey
    private let deviceID: String
    private let appVersion: String
    private let probe: Bool
    private let clock: () -> Int64
    private let cache: DirectNonceCache
    private let ownNonce: String
    public private(set) var peerNonce: String?
    private var msg1: [String: Any]?
    private var msg2: [String: Any]?
    private var msg3: [String: Any]?
    private var msg4: [String: Any]?
    private var peerDevice: String?
    private var peerApp: String?

    public init(direction: Direction, seat: Role, route: String, authKey: SymmetricKey, deviceID: String, appVersion: String,
                probe: Bool = false, nonce: String = DirectHandshakeSession.randomNonce(), cache: DirectNonceCache,
                clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.direction = direction
        self.ownSeat = seat
        self.route = route
        self.authKey = authKey
        self.deviceID = deviceID
        self.appVersion = appVersion
        self.probe = probe
        self.ownNonce = nonce
        self.cache = cache
        self.clock = clock
    }

    public static func randomNonce() -> String {
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: 0...255, using: &rng) }
        return Base64URL.encode(Data(bytes))
    }

    public var peerIdentity: (device: String, app: String)? {
        peerDevice.flatMap { ($0, peerApp ?? "") }
    }

    /// 发起方发出 dhello.
    public mutating func begin() throws -> Outcome {
        guard direction == .initiator, stage == .initial else { throw DirectHandshake.Failure.malformed }
        let fields: [String: Any] = ["t": "dhello", "pv": DirectHandshake.protocolVersion, "seat": ownSeat.rawValue,
                                     "dev": deviceID, "app": appVersion, "nonce": ownNonce, "ts": clock(),
                                     "route": route, "probe": probe]
        let message = try Self.signed(fields, step: "dhello", key: authKey)
        msg1 = message
        stage = .waitD2
        return .progress(try DirectHandshake.encode(message))
    }

    public mutating func receive(_ data: Data) throws -> Outcome {
        guard stage != .authenticated, stage != .failed else { throw DirectHandshake.Failure.malformed }
        let t = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch (direction, stage, t?["t"] as? String) {
        case (.responder, .initial, "dhello"): return try receiveDhello(data)
        case (.initiator, .waitD2, "dhello2"): return try receiveDhello2(data)
        case (.responder, .waitD3, "dhello3"): return try receiveDhello3(data)
        case (.initiator, .waitD4, "dhello4"): return try receiveDhello4(data)
        default: throw DirectHandshake.Failure.malformed
        }
    }

    // MARK: - 响应方

    private mutating func receiveDhello(_ data: Data) throws -> Outcome {
        let o = try DirectHandshake.fields(data, DirectHandshake.dhelloKeys, "dhello")
        guard try DirectHandshake.int(o, "pv") == DirectHandshake.protocolVersion else { throw DirectHandshake.Failure.badVersion }
        guard try DirectHandshake.string(o, "seat") != ownSeat.rawValue else { throw DirectHandshake.Failure.badSeat }
        guard try DirectHandshake.string(o, "route") == route else { throw DirectHandshake.Failure.badRoute }
        let ts = try DirectHandshake.int(o, "ts")
        guard abs(clock() - ts) <= DirectHandshake.tsWindowSeconds * 1000 else { throw DirectHandshake.Failure.staleTimestamp }
        let nonce = try DirectHandshake.string(o, "nonce")
        guard cache.isFresh(nonce) else { throw DirectHandshake.Failure.replayedNonce }
        let (fields, proof) = try DirectHandshake.proof(of: o)
        guard DirectHandshake.mac(step: "dhello", fields: fields, key: authKey) == proof else { throw DirectHandshake.Failure.badProof }
        msg1 = o
        peerNonce = nonce
        peerDevice = try DirectHandshake.string(o, "dev")
        peerApp = try DirectHandshake.string(o, "app")
        peerSeat = Role(rawValue: try DirectHandshake.string(o, "seat"))
        peerProbe = try DirectHandshake.bool(o, "probe")
        let h1 = DirectHandshake.hash(o)
        let f2: [String: Any] = ["t": "dhello2", "pv": DirectHandshake.protocolVersion, "seat": ownSeat.rawValue,
                                 "dev": deviceID, "app": appVersion, "nonce": ownNonce, "ts": clock(),
                                 "route": route, "h1": h1]
        let m2 = try Self.signed(f2, step: "dhello2", key: authKey)
        msg2 = m2
        stage = .waitD3
        return .progress(try DirectHandshake.encode(m2))
    }

    private mutating func receiveDhello3(_ data: Data) throws -> Outcome {
        let o = try DirectHandshake.fields(data, DirectHandshake.dhello3Keys, "dhello3")
        guard let dhello = msg1, let dhello2 = msg2,
              try DirectHandshake.string(o, "h1") == DirectHandshake.hash(dhello),
              try DirectHandshake.string(o, "h2") == DirectHandshake.hash(dhello2) else { throw DirectHandshake.Failure.badHash }
        let (fields, proof) = try DirectHandshake.proof(of: o)
        guard DirectHandshake.mac(step: "dhello3", fields: fields, key: authKey) == proof else { throw DirectHandshake.Failure.badProof }
        let h1 = try DirectHandshake.string(o, "h1")
        let h2 = try DirectHandshake.string(o, "h2")
        let f4: [String: Any] = ["t": "dhello4", "h1": h1, "h2": h2]
        let m4 = try Self.signed(f4, step: "dhello4", key: authKey)
        msg3 = o
        msg4 = m4
        transcript = try DirectHandshake.transcript([dhello, dhello2, o, m4])
        stage = .authenticated
        return .authenticatedSend(try DirectHandshake.encode(m4))
    }

    // MARK: - 发起方

    private mutating func receiveDhello2(_ data: Data) throws -> Outcome {
        let o = try DirectHandshake.fields(data, DirectHandshake.dhello2Keys, "dhello2")
        let pv = try DirectHandshake.int(o, "pv")
        let seat = try DirectHandshake.string(o, "seat")
        let route = try DirectHandshake.string(o, "route")
        let ts = try DirectHandshake.int(o, "ts")
        let h1 = try DirectHandshake.string(o, "h1")
        guard let dhello = msg1, pv == DirectHandshake.protocolVersion, seat != ownSeat.rawValue, route == self.route,
              abs(clock() - ts) <= DirectHandshake.tsWindowSeconds * 1000,
              h1 == DirectHandshake.hash(dhello) else { throw DirectHandshake.Failure.badHash }
        let nonce = try DirectHandshake.string(o, "nonce")
        guard cache.isFresh(nonce) else { throw DirectHandshake.Failure.replayedNonce }
        let (fields, proof) = try DirectHandshake.proof(of: o)
        guard DirectHandshake.mac(step: "dhello2", fields: fields, key: authKey) == proof else { throw DirectHandshake.Failure.badProof }
        msg2 = o
        peerNonce = nonce
        peerDevice = try DirectHandshake.string(o, "dev")
        peerApp = try DirectHandshake.string(o, "app")
        peerSeat = Role(rawValue: try DirectHandshake.string(o, "seat"))
        let h2 = DirectHandshake.hash(o)
        let f3: [String: Any] = ["t": "dhello3", "h1": h1, "h2": h2]
        let m3 = try Self.signed(f3, step: "dhello3", key: authKey)
        msg3 = m3
        stage = .waitD4
        return .progress(try DirectHandshake.encode(m3))
    }

    private mutating func receiveDhello4(_ data: Data) throws -> Outcome {
        let o = try DirectHandshake.fields(data, DirectHandshake.dhello4Keys, "dhello4")
        guard let dhello = msg1, let dhello2 = msg2, let dhello3 = msg3,
              try DirectHandshake.string(o, "h1") == DirectHandshake.hash(dhello),
              try DirectHandshake.string(o, "h2") == DirectHandshake.hash(dhello2) else { throw DirectHandshake.Failure.badHash }
        let (fields, proof) = try DirectHandshake.proof(of: o)
        guard DirectHandshake.mac(step: "dhello4", fields: fields, key: authKey) == proof else { throw DirectHandshake.Failure.badProof }
        msg4 = o
        transcript = try DirectHandshake.transcript([dhello, dhello2, dhello3, o])
        stage = .authenticated
        return .authenticated
    }

    static func signed(_ fields: [String: Any], step: String, key: SymmetricKey) throws -> [String: Any] {
        var m = fields
        m["proof"] = DirectHandshake.mac(step: step, fields: fields, key: key)
        return m
    }
}
