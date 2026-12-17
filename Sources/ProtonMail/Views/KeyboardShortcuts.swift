import AppKit
import SwiftUI

/// Gmail-style single-key shortcuts for the main window:
/// Esc closes the open mail, J / K go to the next / previous mail,
/// D archives, S toggles read / unread.
///
/// Plain keys can't be menu shortcuts (they would fire while typing), so a
/// local key monitor handles them, only when the main window is key and no
/// text field or editor has focus.
struct MailKeyboardShortcuts: ViewModifier {
    let model: AppModel
    @State private var window: NSWindow?
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .background(WindowReader(window: $window))
            .onAppear { install() }
            .onDisappear { remove() }
    }

    private func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event) ? nil : event
        }
    }

    private func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    @MainActor
    private func handle(_ event: NSEvent) -> Bool {
        guard model.phase == .ready,
              let window, event.window === window, window.isKeyWindow,
              window.attachedSheet == nil,
              event.modifierFlags.intersection([.command, .control, .option, .function]).isEmpty,
              !isTyping(in: window)
        else { return false }

        if event.keyCode == 53 { // Escape
            guard !model.selection.isEmpty else { return false }
            model.closeMail()
            return true
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "j": model.selectAdjacent(1)
        case "k": model.selectAdjacent(-1)
        case "d": model.archiveAndAdvance()
        case "s": model.toggleReadSelected()
        default: return false
        }
        return true
    }

    /// True when focus is in something that takes text: the search field,
    /// any text field, or an editable web view.
    private func isTyping(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if responder is NSText { return true } // field editor of every text field
        var view = responder as? NSView
        while let v = view {
            if v is NoScrollWebView { return false } // read-only message body
            if v is NSTextView || v is NSTextField { return true }
            view = v.superview
        }
        return false
    }
}

/// Reports the NSWindow that hosts a SwiftUI view.
private struct WindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { window = view.window }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if nsView.window !== window { DispatchQueue.main.async { window = nsView.window } }
    }
}

extension View {
    func mailKeyboardShortcuts(_ model: AppModel) -> some View {
        modifier(MailKeyboardShortcuts(model: model))
    }
}
