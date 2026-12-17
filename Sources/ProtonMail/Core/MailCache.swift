import CryptoKit
import Foundation

/// On-disk cache for lists, conversations, messages and inline attachments.
///
/// Everything is sealed with AES-GCM using a random key kept in the Keychain,
/// so nothing readable (not even subjects or senders) is written to disk.
/// Message bodies inside cached messages stay PGP-encrypted as Proton sent them.
actor MailCache {
    enum Kind: String, CaseIterable { case list, conv, msg, att }

    private let dir: URL
    private let key: SymmetricKey
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    static let maxFiles = 6000
    static let maxBytes: Int64 = 600 * 1024 * 1024
    static let maxAttachmentBytes = 15 * 1024 * 1024

    init(userID: String) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ProtonMailSwift/Cache", isDirectory: true)
        dir = base.appendingPathComponent(Self.hash(userID), isDirectory: true)
        if let raw = Keychain.loadData(account: "cachekey"), raw.count == 32 {
            key = SymmetricKey(data: raw)
        } else {
            let k = SymmetricKey(size: .bits256)
            Keychain.saveData(k.withUnsafeBytes { Data($0) }, account: "cachekey")
            key = k
            // A new key makes any old cache unreadable: drop it.
            try? FileManager.default.removeItem(at: base)
        }
        for k in Kind.allCases {
            try? FileManager.default.createDirectory(at: dir.appendingPathComponent(k.rawValue),
                                                     withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
    }

    private static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func url(_ kind: Kind, _ id: String) -> URL {
        dir.appendingPathComponent(kind.rawValue).appendingPathComponent(Self.hash(id))
    }

    // MARK: Raw

    func data(_ kind: Kind, _ id: String) -> Data? {
        let u = url(kind, id)
        guard let sealed = try? Data(contentsOf: u),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        // Touch so pruning keeps recently used entries.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
        return plain
    }

    func store(_ data: Data, _ kind: Kind, _ id: String) {
        guard let sealed = try? AES.GCM.seal(data, using: key).combined else { return }
        try? sealed.write(to: url(kind, id), options: .atomic)
    }

    // MARK: Typed

    func get<T: Decodable>(_ type: T.Type, _ kind: Kind, _ id: String) -> T? {
        guard let d = data(kind, id) else { return nil }
        return try? decoder.decode(T.self, from: d)
    }

    func put<T: Encodable>(_ value: T, _ kind: Kind, _ id: String) {
        guard let d = try? encoder.encode(value) else { return }
        store(d, kind, id)
    }

    func remove(_ kind: Kind, _ id: String) {
        try? FileManager.default.removeItem(at: url(kind, id))
    }

    func clearAll() {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Keeps the cache under `maxFiles` / `maxBytes`, dropping least recently used entries.
    func prune() {
        let fm = FileManager.default
        var files: [(url: URL, date: Date, size: Int64)] = []
        for k in Kind.allCases {
            let d = dir.appendingPathComponent(k.rawValue)
            let urls = (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
            for u in urls {
                let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                files.append((u, v?.contentModificationDate ?? .distantPast, Int64(v?.fileSize ?? 0)))
            }
        }
        files.sort { $0.date > $1.date }
        var count = 0
        var bytes: Int64 = 0
        for f in files {
            count += 1
            bytes += f.size
            if count > Self.maxFiles || bytes > Self.maxBytes { try? fm.removeItem(at: f.url) }
        }
    }

    var sizeOnDisk: Int64 {
        let urls = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL] ?? []
        return urls.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

/// Cached conversation: the message list plus the count it was fetched at, so a
/// new reply (count changes) makes the entry stale.
struct CachedConversation: Codable {
    let numMessages: Int
    let messages: [Message]
}

struct CachedList: Codable {
    let items: [MailItem]
    let total: Int
}
