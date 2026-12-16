import CryptoKit
import Foundation

/// V1 Direct: the keys derived from the pair code for the P2P link (docs/direct-v1.md §5). The salt/info are
/// isolated from Hosted so a Direct key can never be reused on the hosted transport (or the reverse). Internal:
/// the only cross-target entry point is `Sealer.direct(pairCode:)`.
struct DirectKeys: Sendable {
    static let salt = Data("lulupet-direct-v1".utf8)
    static let authInfo = "lulupet/direct-auth/v1"
    static let encryptInfo = "lulupet/direct-encrypt/v1"
    static let routeInfo = "lulupet/direct-route/v1"

    /// `K_route` as base32 (lower, no padding): the routing id bound into every Direct envelope's AAD.
    let routingId: String
    let authKey: SymmetricKey
    let encryptKey: SymmetricKey
    let routeKey: SymmetricKey

    /// From the 24 secret characters (upper-cased, without prefix and dashes).
    init(secret: String) {
        let ikm = SymmetricKey(data: Data(secret.utf8))
        authKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Self.salt, info: Data(Self.authInfo.utf8), outputByteCount: 32)
        encryptKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Self.salt, info: Data(Self.encryptInfo.utf8), outputByteCount: 32)
        routeKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Self.salt, info: Data(Self.routeInfo.utf8), outputByteCount: 20)
        routingId = routeKey.withUnsafeBytes { Base32.lower(Array($0)) }
    }

    /// From a hosted (`R1-…`) or bare 24-character code in any accepted spelling; nil when it is neither.
    init?(code: String) {
        let bare = code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard let secret = HostedCode.parse(code) ?? (PairCode.isValid(bare) ? bare : nil) else { return nil }
        self.init(secret: secret)
    }

    /// The Direct sealer: `K_encrypt` under the Direct AAD prefix, `K_route` as the routing id.
    func sealer() -> Sealer {
        Sealer(routingId: routingId, key: encryptKey, aadPrefix: Sealer.directAADPrefix)
    }
}

/// The cross-target material a Direct link needs from a pair code (docs/direct-v1.md §2/§5): `K_auth` for the
/// handshake and `ready`/`select`/`selectAck` MACs, the routing id bound into the handshake `route` field, and the
/// Direct sealer for business envelopes. `DirectKeys` itself stays internal (frozen decision 15).
public struct DirectLinkKeys: Sendable {
    public let authKey: SymmetricKey
    public let routingId: String
    public let sealer: Sealer

    public static func from(pairCode: String) -> DirectLinkKeys? {
        guard let keys = DirectKeys(code: pairCode) else { return nil }
        return DirectLinkKeys(authKey: keys.authKey, routingId: keys.routingId, sealer: keys.sealer())
    }
}
