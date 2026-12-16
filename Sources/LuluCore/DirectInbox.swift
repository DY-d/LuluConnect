import Foundation

/// 入站待 ACK 队列, 持久化在 `directInbox.json`（docs/direct-v1.md §8）. 与去重状态分离: 去重由 history/outbox 的
/// id 决定, 这里只记「已持久化、但 ACK 还没发出去」的对端消息 id. 重连后按 FIFO 补发其中所有 ACK.
/// 与 `OutboxStore` 一样按配对码隔离, 换配对码不会把旧 ACK 发到新对端.
public struct DirectInboxStore: Sendable {
    public struct Snapshot: Equatable, Sendable {
        public var pendingAcks: [String]
        public init(pendingAcks: [String] = []) { self.pendingAcks = pendingAcks }
    }

    private struct File: Codable {
        var pairCode: String
        var ids: [String]
    }

    public let fileURL: URL

    public init(directory: URL) {
        fileURL = directory.appendingPathComponent("directInbox.json")
    }

    public func load(pairCode: String) -> Snapshot {
        guard let data = try? Data(contentsOf: fileURL),
              let f = try? JSONDecoder().decode(File.self, from: data),
              f.pairCode == pairCode else { return Snapshot() }
        return Snapshot(pendingAcks: f.ids)
    }

    public func save(_ s: Snapshot, pairCode: String) {
        if s.pendingAcks.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(File(pairCode: pairCode, ids: s.pendingAcks)) else { return }
        let tmp = fileURL.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
        _ = try? FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
    }
}

/// 启动恢复的纯逻辑（docs/direct-v1.md §8）.
public enum DirectRecovery {
    /// outbox 里有、history 里缺的消息, 按 outbox 顺序去重, 供启动时补入 history（避免「已发送但 UI 历史丢失」）.
    public static func historyGaps(outbox: [Message], history: [Message]) -> [Message] {
        let have = Set(history.map(\.id))
        var seen = Set<String>()
        var gaps: [Message] = []
        for m in outbox where !have.contains(m.id) && seen.insert(m.id).inserted {
            gaps.append(m)
        }
        return gaps
    }
}
