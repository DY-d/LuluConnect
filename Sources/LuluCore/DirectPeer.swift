import Foundation

/// V1 Direct: the peer's Tailscale address (IP or MagicDNS name). Lightweight validation only — the real
/// resolution happens in `NWEndpoint.host` when a connection is made, and a failure there is `.misconfigured`.
public enum DirectPeer {
    public static let defaultPort = 12060
    static let maxHostLength = 253

    /// True for a non-empty host with no scheme / path / port syntax. IPv6 may be bracketed.
    public static func isValidHost(_ s: String) -> Bool {
        let h = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, h.count <= maxHostLength, !h.contains("://") else { return false }
        let bare: String
        if h.hasPrefix("[") && h.hasSuffix("]") {
            bare = String(h.dropFirst().dropLast())
            guard isIPv6(bare) else { return false }
        } else {
            bare = h
            guard !bare.contains("[") && !bare.contains("]") else { return false }
        }
        let forbidden = CharacterSet(charactersIn: " \t\r\n/\\@?#")
        guard bare.rangeOfCharacter(from: forbidden) == nil else { return false }
        if bare.contains(":") { return isIPv6(bare) }
        return bare.rangeOfCharacter(from: .alphanumerics) != nil
    }

    /// Trim whitespace and drop the outer `[ ]` of a bracketed IPv6 literal (`NWEndpoint.host` takes it bare).
    public static func normalizeHost(_ s: String) -> String {
        var h = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        return h
    }

    static func isIPv6(_ s: String) -> Bool {
        guard s.contains(":") else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF:.")
        guard s.rangeOfCharacter(from: allowed.inverted) == nil else { return false }
        return s.contains("::") || s.filter { $0 == ":" }.count >= 2
    }
}
