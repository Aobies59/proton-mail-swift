import AppKit
import SwiftUI
import WebKit

enum HTMLUtil {
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func textToHTML(_ text: String) -> String {
        "<div style=\"white-space: pre-wrap; font-family: -apple-system, sans-serif\">\(escape(text))</div>"
    }

    static func htmlToText(_ html: String) -> String {
        guard let data = html.data(using: .utf8),
              let attr = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html,
                                                                      .characterEncoding: String.Encoding.utf8.rawValue],
                                                 documentAttributes: nil) else { return html }
        return attr.string
    }

    /// Does the HTML reference remote resources that we block by default?
    static func hasRemoteContent(_ html: String) -> Bool {
        html.range(of: #"(src|background|srcset)\s*=\s*["']?\s*https?://|url\(\s*['"]?https?://"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func document(body: String) -> String {
        """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
          html, body { margin: 0; padding: 0; background: #fff; color: #222; }
          body { font: 14px -apple-system, Helvetica, Arial, sans-serif; padding: 14px 16px; word-wrap: break-word; overflow-wrap: anywhere; }
          img { max-width: 100%; height: auto; }
          blockquote.protonmail_quote, blockquote { border-left: 3px solid #ccc; margin: 0 0 0 4px; padding-left: 10px; color: #555; }
          pre { white-space: pre-wrap; }
          table { max-width: 100%; }
        </style></head><body>\(body)</body></html>
        """
    }
}

/// Renders one decrypted email: no JavaScript, remote content blocked unless
/// allowed, links open in the default browser after confirmation, and the view
/// grows to fit its content.
struct MessageWebView: NSViewRepresentable {
    let html: String
    let allowRemote: Bool
    @Binding var height: CGFloat

    private static var blockRules: WKContentRuleList?
    private static let rulesJSON = """
    [{"trigger":{"url-filter":"^https?://","resource-type":["image","style-sheet","script","font","raw","svg-document","media","popup"]},
      "action":{"type":"block"}}]
    """

    static func prepareRules() async {
        guard blockRules == nil else { return }
        blockRules = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "ProtonMailSwiftBlockRemote", encodedContentRuleList: rulesJSON)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.websiteDataStore = .nonPersistent()
        let wv = NoScrollWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.setValue(false, forKey: "drawsBackground")
        return wv
    }

    func updateNSView(_ wv: WKWebView, context: Context) {
        let key = "\(allowRemote)|\(html.hashValue)"
        guard context.coordinator.loadedKey != key else { return }
        context.coordinator.loadedKey = key
        context.coordinator.parent = self
        wv.configuration.userContentController.removeAllContentRuleLists()
        if !allowRemote, let rules = Self.blockRules {
            wv.configuration.userContentController.add(rules)
        }
        wv.loadHTMLString(HTMLUtil.document(body: html), baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: MessageWebView
        var loadedKey = ""
        init(_ p: MessageWebView) { parent = p }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            measure(webView)
            // Images may change the layout after load.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.measure(webView) }
        }

        private func measure(_ webView: WKWebView) {
            webView.evaluateJavaScript("Math.max(document.body.scrollHeight, document.documentElement.scrollHeight)") { r, _ in
                if let h = r as? CGFloat, h > 0, abs(h - self.parent.height) > 1 {
                    DispatchQueue.main.async { self.parent.height = h + 4 }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard action.navigationType == .linkActivated || action.targetFrame == nil,
                  let url = action.request.url else {
                decisionHandler(.allow); return
            }
            decisionHandler(.cancel)
            if url.scheme == "mailto" {
                ComposeLauncher.open(.mailto(url.absoluteString))
                return
            }
            let alert = NSAlert()
            alert.messageText = "Open link?"
            alert.informativeText = url.absoluteString
            alert.addButton(withTitle: "Open")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
        }
    }
}

/// Lets the outer SwiftUI ScrollView handle scrolling.
final class NoScrollWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
}
