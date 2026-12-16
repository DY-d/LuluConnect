import Foundation
import CryptoKit

/// V1 Direct 帧类型（docs/direct-v1.md §6）. 业务/选举帧在这里解析；四步握手帧（`dhello*`）由 `DirectHandshake`
/// 在同一套严格规则下编解码。
public enum DirectFrame: Equatable {
    /// `{"t":"msg","id","p"}` — `p` 是 Direct Sealer 密封的信封，此处不透明。
    case msg(id: String, payload: [String: Any])
    /// `{"t":"ack","id"}` — 对端已持久化该 id。
    case ack(id: String)
    /// `{"t":"presence","p"}` — `p` 是密封的 presence 信封。
    case presence(payload: [String: Any])
    /// `{"t":"signoff","reason"}` — reason 仅 quit / restart / configChange。
    case signoff(reason: String)
    /// `{"t":"ready","h","mac"}` — 握手完成, 携带 transcript `H` 与 MAC。
    case ready(h: String, mac: String)
    /// `{"t":"select","h","epoch","gen","ck","mac"}` — 本端选举选择。
    case select(h: String, epoch: Int64, gen: Int64, ck: String, mac: String)
    /// `{"t":"selectAck","h","epoch","gen","ck","mac"}` — 选举回执（仅诊断）。
    case selectAck(h: String, epoch: Int64, gen: Int64, ck: String, mac: String)

    public static func == (lhs: DirectFrame, rhs: DirectFrame) -> Bool {
        switch (lhs, rhs) {
        case (.msg(let a, let b), .msg(let c, let d)): return a == c && NSDictionary(dictionary: b) == NSDictionary(dictionary: d)
        case (.ack(let a), .ack(let b)): return a == b
        case (.presence(let a), .presence(let b)): return NSDictionary(dictionary: a) == NSDictionary(dictionary: b)
        case (.signoff(let a), .signoff(let b)): return a == b
        case (.ready(let a, let b), .ready(let c, let d)): return a == c && b == d
        case (.select(let a, let b, let c, let d, let e), .select(let f, let g, let h, let i, let j)):
            return (a, b, c, d, e) == (f, g, h, i, j)
        case (.selectAck(let a, let b, let c, let d, let e), .selectAck(let f, let g, let h, let i, let j)):
            return (a, b, c, d, e) == (f, g, h, i, j)
        default: return false
        }
    }
}

/// 帧层编解码（docs/direct-v1.md §6）: 一个 WebSocket 文本帧 = 一个 UTF-8 JSON 对象, 单帧上限 64 KB,
/// 先按字节数拒收再解析。帧层严格 — 未知 `t` / 未知字段 / 类型不符 / 超长都是协议错误。
public enum DirectFrames {
    public static let maxFrameBytes = 64 * 1024
    static let signoffReasons: Set<String> = ["quit", "restart", "configChange"]
    /// `ready` / `select` / `selectAck` 各自的 MAC domain separator（docs/direct-v1.md §6）.
    static let readyDomain = "lulupet/direct/ready/v1"
    static let selectDomain = "lulupet/direct/select/v1"
    static let selectAckDomain = "lulupet/direct/selectAck/v1"

    public enum Failure: Error, Equatable {
        case tooLarge
        case notObject
        case unknownType(String)
        case malformed(String)
        case badSignoffReason(String)
        case badType(String)
    }

    public static func decode(_ data: Data) throws -> DirectFrame {
        guard data.count <= maxFrameBytes else { throw Failure.tooLarge }
        guard let obj = try? JSONSerialization.jsonObject(with: data), let o = obj as? [String: Any] else { throw Failure.notObject }
        guard let t = o["t"] as? String else { throw Failure.malformed("t") }
        switch t {
        case "msg":
            guard o.count == 3, let id = o["id"] as? String, let p = o["p"] as? [String: Any] else { throw Failure.malformed("msg") }
            return .msg(id: id, payload: p)
        case "ack":
            guard o.count == 2, let id = o["id"] as? String else { throw Failure.malformed("ack") }
            return .ack(id: id)
        case "presence":
            guard o.count == 2, let p = o["p"] as? [String: Any] else { throw Failure.malformed("presence") }
            return .presence(payload: p)
        case "signoff":
            guard o.count == 2, let r = o["reason"] as? String else { throw Failure.malformed("signoff") }
            guard signoffReasons.contains(r) else { throw Failure.badSignoffReason(r) }
            return .signoff(reason: r)
        case "ready":
            guard o.count == 3, let h = o["h"] as? String, let mac = o["mac"] as? String else { throw Failure.malformed("ready") }
            return .ready(h: h, mac: mac)
        case "select", "selectAck":
            guard o.count == 6, let h = o["h"] as? String, let ck = o["ck"] as? String, let mac = o["mac"] as? String,
                  let epoch = int64(o, "epoch"), let gen = int64(o, "gen") else { throw Failure.malformed(t) }
            return t == "select" ? .select(h: h, epoch: epoch, gen: gen, ck: ck, mac: mac)
                                : .selectAck(h: h, epoch: epoch, gen: gen, ck: ck, mac: mac)
        default:
            throw Failure.unknownType(t)
        }
    }

    public static func encode(_ frame: DirectFrame) throws -> Data {
        let obj: [String: Any]
        switch frame {
        case .msg(let id, let p): obj = ["t": "msg", "id": id, "p": p]
        case .ack(let id): obj = ["t": "ack", "id": id]
        case .presence(let p): obj = ["t": "presence", "p": p]
        case .signoff(let r): obj = ["t": "signoff", "reason": r]
        case .ready(let h, let mac): obj = ["t": "ready", "h": h, "mac": mac]
        case .select(let h, let epoch, let gen, let ck, let mac): obj = ["t": "select", "h": h, "epoch": epoch, "gen": gen, "ck": ck, "mac": mac]
        case .selectAck(let h, let epoch, let gen, let ck, let mac): obj = ["t": "selectAck", "h": h, "epoch": epoch, "gen": gen, "ck": ck, "mac": mac]
        }
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        guard data.count <= maxFrameBytes else { throw Failure.tooLarge }
        return data
    }

    /// 选举帧的 MAC: `HMAC-SHA256(K_auth, domain + "\n" + canon(fields))`, `fields` 含 `t` 但不含 `mac`.
    static func mac(domain: String, fields: [String: Any], key: SymmetricKey) -> String {
        DirectHandshake.hmac(domain + "\n" + DirectHandshake.canon(fields), key: key)
    }

    public static func verify(_ frame: DirectFrame, key: SymmetricKey) -> Bool {
        switch frame {
        case .ready(let h, let mac):
            return Self.mac(domain: readyDomain, fields: ["t": "ready", "h": h], key: key) == mac
        case .select(let h, let epoch, let gen, let ck, let mac):
            return Self.mac(domain: selectDomain, fields: ["t": "select", "h": h, "epoch": epoch, "gen": gen, "ck": ck], key: key) == mac
        case .selectAck(let h, let epoch, let gen, let ck, let mac):
            return Self.mac(domain: selectAckDomain, fields: ["t": "selectAck", "h": h, "epoch": epoch, "gen": gen, "ck": ck], key: key) == mac
        default:
            return false
        }
    }

    public static func ready(h: String, key: SymmetricKey) throws -> DirectFrame {
        .ready(h: h, mac: mac(domain: readyDomain, fields: ["t": "ready", "h": h], key: key))
    }

    public static func select(h: String, epoch: Int64, gen: Int64, ck: DirectConnKey, key: SymmetricKey) throws -> DirectFrame {
        let fields: [String: Any] = ["t": "select", "h": h, "epoch": epoch, "gen": gen, "ck": ck.wire]
        return .select(h: h, epoch: epoch, gen: gen, ck: ck.wire, mac: mac(domain: selectDomain, fields: fields, key: key))
    }

    public static func selectAck(h: String, epoch: Int64, gen: Int64, ck: DirectConnKey, key: SymmetricKey) throws -> DirectFrame {
        let fields: [String: Any] = ["t": "selectAck", "h": h, "epoch": epoch, "gen": gen, "ck": ck.wire]
        return .selectAck(h: h, epoch: epoch, gen: gen, ck: ck.wire, mac: mac(domain: selectAckDomain, fields: fields, key: key))
    }

    /// JSON 数字（非布尔）→ Int64; 布尔/缺失/非数字 → nil.
    private static func int64(_ o: [String: Any], _ k: String) -> Int64? {
        guard let v = o[k], !(v is NSNumber && CFGetTypeID(v as! NSNumber) == CFBooleanGetTypeID()) else { return nil }
        return (v as? NSNumber)?.int64Value
    }
}
