import SwiftUI

struct MailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
        } content: {
            MessageListView()
                .navigationSplitViewColumnWidth(min: 300, ideal: 380, max: 520)
        } detail: {
            ThreadView()
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Search messages")
        .mailKeyboardShortcuts(model)
        .onSubmit(of: .search) { model.search() }
        .onChange(of: model.searchText) { _, new in if new.isEmpty { model.search() } }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { openWindow(id: "compose", value: ComposeRequest(kind: .new)) } label: {
                    Label("New Message", systemImage: "square.and.pencil")
                }
                .help("New message (⌘N)")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { Task { await model.checkForNewMail() } } label: {
                    Label("Check for New Mail", systemImage: "arrow.clockwise")
                }
                .help("Check for new mail (⌘R)")
                .disabled(model.isRefreshing)
                Menu {
                    Toggle("Unread only", isOn: $model.unreadOnly)
                    Toggle("Has attachments", isOn: $model.attachmentsOnly)
                    Divider()
                    Picker("Sort", selection: $model.sortAscending) {
                        Text("Newest first").tag(false)
                        Text("Oldest first").tag(true)
                    }
                    Divider()
                    Toggle("Group by conversation", isOn: $model.conversationMode)
                } label: {
                    Label("Filter", systemImage: model.unreadOnly || model.attachmentsOnly
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
            }
        }
        .navigationTitle(model.labelName(model.selectedLabel))
        .navigationSubtitle(subtitle)
    }

    private var subtitle: String {
        let u = model.counts[model.selectedLabel]?.unread ?? 0
        return u > 0 ? "\(u) unread" : ""
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var editing: LabelEditorView.Target?

    var body: some View {
        @Bindable var model = model
        List(selection: Binding(get: { model.selectedLabel }, set: { if let v = $0 { model.selectedLabel = v } })) {
            Section {
                ForEach(SystemLabel.allCases) { l in
                    row(id: l.rawValue, title: l.title, icon: l.icon, color: nil, indent: 0)
                }
            }
            Section {
                ForEach(orderedFolders, id: \.0.id) { folder, depth in
                    row(id: folder.id, title: folder.name, icon: "folder", color: folder.color, indent: depth)
                        .contextMenu { labelMenu(folder) }
                }
            } header: {
                header("Folders") { editing = .new(folder: true) }
            }
            Section {
                ForEach(model.labels) { label in
                    row(id: label.id, title: label.name, icon: "tag", color: label.color, indent: 0)
                        .contextMenu { labelMenu(label) }
                }
            } header: {
                header("Labels") { editing = .new(folder: false) }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) { accountFooter }
        .sheet(item: $editing) { t in LabelEditorView(target: t) }
    }

    private func header(_ title: String, add: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button(action: add) { Image(systemName: "plus") }.buttonStyle(.borderless).help("New \(title.lowercased().dropLast())")
        }
    }

    @ViewBuilder private func labelMenu(_ l: MailLabel) -> some View {
        Button("Edit…") { editing = .edit(l) }
        Button("Delete…", role: .destructive) { Task { await model.deleteLabel(l) } }
    }

    /// Folders in tree order with their depth.
    private var orderedFolders: [(MailLabel, Int)] {
        var out: [(MailLabel, Int)] = []
        func add(parent: String?, depth: Int) {
            for f in model.folders where (f.parentID ?? "") == (parent ?? "") {
                out.append((f, depth))
                add(parent: f.id, depth: depth + 1)
            }
        }
        add(parent: nil, depth: 0)
        // Orphans (parent missing) still appear.
        for f in model.folders where !out.contains(where: { $0.0.id == f.id }) { out.append((f, 0)) }
        return out
    }

    private func row(id: String, title: String, icon: String, color: String?, indent: Int) -> some View {
        let unread = model.counts[id]?.unread ?? 0
        let showCount = id != SystemLabel.sent.rawValue && id != SystemLabel.allMail.rawValue
        return HStack {
            Image(systemName: icon)
                .foregroundStyle(color.flatMap(Color.init(hex:)) ?? .accentColor)
                .frame(width: 18)
            Text(title).lineLimit(1)
            Spacer()
            if unread > 0 && showCount {
                Text("\(unread)").font(.caption.bold()).foregroundStyle(.secondary)
            }
        }
        .padding(.leading, CGFloat(indent) * 14)
        .tag(id)
        .dropDestination(for: String.self) { ids, _ in
            let targets = ids.flatMap { $0.split(separator: ",").map(String.init) }
            if model.isLocation(id) { model.move(targets, to: id) }
            else if id == SystemLabel.starred.rawValue || model.labels.contains(where: { $0.id == id }) {
                Task { await model.perform(.label(id), on: targets) }
            }
            return true
        }
    }

    private var accountFooter: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle.fill").font(.title2).foregroundStyle(.purple)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.user?.displayName ?? model.user?.name ?? "").font(.callout).lineLimit(1)
                Text(model.defaultAddress?.email ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let u = model.user, let used = u.usedSpace, let max = u.maxSpace, max > 0 {
                    ProgressView(value: Double(used), total: Double(max)).controlSize(.mini)
                    Text("\(ByteCountFormatter.string(fromByteCount: used, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: max, countStyle: .file))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(10)
    }
}

extension Color {
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}
