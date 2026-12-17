import Foundation
import CProtonCrypto

/// Thin Swift wrapper over the Go crypto core (crypto/main.go).
/// Every call is JSON in, JSON out. Calls are thread-safe and may be slow
/// (bcrypt, RSA), so call them off the main actor.
enum Crypto {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func call(_ method: String, _ args: [String: Any]) throws -> Any {
        let data = try JSONSerialization.data(withJSONObject: args)
        let json = String(decoding: data, as: UTF8.self)
        let raw: String = method.withCString { m in
            json.withCString { a in
                let out = PMCall(UnsafeMutablePointer(mutating: m), UnsafeMutablePointer(mutating: a))!
                defer { PMFree(out) }
                return String(cString: out)
            }
        }
        let obj = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] ?? [:]
        if let err = obj["error"] as? String { throw Failure(message: err) }
        return obj["result"] ?? NSNull()
    }

    static func string(_ method: String, _ args: [String: Any]) throws -> String {
        guard let s = try call(method, args) as? String else { throw Failure(message: "\(method): bad result") }
        return s
    }

    // MARK: Auth

    struct SRPProofs { let clientEphemeral, clientProof, expectedServerProof: String }

    static func srpProofs(username: String, password: String, info: AuthInfo) throws -> SRPProofs {
        let r = try call("srpProofs", [
            "Username": username, "Password": password, "Version": info.version,
            "Salt": info.salt, "Modulus": info.modulus, "ServerEphemeral": info.serverEphemeral,
        ]) as? [String: String] ?? [:]
        guard let a = r["clientEphemeral"], let p = r["clientProof"], let e = r["expectedServerProof"] else {
            throw Failure(message: "SRP failed")
        }
        return SRPProofs(clientEphemeral: a, clientProof: p, expectedServerProof: e)
    }

    /// Salted key passphrase (base64) used to unlock the user key.
    static func keyPassphrase(password: String, salt: String?) throws -> String {
        try string("keyPassphrase", ["Password": password, "Salt": salt ?? ""])
    }

    static func unlock(user: User, addresses: [Address], passphrases: [String: String]) throws -> [String] {
        func keys(_ ks: [Key]) -> [[String: Any]] {
            ks.map { ["ID": $0.id, "PrivateKey": $0.privateKey, "Token": $0.token ?? "",
                      "Signature": $0.signature ?? "", "Active": $0.active ?? 1] }
        }
        let r = try call("unlock", [
            "UserKeys": keys(user.keys),
            "Passphrases": passphrases,
            "Addresses": addresses.map { ["ID": $0.id, "Keys": keys($0.keys ?? [])] },
        ]) as? [String: Any]
        return r?["addresses"] as? [String] ?? []
    }

    static func lock() { _ = try? call("lock", [:]) }

    // MARK: Messages

    struct DecryptedBody {
        var html: String
        var text: String
        var mimeAttachments: [MIMEAttachment]
    }

    struct MIMEAttachment: Identifiable, Hashable {
        let id = UUID()
        let name: String
        let mimeType: String
        let contentID: String
        let inline: Bool
        let data: Data
    }

    static func decryptMessage(addressID: String, body: String, mimeType: String) throws -> DecryptedBody {
        let r = try call("decryptMessage", ["AddressID": addressID, "Body": body, "MIMEType": mimeType])
            as? [String: Any] ?? [:]
        let atts = (r["attachments"] as? [[String: Any]] ?? []).map {
            MIMEAttachment(name: $0["name"] as? String ?? "attachment",
                           mimeType: $0["mimeType"] as? String ?? "application/octet-stream",
                           contentID: $0["contentID"] as? String ?? "",
                           inline: $0["inline"] as? Bool ?? false,
                           data: Data(base64Encoded: $0["data"] as? String ?? "") ?? Data())
        }
        return DecryptedBody(html: r["html"] as? String ?? "", text: r["text"] as? String ?? "", mimeAttachments: atts)
    }

    static func decryptAttachment(addressID: String, keyPackets: String, data: Data) throws -> Data {
        let s = try string("decryptAttachment", ["AddressID": addressID, "KeyPackets": keyPackets,
                                                 "Data": data.base64EncodedString()])
        return Data(base64Encoded: s) ?? Data()
    }

    static func encryptBody(addressID: String, body: String) throws -> String {
        try string("encryptBody", ["AddressID": addressID, "Body": body])
    }

    struct EncryptedAttachment { let keyPackets, dataPacket, signature: Data }

    static func encryptAttachment(addressID: String, filename: String, data: Data) throws -> EncryptedAttachment {
        let r = try call("encryptAttachment", ["AddressID": addressID, "Filename": filename,
                                               "Data": data.base64EncodedString()]) as? [String: String] ?? [:]
        return EncryptedAttachment(keyPackets: Data(base64Encoded: r["keyPackets"] ?? "") ?? Data(),
                                   dataPacket: Data(base64Encoded: r["dataPacket"] ?? "") ?? Data(),
                                   signature: Data(base64Encoded: r["signature"] ?? "") ?? Data())
    }

    struct SendRecipient { let email: String; let isInternal: Bool; let publicKeys: [String] }

    static func buildPackages(addressID: String, body: String, recipients: [SendRecipient],
                              attachments: [(id: String, keyPackets: String)]) throws -> Any {
        try call("buildPackages", [
            "AddressID": addressID, "Body": body, "MIMEType": "text/html",
            "Recipients": recipients.map { ["Email": $0.email, "Internal": $0.isInternal, "PublicKeys": $0.publicKeys] },
            "Attachments": attachments.map { ["ID": $0.id, "KeyPackets": $0.keyPackets] },
        ])
    }

    static func decryptContactCard(type: Int, data: String) throws -> String {
        try string("decryptContactCard", ["Type": type, "Data": data])
    }
}
