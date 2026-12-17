import SwiftUI

struct MessageListView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            if model.selectedLabel == SystemLabel.trash.rawValue || model.selectedLabel == SystemLabel.spam.rawValue,
               !model.items.isEmpty {
                HStack {
                    Text(model.selectedLabel == SystemLabel.trash.rawValue
                         ? "Messages in trash are kept until you delete them."
                         : "Spam is kept until you delete it.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Empty \(model.labelName(model.selectedLabel))", role: .destructive) { model.emptyCurrentFolder() }
                        .controlSize(.small)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                Divider()
            }
            if !model.searchText.isEmpty {
                HStack {
                    Text("Search results for “\(model.searchText)” (subject, sender and recipients)")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                Divider()
            }
            ScrollViewReader { proxy in
                List(selection: $model.selection) {
                    ForEach(model.items) { item in
                        MailRow(item: item)
                            .tag(item.id)
                            .draggable(dragPayload(for: item))
                            .onAppear {
                                if item.id == model.items.last?.id { Task { await model.loadMore() } }
                            }
                    }
                    if model.loadingList && !model.items.isEmpty {
                        HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
                    }
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: String.self) { ids in
                    ItemMenu(ids: Array(ids))
                } primaryAction: { ids in
                    guard ids.count == 1, let id = ids.first, let item = model.items.first(where: { $0.id == id }) else { return }
                    if item.isDraft && !item.isConversation {
                        ComposeLauncher.open(.init(kind: .draft, messageID: id))
                    }
                }
                .overlay {
                    if model.items.isEmpty {
                        if model.loadingList { ProgressView() }
                        else {
                            ContentUnavailableView(model.searchText.isEmpty ? "No messages" : "No results",
                                                   systemImage: model.searchText.isEmpty ? "tray" : "magnifyingglass")
                        }
                    }
                }
                .onChange(of: model.selection) { _, _ in model.selectionChanged() }
                .onChange(of: model.scrollTarget) { _, id in
                    guard let id else { return }
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) }
                    model.scrollTarget = nil
                }
            }
            .onDeleteCommand { model.trash(model.selectedIDs) }
            HStack {
                Text(model.total == 1 ? "1 item" : "\(model.total) items")
                Spacer()
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 4)
        }
    }

    /// Dragging a selected row drags the whole selection.
    private func dragPayload(for item: MailItem) -> String {
        model.selection.contains(item.id) ? model.selection.joined(separator: ",") : item.id
    }
}

struct MailRow: View {
    @Environment(AppModel.self) private var model
    let item: MailItem

    private var showsRecipients: Bool {
        [SystemLabel.sent.rawValue, SystemLabel.drafts.rawValue, SystemLabel.scheduled.rawValue].contains(model.selectedLabel)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(item.unread ? Color.accentColor : .clear)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(people)
                        .fontWeight(item.unread ? .bold : .regular)
                        .lineLimit(1)
                    if item.numMessages > 1 {
                        Text("\(item.numMessages)")
                            .font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                    Spacer()
                    Text(Self.format(item.date)).font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    if item.isDraft { Text("Draft").font(.caption.bold()).foregroundStyle(.red) }
                    Text(item.subject.isEmpty ? "(No subject)" : item.subject)
                        .font(.callout)
                        .fontWeight(item.unread ? .semibold : .regular)
                        .foregroundStyle(item.unread ? .primary : .secondary)
                        .lineLimit(1)
                    Spacer()
                    if item.hasAttachments { Image(systemName: "paperclip").font(.caption).foregroundStyle(.secondary) }
                    Button { model.toggleStar([item.id]) } label: {
                        Image(systemName: item.starred ? "star.fill" : "star")
                            .foregroundStyle(item.starred ? .yellow : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(item.starred ? "Unstar" : "Star")
                }
                let chips = item.labelIDs.compactMap { id in model.labels.first { $0.id == id } }
                if !chips.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(chips) { LabelChip(label: $0) }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var people: String {
        let list = showsRecipients ? item.recipients : item.senders
        let names = list.map(\.display)
        return names.isEmpty ? (showsRecipients ? "(No recipient)" : "(Unknown sender)") : names.joined(separator: ", ")
    }

    static func format(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        if cal.isDate(d, equalTo: .now, toGranularity: .year) { return d.formatted(.dateTime.month(.abbreviated).day()) }
        return d.formatted(date: .numeric, time: .omitted)
    }
}

struct LabelChip: View {
    let label: MailLabel
    var body: some View {
        Text(label.name)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Color(hex: label.color ?? "") ?? .gray, in: Capsule())
            .lineLimit(1)
    }
}

/// Context / toolbar menu for a set of items.
struct ItemMenu: View {
    @Environment(AppModel.self) private var model
    let ids: [String]

    var body: some View {
        let items = model.items.filter { ids.contains($0.id) }
        let anyUnread = items.contains(where: \.unread)
        let allStarred = !items.isEmpty && items.allSatisfy(\.starred)
        Button(anyUnread ? "Mark as Read" : "Mark as Unread") { model.toggleRead(ids) }
        Button(allStarred ? "Unstar" : "Star") { model.toggleStar(ids) }
        Divider()
        Button("Archive") { model.archive(ids) }
        Button("Move to Trash") { model.trash(ids) }
        Button("Move to Spam") { model.move(ids, to: SystemLabel.spam.rawValue) }
        Menu("Move to") {
            ForEach(SystemLabel.moveTargets) { l in Button(l.title) { model.move(ids, to: l.rawValue) } }
            if !model.folders.isEmpty { Divider() }
            ForEach(model.folders) { f in Button(f.name) { model.move(ids, to: f.id) } }
        }
        Menu("Label as") {
            ForEach(model.labels) { l in
                let on = !items.isEmpty && items.allSatisfy { $0.labelIDs.contains(l.id) }
                Button { model.toggleLabel(l.id, on: ids) } label: {
                    if on { Label(l.name, systemImage: "checkmark") } else { Text(l.name) }
                }
            }
            if model.labels.isEmpty { Text("No labels yet") }
        }
        if [SystemLabel.trash.rawValue, SystemLabel.spam.rawValue, SystemLabel.drafts.rawValue].contains(model.selectedLabel) {
            Divider()
            Button("Delete Permanently…", role: .destructive) { model.deletePermanently(ids) }
        }
    }
}
