import AppKit
import Foundation
import Observation
import UserNotifications

/// Decrypted message, ready to display.
struct LoadedMessage: Identifiable {
    var message: Message
    var html: String          // sanitized-for-display HTML (cid: images inlined)
    var text: String          // plain-text part, if the mail had one
    var attachments: [DisplayAttachment]
    /// Worked out once off the main thread: the check is slow on big mails.
    var hasRemoteContent = false
    var error: String?
    var id: String { message.id }
}

struct DisplayAttachment: Identifiable, Hashable {
    let id: String
    let name: String
    let size: Int
    let mimeType: String
    let inline: Bool
    /// Remote attachment (needs download + decrypt) or already-decrypted MIME part.
    let remote: Attachment?
    let localData: Data?
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    enum Phase { case launching, loggedOut, needsTOTP, needsMailboxPassword, ready }

    // Session
    var phase: Phase = .launching
    var user: User?
    var addresses: [Address] = []
    var api = ProtonAPI()
    private var stored: StoredSession?
    private var pendingPassword = ""
    private var pendingAuth: AuthResponse?

    // Folders & counts
    var folders: [MailLabel] = []
    var labels: [MailLabel] = []
    var counts: [String: (total: Int, unread: Int)] = [:]
    var contacts: [ContactEmail] = []

    // List
    var selectedLabel: String = SystemLabel.inbox.rawValue { didSet { if oldValue != selectedLabel { resetList() } } }
    var items: [MailItem] = []
    var total = 0
    var page = 0
    var loadingList = false
    var searchText = ""
    var unreadOnly = false { didSet { resetList() } }
    var attachmentsOnly = false { didSet { resetList() } }
    var sortAscending = false { didSet { resetList() } }
    var selection: Set<String> = []
    /// Row the list should scroll to after keyboard navigation.
    var scrollTarget: String?

    // Detail
    var thread: [LoadedMessage] = []
    var threadSubject = ""
    var loadingThread = false
    private var threadTask: Task<Void, Never>?

    // Status
    var errorMessage: String?
    var isRefreshing = false

    // Preferences
    var conversationMode: Bool = UserDefaults.standard.object(forKey: "conversationMode") as? Bool ?? true {
        didSet { UserDefaults.standard.set(conversationMode, forKey: "conversationMode"); resetList() }
    }
    var loadRemoteContent: Bool = UserDefaults.standard.bool(forKey: "loadRemoteContent") {
        didSet { UserDefaults.standard.set(loadRemoteContent, forKey: "loadRemoteContent") }
    }
    var notificationsEnabled: Bool = UserDefaults.standard.object(forKey: "notifications") as? Bool ?? true {
        didSet { UserDefaults.standard.set(notificationsEnabled, forKey: "notifications") }
    }
    /// Keep running in the menu bar when the last window closes.
    var menuBarEnabled: Bool = UserDefaults.standard.object(forKey: "menuBarEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(menuBarEnabled, forKey: "menuBarEnabled") }
    }
    /// The newest mail notified while running, shown in the menu bar menu.
    var recentMail: [RecentMail] = []
    /// Row to select once the list that contains it has loaded.
    private var pendingReveal: String?
    /// Keeps macOS from napping the app (and its mail checks) while it sits in the menu bar.
    private var backgroundActivity: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    var inboxUnread: Int { counts[SystemLabel.inbox.rawValue]?.1 ?? 0 }

    var pollInterval: Double = UserDefaults.standard.object(forKey: "pollInterval") as? Double ?? 30 {
        didSet { UserDefaults.standard.set(pollInterval, forKey: "pollInterval") }
    }
    var markReadOnOpen: Bool = UserDefaults.standard.object(forKey: "markReadOnOpen") as? Bool ?? true {
        didSet { UserDefaults.standard.set(markReadOnOpen, forKey: "markReadOnOpen") }
    }

    private var eventID: String?
    private var eventTask: Task<Void, Never>?
    private var knownNotified = Set<String>()
    private var bodyCache: [String: LoadedMessage] = [:]

    // Disk cache + background prefetch (see MailCache).
    private(set) var cache: MailCache?
    private var prefetchTask: Task<Void, Never>?
    private var prefetched = Set<String>()
    static let prefetchGroupSize = 10

    // MARK: - Launch / login

    func start() async {
        await api.setTokenObserver { tokens in
            Task { @MainActor in AppModel.shared.tokensChanged(tokens) }
        }
        guard let s = Keychain.load() else { phase = .loggedOut; return }
        stored = s
        await api.setTokens(.init(uid: s.uid, accessToken: s.accessToken, refreshToken: s.refreshToken))
        do {
            try await unlockAndLoad(passphrases: s.keyPassphrases)
        } catch APIError.sessionExpired {
            await logout()
        } catch {
            errorMessage = error.localizedDescription
            // Keep the session: probably offline. Allow retry from the login screen.
            phase = .loggedOut
        }
    }

    private func tokensChanged(_ t: ProtonAPI.Tokens?) {
        guard var s = stored else { return }
        guard let t else { Keychain.delete(); phase = .loggedOut; return }
        s.uid = t.uid; s.accessToken = t.accessToken; s.refreshToken = t.refreshToken
        stored = s
        Keychain.save(s)
    }

    /// Step 1: SRP login. Throws `.humanVerification` when Proton wants a CAPTCHA.
    func login(username: String, password: String, hv: ProtonAPI.HVToken? = nil) async throws {
        let info = try await api.authInfo(username: username, hv: hv)
        let proofs = try await Task.detached { try Crypto.srpProofs(username: username, password: password, info: info) }.value
        let auth = try await api.auth(username: username, proofs: proofs, srpSession: info.session, hv: hv)
        guard Data(base64Encoded: auth.serverProof) == Data(base64Encoded: proofs.expectedServerProof) else {
            throw Crypto.Failure(message: "Server proof mismatch: refusing to continue.")
        }
        await api.setTokens(.init(uid: auth.uid, accessToken: auth.accessToken, refreshToken: auth.refreshToken))
        pendingAuth = auth
        pendingPassword = password
        stored = StoredSession(uid: auth.uid, accessToken: auth.accessToken, refreshToken: auth.refreshToken,
                               username: username, keyPassphrases: [:])
        if let tfa = auth.twoFA, tfa.enabled != 0 {
            guard (tfa.enabled & 1) != 0 || tfa.totp == 1 else {
                throw Crypto.Failure(message: "This account only has a security key (FIDO2) as second factor. Add an authenticator app (TOTP) in Proton's settings to use this client.")
            }
            phase = .needsTOTP
            return
        }
        try await afterSecondFactor()
    }

    func submitTOTP(_ code: String) async throws {
        try await api.submitTOTP(code.trimmingCharacters(in: .whitespaces))
        try await afterSecondFactor()
    }

    private func afterSecondFactor() async throws {
        if pendingAuth?.passwordMode == 2 {
            phase = .needsMailboxPassword
            return
        }
        try await deriveKeysAndLoad(mailboxPassword: pendingPassword)
    }

    func submitMailboxPassword(_ pw: String) async throws {
        try await deriveKeysAndLoad(mailboxPassword: pw)
    }

    private func deriveKeysAndLoad(mailboxPassword: String) async throws {
        let user = try await api.user()
        let salts = try await api.keySalts()
        var passphrases: [String: String] = [:]
        for key in user.keys {
            let salt = salts.first { $0.id == key.id }?.keySalt
            passphrases[key.id] = try await Task.detached {
                try Crypto.keyPassphrase(password: mailboxPassword, salt: salt)
            }.value
        }
        pendingPassword = ""
        try await unlockAndLoad(passphrases: passphrases, user: user)
        stored?.keyPassphrases = passphrases
        if let s = stored { Keychain.save(s) }
    }

    private func unlockAndLoad(passphrases: [String: String], user preloaded: User? = nil) async throws {
        let user: User
        if let preloaded { user = preloaded } else { user = try await api.user() }
        let addrs = try await api.addresses()
        _ = try await Task.detached { try Crypto.unlock(user: user, addresses: addrs, passphrases: passphrases) }.value
        self.user = user
        self.addresses = addrs.sorted { ($0.order ?? 0) < ($1.order ?? 0) }
        let c = MailCache(userID: user.id)
        cache = c
        Task.detached(priority: .background) { await c.prune() }
        phase = .ready
        requestNotificationPermission()
        await refreshAll()
        startEventLoop()
        Task { contacts = (try? await api.contactEmails()) ?? [] }
    }

    func logout() async {
        eventTask?.cancel()
        if let backgroundActivity { ProcessInfo.processInfo.endActivity(backgroundActivity) }
        backgroundActivity = nil
        recentMail = []
        prefetchTask?.cancel()
        await cache?.clearAll()
        Keychain.deleteData(account: "cachekey")
        cache = nil
        prefetched = []
        await api.logout()
        await api.setTokens(nil)
        Crypto.lock()
        Keychain.delete()
        stored = nil
        user = nil; addresses = []; items = []; thread = []; folders = []; labels = []; counts = [:]
        bodyCache = [:]; selection = []
        NSApp.dockTile.badgeLabel = nil
        phase = .loggedOut
    }

    // MARK: - Loading

    /// ⌘R / Refresh / Check for New Mail: pull new events (so new mail also
    /// notifies), then reload counts, folders and the current list.
    func checkForNewMail() async {
        await pollEvents()
        await refreshAll()
    }

    func refreshAll() async {
        isRefreshing = true
        defer { isRefreshing = false }
        async let f = try? api.labels(type: 3)
        async let l = try? api.labels(type: 1)
        async let c = try? api.counts(conversations: conversationMode)
        folders = await f ?? folders
        labels = await l ?? labels
        if let cs = await c { applyCounts(cs) }
        await reloadList(keepSelection: true)
    }

    private func applyCounts(_ cs: [LabelCount]) {
        var d: [String: (Int, Int)] = [:]
        for c in cs { d[c.labelID] = (c.total ?? 0, c.unread ?? 0) }
        counts = d
        let inbox = d[SystemLabel.inbox.rawValue]?.1 ?? 0
        NSApp.dockTile.badgeLabel = inbox > 0 ? "\(inbox)" : nil
    }

    private func resetList() {
        guard phase == .ready else { return }
        selection = []
        thread = []
        items = []
        total = 0
        prefetchTask?.cancel()
        Task { await reloadList(keepSelection: false) }
    }

    private var query: ProtonAPI.ListQuery {
        var q = ProtonAPI.ListQuery(labelID: searchText.isEmpty ? selectedLabel : (selectedLabel == SystemLabel.inbox.rawValue ? SystemLabel.allMail.rawValue : selectedLabel))
        q.keyword = searchText.isEmpty ? nil : searchText
        q.unreadOnly = unreadOnly
        q.attachmentsOnly = attachmentsOnly
        q.ascending = sortAscending
        return q
    }

    func search() { resetList() }

    /// Lists are cached only for the plain folder view (no search / filters).
    private var listCacheKey: String? {
        guard searchText.isEmpty, !unreadOnly, !attachmentsOnly else { return nil }
        return "\(conversationMode ? "c" : "m")|\(selectedLabel)|\(sortAscending)"
    }

    func reloadList(keepSelection: Bool) async {
        loadingList = true
        defer { loadingList = false }
        let cacheKey = listCacheKey
        if items.isEmpty, let cacheKey, let cached = await cache?.get(CachedList.self, .list, cacheKey),
           listCacheKey == cacheKey {
            items = cached.items
            total = cached.total
        }
        do {
            var q = query
            // Reload as many items as are on screen so paging survives refreshes.
            q.pageSize = max(50, min(150, items.count))
            let (newItems, t) = try await fetch(q)
            // The user may have switched folder while this was loading.
            guard listCacheKey == cacheKey, q.labelID == query.labelID else { return }
            items = newItems
            total = t
            if let cacheKey { await cache?.put(CachedList(items: Array(newItems.prefix(50)), total: t), .list, cacheKey) }
            schedulePrefetch()
            page = (newItems.count - 1) / 50
            if !keepSelection { selection = [] }
            else { selection = selection.filter { id in newItems.contains { $0.id == id } } }
            if let target = pendingReveal {
                pendingReveal = nil
                if newItems.contains(where: { $0.id == target }) {
                    selection = [target]
                    scrollTarget = target
                }
            }
        } catch {
            report(error)
        }
    }

    func loadMore() async {
        guard !loadingList, items.count < total else { return }
        loadingList = true
        defer { loadingList = false }
        var q = query
        q.page = items.count / 50
        do {
            let (more, t) = try await fetch(q)
            let existing = Set(items.map(\.id))
            items += more.filter { !existing.contains($0.id) }
            total = t
            schedulePrefetch()
        } catch { report(error) }
    }

    private func fetch(_ q: ProtonAPI.ListQuery) async throws -> ([MailItem], Int) {
        if conversationMode {
            let (cs, t) = try await api.conversations(q)
            return (cs.map { MailItem(conversation: $0, labelID: q.labelID) }, t)
        } else {
            let (ms, t) = try await api.messages(q)
            return (ms.map { MailItem(message: $0) }, t)
        }
    }

    // MARK: - Thread / detail

    func selectionChanged() {
        threadTask?.cancel()
        guard selection.count == 1, let id = selection.first, let item = items.first(where: { $0.id == id }) else {
            thread = []
            return
        }
        threadTask = Task { await openThread(item) }
        if let i = items.firstIndex(where: { $0.id == id }) { schedulePrefetch(from: i + 1) }
    }

    private func openThread(_ item: MailItem) async {
        loadingThread = true
        defer { loadingThread = false }
        do {
            // 1. Show whatever is cached right away.
            var shownIDs: [String] = []
            let cm = await cachedMetas(for: item)
            if cm == nil {
                // Nothing cached: show the spinner while it downloads.
                threadSubject = item.subject
                thread = []
            }
            if let cached = cm {
                let visible = visibleThread(cached)
                let all = await loadAll(visible)
                if Task.isCancelled { return }
                // Swap straight from the old thread to the new one: blanking it
                // first tore down and rebuilt every view for nothing.
                threadSubject = item.subject
                thread = all
                shownIDs = visible.map(\.id)
                if Task.isCancelled { return }
            }
            // 2. Refresh the thread from the server; redraw only if it changed.
            let fresh = visibleThread(try await fetchMetas(for: item))
            if Task.isCancelled { return }
            if fresh.map(\.id) != shownIDs || thread.isEmpty {
                let loaded = await loadAll(fresh)
                if Task.isCancelled { return }
                thread = loaded
            } else {
                // Same messages: just refresh flags/labels.
                for i in thread.indices { if let m = fresh.first(where: { $0.id == thread[i].id }) { thread[i].message.unread = m.unread; thread[i].message.labelIDs = m.labelIDs } }
            }
            if item.unread, markReadOnOpen {
                await perform(.read, on: [item.id], optimistic: true)
            }
        } catch {
            if !Task.isCancelled && thread.isEmpty { report(error) }
        }
    }

    private func visibleThread(_ metas: [Message]) -> [Message] {
        var m = metas.sorted { $0.time < $1.time }
        // In folders other than trash, hide trashed messages of the thread like the web client.
        if selectedLabel != SystemLabel.trash.rawValue {
            let visible = m.filter { !($0.labelIDs ?? []).contains(SystemLabel.trash.rawValue) }
            if !visible.isEmpty { m = visible }
        }
        return m
    }

    /// Loads a thread's messages in parallel, keeping their order.
    private func loadAll(_ metas: [Message]) async -> [LoadedMessage] {
        await withTaskGroup(of: (Int, LoadedMessage).self) { group in
            for (i, m) in metas.enumerated() { group.addTask { (i, await self.loadMessage(m)) } }
            var out = [LoadedMessage?](repeating: nil, count: metas.count)
            for await (i, lm) in group { out[i] = lm }
            return out.compactMap { $0 }
        }
    }

    /// Thread metadata from the disk cache, if still valid for this list row.
    private func cachedMetas(for item: MailItem) async -> [Message]? {
        if item.isConversation {
            guard let c = await cache?.get(CachedConversation.self, .conv, item.id),
                  c.numMessages == item.numMessages else { return nil }
            return c.messages
        }
        guard var m = await cache?.get(Message.self, .msg, item.id) else { return nil }
        m.unread = item.unread ? 1 : 0
        m.labelIDs = item.labelIDs
        return [m]
    }

    private func fetchMetas(for item: MailItem) async throws -> [Message] {
        if item.isConversation {
            let metas = try await api.conversation(id: item.id).1
            await cache?.put(CachedConversation(numMessages: metas.count, messages: metas), .conv, item.id)
            return metas
        }
        let m = try await api.message(id: item.id)
        if !m.isDraft { await cache?.put(m, .msg, m.id) }
        return [m]
    }

    // MARK: - Prefetch (groups of 10)

    /// Walks the loaded list from `from` (then wraps around) and downloads and
    /// decrypts items ten at a time, so opening them later is instant.
    /// Restarting is cheap: already prefetched rows are skipped.
    func schedulePrefetch(from start: Int = 0) {
        guard phase == .ready, cache != nil else { return }
        prefetchTask?.cancel()
        let list = items
        guard !list.isEmpty else { return }
        let s = min(max(start, 0), list.count)
        let order = Array(list[s...]) + Array(list[..<s])
        prefetchTask = Task { [weak self] in
            let n = AppModel.prefetchGroupSize
            for g in stride(from: 0, to: order.count, by: n) {
                guard let self, !Task.isCancelled else { return }
                let group = order[g..<min(g + n, order.count)].filter { !self.prefetched.contains(Self.prefetchKey($0)) }
                if group.isEmpty { continue }
                let started = Date()
                await withTaskGroup(of: Void.self) { tg in
                    for item in group { tg.addTask { await self.prefetch(item) } }
                }
                apiLog.debug("prefetch group of \(group.count, privacy: .public) done in \(Int(Date().timeIntervalSince(started) * 1000), privacy: .public) ms")
            }
            apiLog.debug("prefetch pass over \(order.count, privacy: .public) items complete")
        }
    }

    private static func prefetchKey(_ i: MailItem) -> String { "\(i.id)#\(i.numMessages)" }

    private func prefetch(_ item: MailItem) async {
        if Task.isCancelled { return }
        do {
            let metas: [Message]
            if let cached = await cachedMetas(for: item) { metas = cached }
            else { metas = try await fetchMetas(for: item) }
            for m in visibleThread(metas) {
                if Task.isCancelled { return }
                let lm = await loadMessage(m)
                if let e = lm.error { apiLog.notice("prefetch body failed: \(e, privacy: .public)"); return }
            }
            prefetched.insert(Self.prefetchKey(item))
            apiLog.debug("prefetched \(item.numMessages) msg(s)")
        } catch {
            apiLog.notice("prefetch failed: \(error.localizedDescription, privacy: .public)")
            // Network hiccup: it will be retried on the next pass.
        }
    }

    /// Downloads (if needed) and decrypts one message.
    func loadMessage(_ meta: Message) async -> LoadedMessage {
        if var cached = bodyCache[meta.id] {
            cached.message.unread = meta.unread
            cached.message.labelIDs = meta.labelIDs ?? cached.message.labelIDs
            return cached
        }
        do {
            var full: Message
            if meta.body != nil {
                full = meta
            } else if let disk = await cache?.get(Message.self, .msg, meta.id), !meta.isDraft {
                full = disk
                full.unread = meta.unread
                full.labelIDs = meta.labelIDs ?? disk.labelIDs
            } else {
                full = try await api.message(id: meta.id)
                if !full.isDraft { await cache?.put(full, .msg, full.id) }
            }
            let addressID = full.addressID ?? ""
            let body = full.body ?? ""
            let mime = full.mimeType ?? "text/html"
            let remoteAtts = full.attachments ?? []
            // Decrypting, parsing and inlining images can take a while on big
            // mails: keep all of it off the main thread so the UI never stalls.
            let (decHTML, decText, atts) = try await Task.detached(priority: .userInitiated) {
                let dec = try Crypto.decryptMessage(addressID: addressID, body: body, mimeType: mime)
                var atts: [DisplayAttachment] = remoteAtts.map {
                    DisplayAttachment(id: $0.id, name: $0.name ?? "attachment", size: $0.size ?? 0,
                                      mimeType: $0.mimeType ?? "application/octet-stream",
                                      inline: $0.isInline && $0.contentID != nil, remote: $0, localData: nil)
                }
                atts += dec.mimeAttachments.map {
                    DisplayAttachment(id: $0.id.uuidString, name: $0.name, size: $0.data.count, mimeType: $0.mimeType,
                                      inline: $0.inline && !$0.contentID.isEmpty, remote: nil, localData: $0.data)
                }
                var html = dec.html.isEmpty ? HTMLUtil.textToHTML(dec.text) : dec.html
                if html.contains("cid:") {
                    for a in dec.mimeAttachments where !a.contentID.isEmpty {
                        html = html.replacingOccurrences(of: "cid:\(a.contentID)",
                            with: "data:\(a.mimeType);base64,\(a.data.base64EncodedString())")
                    }
                }
                return (html, dec.text, atts)
            }.value
            // Inline cid: images stored as Proton attachments, as the web client does.
            var replacements: [(String, String)] = []
            if decHTML.contains("cid:") {
                for a in remoteAtts {
                    guard let cid = a.contentID, decHTML.contains("cid:\(cid)"),
                          let data = try? await attachmentData(a, addressID: addressID) else { continue }
                    replacements.append(("cid:\(cid)", "data:\(a.mimeType ?? "image/png");base64,\(data.base64EncodedString())"))
                }
            }
            let (html, hasRemote, text) = await Task.detached(priority: .userInitiated) {
                var h = decHTML
                for (from, to) in replacements { h = h.replacingOccurrences(of: from, with: to) }
                return (h, HTMLUtil.hasRemoteContent(h), decText.isEmpty ? HTMLUtil.quickText(h) : decText)
            }.value
            var lm = LoadedMessage(message: full, html: html, text: text, attachments: atts, error: nil)
            lm.hasRemoteContent = hasRemote
            if !full.isDraft { bodyCache[meta.id] = lm }
            return lm
        } catch {
            return LoadedMessage(message: meta, html: "", text: "", attachments: [], error: error.localizedDescription)
        }
    }

    func attachmentData(_ a: Attachment, addressID: String) async throws -> Data {
        if let d = await cache?.data(.att, a.id) { return d }
        let raw = try await api.attachmentData(id: a.id)
        let kp = a.keyPackets ?? ""
        let plain = try await Task.detached {
            try Crypto.decryptAttachment(addressID: addressID, keyPackets: kp, data: raw)
        }.value
        if plain.count <= MailCache.maxAttachmentBytes { await cache?.store(plain, .att, a.id) }
        return plain
    }

    func data(for att: DisplayAttachment, in message: Message) async throws -> Data {
        if let d = att.localData { return d }
        guard let r = att.remote else { throw APIError.invalidResponse }
        return try await attachmentData(r, addressID: message.addressID ?? "")
    }

    func saveAttachment(_ att: DisplayAttachment, in message: Message) {
        Task {
            do {
                let data = try await data(for: att, in: message)
                let panel = NSSavePanel()
                panel.nameFieldStringValue = att.name
                if panel.runModal() == .OK, let url = panel.url { try data.write(to: url) }
            } catch { report(error) }
        }
    }

    func openAttachment(_ att: DisplayAttachment, in message: Message) {
        Task {
            do {
                let data = try await data(for: att, in: message)
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ProtonMailSwift/\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(att.name.replacingOccurrences(of: "/", with: "_"))
                try data.write(to: url)
                NSWorkspace.shared.open(url)
            } catch { report(error) }
        }
    }

    // MARK: - Actions

    var contextIsConversation: Bool { conversationMode }

    func perform(_ action: ProtonAPI.Action, on ids: [String], optimistic: Bool = true) async {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        if optimistic {
            for i in items.indices where idSet.contains(items[i].id) {
                switch action {
                case .read: items[i].unread = false
                case .unread: items[i].unread = true
                case .label(let l): if !items[i].labelIDs.contains(l) { items[i].labelIDs.append(l) }
                case .unlabel(let l): items[i].labelIDs.removeAll { $0 == l }
                case .delete: break
                }
            }
            // Moving out of the current folder removes the rows right away.
            if case .label(let l) = action, isLocation(l), l != selectedLabel { removeFromList(idSet) }
            if case .delete = action { removeFromList(idSet) }
        }
        do {
            try await api.perform(action, ids: ids, conversations: conversationMode, contextLabel: selectedLabel)
            if case .unread = action { for id in ids { bodyCache[id] = nil } }
            if let c = try? await api.counts(conversations: conversationMode) { applyCounts(c) }
        } catch {
            report(error)
            await reloadList(keepSelection: true)
        }
    }

    private func removeFromList(_ ids: Set<String>) {
        items.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        if selection.isEmpty { thread = [] }
        total = max(0, total - ids.count)
    }

    func isLocation(_ id: String) -> Bool {
        SystemLabel.moveTargets.map(\.rawValue).contains(id) || folders.contains { $0.id == id }
    }

    var selectedIDs: [String] { Array(selection) }
    var selectedItems: [MailItem] { items.filter { selection.contains($0.id) } }

    func move(_ ids: [String], to folder: String) { Task { await perform(.label(folder), on: ids) } }
    func archive(_ ids: [String]) { move(ids, to: SystemLabel.archive.rawValue) }
    func trash(_ ids: [String]) {
        if selectedLabel == SystemLabel.trash.rawValue || selectedLabel == SystemLabel.spam.rawValue
            || selectedLabel == SystemLabel.drafts.rawValue {
            deletePermanently(ids)
        } else {
            move(ids, to: SystemLabel.trash.rawValue)
        }
    }
    func deletePermanently(_ ids: [String]) {
        let alert = NSAlert()
        alert.messageText = "Delete \(ids.count == 1 ? "this item" : "\(ids.count) items") permanently?"
        alert.informativeText = "This can't be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await perform(.delete, on: ids) }
    }
    func toggleStar(_ ids: [String]) {
        let allStarred = items.filter { ids.contains($0.id) }.allSatisfy(\.starred)
        Task { await perform(allStarred ? .unlabel(SystemLabel.starred.rawValue) : .label(SystemLabel.starred.rawValue), on: ids) }
    }
    func toggleRead(_ ids: [String]) {
        let anyUnread = items.filter { ids.contains($0.id) }.contains(where: \.unread)
        Task { await perform(anyUnread ? .read : .unread, on: ids) }
    }
    // MARK: - Single-key shortcuts (Esc, J, K, D, S)

    /// Esc: close the open mail.
    func closeMail() { selection = [] }

    /// J (+1) / K (-1): open the next or previous mail in the list.
    func selectAdjacent(_ offset: Int) {
        guard !items.isEmpty else { return }
        let indices = items.indices.filter { selection.contains(items[$0].id) }
        let target: Int
        if indices.isEmpty {
            target = offset > 0 ? 0 : items.count - 1
        } else {
            target = offset > 0 ? min(indices.max()! + 1, items.count - 1) : max(indices.min()! - 1, 0)
        }
        let id = items[target].id
        if selection != [id] { selection = [id] }
        scrollTarget = id
        if target >= items.count - 3 { Task { await loadMore() } }
    }

    /// D: archive the selected mail and open the next one.
    func archiveAndAdvance() {
        let ids = selectedIDs
        guard !ids.isEmpty, selectedLabel != SystemLabel.archive.rawValue else { return }
        let set = Set(ids)
        let indices = items.indices.filter { set.contains(items[$0].id) }
        // The next mail below the selection, or the one above if it was the last.
        let next = items[(indices.max()! + 1)...].first { !set.contains($0.id) }
            ?? items[..<indices.min()!].last { !set.contains($0.id) }
        archive(ids)
        if let next {
            selection = [next.id]
            scrollTarget = next.id
        } else {
            selection = []
        }
    }

    /// S: toggle read / unread on the selected mail.
    func toggleReadSelected() {
        guard !selection.isEmpty else { return }
        toggleRead(selectedIDs)
    }

    func toggleLabel(_ labelID: String, on ids: [String]) {
        let all = items.filter { ids.contains($0.id) }.allSatisfy { $0.labelIDs.contains(labelID) }
        Task { await perform(all ? .unlabel(labelID) : .label(labelID), on: ids) }
    }

    func emptyCurrentFolder() {
        let alert = NSAlert()
        alert.messageText = "Empty \(labelName(selectedLabel))?"
        alert.informativeText = "All messages in this folder will be deleted permanently. This can't be undone."
        alert.addButton(withTitle: "Empty")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do { try await api.emptyFolder(selectedLabel); await refreshAll() } catch { report(error) }
        }
    }

    // MARK: - Labels & folders

    func labelName(_ id: String) -> String {
        if let s = SystemLabel(rawValue: id) { return s.title }
        return (folders + labels).first { $0.id == id }?.name ?? id
    }
    func label(_ id: String) -> MailLabel? { (folders + labels).first { $0.id == id } }

    func createLabel(name: String, color: String, folder: Bool, parentID: String?) async {
        do { try await api.createLabel(name: name, color: color, type: folder ? 3 : 1, parentID: parentID); await refreshAll() }
        catch { report(error) }
    }
    func updateLabel(_ l: MailLabel) async {
        do { try await api.updateLabel(l); await refreshAll() } catch { report(error) }
    }
    func deleteLabel(_ l: MailLabel) async {
        let alert = NSAlert()
        alert.messageText = "Delete \(l.isFolder ? "folder" : "label") “\(l.name)”?"
        alert.informativeText = l.isFolder ? "Messages in it are moved to the inbox." : "Messages keep their other labels."
        alert.addButton(withTitle: "Delete"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try await api.deleteLabel(id: l.id)
            if selectedLabel == l.id { selectedLabel = SystemLabel.inbox.rawValue }
            await refreshAll()
        } catch { report(error) }
    }

    // MARK: - Addresses

    func updateAddress(_ a: Address, displayName: String, signature: String) async {
        do {
            try await api.updateAddress(id: a.id, displayName: displayName, signature: signature)
            if let i = addresses.firstIndex(where: { $0.id == a.id }) {
                addresses[i].displayName = displayName
                addresses[i].signature = signature
            }
        } catch { report(error) }
    }

    // MARK: - Events (live updates)

    private func startEventLoop() {
        eventTask?.cancel()
        if backgroundActivity == nil {
            backgroundActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep], reason: "Checking for new mail")
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in await AppModel.shared.pollEvents() }
            }
        }
        eventTask = Task { [weak self] in
            guard let self else { return }
            self.eventID = try? await self.api.latestEventID()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(self.pollInterval))
                await self.pollEvents()
            }
        }
    }

    func pollEvents() async {
        guard phase == .ready, let id = eventID, !id.isEmpty else { return }
        do {
            var current = id
            var changed = false
            var refreshFull = false
            var newMessages: [[String: Any]] = []
            while true {
                let ev = try await api.events(since: current)
                current = ev["EventID"] as? String ?? current
                if (ev["Refresh"] as? Int ?? 0) != 0 { refreshFull = true }
                if let msgs = ev["Messages"] as? [[String: Any]], !msgs.isEmpty {
                    changed = true
                    for m in msgs where (m["Action"] as? Int) == 0 {
                        if let id = m["ID"] as? String { await forget(messageID: id) }
                    }
                    newMessages += msgs.filter { ($0["Action"] as? Int) == 1 }
                }
                for c in ev["Conversations"] as? [[String: Any]] ?? [] where (c["Action"] as? Int) == 0 {
                    if let id = c["ID"] as? String { await cache?.remove(.conv, id) }
                }
                if ev["Conversations"] != nil || ev["Labels"] != nil || ev["MessageCounts"] != nil { changed = true }
                if ev["Addresses"] != nil, let a = try? await api.addresses() { addresses = a }
                if (ev["More"] as? Int ?? 0) == 0 { break }
            }
            eventID = current
            for m in newMessages { notifyIfNeeded(m) }
            if refreshFull || changed {
                if let c = try? await api.counts(conversations: conversationMode) { applyCounts(c) }
                let f = try? await api.labels(type: 3); if let f { folders = f }
                let l = try? await api.labels(type: 1); if let l { labels = l }
                await reloadList(keepSelection: true)
            }
        } catch APIError.sessionExpired {
            await logout()
        } catch {
            // Offline etc: try again next tick.
        }
    }

    // MARK: - Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func notifyIfNeeded(_ event: [String: Any]) {
        guard notificationsEnabled, let m = event["Message"] as? [String: Any], let id = m["ID"] as? String,
              (m["Unread"] as? Int ?? 0) == 1,
              (m["LabelIDs"] as? [String] ?? []).contains(SystemLabel.inbox.rawValue),
              !knownNotified.contains(id) else { return }
        knownNotified.insert(id)
        let sender = m["Sender"] as? [String: Any]
        let content = UNMutableNotificationContent()
        let name = sender?["Name"] as? String ?? ""
        content.title = name.isEmpty ? (sender?["Address"] as? String ?? "New message") : name
        content.body = m["Subject"] as? String ?? ""
        content.sound = .default
        let conversationID = m["ConversationID"] as? String
        if let conversationID { content.userInfo = ["conversationID": conversationID] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))

        recentMail.removeAll { $0.id == id }
        recentMail.insert(RecentMail(id: id, conversationID: conversationID, sender: content.title,
                                     subject: content.body), at: 0)
        if recentMail.count > 5 { recentMail.removeLast(recentMail.count - 5) }
    }

    /// Posts a sample notification. Returns a problem to show, or nil if it was sent.
    func sendTestNotification() async -> String? {
        let center = UNUserNotificationCenter.current()
        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            status = await center.notificationSettings().authorizationStatus
        }
        guard status == .authorized || status == .provisional else {
            return "Notifications are turned off for Proton Mail Swift. Turn them on in System Settings → Notifications."
        }
        let content = UNMutableNotificationContent()
        content.title = "Proton Mail Swift"
        content.body = "Test notification: new mail alerts are working."
        content.sound = .default
        do {
            try await center.add(UNNotificationRequest(identifier: "test-\(UUID().uuidString)", content: content, trigger: nil))
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Shows a mail in the Inbox: from a notification or the menu bar menu.
    func reveal(messageID: String, conversationID: String?) {
        if messageID.hasPrefix("test-") { return }
        recentMail.removeAll { $0.id == messageID }
        guard phase == .ready else { return }
        let target = conversationMode ? (conversationID ?? messageID) : messageID
        if selectedLabel == SystemLabel.inbox.rawValue, searchText.isEmpty,
           items.contains(where: { $0.id == target }) {
            selection = [target]
            scrollTarget = target
            return
        }
        pendingReveal = target
        if !searchText.isEmpty { searchText = "" }
        if selectedLabel != SystemLabel.inbox.rawValue { selectedLabel = SystemLabel.inbox.rawValue }
        else { resetList() }
    }

    // MARK: - Errors

    func report(_ error: Error) {
        if case APIError.sessionExpired = error { Task { await logout() } }
        errorMessage = error.localizedDescription
    }

    // MARK: - Helpers for compose

    var defaultAddress: Address? { addresses.first { $0.canSend } ?? addresses.first }

    func address(for message: Message) -> Address? {
        addresses.first { $0.id == message.addressID } ?? defaultAddress
    }

    func cachedMessage(_ id: String) -> LoadedMessage? { bodyCache[id] }

    func invalidateCache(_ id: String) { bodyCache[id] = nil }

    func clearCache() async {
        prefetchTask?.cancel()
        await cache?.clearAll()
        if let u = user { cache = MailCache(userID: u.id) }
        bodyCache = [:]
        prefetched = []
    }

    private func forget(messageID id: String) async {
        bodyCache[id] = nil
        await cache?.remove(.msg, id)
    }
}

/// A new mail shown in the menu bar menu.
struct RecentMail: Identifiable, Hashable {
    let id: String
    let conversationID: String?
    let sender: String
    let subject: String
}
