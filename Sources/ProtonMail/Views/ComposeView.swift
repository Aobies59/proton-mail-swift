import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComposeAttachment: Identifiable {
    let id = UUID()
    var name: String
    var mimeType: String
    var data: Data?
    var remoteID: String?
    var keyPackets: String?
    var size: Int
}

@MainActor
@Observable
final class ComposeModel {
    let app = AppModel.shared
    let editor = EditorController()

    var fromID = ""
    var to = ""
    var cc = ""
    var bcc = ""
    var showCcBcc = false
    var subject = ""
    var attachments: [ComposeAttachment] = []

    var draftID: String?
    var parentID: String?
    var action: ProtonAPI.DraftAction?
    var dirty = false
    var busy = false
    var status = ""
    var sent = false
    var error: String?
    var ready = false

    var from: Address? { app.addresses.first { $0.id == fromID } }

    // MARK: Setup

    func setup(_ r: ComposeRequest) async {
        guard !ready else { return }
        fromID = app.defaultAddress?.id ?? ""
        let sig = signatureBlock(for: app.defaultAddress)
        switch r.kind {
        case .new:
            editor.setHTML("<div><br></div>\(sig)")
        case .mailto:
            applyMailto(r.mailto ?? "")
            editor.setHTML(editor.initialHTML + sig)
        case .reply, .replyAll, .forward:
            guard let id = r.messageID else { break }
            await prepareResponse(kind: r.kind, messageID: id)
        case .draft:
            guard let id = r.messageID else { break }
            await loadDraft(id)
        }
        ready = true
        dirty = false
        editor.onChange = { [weak self] in self?.dirty = true }
    }

    private func signatureBlock(for a: Address?) -> String {
        guard let s = a?.signature, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        return "<div><br></div><div class=\"protonmail_signature_block\">\(s)</div>"
    }

    private func applyMailto(_ s: String) {
        guard let comps = URLComponents(string: s) else { return }
        to = comps.path.removingPercentEncoding ?? comps.path
        for item in comps.queryItems ?? [] {
            switch item.name.lowercased() {
            case "subject": subject = item.value ?? ""
            case "cc": cc = item.value ?? ""; showCcBcc = true
            case "bcc": bcc = item.value ?? ""; showCcBcc = true
            case "to": to += (to.isEmpty ? "" : ", ") + (item.value ?? "")
            case "body": editor.initialHTML = HTMLUtil.textToHTML(item.value ?? "")
            default: break
            }
        }
    }

    private func loaded(_ id: String) async -> LoadedMessage? {
        if let c = app.cachedMessage(id) { return c }
        guard let meta = try? await app.api.message(id: id) else { return nil }
        return await app.loadMessage(meta)
    }

    private func prepareResponse(kind: ComposeRequest.Kind, messageID: String) async {
        guard let lm = await loaded(messageID) else { error = "Couldn't load the original message."; return }
        let m = lm.message
        let mine = Set(app.addresses.map { $0.email.lowercased() })
        if let a = app.address(for: m) { fromID = a.id }
        parentID = m.id
        let baseSubject = m.subject ?? ""
        let sig = signatureBlock(for: from)

        switch kind {
        case .reply, .replyAll:
            action = kind == .reply ? .reply : .replyAll
            subject = baseSubject.lowercased().hasPrefix("re:") ? baseSubject : "Re: \(baseSubject)"
            let fromMe = m.sender.map { mine.contains($0.address.lowercased()) } ?? false
            var toList: [EmailAddress] = fromMe ? (m.toList ?? []) : ((m.replyTos?.isEmpty == false ? m.replyTos : nil) ?? [m.sender].compactMap { $0 })
            var ccList: [EmailAddress] = []
            if kind == .replyAll {
                if !fromMe { toList += (m.toList ?? []) }
                ccList = m.cc
                toList = toList.filter { !mine.contains($0.address.lowercased()) || fromMe }
                ccList = ccList.filter { !mine.contains($0.address.lowercased()) }
            }
            to = unique(toList).map(\.full).joined(separator: ", ")
            cc = unique(ccList).map(\.full).joined(separator: ", ")
            showCcBcc = !cc.isEmpty
            let who = m.sender?.full ?? ""
            let when = m.date.formatted(date: .complete, time: .shortened)
            editor.setHTML("""
            <div><br></div>\(sig)<div><br></div>
            <div class="protonmail_quote">On \(HTMLUtil.escape(when)), \(HTMLUtil.escape(who)) wrote:<br>
            <blockquote class="protonmail_quote" type="cite">\(lm.html)</blockquote></div>
            """)
        case .forward:
            action = .forward
            subject = baseSubject.lowercased().hasPrefix("fw") ? baseSubject : "Fw: \(baseSubject)"
            let header = """
            ------- Forwarded Message -------<br>
            From: \(HTMLUtil.escape(m.sender?.full ?? ""))<br>
            Date: \(HTMLUtil.escape(m.date.formatted(date: .complete, time: .shortened)))<br>
            Subject: \(HTMLUtil.escape(baseSubject))<br>
            To: \(HTMLUtil.escape((m.toList ?? []).map(\.full).joined(separator: ", ")))<br>
            \(m.cc.isEmpty ? "" : "CC: \(HTMLUtil.escape(m.cc.map(\.full).joined(separator: ", ")))<br>")
            """
            editor.setHTML("<div><br></div>\(sig)<div><br></div><div class=\"protonmail_quote\">\(header)<br><blockquote class=\"protonmail_quote\" type=\"cite\">\(lm.html)</blockquote></div>")
            // Forward the original attachments (decrypted here, re-encrypted for the new draft).
            for a in lm.attachments where !a.inline {
                status = "Fetching attachments…"
                if let data = try? await app.data(for: a, in: m) {
                    attachments.append(ComposeAttachment(name: a.name, mimeType: a.mimeType, data: data, size: data.count))
                }
            }
            status = ""
        default: break
        }
    }

    private func unique(_ list: [EmailAddress]) -> [EmailAddress] {
        var seen = Set<String>()
        return list.filter { seen.insert($0.address.lowercased()).inserted }
    }

    private func loadDraft(_ id: String) async {
        app.invalidateCache(id)
        guard let lm = await loaded(id) else { error = "Couldn't load the draft."; return }
        let m = lm.message
        draftID = m.id
        if let a = app.address(for: m) { fromID = a.id }
        to = (m.toList ?? []).map(\.full).joined(separator: ", ")
        cc = m.cc.map(\.full).joined(separator: ", ")
        bcc = m.bcc.map(\.full).joined(separator: ", ")
        showCcBcc = !cc.isEmpty || !bcc.isEmpty
        subject = m.subject ?? ""
        editor.setHTML(lm.html)
        attachments = (m.attachments ?? []).map {
            ComposeAttachment(name: $0.name ?? "attachment", mimeType: $0.mimeType ?? "application/octet-stream",
                              data: nil, remoteID: $0.id, keyPackets: $0.keyPackets, size: $0.size ?? 0)
        }
    }

    // MARK: Recipients

    static func parse(_ s: String) -> [EmailAddress] {
        s.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" }).compactMap { raw in
            let part = raw.trimmingCharacters(in: .whitespaces)
            guard !part.isEmpty else { return nil }
            if let lt = part.lastIndex(of: "<"), let gt = part.lastIndex(of: ">"), lt < gt {
                let addr = String(part[part.index(after: lt)..<gt]).trimmingCharacters(in: .whitespaces)
                let name = String(part[..<lt]).trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                return EmailAddress(name: name.isEmpty ? nil : name, address: addr)
            }
            return EmailAddress(name: nil, address: part)
        }
    }

    var allRecipients: [EmailAddress] { Self.parse(to) + Self.parse(cc) + Self.parse(bcc) }

    func invalidRecipients() -> [String] {
        allRecipients.map(\.address).filter {
            $0.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) == nil
        }
    }

    // MARK: Attachments

    func addFiles(_ urls: [URL]) {
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { continue }
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            attachments.append(ComposeAttachment(name: url.lastPathComponent, mimeType: type, data: data, size: data.count))
            dirty = true
        }
    }

    func remove(_ a: ComposeAttachment) {
        attachments.removeAll { $0.id == a.id }
        dirty = true
        if let rid = a.remoteID { Task { try? await app.api.deleteAttachment(id: rid) } }
    }

    // MARK: Save / send

    @discardableResult
    func saveDraft() async throws -> String {
        guard let from else { throw Crypto.Failure(message: "Choose a sender address.") }
        status = "Saving…"
        let html = await editor.html()
        let addressID = from.id
        let enc = try await Task.detached { try Crypto.encryptBody(addressID: addressID, body: html) }.value
        let msg: [String: Any] = [
            "Subject": subject,
            "Sender": ["Name": from.displayName ?? "", "Address": from.email],
            "ToList": Self.parse(to).map(\.json),
            "CCList": Self.parse(cc).map(\.json),
            "BCCList": Self.parse(bcc).map(\.json),
            "Body": enc,
            "MIMEType": "text/html",
            "Unread": 0,
            "AddressID": addressID,
        ]
        let saved = try await app.api.saveDraft(id: draftID, message: msg, parentID: parentID, action: action)
        draftID = saved.id
        for i in attachments.indices where attachments[i].remoteID == nil {
            guard let data = attachments[i].data else { continue }
            status = "Uploading \(attachments[i].name)…"
            let name = attachments[i].name
            let encAtt = try await Task.detached {
                try Crypto.encryptAttachment(addressID: addressID, filename: name, data: data)
            }.value
            let up = try await app.api.uploadAttachment(messageID: saved.id, filename: name, mimeType: attachments[i].mimeType,
                                                        inline: false, contentID: nil, enc: encAtt)
            attachments[i].remoteID = up.id
            attachments[i].keyPackets = up.keyPackets ?? encAtt.keyPackets.base64EncodedString()
        }
        dirty = false
        status = "Draft saved"
        app.invalidateCache(saved.id)
        return saved.id
    }

    func send(at deliveryTime: Date? = nil) async -> Bool {
        error = nil
        let bad = invalidRecipients()
        guard bad.isEmpty else { error = "Invalid address: \(bad.joined(separator: ", "))"; return false }
        guard !allRecipients.isEmpty else { error = "Add at least one recipient."; return false }
        busy = true
        defer { busy = false }
        do {
            let id = try await saveDraft()
            guard let from else { return false }
            status = "Looking up recipient keys…"
            var recipients: [Crypto.SendRecipient] = []
            var seen = Set<String>()
            for r in allRecipients where seen.insert(r.address.lowercased()).inserted {
                let keys = try? await app.api.recipientKeys(email: r.address)
                let pub = (keys?.keys ?? []).filter { ($0.flags ?? 3) & 2 != 0 }.map(\.publicKey)
                let isInt = keys?.recipientType == 1 && !pub.isEmpty
                recipients.append(.init(email: r.address, isInternal: isInt, publicKeys: pub))
            }
            status = "Encrypting…"
            let html = await editor.html()
            let atts = attachments.compactMap { a -> (id: String, keyPackets: String)? in
                guard let id = a.remoteID, let kp = a.keyPackets else { return nil }
                return (id, kp)
            }
            let addressID = from.id
            let recs = recipients
            let packages = try await Task.detached {
                try Crypto.buildPackages(addressID: addressID, body: html, recipients: recs, attachments: atts)
            }.value
            status = deliveryTime == nil ? "Sending…" : "Scheduling…"
            try await app.api.send(draftID: id, packages: packages,
                                   deliveryTime: deliveryTime.map { Int($0.timeIntervalSince1970) })
            sent = true
            status = deliveryTime == nil ? "Sent" : "Scheduled"
            Task { await app.refreshAll() }
            return true
        } catch {
            self.error = error.localizedDescription
            status = ""
            return false
        }
    }

    func discard() async {
        if let id = draftID {
            try? await app.api.perform(.delete, ids: [id], conversations: false, contextLabel: SystemLabel.drafts.rawValue)
            await app.refreshAll()
        }
        sent = true
    }
}

struct ComposeView: View {
    let request: ComposeRequest
    @State private var model = ComposeModel()
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var importing = false
    @State private var focusedField: String?
    @State private var showSchedule = false
    @State private var scheduleDate = Calendar.current.date(byAdding: .hour, value: 1, to: .now) ?? .now

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                field("From") {
                    Picker("", selection: $model.fromID) {
                        ForEach(app.addresses.filter(\.canSend)) { a in
                            Text(a.displayName.map { $0.isEmpty ? a.email : "\($0) <\(a.email)>" } ?? a.email).tag(a.id)
                        }
                    }
                    .labelsHidden()
                    .disabled(model.attachments.contains { $0.remoteID != nil })
                }
                Divider()
                recipientField("To", text: $model.to, key: "to") {
                    Button(model.showCcBcc ? "Hide Cc/Bcc" : "Cc/Bcc") { model.showCcBcc.toggle() }
                        .buttonStyle(.borderless).font(.caption)
                }
                if model.showCcBcc {
                    Divider()
                    recipientField("Cc", text: $model.cc, key: "cc") { EmptyView() }
                    Divider()
                    recipientField("Bcc", text: $model.bcc, key: "bcc") { EmptyView() }
                }
                Divider()
                field("Subject") {
                    TextField("", text: $model.subject).textFieldStyle(.plain)
                        .onChange(of: model.subject) { _, _ in model.dirty = true }
                }
                Divider()
                EditorToolbar(controller: model.editor)
                Divider()
            }
            RichEditor(controller: model.editor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !model.attachments.isEmpty {
                Divider()
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(model.attachments) { a in
                            HStack(spacing: 4) {
                                Image(systemName: a.remoteID == nil ? "doc" : "doc.fill")
                                Text(a.name).lineLimit(1)
                                Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file))
                                    .foregroundStyle(.secondary)
                                Button { model.remove(a) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.borderless)
                            }
                            .font(.caption)
                            .padding(6)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(8)
                }
            }
            Divider()
            bottomBar
        }
        .navigationTitle(model.subject.isEmpty ? "New Message" : model.subject)
        .task {
            model.editor.onDropFiles = { [weak model] urls in model?.addFiles(urls) }
            await model.setup(request)
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in model.addFiles([url]) } }
                }
            }
            return true
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { model.addFiles(urls) }
        }
        .onDisappear {
            // Closing the window keeps unsent work as a draft, like the web client.
            if !model.sent && model.dirty { Task { try? await model.saveDraft(); await app.refreshAll() } }
        }
        .alert("Couldn't send", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private var bottomBar: some View {
        HStack {
            Button {
                Task { if await model.send() { dismiss() } }
            } label: {
                Label("Send", systemImage: "paperplane.fill").padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(model.busy || !model.ready)

            Menu {
                Button("Tomorrow at 8:00") { schedule(daysAhead: 1) }
                Button("Monday at 8:00") { scheduleMonday() }
                Button("Custom…") { showSchedule = true }
            } label: { Image(systemName: "clock") }
                .menuStyle(.borderlessButton).fixedSize().help("Schedule send")
                .disabled(model.busy || !model.ready)
                .popover(isPresented: $showSchedule) {
                    VStack {
                        DatePicker("Send at", selection: $scheduleDate, in: Date.now...)
                        Button("Schedule") { showSchedule = false; send(at: scheduleDate) }.keyboardShortcut(.defaultAction)
                    }.padding()
                }

            Button { importing = true } label: { Image(systemName: "paperclip") }
                .help("Attach files (or drop them on the window)")
            if model.busy { ProgressView().controlSize(.small) }
            Text(model.status).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Save Draft") { Task { do { try await model.saveDraft(); await app.refreshAll() } catch { model.error = error.localizedDescription } } }
                .keyboardShortcut("s")
                .disabled(model.busy)
            Button(role: .destructive) {
                Task { await model.discard(); dismiss() }
            } label: { Image(systemName: "trash") }
                .help("Discard")
        }
        .padding(10)
    }

    private func send(at date: Date) { Task { if await model.send(at: date) { dismiss() } } }

    private func schedule(daysAhead: Int) {
        let cal = Calendar.current
        let day = cal.date(byAdding: .day, value: daysAhead, to: .now)!
        send(at: cal.date(bySettingHour: 8, minute: 0, second: 0, of: day)!)
    }

    private func scheduleMonday() {
        let cal = Calendar.current
        let next = cal.nextDate(after: .now, matching: DateComponents(hour: 8, minute: 0, weekday: 2), matchingPolicy: .nextTime)!
        send(at: next)
    }

    private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary).frame(width: 60, alignment: .trailing)
            content()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func recipientField<Extra: View>(_ title: String, text: Binding<String>, key: String,
                                             @ViewBuilder extra: () -> Extra) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            field(title) {
                TextField("", text: text, prompt: Text("name@example.com, …"))
                    .textFieldStyle(.plain)
                    .onChange(of: text.wrappedValue) { _, _ in focusedField = key; model.dirty = true }
                extra()
            }
            if focusedField == key {
                let suggestions = suggest(for: text.wrappedValue)
                if !suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(suggestions) { c in
                            Button {
                                var parts = text.wrappedValue.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                                parts.removeLast()
                                let entry = (c.name?.isEmpty == false && c.name != c.email) ? "\(c.name!) <\(c.email)>" : c.email
                                parts.append((parts.isEmpty ? "" : " ") + entry)
                                text.wrappedValue = parts.joined(separator: ",") + ", "
                                focusedField = nil
                            } label: {
                                HStack {
                                    Avatar(name: c.name ?? c.email).scaleEffect(0.6).frame(width: 22, height: 22)
                                    Text(c.name ?? "").bold()
                                    Text(c.email).foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 76).padding(.vertical, 2)
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
    }

    private func suggest(for text: String) -> [ContactEmail] {
        let token = text.split(separator: ",", omittingEmptySubsequences: false).last.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        } ?? ""
        guard token.count >= 2 else { return [] }
        return Array(app.contacts.filter {
            $0.email.lowercased().contains(token) || ($0.name ?? "").lowercased().contains(token)
        }.prefix(5))
    }
}
