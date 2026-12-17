import Foundation

// Proton's API uses PascalCase keys ("LabelIDs", "MIMEType", "ID").
// `ProtonDecoder` maps them to camelCase ("labelIDs", "mimeType", "id").
enum ProtonJSON {
    static func camel(_ key: String) -> String {
        let chars = Array(key)
        var i = 0
        while i < chars.count, chars[i].isUppercase { i += 1 }
        if i == 0 { return key }
        // "MIMEType" -> lowercase "MIME", keep "T": the last capital starts the next word.
        if i > 1, i < chars.count, chars[i].isLowercase { i -= 1 }
        return String(chars[..<i]).lowercased() + String(chars[i...])
    }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .custom { path in
            AnyKey(stringValue: camel(path.last!.stringValue))
        }
        return d
    }()

    struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
}

// MARK: - Auth

struct AuthInfo: Decodable {
    let version: Int
    let modulus: String
    let serverEphemeral: String
    let salt: String
    let sRPSession: String?
    let srpSession: String?
    var session: String { srpSession ?? sRPSession ?? "" }
}

struct AuthResponse: Decodable {
    let uid: String
    let accessToken: String
    let refreshToken: String
    let serverProof: String
    let scope: String?
    let scopes: [String]?
    let passwordMode: Int?
    let twoFA: TwoFA?

    struct TwoFA: Decodable {
        let enabled: Int
        let totp: Int?
    }

    enum CodingKeys: String, CodingKey {
        case uid, accessToken, refreshToken, serverProof, scope, scopes, passwordMode
        case twoFA = "2FA"
    }
}

struct RefreshResponse: Decodable {
    let accessToken: String
    let refreshToken: String
}

// MARK: - User / addresses / keys

struct Key: Codable, Hashable {
    let id: String
    let privateKey: String
    let token: String?
    let signature: String?
    let primary: Int?
    let active: Int?
    let flags: Int?
}

struct User: Codable {
    let id: String
    let name: String?
    let displayName: String?
    let email: String?
    let usedSpace: Int64?
    let maxSpace: Int64?
    let keys: [Key]
}

struct Address: Codable, Identifiable, Hashable {
    let id: String
    let email: String
    var displayName: String?
    var signature: String?
    let status: Int?
    let send: Int?
    let receive: Int?
    let order: Int?
    let keys: [Key]?

    var canSend: Bool { (send ?? 1) == 1 && (status ?? 1) == 1 }
}

struct KeySalt: Decodable { let id: String; let keySalt: String? }

// MARK: - Mail

struct EmailAddress: Codable, Hashable {
    var name: String?
    var address: String

    var display: String {
        if let n = name, !n.isEmpty { return n }
        return address
    }
    var full: String {
        if let n = name, !n.isEmpty, n != address { return "\(n) <\(address)>" }
        return address
    }
    var json: [String: Any] { ["Name": name ?? "", "Address": address] }
}

struct MailLabel: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var color: String?
    let type: Int          // 1 label, 2 contact group, 3 folder
    var parentID: String?
    let order: Int?
    let path: String?
    let notify: Int?
    let expanded: Int?

    var isFolder: Bool { type == 3 }
}

enum SystemLabel: String, CaseIterable, Identifiable {
    case inbox = "0", drafts = "8", scheduled = "12", sent = "7", starred = "10",
         archive = "6", spam = "4", trash = "3", allMail = "5", snoozed = "16"
    static let allDrafts = "1", allSent = "2", outbox = "9", almostAllMail = "15"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .inbox: "Inbox"; case .drafts: "Drafts"; case .scheduled: "Scheduled"
        case .sent: "Sent"; case .starred: "Starred"; case .archive: "Archive"
        case .spam: "Spam"; case .trash: "Trash"; case .allMail: "All mail"; case .snoozed: "Snoozed"
        }
    }
    var icon: String {
        switch self {
        case .inbox: "tray"; case .drafts: "doc"; case .scheduled: "clock"
        case .sent: "paperplane"; case .starred: "star"; case .archive: "archivebox"
        case .spam: "xmark.octagon"; case .trash: "trash"; case .allMail: "envelope.open"
        case .snoozed: "moon.zzz"
        }
    }
    /// Folders a message can be moved to (one location at a time).
    static let moveTargets: [SystemLabel] = [.inbox, .archive, .spam, .trash]
}

struct StringOrArray: Codable, Hashable {
    let values: [String]
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { values = [s] }
        else { values = (try? c.decode([String].self)) ?? [] }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
    }
}

struct Attachment: Codable, Identifiable, Hashable {
    let id: String
    let name: String?
    let size: Int?
    let mimeType: String?
    let keyPackets: String?
    let disposition: String?
    let headers: [String: StringOrArray]?

    var contentID: String? {
        guard let h = headers else { return nil }
        for (k, v) in h where k.lowercased() == "content-id" {
            return v.values.first?.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        }
        return nil
    }
    var isInline: Bool {
        if disposition == "inline" { return true }
        if let h = headers, let d = h.first(where: { $0.key.lowercased() == "content-disposition" }) {
            return d.value.values.first?.lowercased().hasPrefix("inline") == true
        }
        return false
    }
}

struct Message: Codable, Identifiable, Hashable {
    let id: String
    let conversationID: String?
    let addressID: String?
    let subject: String?
    let sender: EmailAddress?
    let toList: [EmailAddress]?
    let cCList: [EmailAddress]?
    let ccList: [EmailAddress]?
    let bCCList: [EmailAddress]?
    let bccList: [EmailAddress]?
    let replyTos: [EmailAddress]?
    let time: Int
    let size: Int?
    let numAttachments: Int?
    var unread: Int
    var labelIDs: [String]?
    let flags: Int?
    let expirationTime: Int?
    // Present only on the full message.
    let body: String?
    let mimeType: String?
    let header: String?
    let attachments: [Attachment]?

    var cc: [EmailAddress] { ccList ?? cCList ?? [] }
    var bcc: [EmailAddress] { bccList ?? bCCList ?? [] }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(time)) }
    var isUnread: Bool { unread != 0 }
    var isStarred: Bool { labelIDs?.contains(SystemLabel.starred.rawValue) == true }
    var isDraft: Bool { labelIDs?.contains(SystemLabel.allDrafts) == true || labelIDs?.contains(SystemLabel.drafts.rawValue) == true }

    // Flags bit field (see Proton web client MESSAGE_FLAGS).
    var isReceived: Bool { (flags ?? 0) & 1 != 0 }
    var isSent: Bool { (flags ?? 0) & 2 != 0 }
    var isInternal: Bool { (flags ?? 0) & 4 != 0 }
    var isE2E: Bool { (flags ?? 0) & 8 != 0 }
    var isReplied: Bool { (flags ?? 0) & 32 != 0 }
    var isRepliedAll: Bool { (flags ?? 0) & 64 != 0 }
    var isForwarded: Bool { (flags ?? 0) & 128 != 0 }
    var isPhishing: Bool { (flags ?? 0) & (1 << 30) != 0 }
}

struct ConversationLabel: Codable, Hashable {
    let id: String
    let contextNumUnread: Int?
    let contextNumMessages: Int?
    let contextTime: Int?
}

struct Conversation: Codable, Identifiable, Hashable {
    let id: String
    let subject: String?
    let senders: [EmailAddress]?
    let recipients: [EmailAddress]?
    let numMessages: Int?
    var numUnread: Int?
    let numAttachments: Int?
    let contextTime: Int?
    let time: Int?
    let contextNumUnread: Int?
    var labels: [ConversationLabel]?
    var labelIDs: [String]?
    let expirationTime: Int?
}

struct LabelCount: Decodable { let labelID: String; let total: Int?; let unread: Int? }

struct ContactEmail: Decodable, Identifiable, Hashable {
    let id: String
    let name: String?
    let email: String
    let contactID: String?
}

struct RecipientKeys: Decodable {
    let recipientType: Int?   // 1 internal (Proton), 2 external
    let keys: [PublicKey]?
    struct PublicKey: Decodable { let flags: Int?; let publicKey: String }
}

// MARK: - Unified list row (message or conversation mode)

struct MailItem: Identifiable, Hashable, Codable {
    let id: String
    let isConversation: Bool
    var subject: String
    var senders: [EmailAddress]
    var recipients: [EmailAddress]
    var date: Date
    var unread: Bool
    var labelIDs: [String]
    var numMessages: Int
    var hasAttachments: Bool
    var addressID: String?
    var isDraft: Bool

    var starred: Bool { labelIDs.contains(SystemLabel.starred.rawValue) }

    init(message m: Message) {
        id = m.id; isConversation = false
        subject = m.subject ?? ""
        senders = m.sender.map { [$0] } ?? []
        recipients = (m.toList ?? []) + m.cc
        date = m.date; unread = m.isUnread
        labelIDs = m.labelIDs ?? []
        numMessages = 1
        hasAttachments = (m.numAttachments ?? 0) > 0
        addressID = m.addressID
        isDraft = m.isDraft
    }

    init(conversation c: Conversation, labelID: String) {
        id = c.id; isConversation = true
        subject = c.subject ?? ""
        senders = c.senders ?? []
        recipients = c.recipients ?? []
        let ctx = c.labels?.first { $0.id == labelID }
        let t = c.contextTime ?? ctx?.contextTime ?? c.time ?? 0
        date = Date(timeIntervalSince1970: TimeInterval(t))
        unread = (c.contextNumUnread ?? ctx?.contextNumUnread ?? c.numUnread ?? 0) > 0
        labelIDs = c.labelIDs ?? c.labels?.map(\.id) ?? []
        numMessages = c.numMessages ?? 1
        hasAttachments = (c.numAttachments ?? 0) > 0
        addressID = nil
        isDraft = labelIDs.contains(SystemLabel.allDrafts)
    }
}
