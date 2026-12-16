import Foundation

/// 连接选举键（docs/direct-v1.md §7）: `(initiatorDev, initiatorNonce)`, 按原始字节字典序比较, min 胜.
/// 线上编码 `ck = "<initiatorDev>:<initiatorNonce>"`（deviceID 与 nonce 都不含冒号）.
public struct DirectConnKey: Comparable, Equatable, Sendable {
    public let initiatorDev: String
    public let initiatorNonce: String

    public init(initiatorDev: String, initiatorNonce: String) {
        self.initiatorDev = initiatorDev
        self.initiatorNonce = initiatorNonce
    }

    /// `dev || 0x00 || nonce` 的 UTF-8 字节; 分隔符 0x00 小于任何合法字符, 故拼接比较等价于元组字典序.
    public var raw: Data { Data(initiatorDev.utf8) + Data([0]) + Data(initiatorNonce.utf8) }

    public var wire: String { initiatorDev + ":" + initiatorNonce }

    public init?(wire: String) {
        guard let colon = wire.firstIndex(of: ":") else { return nil }
        initiatorDev = String(wire[..<colon])
        initiatorNonce = String(wire[wire.index(after: colon)...])
    }

    public static func < (lhs: DirectConnKey, rhs: DirectConnKey) -> Bool {
        let a = Array(lhs.raw), b = Array(rhs.raw)
        for i in 0..<min(a.count, b.count) where a[i] != b[i] { return a[i] < b[i] }
        return a.count < b.count
    }
}
