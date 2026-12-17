import Foundation

/// Every Proton endpoint the client uses, as typed calls.
extension ProtonAPI {
    // MARK: Auth

    func authInfo(username: String, hv: HVToken?) async throws -> AuthInfo {
        try await decode(AuthInfo.self, "POST", "core/v4/auth/info", json: ["Username": username],
                         hv: hv, authenticated: false)
    }

    func auth(username: String, proofs: Crypto.SRPProofs, srpSession: String, hv: HVToken?) async throws -> AuthResponse {
        try await decode(AuthResponse.self, "POST", "core/v4/auth", json: [
            "Username": username,
            "ClientEphemeral": proofs.clientEphemeral,
            "ClientProof": proofs.clientProof,
            "SRPSession": srpSession,
            "PersistentCookies": 0,
        ], hv: hv, authenticated: false)
    }

    func submitTOTP(_ code: String) async throws {
        _ = try await json("POST", "core/v4/auth/2fa", json: ["TwoFactorCode": code])
    }

    func logout() async {
        _ = try? await data("DELETE", "core/v4/auth")
    }

    // MARK: Account

    func user() async throws -> User { try await decode(User.self, "GET", "core/v4/users", key: "User") }
    func addresses() async throws -> [Address] { try await decode([Address].self, "GET", "core/v4/addresses", key: "Addresses") }
    func keySalts() async throws -> [KeySalt] { try await decode([KeySalt].self, "GET", "core/v4/keys/salts", key: "KeySalts") }

    func updateAddress(id: String, displayName: String, signature: String) async throws {
        _ = try await json("PUT", "core/v4/addresses/\(id)", json: ["DisplayName": displayName, "Signature": signature])
    }

    // MARK: Labels & folders

    func labels(type: Int) async throws -> [MailLabel] {
        try await decode([MailLabel].self, "GET", "core/v4/labels", key: "Labels", query: ["Type": "\(type)"])
    }

    func createLabel(name: String, color: String, type: Int, parentID: String?) async throws {
        var body: [String: Any] = ["Name": name, "Color": color, "Type": type]
        if let parentID { body["ParentID"] = parentID }
        _ = try await json("POST", "core/v4/labels", json: body)
    }

    func updateLabel(_ l: MailLabel) async throws {
        var body: [String: Any] = ["Name": l.name, "Color": l.color ?? "#8080FF"]
        if let p = l.parentID { body["ParentID"] = p }
        _ = try await json("PUT", "core/v4/labels/\(l.id)", json: body)
    }

    func deleteLabel(id: String) async throws { _ = try await json("DELETE", "core/v4/labels/\(id)") }

    // MARK: Lists

    func counts(conversations: Bool) async throws -> [LabelCount] {
        try await decode([LabelCount].self, "GET", conversations ? "mail/v4/conversations/count" : "mail/v4/messages/count",
                         key: "Counts")
    }

    struct ListQuery {
        var labelID: String
        var page = 0
        var pageSize = 50
        var keyword: String?
        var unreadOnly = false
        var attachmentsOnly = false
        var ascending = false

        var params: [String: String] {
            var q: [String: String] = ["LabelID": labelID, "Page": "\(page)", "PageSize": "\(pageSize)",
                                       "Sort": "Time", "Desc": ascending ? "0" : "1"]
            if let k = keyword, !k.isEmpty { q["Keyword"] = k }
            if unreadOnly { q["Unread"] = "1" }
            if attachmentsOnly { q["Attachments"] = "1" }
            return q
        }
    }

    func messages(_ q: ListQuery) async throws -> (items: [Message], total: Int) {
        struct R: Decodable { let total: Int?; let messages: [Message] }
        let r = try await decode(R.self, "GET", "mail/v4/messages", query: q.params)
        return (r.messages, r.total ?? r.messages.count)
    }

    func conversations(_ q: ListQuery) async throws -> (items: [Conversation], total: Int) {
        struct R: Decodable { let total: Int?; let conversations: [Conversation] }
        let r = try await decode(R.self, "GET", "mail/v4/conversations", query: q.params)
        return (r.conversations, r.total ?? r.conversations.count)
    }

    func message(id: String) async throws -> Message {
        try await decode(Message.self, "GET", "mail/v4/messages/\(id)", key: "Message")
    }

    func conversation(id: String) async throws -> (Conversation, [Message]) {
        struct R: Decodable { let conversation: Conversation; let messages: [Message] }
        let r = try await decode(R.self, "GET", "mail/v4/conversations/\(id)")
        return (r.conversation, r.messages)
    }

    // MARK: Actions

    enum Action { case read, unread, label(String), unlabel(String), delete }

    /// Applies an action to messages or conversations. `contextLabel` is the
    /// folder being viewed (used by conversation unread / delete).
    func perform(_ action: Action, ids: [String], conversations: Bool, contextLabel: String) async throws {
        guard !ids.isEmpty else { return }
        let base = conversations ? "mail/v4/conversations" : "mail/v4/messages"
        // The API accepts at most 150 IDs per call.
        for chunk in stride(from: 0, to: ids.count, by: 150).map({ Array(ids[$0..<min($0 + 150, ids.count)]) }) {
            switch action {
            case .read:
                _ = try await json("PUT", "\(base)/read", json: ["IDs": chunk])
            case .unread:
                var b: [String: Any] = ["IDs": chunk]
                if conversations { b["LabelID"] = contextLabel }
                _ = try await json("PUT", "\(base)/unread", json: b)
            case .label(let l):
                _ = try await json("PUT", "\(base)/label", json: ["LabelID": l, "IDs": chunk])
            case .unlabel(let l):
                _ = try await json("PUT", "\(base)/unlabel", json: ["LabelID": l, "IDs": chunk])
            case .delete:
                var b: [String: Any] = ["IDs": chunk]
                if conversations { b["LabelID"] = contextLabel }
                _ = try await json("PUT", "\(base)/delete", json: b)
            }
        }
    }

    func emptyFolder(_ labelID: String) async throws {
        _ = try await json("DELETE", "mail/v4/messages/empty", query: ["LabelID": labelID])
    }

    // MARK: Attachments

    func attachmentData(id: String) async throws -> Data {
        try await data("GET", "mail/v4/attachments/\(id)")
    }

    func uploadAttachment(messageID: String, filename: String, mimeType: String, inline: Bool,
                          contentID: String?, enc: Crypto.EncryptedAttachment) async throws -> Attachment {
        var parts: [Part] = [
            Part(name: "MessageID", filename: nil, contentType: nil, data: Data(messageID.utf8)),
            Part(name: "Filename", filename: nil, contentType: nil, data: Data(filename.utf8)),
            Part(name: "MIMEType", filename: nil, contentType: nil, data: Data(mimeType.utf8)),
            Part(name: "Disposition", filename: nil, contentType: nil, data: Data((inline ? "inline" : "attachment").utf8)),
            Part(name: "KeyPackets", filename: "blob", contentType: "application/octet-stream", data: enc.keyPackets),
            Part(name: "DataPacket", filename: "blob", contentType: "application/octet-stream", data: enc.dataPacket),
            Part(name: "Signature", filename: "blob", contentType: "application/octet-stream", data: enc.signature),
        ]
        if let contentID { parts.append(Part(name: "ContentID", filename: nil, contentType: nil, data: Data(contentID.utf8))) }
        let r = try await multipart("mail/v4/attachments", parts: parts)
        let d = try JSONSerialization.data(withJSONObject: r["Attachment"] ?? [:])
        return try ProtonJSON.decoder.decode(Attachment.self, from: d)
    }

    func deleteAttachment(id: String) async throws { _ = try await json("DELETE", "mail/v4/attachments/\(id)") }

    // MARK: Drafts & sending

    enum DraftAction: Int { case reply = 0, replyAll = 1, forward = 2 }

    func saveDraft(id: String?, message: [String: Any], parentID: String?, action: DraftAction?) async throws -> Message {
        if let id {
            return try await decode(Message.self, "PUT", "mail/v4/messages/\(id)", key: "Message",
                                    json: ["Message": message])
        }
        var body: [String: Any] = ["Message": message]
        if let parentID, let action {
            body["ParentID"] = parentID
            body["Action"] = action.rawValue
        }
        return try await decode(Message.self, "POST", "mail/v4/messages", key: "Message", json: body)
    }

    func send(draftID: String, packages: Any, deliveryTime: Int?) async throws {
        var body: [String: Any] = ["Packages": packages]
        if let deliveryTime { body["DeliveryTime"] = deliveryTime }
        _ = try await json("POST", "mail/v4/messages/\(draftID)", json: body)
    }

    func recipientKeys(email: String) async throws -> RecipientKeys {
        try await decode(RecipientKeys.self, "GET", "core/v4/keys", query: ["Email": email])
    }

    // MARK: Contacts

    func contactEmails() async throws -> [ContactEmail] {
        var all: [ContactEmail] = []
        var page = 0
        while true {
            struct R: Decodable { let contactEmails: [ContactEmail]; let total: Int? }
            let r = try await decode(R.self, "GET", "contacts/v4/contacts/emails",
                                     query: ["Page": "\(page)", "PageSize": "1000"])
            all += r.contactEmails
            if r.contactEmails.count < 1000 || all.count >= (r.total ?? 0) { break }
            page += 1
        }
        return all
    }

    // MARK: Events

    func latestEventID() async throws -> String {
        let r = try await json("GET", "core/v4/events/latest")
        return r["EventID"] as? String ?? ""
    }

    func events(since id: String) async throws -> [String: Any] {
        try await json("GET", "core/v4/events/\(id)")
    }
}
