import SwiftUI

struct ThreadView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.selection.count > 1 {
                VStack(spacing: 14) {
                    Image(systemName: "envelope.stack").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("\(model.selection.count) selected").font(.title2)
                    HStack {
                        Button("Mark Read/Unread") { model.toggleRead(model.selectedIDs) }
                        Button("Archive") { model.archive(model.selectedIDs) }
                        Button("Trash") { model.trash(model.selectedIDs) }
                        Menu("More") { ItemMenu(ids: model.selectedIDs) }.fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.selection.isEmpty {
                ContentUnavailableView("No message selected", systemImage: "envelope.open")
            } else if model.thread.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content
            }
        }
        .toolbar {
            // The buttons always exist and are only disabled: adding and
            // removing toolbar items re-lays out the whole window, which made
            // every mail take about half a second longer to open.
            ToolbarItemGroup {
                let target = model.selection.count == 1 ? replyTarget : nil
                Button { if let target { ComposeLauncher.open(.init(kind: .reply, messageID: target)) } } label: {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                }
                .disabled(target == nil)
                Button { if let target { ComposeLauncher.open(.init(kind: .replyAll, messageID: target)) } } label: {
                    Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
                }
                .disabled(target == nil)
                Button { if let target { ComposeLauncher.open(.init(kind: .forward, messageID: target)) } } label: {
                    Label("Forward", systemImage: "arrowshape.turn.up.right")
                }
                .disabled(target == nil)
                Button { model.archive(model.selectedIDs) } label: { Label("Archive", systemImage: "archivebox") }
                    .disabled(model.selection.isEmpty)
                Button { model.trash(model.selectedIDs) } label: { Label("Trash", systemImage: "trash") }
                    .disabled(model.selection.isEmpty)
                Menu {
                    ItemMenu(ids: model.selectedIDs)
                } label: { Label("More", systemImage: "ellipsis.circle") }
                .disabled(model.selection.isEmpty)
            }
        }
    }

    private var replyTarget: String? {
        model.thread.last(where: { !$0.message.isDraft })?.message.id ?? model.thread.last?.message.id
    }

    private var content: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(model.threadSubject.isEmpty ? "(No subject)" : model.threadSubject)
                        .font(.title2.bold())
                        .textSelection(.enabled)
                    if let item = model.items.first(where: { model.selection.contains($0.id) }) {
                        let chips = item.labelIDs.compactMap { id in model.labels.first { $0.id == id } }
                        if !chips.isEmpty { HStack { ForEach(chips) { LabelChip(label: $0) } } }
                    }
                    ForEach(Array(model.thread.enumerated()), id: \.element.id) { i, lm in
                        MessageCard(loaded: lm, startExpanded: i == model.thread.count - 1 || lm.message.isUnread
                                    || model.thread.count == 1)
                            .id(lm.id)
                    }
                    if model.loadingThread && model.thread.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                }
                .padding(18)
            }
            .onChange(of: model.thread.count) { _, _ in
                if let last = model.thread.last { proxy.scrollTo(last.id, anchor: .top) }
            }
        }
    }
}

struct MessageCard: View {
    @Environment(AppModel.self) private var model
    let loaded: LoadedMessage
    @State var expanded: Bool
    @State private var height: CGFloat = 60
    @State private var allowRemote = false
    @State private var showDetails = false
    @State private var showSource = false

    init(loaded: LoadedMessage, startExpanded: Bool) {
        self.loaded = loaded
        _expanded = State(initialValue: startExpanded)
    }

    private var m: Message { loaded.message }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } }
            if expanded {
                Divider()
                if let err = loaded.error {
                    Label("Couldn't decrypt this message: \(err)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).padding(12)
                } else {
                    if m.isPhishing {
                        banner("This message looks like phishing. Be careful with links and attachments.", color: .red)
                    }
                    if !(allowRemote || model.loadRemoteContent) && loaded.hasRemoteContent {
                        HStack {
                            Image(systemName: "photo.badge.exclamationmark")
                            Text("Remote content was blocked to protect your privacy.").font(.callout)
                            Spacer()
                            Button("Load") { allowRemote = true }.controlSize(.small)
                        }
                        .padding(8)
                        .background(Color.yellow.opacity(0.15))
                    }
                    MessageWebView(html: loaded.html, allowRemote: allowRemote || model.loadRemoteContent, height: $height)
                        .frame(height: max(height, 40))
                    let files = loaded.attachments.filter { !$0.inline }
                    if !files.isEmpty {
                        Divider()
                        AttachmentStrip(attachments: files, message: m)
                    }
                    if m.isDraft {
                        Divider()
                        Button("Edit draft") { ComposeLauncher.open(.init(kind: .draft, messageID: m.id)) }.padding(10)
                    }
                }
            }
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
        .sheet(isPresented: $showSource) { SourceView(loaded: loaded) }
    }

    private func banner(_ text: String, color: Color) -> some View {
        Label(text, systemImage: "exclamationmark.shield").font(.callout)
            .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(color.opacity(0.15))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Avatar(name: m.sender?.display ?? "?")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(m.sender?.display ?? "Unknown").fontWeight(.semibold)
                    if let addr = m.sender?.address, addr != m.sender?.display {
                        Text("<\(addr)>").foregroundStyle(.secondary).lineLimit(1)
                    }
                    encryptionIcon
                }
                if expanded {
                    recipientsLine
                } else {
                    Text(loaded.text.replacingOccurrences(of: "\n", with: " ").prefix(140))
                        .foregroundStyle(.secondary).lineLimit(1).font(.callout)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(m.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 2) {
                    if (m.numAttachments ?? 0) > 0 { Image(systemName: "paperclip").foregroundStyle(.secondary) }
                    if m.isReplied || m.isRepliedAll { Image(systemName: "arrowshape.turn.up.left").foregroundStyle(.secondary) }
                    if m.isForwarded { Image(systemName: "arrowshape.turn.up.right").foregroundStyle(.secondary) }
                    if expanded { actionsMenu }
                }
                .font(.caption)
            }
        }
        .padding(12)
    }

    private var encryptionIcon: some View {
        let e2e = m.isE2E || m.isInternal
        return Image(systemName: e2e ? "lock.fill" : "lock")
            .font(.caption)
            .foregroundStyle(e2e ? .purple : .secondary)
            .help(e2e ? "End-to-end encrypted" : "Stored with zero-access encryption")
    }

    @ViewBuilder private var recipientsLine: some View {
        let to = (m.toList ?? []).map(\.display).joined(separator: ", ")
        Text("to \(to.isEmpty ? "undisclosed recipients" : to)")
            .font(.callout).foregroundStyle(.secondary)
            .lineLimit(showDetails ? nil : 1)
            .onTapGesture { showDetails.toggle() }
        if showDetails {
            VStack(alignment: .leading, spacing: 2) {
                detail("From", [m.sender].compactMap { $0 })
                detail("To", m.toList ?? [])
                detail("Cc", m.cc)
                detail("Bcc", m.bcc)
                detail("Reply-To", m.replyTos ?? [])
                Text("Date: \(m.date.formatted(date: .complete, time: .standard))")
            }
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    @ViewBuilder private func detail(_ title: String, _ list: [EmailAddress]) -> some View {
        if !list.isEmpty { Text("\(title): \(list.map(\.full).joined(separator: ", "))") }
    }

    private var actionsMenu: some View {
        Menu {
            Button("Reply") { ComposeLauncher.open(.init(kind: .reply, messageID: m.id)) }
            Button("Reply All") { ComposeLauncher.open(.init(kind: .replyAll, messageID: m.id)) }
            Button("Forward") { ComposeLauncher.open(.init(kind: .forward, messageID: m.id)) }
            Divider()
            Button("Mark as Unread") {
                Task { await model.perform(.unread, on: [m.id], optimistic: false); await model.reloadList(keepSelection: true) }
            }
            .disabled(model.conversationMode) // conversation mode: use the list action
            Button(showDetails ? "Hide Details" : "Show Details") { showDetails.toggle() }
            Button("View Headers and Source") { showSource = true }
            Button("Print…") { printMessage() }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func printMessage() {
        let attr = (try? NSAttributedString(data: Data(HTMLUtil.document(body: loaded.html).utf8),
                                            options: [.documentType: NSAttributedString.DocumentType.html,
                                                      .characterEncoding: String.Encoding.utf8.rawValue],
                                            documentAttributes: nil)) ?? NSAttributedString(string: loaded.text)
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 540, height: 800))
        tv.textStorage?.setAttributedString(attr)
        NSPrintOperation(view: tv).run()
    }
}

struct Avatar: View {
    let name: String
    var body: some View {
        let initial = name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"
        let hue = Double(abs(name.hashValue) % 360) / 360
        Text(initial)
            .font(.headline).foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(Color(hue: hue, saturation: 0.45, brightness: 0.7), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct AttachmentStrip: View {
    @Environment(AppModel.self) private var model
    let attachments: [DisplayAttachment]
    let message: Message

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(attachments.count) attachment\(attachments.count == 1 ? "" : "s")")
                .font(.caption.bold()).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(attachments) { a in
                        HStack(spacing: 6) {
                            Image(systemName: icon(a.mimeType)).foregroundStyle(.secondary)
                            VStack(alignment: .leading) {
                                Text(a.name).lineLimit(1).font(.callout)
                                Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Button { model.openAttachment(a, in: message) } label: { Image(systemName: "eye") }
                                .buttonStyle(.borderless).help("Open")
                            Button { model.saveAttachment(a, in: message) } label: { Image(systemName: "arrow.down.circle") }
                                .buttonStyle(.borderless).help("Download")
                        }
                        .padding(8)
                        .frame(maxWidth: 260)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
        .padding(12)
    }

    private func icon(_ mime: String) -> String {
        if mime.hasPrefix("image/") { return "photo" }
        if mime == "application/pdf" { return "doc.richtext" }
        if mime.hasPrefix("video/") { return "film" }
        if mime.hasPrefix("audio/") { return "waveform" }
        if mime.contains("zip") || mime.contains("compressed") { return "doc.zipper" }
        return "doc"
    }
}

struct SourceView: View {
    let loaded: LoadedMessage
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Headers and decrypted source").font(.headline)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(source, forType: .string)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            ScrollView {
                Text(source).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .frame(width: 720, height: 560)
    }
    private var source: String { (loaded.message.header ?? "") + "\n" + (loaded.html.isEmpty ? loaded.text : loaded.html) }
}
