import SwiftUI
import WebKit

/// Holds the editor web view so the compose model can read the HTML.
@MainActor
final class EditorController {
    weak var webView: WKWebView?
    var initialHTML = ""
    var onChange: (() -> Void)?
    /// Files dropped onto the editor become attachments.
    var onDropFiles: (([URL]) -> Void)?

    func html() async -> String {
        guard let wv = webView else { return initialHTML }
        return (try? await wv.evaluateJavaScript("document.getElementById('e').innerHTML") as? String) ?? initialHTML
    }

    func exec(_ command: String, _ value: String? = nil) {
        let v = value.map { "'\($0.replacingOccurrences(of: "'", with: "\\'"))'" } ?? "null"
        webView?.evaluateJavaScript("document.execCommand('\(command)', false, \(v)); document.getElementById('e').focus();")
    }

    func setHTML(_ html: String) {
        initialHTML = html
        guard let wv = webView,
              let data = try? JSONSerialization.data(withJSONObject: [html]),
              let json = String(data: data, encoding: .utf8) else { return }
        wv.evaluateJavaScript("document.getElementById('e').innerHTML = \(json)[0];")
    }

    func focus() { webView?.evaluateJavaScript("document.getElementById('e').focus()") }
}

struct RichEditor: NSViewRepresentable {
    let controller: EditorController

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.userContentController.add(context.coordinator, name: "changed")
        let wv = EditorWebView(frame: .zero, configuration: cfg)
        wv.onDropFiles = { [weak controller] urls in controller?.onDropFiles?(urls) }
        wv.navigationDelegate = context.coordinator
        wv.setValue(false, forKey: "drawsBackground")
        controller.webView = wv
        let page = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><style>
        :root { color-scheme: light dark; }
        html, body { margin: 0; height: 100%; }
        #e { min-height: 100%; box-sizing: border-box; padding: 12px 16px; outline: none;
             font: 14px -apple-system, Helvetica, Arial, sans-serif; word-wrap: break-word; }
        blockquote { border-left: 3px solid #aaa; margin: 0 0 0 4px; padding-left: 10px; color: #777; }
        img { max-width: 100%; }
        </style></head><body><div id="e" contenteditable="true"></div>
        <script>
        const e = document.getElementById('e');
        e.addEventListener('input', () => window.webkit.messageHandlers.changed.postMessage(1));
        </script></body></html>
        """
        wv.loadHTMLString(page, baseURL: nil)
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let controller: EditorController
        init(controller: EditorController) { self.controller = controller }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                controller.setHTML(controller.initialHTML)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Never navigate away from the editor (e.g. clicking a link in a quote).
            decisionHandler(action.navigationType == .other ? .allow : .cancel)
        }

        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            Task { @MainActor in controller.onChange?() }
        }
    }
}

struct EditorToolbar: View {
    let controller: EditorController
    @State private var linkURL = ""
    @State private var showLink = false

    var body: some View {
        HStack(spacing: 2) {
            tool("bold", "bold", "Bold")
            tool("italic", "italic", "Italic")
            tool("underline", "underline", "Underline")
            tool("strikethrough", "strikeThrough", "Strikethrough")
            Divider().frame(height: 16)
            tool("list.bullet", "insertUnorderedList", "Bulleted list")
            tool("list.number", "insertOrderedList", "Numbered list")
            tool("decrease.indent", "outdent", "Decrease indent")
            tool("increase.indent", "indent", "Increase indent")
            Divider().frame(height: 16)
            tool("text.alignleft", "justifyLeft", "Align left")
            tool("text.aligncenter", "justifyCenter", "Center")
            tool("text.alignright", "justifyRight", "Align right")
            Divider().frame(height: 16)
            Menu {
                Button("Small") { controller.exec("fontSize", "2") }
                Button("Normal") { controller.exec("fontSize", "3") }
                Button("Large") { controller.exec("fontSize", "5") }
                Button("Huge") { controller.exec("fontSize", "6") }
            } label: { Image(systemName: "textformat.size") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Text size")
            Button { showLink = true } label: { Image(systemName: "link") }
                .buttonStyle(.borderless).help("Insert link")
                .popover(isPresented: $showLink) {
                    HStack {
                        TextField("https://", text: $linkURL).frame(width: 240)
                        Button("Insert") {
                            controller.exec("createLink", linkURL); showLink = false; linkURL = ""
                        }
                        .keyboardShortcut(.defaultAction)
                    }.padding()
                }
            tool("text.quote", "formatBlock", "Quote", value: "blockquote")
            tool("eraser", "removeFormat", "Clear formatting")
            Spacer()
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
    }

    private func tool(_ icon: String, _ cmd: String, _ help: String, value: String? = nil) -> some View {
        Button { controller.exec(cmd, value) } label: { Image(systemName: icon).frame(width: 22, height: 20) }
            .buttonStyle(.borderless)
            .help(help)
    }
}

/// The editor's web view. The web view takes every drop over the text, so a
/// SwiftUI drop handler on the window never sees files dropped there. File
/// drops are taken here and handed to the composer as attachments; text and
/// other drags still go to the editor as usual.
final class EditorWebView: WKWebView {
    var onDropFiles: (([URL]) -> Void)?

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? super.draggingUpdated(sender) : .copy
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        fileURLs(sender).isEmpty ? super.prepareForDragOperation(sender) : true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        onDropFiles?(urls)
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let sender, !fileURLs(sender).isEmpty { return }
        super.concludeDragOperation(sender)
    }
}
