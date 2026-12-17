import Foundation
import os

let apiLog = Logger(subsystem: "com.aobies.protonmailswift", category: "api")

enum APIError: LocalizedError {
    case api(code: Int, message: String)
    case http(Int)
    case humanVerification(token: String, methods: [String], webURL: String?)
    case sessionExpired
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .api(let code, let message): "\(message) (\(code))"
        case .http(let s): "HTTP error \(s)"
        case .humanVerification: "Proton asks you to prove you're human."
        case .sessionExpired: "Your session expired. Please log in again."
        case .invalidResponse: "Unexpected response from Proton."
        }
    }
}

/// Talks to Proton's REST API the same way the web client does.
///
/// Free accounts: the official Bridge refuses free plans, but the API itself
/// does not. Like hydroxide and proton-cli we identify honestly with the
/// generic app version "Other", which Proton accepts for third-party clients.
actor ProtonAPI {
    static let baseURL = URL(string: "https://mail.proton.me/api")!
    static let appVersion = "Other"
    static let userAgent = "ProtonMailSwift/0.1 (macOS; unofficial open-source client)"

    struct Tokens: Sendable { var uid: String; var accessToken: String; var refreshToken: String }

    private(set) var tokens: Tokens?
    private var refreshTask: Task<Void, Error>?
    private let urlSession: URLSession
    /// Called (on the API actor) after a token refresh so the app can persist it.
    private var onTokens: (@Sendable (Tokens?) -> Void)?

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.timeoutIntervalForRequest = 60
        urlSession = URLSession(configuration: cfg)
    }

    func setTokens(_ t: Tokens?) { tokens = t }
    func setTokenObserver(_ f: @escaping @Sendable (Tokens?) -> Void) { onTokens = f }

    // MARK: Requests

    struct HVToken: Sendable { let token: String; let type: String }

    func data(_ method: String, _ path: String, query: [String: String] = [:], json: [String: Any]? = nil,
              body: Data? = nil, contentType: String? = nil, hv: HVToken? = nil,
              authenticated: Bool = true, retry: Int = 0) async throws -> Data {
        var comps = URLComponents(url: Self.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            comps.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue(Self.appVersion, forHTTPHeaderField: "x-pm-appversion")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.protonmail.v1+json", forHTTPHeaderField: "Accept")
        if authenticated, let t = tokens {
            req.setValue(t.uid, forHTTPHeaderField: "x-pm-uid")
            req.setValue("Bearer \(t.accessToken)", forHTTPHeaderField: "Authorization")
        }
        if let hv {
            req.setValue(hv.token, forHTTPHeaderField: "x-pm-human-verification-token")
            req.setValue(hv.type, forHTTPHeaderField: "x-pm-human-verification-token-type")
        }
        if let json {
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if let body {
            req.httpBody = body
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }

        let (data, resp) = try await urlSession.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw APIError.invalidResponse }
        if !(200..<300).contains(http.statusCode) {
            apiLog.notice("\(method, privacy: .public) \(path.split(separator: "/").prefix(3).joined(separator: "/"), privacy: .public) -> \(http.statusCode) retry-after=\(http.value(forHTTPHeaderField: "Retry-After") ?? "-", privacy: .public)")
        }

        if http.statusCode == 401, authenticated, tokens != nil, retry < 2 {
            try await refresh()
            return try await self.data(method, path, query: query, json: json, body: body,
                                       contentType: contentType, hv: hv, authenticated: authenticated, retry: retry + 1)
        }
        if (http.statusCode == 429 || http.statusCode == 503), retry < 3 {
            let wait = min(Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? Double(1 << retry), 30)
            try await Task.sleep(for: .seconds(wait))
            return try await self.data(method, path, query: query, json: json, body: body,
                                       contentType: contentType, hv: hv, authenticated: authenticated, retry: retry + 1)
        }

        // Binary endpoints (attachments) return raw bytes on success.
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let obj, let code = obj["Code"] as? Int, code != 1000, code != 1001 {
            if code == 9001, let details = obj["Details"] as? [String: Any] {
                throw APIError.humanVerification(
                    token: details["HumanVerificationToken"] as? String ?? "",
                    methods: details["HumanVerificationMethods"] as? [String] ?? [],
                    webURL: details["WebUrl"] as? String)
            }
            throw APIError.api(code: code, message: obj["Error"] as? String ?? "Unknown error")
        }
        if http.statusCode == 401 { throw APIError.sessionExpired }
        guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode) }
        return data
    }

    func json(_ method: String, _ path: String, query: [String: String] = [:], json: [String: Any]? = nil,
              hv: HVToken? = nil, authenticated: Bool = true) async throws -> [String: Any] {
        let d = try await data(method, path, query: query, json: json, hv: hv, authenticated: authenticated)
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }

    func decode<T: Decodable>(_ type: T.Type, _ method: String, _ path: String, key: String? = nil,
                              query: [String: String] = [:], json: [String: Any]? = nil,
                              hv: HVToken? = nil, authenticated: Bool = true) async throws -> T {
        let d = try await data(method, path, query: query, json: json, hv: hv, authenticated: authenticated)
        if let key {
            let dec = ProtonJSON.decoder
            let copy = JSONDecoder()
            copy.keyDecodingStrategy = dec.keyDecodingStrategy
            copy.userInfo[.wrapperKey] = key
            return try copy.decode(KeyedWrapper<T>.self, from: d).value
        }
        return try ProtonJSON.decoder.decode(T.self, from: d)
    }

    // MARK: Multipart

    struct Part { let name: String; let filename: String?; let contentType: String?; let data: Data }

    func multipart(_ path: String, parts: [Part]) async throws -> [String: Any] {
        let boundary = "----ProtonMailSwift\(UUID().uuidString)"
        var body = Data()
        for p in parts {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            var disp = "Content-Disposition: form-data; name=\"\(p.name)\""
            if let f = p.filename { disp += "; filename=\"\(f.replacingOccurrences(of: "\"", with: "_"))\"" }
            body.append("\(disp)\r\n".data(using: .utf8)!)
            if let ct = p.contentType { body.append("Content-Type: \(ct)\r\n".data(using: .utf8)!) }
            body.append("\r\n".data(using: .utf8)!)
            body.append(p.data)
            body.append("\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        let d = try await data("POST", path, body: body, contentType: "multipart/form-data; boundary=\(boundary)")
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }

    // MARK: Session refresh

    private func refresh() async throws {
        if let task = refreshTask { return try await task.value }
        let task = Task<Void, Error> { try await self.doRefresh() }
        refreshTask = task
        defer { refreshTask = nil }
        try await task.value
    }

    private func doRefresh() async throws {
        guard let t = tokens else { throw APIError.sessionExpired }
        var req = URLRequest(url: Self.baseURL.appendingPathComponent("auth/v4/refresh"))
        req.httpMethod = "POST"
        req.setValue(Self.appVersion, forHTTPHeaderField: "x-pm-appversion")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(t.uid, forHTTPHeaderField: "x-pm-uid")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "UID": t.uid, "RefreshToken": t.refreshToken, "ResponseType": "token",
            "GrantType": "refresh_token", "RedirectURI": "https://protonmail.ch",
            "State": UUID().uuidString,
        ])
        let (data, _) = try await urlSession.data(for: req)
        guard let r = try? ProtonJSON.decoder.decode(RefreshResponse.self, from: data) else {
            tokens = nil
            onTokens?(nil)
            throw APIError.sessionExpired
        }
        let new = Tokens(uid: t.uid, accessToken: r.accessToken, refreshToken: r.refreshToken)
        tokens = new
        onTokens?(new)
    }
}

extension CodingUserInfoKey {
    static let wrapperKey = CodingUserInfoKey(rawValue: "wrapperKey")!
}

/// Decodes `{ "<Key>": T, ... }`, the key being passed in userInfo.
struct KeyedWrapper<T: Decodable>: Decodable {
    let value: T
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: ProtonJSON.AnyKey.self)
        let k = decoder.userInfo[.wrapperKey] as! String
        value = try c.decode(T.self, forKey: ProtonJSON.AnyKey(stringValue: ProtonJSON.camel(k)))
    }
}
