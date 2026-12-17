import SwiftUI

// MARK: - Label / folder editor

struct LabelEditorView: View {
    enum Target: Identifiable {
        case new(folder: Bool), edit(MailLabel)
        var id: String {
            switch self { case .new(let f): "new-\(f)"; case .edit(let l): l.id }
        }
    }

    let target: Target
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var color = "#8080FF"
    @State private var parentID = ""

    static let palette = ["#8080FF", "#DB60D6", "#415DF0", "#179FD9", "#1DA583", "#3CBB3A", "#B4A40E",
                          "#936D58", "#EA7665", "#E93671", "#9E329A", "#5252CC", "#0F735A", "#C3D261"]

    private var isFolder: Bool {
        switch target { case .new(let f): f; case .edit(let l): l.isFolder }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            if isFolder {
                Picker("Parent folder", selection: $parentID) {
                    Text("None").tag("")
                    ForEach(model.folders.filter { f in
                        if case .edit(let l) = target { return f.id != l.id }
                        return true
                    }) { Text($0.name).tag($0.id) }
                }
            }
            HStack(spacing: 6) {
                ForEach(Self.palette, id: \.self) { c in
                    Circle().fill(Color(hex: c) ?? .gray).frame(width: 20, height: 20)
                        .overlay(Circle().stroke(.primary, lineWidth: color == c ? 2 : 0))
                        .onTapGesture { color = c }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            if case .edit(let l) = target { name = l.name; color = l.color ?? color; parentID = l.parentID ?? "" }
        }
    }

    private var title: String {
        switch target {
        case .new(let f): f ? "New folder" : "New label"
        case .edit(let l): l.isFolder ? "Edit folder" : "Edit label"
        }
    }

    private func save() {
        let n = name.trimmingCharacters(in: .whitespaces)
        Task {
            switch target {
            case .new(let f):
                await model.createLabel(name: n, color: color, folder: f, parentID: parentID.isEmpty ? nil : parentID)
            case .edit(var l):
                l.name = n; l.color = color; l.parentID = parentID.isEmpty ? nil : parentID
                await model.updateLabel(l)
            }
            dismiss()
        }
    }
}

// MARK: - Contacts

struct ContactsView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var loading = false

    var body: some View {
        List {
            ForEach(filtered) { c in
                HStack {
                    Avatar(name: c.name ?? c.email)
                    VStack(alignment: .leading) {
                        Text(c.name?.isEmpty == false ? c.name! : c.email).bold()
                        Text(c.email).foregroundStyle(.secondary).font(.callout)
                    }
                    Spacer()
                    Button {
                        ComposeLauncher.open(.mailto("mailto:\(c.email)"))
                    } label: { Image(systemName: "square.and.pencil") }
                        .buttonStyle(.borderless).help("Write to \(c.email)")
                }
                .contextMenu {
                    Button("Copy Address") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(c.email, forType: .string)
                    }
                }
            }
        }
        .searchable(text: $query, prompt: "Search contacts")
        .overlay {
            if model.contacts.isEmpty {
                if loading { ProgressView() } else { ContentUnavailableView("No contacts", systemImage: "person.2") }
            }
        }
        .toolbar {
            Button { reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
        }
        .navigationTitle("Contacts (\(model.contacts.count))")
        .onAppear { if model.contacts.isEmpty { reload() } }
    }

    private var filtered: [ContactEmail] {
        let sorted = model.contacts.sorted { ($0.name ?? $0.email).localizedCaseInsensitiveCompare($1.name ?? $1.email) == .orderedAscending }
        guard !query.isEmpty else { return sorted }
        return sorted.filter { ($0.name ?? "").localizedCaseInsensitiveContains(query) || $0.email.localizedCaseInsensitiveContains(query) }
    }

    private func reload() {
        loading = true
        Task {
            defer { loading = false }
            do { model.contacts = try await model.api.contactEmails() } catch { model.report(error) }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var openAtLogin = LoginItem.isEnabled
    @State private var testResult: String?

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gear") }
            AddressesSettings().tabItem { Label("Addresses", systemImage: "at") }
            account.tabItem { Label("Account", systemImage: "person.crop.circle") }
        }
        .frame(width: 520, height: 400)
    }

    private var general: some View {
        @Bindable var model = model
        return Form {
            Toggle("Group messages by conversation", isOn: $model.conversationMode)
            Toggle("Load remote content (images) automatically", isOn: $model.loadRemoteContent)
            Toggle("Mark messages as read when opened", isOn: $model.markReadOnOpen)
            Toggle("Notify about new messages in Inbox", isOn: $model.notificationsEnabled)
            HStack {
                Button("Send Test Notification") {
                    Task { testResult = await model.sendTestNotification() ?? "Sent." }
                }
                if let testResult { Text(testResult).font(.caption).foregroundStyle(.secondary) }
            }
            Toggle("Keep running in the menu bar when the window is closed", isOn: $model.menuBarEnabled)
            Toggle("Open at login (starts in the menu bar)", isOn: Binding(
                get: { openAtLogin },
                set: { on in
                    do { try LoginItem.set(on) } catch { model.errorMessage = error.localizedDescription }
                    openAtLogin = LoginItem.isEnabled
                }))
            Picker("Check for new mail", selection: $model.pollInterval) {
                Text("Every 15 seconds").tag(15.0)
                Text("Every 30 seconds").tag(30.0)
                Text("Every minute").tag(60.0)
                Text("Every 5 minutes").tag(300.0)
            }
            Text("Remote content is blocked by default so senders can't track when you read their email.")
                .font(.caption).foregroundStyle(.secondary)
            CacheRow()
        }
        .padding(20)
    }

    private var account: some View {
        Form {
            if let u = model.user {
                LabeledContent("Username", value: u.name ?? "")
                LabeledContent("Display name", value: u.displayName ?? "")
                LabeledContent("Email", value: u.email ?? model.defaultAddress?.email ?? "")
                if let used = u.usedSpace, let max = u.maxSpace {
                    LabeledContent("Storage") {
                        VStack(alignment: .trailing) {
                            ProgressView(value: Double(used), total: Double(Swift.max(max, 1)))
                            Text("\(ByteCountFormatter.string(fromByteCount: used, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: max, countStyle: .file))")
                                .font(.caption)
                        }
                    }
                }
            }
            Button("Sign Out", role: .destructive) { Task { await model.logout() } }
                .disabled(model.phase != .ready)
            Text("Signing out removes the saved session and key passphrase from the Keychain.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
    }
}

struct AddressesSettings: View {
    @Environment(AppModel.self) private var model
    @State private var selected: String = ""
    @State private var displayName = ""
    @State private var signature = ""
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Address", selection: $selected) {
                ForEach(model.addresses) { Text($0.email).tag($0.id) }
            }
            TextField("Display name", text: $displayName).textFieldStyle(.roundedBorder)
            Text("Signature (HTML allowed)").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $signature).font(.system(.body, design: .monospaced))
                .frame(minHeight: 140)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
            HStack {
                if saved { Text("Saved").foregroundStyle(.green).font(.caption) }
                Spacer()
                Button("Save") {
                    guard let a = model.addresses.first(where: { $0.id == selected }) else { return }
                    Task { await model.updateAddress(a, displayName: displayName, signature: signature); saved = true }
                }
                .disabled(selected.isEmpty)
            }
        }
        .padding(20)
        .onAppear { if selected.isEmpty { selected = model.addresses.first?.id ?? "" }; load() }
        .onChange(of: selected) { _, _ in load() }
    }

    private func load() {
        saved = false
        guard let a = model.addresses.first(where: { $0.id == selected }) else { return }
        displayName = a.displayName ?? ""
        signature = a.signature ?? ""
    }
}

/// Offline cache size and a button to empty it.
struct CacheRow: View {
    @Environment(AppModel.self) private var model
    @State private var size: Int64?

    var body: some View {
        LabeledContent("Offline cache") {
            HStack {
                Text(size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…")
                    .foregroundStyle(.secondary)
                Button("Clear") { Task { await model.clearCache(); await measure() } }
            }
        }
        .task { await measure() }
        Text("Messages are downloaded ahead in groups of 10 and kept encrypted on this Mac, so they open instantly.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func measure() async { size = await model.cache?.sizeOnDisk ?? 0 }
}
