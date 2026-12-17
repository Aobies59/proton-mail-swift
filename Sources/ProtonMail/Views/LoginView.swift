import SwiftUI
import WebKit

struct LoginView: View {
    @Environment(AppModel.self) private var model
    @State private var username = ""
    @State private var password = ""
    @State private var code = ""
    @State private var mailboxPassword = ""
    @State private var busy = false
    @State private var error: String?
    @State private var hv: HVChallenge?

    struct HVChallenge: Identifiable { let id = UUID(); let url: URL }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "envelope.badge.shield.half.filled")
                .font(.system(size: 54)).foregroundStyle(.purple)
            Text("Proton Mail").font(.largeTitle.bold())
            Text("Unofficial native client. Works with free accounts.")
                .foregroundStyle(.secondary)

            Group {
                switch model.phase {
                case .needsTOTP:
                    Text("Enter the 6-digit code from your authenticator app.")
                    TextField("Two-factor code", text: $code)
                        .textContentType(.oneTimeCode)
                        .onSubmit(submitTOTP)
                    Button("Verify", action: submitTOTP).keyboardShortcut(.defaultAction).disabled(code.count < 6 || busy)
                case .needsMailboxPassword:
                    Text("This account uses a separate mailbox password.")
                    SecureField("Mailbox password", text: $mailboxPassword).onSubmit(submitMailbox)
                    Button("Unlock", action: submitMailbox).keyboardShortcut(.defaultAction).disabled(mailboxPassword.isEmpty || busy)
                default:
                    TextField("Email or username", text: $username)
                        .textContentType(.username)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .onSubmit { login() }
                    Button("Sign in") { login() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(username.isEmpty || password.isEmpty || busy)
                }
            }
            .textFieldStyle(.roundedBorder)
            .frame(width: 300)

            if busy { ProgressView().controlSize(.small) }
            if let error { Text(error).foregroundStyle(.red).multilineTextAlignment(.center).frame(width: 340) }
            Spacer().frame(height: 10)
            Text("Your password never leaves this Mac: login uses SRP, and mail is decrypted locally.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $hv) { c in
            HumanVerificationView(url: c.url) { token in
                hv = nil
                if let token { login(hvToken: token) }
            }
        }
    }

    private func login(hvToken: ProtonAPI.HVToken? = nil) {
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                try await model.login(username: username.trimmingCharacters(in: .whitespaces), password: password, hv: hvToken)
                password = ""
            } catch let APIError.humanVerification(token, methods, webURL) {
                hv = HVChallenge(url: HumanVerificationView.url(token: token, methods: methods, webURL: webURL))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func submitTOTP() {
        busy = true; error = nil
        Task {
            defer { busy = false }
            do { try await model.submitTOTP(code) } catch { self.error = error.localizedDescription; code = "" }
        }
    }

    private func submitMailbox() {
        busy = true; error = nil
        Task {
            defer { busy = false }
            do { try await model.submitMailboxPassword(mailboxPassword) } catch { self.error = error.localizedDescription }
        }
    }
}

/// Shows Proton's own verification page (CAPTCHA / email / SMS), the same way
/// Proton's official apps do: the page is loaded with `embed=true` and reports
/// back through a native message handler named "iOS" with a JSON string such as
/// {"type":"HUMAN_VERIFICATION_SUCCESS","payload":{"token":"…","type":"captcha"}}.
struct HumanVerificationView: View {
    let url: URL
    let done: (ProtonAPI.HVToken?) -> Void
    @State private var notice: String?

    static func url(token: String, methods: [String], webURL: String?) -> URL {
        let base = webURL.flatMap(URL.init(string:)).flatMap { u -> URL? in
            var c = URLComponents(url: u, resolvingAgainstBaseURL: false)
            c?.query = nil
            return c?.url
        } ?? URL(string: "https://verify.proton.me/")!
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        c.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "methods", value: (methods.isEmpty ? ["captcha"] : methods).joined(separator: ",")),
            URLQueryItem(name: "theme", value: dark ? "1" : "2"),
            URLQueryItem(name: "locale", value: Locale.current.identifier),
            URLQueryItem(name: "defaultCountry", value: Locale.current.region?.identifier ?? ""),
            URLQueryItem(name: "embed", value: "true"),
        ]
        return c.url!
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Human verification").font(.headline)
                Spacer()
                Button("Cancel") { done(nil) }
            }
            .padding(10)
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.bottom, 6)
            }
            HVWebView(url: url, done: done, notify: { notice = $0 })
        }
        .frame(width: 520, height: 680)
    }
}

struct HVWebView: NSViewRepresentable {
    let url: URL
    let done: (ProtonAPI.HVToken?) -> Void
    let notify: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done, notify: notify) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        // Name used by Proton's verify page in embedded mode.
        cfg.userContentController.add(context.coordinator, name: "iOS")
        // Fallback: also catch window.postMessage, in case the page uses it.
        let js = """
        (function(){
          const fwd = d => { try { window.webkit.messageHandlers.iOS.postMessage(typeof d === 'string' ? d : JSON.stringify(d)); } catch(_){} };
          window.addEventListener('message', e => fwd(e.data));
        })();
        """
        cfg.userContentController.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let wv = WKWebView(frame: .zero, configuration: cfg)
        URLCache.shared.removeAllCachedResponses()
        wv.load(URLRequest(url: url))
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let done: (ProtonAPI.HVToken?) -> Void
        let notify: (String) -> Void
        var finished = false
        init(done: @escaping (ProtonAPI.HVToken?) -> Void, notify: @escaping (String) -> Void) {
            self.done = done; self.notify = notify
        }

        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            var obj = message.body as? [String: Any]
            if obj == nil, let s = message.body as? String, let d = s.data(using: .utf8) {
                obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            }
            guard !finished, let obj, let type = obj["type"] as? String else { return }
            let payload = obj["payload"] as? [String: Any]
            DispatchQueue.main.async {
                switch type {
                case "HUMAN_VERIFICATION_SUCCESS":
                    guard let token = payload?["token"] as? String else { return }
                    self.finished = true
                    self.done(.init(token: token, type: payload?["type"] as? String ?? "captcha"))
                case "NOTIFICATION":
                    if let text = payload?["text"] as? String { self.notify(text) }
                case "ERROR":
                    self.notify(payload?["message"] as? String ?? "Verification error")
                case "CLOSE":
                    self.finished = true
                    self.done(nil)
                default:
                    break
                }
            }
        }
    }
}
