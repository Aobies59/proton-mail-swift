import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

struct ComposeRequest: Codable, Hashable {
    enum Kind: String, Codable { case new, reply, replyAll, forward, draft, mailto }
    var id = UUID()
    var kind: Kind
    var messageID: String?
    var mailto: String?

    static func mailto(_ url: String) -> ComposeRequest { .init(kind: .mailto, mailto: url) }
}

/// Opens windows from anywhere (menus, web views, keyboard shortcuts, the
/// menu bar, notifications).
@MainActor
enum ComposeLauncher {
    static var openWindow: OpenWindowAction?

    static func open(_ r: ComposeRequest) {
        showInDock()
        openWindow?(id: "compose", value: r)
    }

    /// Brings the main window back, opening it if it was closed.
    static func showMain() {
        showInDock()
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
            w.makeKeyAndOrderFront(nil)
        } else {
            openWindow?(id: "main")
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    static func showInDock() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    }
}

/// Runs the mail core for the whole life of the process. Closing the last
/// window leaves the app in the menu bar (no Dock icon), still checking for
/// mail and posting notifications.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var launchedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        let event = NSAppleEventManager.shared().currentAppleEvent
        launchedAtLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            await MessageWebView.prepareRules()
            await AppModel.shared.start()
        }
        for name in [NSWindow.willCloseNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // After willClose the window is still on screen; look once it is gone.
                DispatchQueue.main.async { self?.updateDockIcon() }
            }
        }
        if launchedAtLogin && AppModel.shared.menuBarEnabled {
            // Start quietly in the menu bar: close the main window SwiftUI opened.
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.async {
                NSApp.windows.filter { $0.identifier?.rawValue.hasPrefix("main") == true }.forEach { $0.close() }
            }
        } else {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Dock icon only while a window is open.
    @MainActor private func updateDockIcon() {
        guard AppModel.shared.menuBarEnabled else { return }
        let hasWindow = NSApp.windows.contains {
            $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel)
        }
        let policy: NSApplication.ActivationPolicy = hasWindow ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "mailto" {
            Task { @MainActor in ComposeLauncher.open(.mailto(url.absoluteString)) }
        }
    }

    /// Opening the app again (Finder, Spotlight, Dock) brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { Task { @MainActor in ComposeLauncher.showMain() } }
        return true
    }

    @MainActor
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !AppModel.shared.menuBarEnabled
    }

    // MARK: Notifications

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.identifier
        let conversationID = response.notification.request.content.userInfo["conversationID"] as? String
        Task { @MainActor in
            ComposeLauncher.showMain()
            AppModel.shared.reveal(messageID: id, conversationID: conversationID)
            completionHandler()
        }
    }
}

/// "Open at login" via the system's login items.
@MainActor
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}

@main
struct ProtonMailApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("Proton Mail", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 560)
        }
        .commands { MailCommands(model: model) }

        MenuBarExtra(isInserted: Binding(get: { model.menuBarEnabled }, set: { model.menuBarEnabled = $0 })) {
            MenuBarMenu().environment(model)
        } label: {
            MenuBarLabel().environment(model)
        }

        WindowGroup("New Message", id: "compose", for: ComposeRequest.self) { $req in
            if let req {
                ComposeView(request: req)
                    .environment(model)
                    .frame(minWidth: 560, minHeight: 460)
            }
        }
        .defaultSize(width: 720, height: 640)

        Window("Contacts", id: "contacts") {
            ContactsView().environment(model).frame(minWidth: 420, minHeight: 400)
        }

        Settings {
            SettingsView().environment(model)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            switch model.phase {
            case .launching:
                ProgressView("Unlocking…").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loggedOut, .needsTOTP, .needsMailboxPassword:
                LoginView()
            case .ready:
                MailView()
            }
        }
        .onAppear { ComposeLauncher.openWindow = openWindow }
        .alert("Error", isPresented: Binding(get: { model.errorMessage != nil },
                                             set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

struct MailCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Message") { openWindow(id: "compose", value: ComposeRequest(kind: .new)) }
                .keyboardShortcut("n")
            Button("Contacts") { openWindow(id: "contacts") }
                .keyboardShortcut("k", modifiers: [.command, .shift])
        }
        CommandMenu("Message") {
            let ids = model.selectedIDs
            let one = singleMessageID
            Button("Reply") { if let one { ComposeLauncher.open(.init(kind: .reply, messageID: one)) } }
                .keyboardShortcut("r", modifiers: [.command, .option]).disabled(one == nil)
            Button("Reply All") { if let one { ComposeLauncher.open(.init(kind: .replyAll, messageID: one)) } }
                .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(one == nil)
            Button("Forward") { if let one { ComposeLauncher.open(.init(kind: .forward, messageID: one)) } }
                .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(one == nil)
            Divider()
            Button("Mark as Read / Unread") { model.toggleRead(ids) }
                .keyboardShortcut("u", modifiers: [.command, .shift]).disabled(ids.isEmpty)
            Button("Star / Unstar") { model.toggleStar(ids) }
                .keyboardShortcut("l", modifiers: [.command, .shift]).disabled(ids.isEmpty)
            Button("Archive") { model.archive(ids) }
                .keyboardShortcut("a", modifiers: [.command, .control]).disabled(ids.isEmpty)
            Button("Move to Trash") { model.trash(ids) }
                .keyboardShortcut(.delete, modifiers: [.command]).disabled(ids.isEmpty)
            Button("Move to Spam") { model.move(ids, to: SystemLabel.spam.rawValue) }
                .keyboardShortcut("j", modifiers: [.command, .shift]).disabled(ids.isEmpty)
            Button("Move to Inbox") { model.move(ids, to: SystemLabel.inbox.rawValue) }
                .keyboardShortcut("i", modifiers: [.command, .shift]).disabled(ids.isEmpty)
            Divider()
            Button("Check for New Mail") { Task { await model.checkForNewMail() } }
                .keyboardShortcut("r")
        }
        CommandMenu("Go") {
            // J / K in the main window; listed here so they can be found.
            Button("Next Message (J)") { model.selectAdjacent(1) }.disabled(model.items.isEmpty)
            Button("Previous Message (K)") { model.selectAdjacent(-1) }.disabled(model.items.isEmpty)
            Button("Close Message (Esc)") { model.closeMail() }.disabled(model.selection.isEmpty)
            Divider()
            ForEach(Array(SystemLabel.allCases.enumerated()), id: \.element) { i, l in
                if i < 9 {
                    Button(l.title) { model.selectedLabel = l.rawValue }
                        .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [.command])
                } else {
                    Button(l.title) { model.selectedLabel = l.rawValue }
                }
            }
        }
    }

    /// Newest message of the selected thread (for reply/forward).
    @MainActor private var singleMessageID: String? {
        guard model.selection.count == 1 else { return nil }
        return model.thread.last(where: { !$0.message.isDraft })?.message.id ?? model.thread.last?.message.id
    }
}

// MARK: - Menu bar

struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let unread = model.phase == .ready ? model.inboxUnread : 0
        HStack(spacing: 3) {
            Image(systemName: unread > 0 ? "envelope.badge" : "envelope")
            if unread > 0 { Text("\(unread)") }
        }
        // The label exists even when no window was ever opened (launch at login).
        .onAppear { if ComposeLauncher.openWindow == nil { ComposeLauncher.openWindow = openWindow } }
    }
}

struct MenuBarMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.phase == .ready {
            let unread = model.inboxUnread
            Text(unread == 0 ? "No unread mail in Inbox" : unread == 1 ? "1 unread in Inbox" : "\(unread) unread in Inbox")
            if !model.recentMail.isEmpty {
                Divider()
                Text("New mail")
                ForEach(model.recentMail) { mail in
                    Button("\(mail.sender) – \(mail.subject.isEmpty ? "(no subject)" : mail.subject)") {
                        ComposeLauncher.showMain()
                        model.reveal(messageID: mail.id, conversationID: mail.conversationID)
                    }
                }
            }
            Divider()
            Button("Open Proton Mail") { ComposeLauncher.showMain() }
            Button("New Message") { ComposeLauncher.open(.init(kind: .new)) }
            Button("Check for New Mail") { Task { await model.checkForNewMail() } }
            Button("Send Test Notification") { Task { if let e = await model.sendTestNotification() { model.errorMessage = e } } }
        } else {
            Text(model.phase == .launching ? "Unlocking…" : "Not signed in")
            Divider()
            Button("Open Proton Mail") { ComposeLauncher.showMain() }
        }
        Divider()
        SettingsLink { Text("Settings…") }
            .simultaneousGesture(TapGesture().onEnded { ComposeLauncher.showInDock(); NSApp.activate(ignoringOtherApps: true) })
        Button("Quit Proton Mail") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
