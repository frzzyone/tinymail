import SwiftUI
import CryptoKit
import UserNotifications

@main struct TinyMailApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    private var store: Store { delegate.store }

    var body: some Scene {
        WindowGroup {
            Group {
                if store.jmap != nil { MailView() }
                else if store.account != nil { ConnectingView() }
                else { LoginView() }
            }
            .environment(store)
            .alert("Something went wrong", isPresented: Binding { store.error != nil } set: { if !$0 { store.error = nil } }) {
            } message: { Text(store.error ?? "") }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                store.restoreDraft() // a start in the background on a locked phone could not read it
                store.showNews() // now, not when the server answers: the mail of a notification is there as the app appears
                Task { await store.refresh() }
                Task { await store.enablePush() } // also keeps the subscription from running out
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in store.leave() }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let store = Store()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        try? FileManager.default.removeItem(at: JMAP.downloads)
        SavedMail.moveIn()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Task { await store.subscribe(token) }
    }

    /// The push also wakes the app (the relay sets content-available), so the new mail is there before the app is opened.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard application.applicationState != .active else { return .noData } // on screen: `willPresent` refreshes
        return await store.fetchInBackground() ? .newData : .failed
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        Task { await store.refresh() }
        return Email.ID(notification) == nil ? [] : [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        // "Copy 482913" under a notification. The action opens the app, which only then may write to the clipboard.
        if response.actionIdentifier == "copy", let code = response.notification.request.content.userInfo["code"] as? String { return copyCode(code) }
        if let id = Email.ID(response.notification) { store.open(id) }
    }
}

/// Puts a sign-in code on the clipboard for ten minutes: by then it has run out, and nothing of it is left behind.
/// Not local only: the code is often wanted on the Mac beside the phone.
func copyCode(_ code: String) {
    UIPasteboard.general.setItems([["public.utf8-plain-text": code]], options: [.expirationDate: Date.now.addingTimeInterval(600)])
    AccessibilityNotification.Announcement("Code copied").post()
}

extension Email.ID {
    /// The message a notification is about, as NotificationService filled it in.
    init?(_ notification: UNNotification) {
        let info = notification.request.content.userInfo
        guard let account = info["account"] as? String, let email = info["email"] as? String else { return nil }
        self.init(account: account, email: email)
    }
}

@Observable final class Store {
    private(set) var account = Keychain.load()
    private(set) var jmap: JMAP?
    private(set) var identities: [Identity] = [] // of every account
    private(set) var allMailboxes: [String: [Mailbox]] = [:] { // by account id
        didSet { if isLive || allMailboxes.isEmpty { UNUserNotificationCenter.current().setBadgeCount(unread) } }
    }
    /// Whether the server has answered since launch. The saved counts are older than the badge a notification set.
    private var isLive = false
    private(set) var list = MailList()
    private(set) var isLoading = false
    /// The last check couldn't reach the server, so the list may be old.
    private(set) var isOffline = false
    private var answers = 0 // so a check that timed out can't hide that a later one worked
    var opened: Email? { full.map(asChanged) }
    private var full: Email?
    /// The account whose mailboxes are shown. Messages carry their own: act on that one, not this.
    private(set) var accountID: String?
    var mailboxID: String?
    var emailID: Email.ID?
    var search = ""
    var filter: MailFilter? // not kept, so a forgotten one can't hide new mail
    var error: String?
    /// The message being written. Kept here so opening another message, say from a notification, can't lose it.
    var draft: Draft? { didSet { if draft == nil { Draft.delete() } } }

    /// What the list shows. Loads compare it before and after awaiting, so a slow reply can't fill the wrong mailbox.
    struct Query: Hashable { let accountID, mailboxID: String?, search: String, filter: MailFilter? }
    var query: Query { Query(accountID: accountID, mailboxID: mailboxID, search: search.trimmingCharacters(in: .whitespaces), filter: filter) }
    private var loaded: Query?

    /// The mailbox id that stands for every account's inbox. "*" can't be a real one (RFC 8620 section 1.2).
    static let allInboxes = "*"
    var showsAllInboxes: Bool { mailboxID == Self.allInboxes }

    /// As the server has it, plus what was changed since. Kept apart, so that a refresh can't bring back the old state.
    var emails: [Email] { leaving.isEmpty && marks.isEmpty ? list.emails : list.emails.filter { !leaving.contains($0.id) }.map(asChanged) }
    /// Deleted, archived or moved, but the server hasn't agreed yet.
    private var leaving: Set<Email.ID> = []
    /// Keywords turned on or off, but the server hasn't agreed yet.
    private var marks: [Email.ID: [String: Bool]] = [:]
    var mailboxes: [Mailbox] { accountID.flatMap { allMailboxes[$0] } ?? [] }

    /// Unread mail in every account's inbox: the app's badge.
    var unread: Int { allMailboxes.values.joined().filter { $0.role == "inbox" }.reduce(0) { $0 + $1.unreadEmails } }

    func mailbox(role: String, in account: String) -> Mailbox? { allMailboxes[account]?.first { $0.role == role } }
    func identities(of account: String) -> [Identity] { identities.filter { $0.accountId == account } }

    /// Who a new message is from: the shown account, or from All Inboxes any account that can send.
    var defaultIdentity: Identity? {
        accountID.flatMap { identities(of: $0).first } ?? (showsAllInboxes ? identities.first : nil)
    }

    // MARK: Account

    /// Shows the inbox as it was last time, then catches up with the server: MailView refreshes it, `resync` does the rest.
    /// Tried again when the app is opened: iOS may have started it while the phone was locked and the file unreadable.
    init() { restore() }

    @discardableResult func restore() -> Bool {
        guard jmap == nil, let account, let saved = Snapshot.load(),
              let client = try? JMAP(server: account.server, username: account.username, secret: account.secret, saved: saved) else { return false }
        jmap = client; identities = saved.identities; allMailboxes = saved.mailboxes
        restoreDraft()
        genuine = saved.genuine; checked = genuine
        showStart()
        list = MailList(sources, showing: saved.emails); loaded = query
        showNews()
        if let id = tapped { tapped = nil; open(id) }
        Task { await resync() }
        return true
    }

    /// A push woke the app while it was not on screen. Returns whether the server answered.
    func fetchInBackground() async -> Bool {
        // The phone may be locked and the saved start unreadable: then connect from scratch.
        if jmap == nil, !restore(), let account { try? await connect(account) }
        guard jmap != nil else { return false }
        let before = answers
        await refresh()
        // The texts of the newest mail too, so it opens at once. iOS allows about 30 seconds in all; what is not
        // there by then comes with the next check.
        let texts = keeping
        let limit = Task { try? await Task.sleep(for: .seconds(15)); texts?.cancel() }
        await texts?.value
        limit.cancel()
        return answers != before
    }

    /// Brings back the message being written when iOS closed the app. Setting nil would delete one that can't be read yet.
    func restoreDraft() {
        if draft == nil, let saved = Draft.load() { draft = saved }
    }

    /// The accounts, addresses or server details may have changed since they were saved. Problems surface in `refresh`.
    private func resync() async {
        if let account, let client = try? await JMAP(server: account.server, username: account.username, secret: account.secret),
           let identities = try? await client.identities(), let old = jmap, self.account == account { // not signed out meanwhile
            jmap = client; self.identities = identities
            if client.accounts != old.accounts || client.apiURL != old.apiURL {
                if !client.accounts.contains(where: { $0.id == accountID }) { showStart() }
                await refresh()
            }
            save()
        }
        await enablePush()
    }

    private func save() {
        guard isLive, let jmap, showsStart else { return }
        Snapshot(jmap, mailboxes: allMailboxes, identities: identities, emails: list.emails, genuine: genuine).save()
    }

    private var showsStart: Bool {
        loaded == query && query.search.isEmpty && filter == nil && (accountID == jmap?.primaryAccountId || showsAllInboxes) && mailboxID == startMailbox
    }

    /// Downloads the newest messages in the inbox, and unread ones further down, so they open at once, and makes room
    /// among what else was kept (`SavedMail.clear`).
    private func keepMail() {
        guard let jmap, showsStart else { return }
        let newest = emails.prefix(50), unreadInboxes = sources.map {
            Source(account: $0.account, filter: $0.filter.merging(["notKeyword": "$seen"]) { $1 })
        }
        keeping?.cancel()
        keeping = Task {
            var ids = newest.map(\.id)
            do { // whatever fails is tried again after the next check
                if unread > newest.count(where: \.isUnread) {
                    // ponytail: at most 100 unread per account; page through them if someone keeps more.
                    ids += try await jmap.emails(unreadInboxes, limit: 100).flatMap(\.emails).map(\.id).filter { !ids.contains($0) }
                }
                if Task.isCancelled { return }
                // Not on the main actor, and not waited for: the list has just appeared, and this looks at every file.
                let folder = SavedMail.folder, held = Set(ids)
                Task.detached(priority: .utility) { SavedMail.clear(folder, keeping: held) }
                let missing = ids.filter { !SavedMail.has($0) }
                for start in stride(from: 0, to: missing.count, by: 5) { // small, so a weak signal still gets some through
                    let mail = try await jmap.full(Array(missing[start..<min(start + 5, missing.count)]), ahead: true)
                    if Task.isCancelled { return } // signed out, or a newer check took over
                    mail.forEach(SavedMail.save)
                }
                // Then what the newest carry, once for each set of them. Not in the time iOS gives a push in the
                // background: that is for the rows and the texts.
                let carrying = newest.map(\.id)
                if carrying != carried, UIApplication.shared.applicationState != .background {
                    try await jmap.keepParts(of: carrying)
                    if !Task.isCancelled { carried = carrying }
                }
            } catch {}
        }
    }
    private var keeping: Task<Void, Never>?
    /// The newest messages whose parts `keepMail` last went through to the end.
    private var carried: [Email.ID] = []

    private var startMailbox: String? {
        jmap.flatMap { $0.accounts.count > 1 ? Self.allInboxes : mailbox(role: "inbox", in: $0.primaryAccountId)?.id }
    }

    private func showStart() {
        guard let jmap else { return }
        show(jmap.primaryAccountId)
        mailboxID = startMailbox
    }

    /// Throws so the caller decides how to show it. A saved account survives a failed launch.
    func connect(_ account: Account) async throws {
        let client = try await JMAP(server: account.server, username: account.username, secret: account.secret)
        // Nothing changes if loading fails.
        async let boxes = client.mailboxes(), senders = client.identities()
        let (mailboxes, identities) = try await (boxes, senders)
        // A push started the app on a locked phone and this with it; then the app was opened and showed its saved
        // start. Going on would empty that list and close the mail a tapped notification opened.
        guard jmap == nil else { return }
        // Another login starts with nothing kept: ids are only unique within one server, and a download that ended
        // just after signing out may have left its file behind.
        if self.account != account { SavedMail.deleteAll() }
        isLive = true
        jmap = client; allMailboxes = mailboxes; self.identities = identities
        restoreDraft()
        showStart()
        self.account = account
        do { try Keychain.save(account) } catch { self.error = error.localizedDescription } // still usable until quit
        if let id = tapped { tapped = nil; open(id) }
        Task { await enablePush() }
    }

    /// Shows an account, starting at its inbox.
    func show(_ account: String) {
        accountID = account
        list = MailList(); emailID = nil; search = ""
        mailboxID = mailbox(role: "inbox", in: account)?.id
    }

    /// Opens the message of a tapped notification, now or once connected.
    func open(_ id: Email.ID) {
        guard let jmap else { return tapped = id }
        let inbox = mailbox(role: "inbox", in: id.account)?.id
        if !showsAllInboxes, accountID != id.account || mailboxID != inbox {
            show(id.account)
            if jmap.accounts.count > 1 { mailboxID = Self.allInboxes }
        }
        search = ""; filter = nil
        emailID = id
    }
    private var tapped: Email.ID?

    func signOut() {
        if let jmap, let device = Keychain.device { Task { try? await jmap.unsubscribe(device: device) } }
        UIApplication.shared.unregisterForRemoteNotifications() // stops them even if the server didn't hear
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        UNUserNotificationCenter.current().setNotificationCategories([]) // their titles hold sign-in codes
        tapped = nil; pending = [:]; leaving = []; marks = [:]; countdown?.cancel(); undo = nil; isOffline = false; announced = nil; carried = []
        Keychain.delete(); Snapshot.delete()
        keeping?.cancel(); SavedMail.deleteAll()
        genuine = []; checked = []; Avatars.shared.deleteAll()
        try? FileManager.default.removeItem(at: JMAP.downloads)
        account = nil; jmap = nil; loaded = nil
        identities = []; allMailboxes = [:]; list = MailList()
        accountID = nil; mailboxID = nil; emailID = nil; full = nil; draft = nil; search = ""; filter = nil
    }

    // MARK: Push

    /// Passes the server's pushes on to Apple; see relay/worker.js.
    /// Its host comes from Local.xcconfig; without one there are no notifications.
    private static let relay = (Bundle.main.object(forInfoDictionaryKey: "PushRelay") as? String)
        .flatMap { $0.isEmpty ? nil : URL(string: "https://\($0)") }
    private var pushFailed = false
    private var isSubscribing = false

    /// Asks for permission the first time. Then the app delegate gets a token, which goes to `subscribe`.
    func enablePush() async {
        let options: UNAuthorizationOptions = [.alert, .badge, .sound]
        guard jmap != nil, (try? await UNUserNotificationCenter.current().requestAuthorization(options: options)) == true else { return }
        if isLive { try? await UNUserNotificationCenter.current().setBadgeCount(unread) }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func subscribe(_ token: Data) async {
        // Launching and coming to the foreground both lead here. Two at once would each find no subscription and make one.
        guard let jmap, let relay = Self.relay, !isSubscribing else { return }
        isSubscribing = true
        defer { isSubscribing = false }
        let device = SHA256.hash(data: token).map { String(format: "%02x", $0) }.joined()
        if Keychain.device != device { Keychain.device = device }
        if Keychain.notified == nil { Keychain.notified = .now }
        do {
            try await jmap.subscribe(device: device, url: relay.appending(path: token.map { String(format: "%02x", $0) }.joined()))
        } catch where !(error is URLError || error.isTemporary || error is CancellationError || pushFailed) { // offline: the next launch tries again
            pushFailed = true
            self.error = "New mail notifications are off. \(error.localizedDescription)"
        } catch {}
    }

    // MARK: List

    /// One source per account the list draws from.
    private var sources: [Source] {
        let accounts = showsAllInboxes ? jmap?.accounts.map(\.id) ?? [] : accountID.map { [$0] } ?? []
        let narrowed = filter?.condition ?? [:]
        return accounts.compactMap { account in
            // Search covers all mail, not just the open mailbox.
            if !query.search.isEmpty { return Source(account: account, filter: narrowed.merging(["text": query.search]) { $1 }) }
            let box = showsAllInboxes ? mailbox(role: "inbox", in: account)?.id : mailboxID
            return box.map { Source(account: account, filter: narrowed.merging(["inMailbox": $0]) { $1 }) }
        }
    }

    /// Shows the mail a notification announced before the server has answered: NotificationService left its rows in
    /// the Keychain. Each is shown once, in the list it belongs in. Counted as a change, so that an answer asked for
    /// before this is asked for again: the next answer has then overtaken these rows, and `refresh` says so.
    func showNews() {
        guard let account else { return }
        let news = Keychain.news(for: account).filter { $0.receivedAt > announced ?? .distantPast }
        guard let newest = news.map(\.receivedAt).max() else { return }
        announced = newest; changes += 1
        if loaded == query { list.insert(news, in: sources) }
    }
    /// When the newest mail arrived that `showNews` has taken from the Keychain and the server has not overtaken yet.
    private var announced: Date?

    func refresh() async {
        showNews() // before asking, on every way here: the answer is then newer than the news
        let sources = sources
        guard let jmap, !sources.isEmpty else { return }
        let wanted = query, before = changes
        if loaded != wanted { list = MailList() }
        isLoading = true
        defer { if query == wanted { isLoading = false } }
        var done = false
        await attempt {
            async let mailboxes = jmap.mailboxes()
            let pages = try await jmap.emails(sources), boxes = try await mailboxes
            // Something was archived or marked meanwhile, and this may be from before that: ask again.
            guard query == wanted, changes == before else { return }
            var fresh = MailList(sources)
            fresh.add(pages)
            // The open mail had a row here and this answer has none: moved or deleted elsewhere, or its row was only
            // what a notification left. The server says which.
            if let open = full?.id, loaded == wanted, list.emails.contains(where: { $0.id == open }), !fresh.emails.contains(where: { $0.id == open }) {
                Task { await confirm(open) }
            }
            isLive = true
            allMailboxes = boxes; list = fresh; loaded = wanted
            isOffline = false; answers += 1
            // Asked for after `showNews`: its rows are in this answer, or read or gone since. Never again from the Keychain.
            if let announced { Keychain.seen = announced; self.announced = nil }
            save(); keepMail()
            Task { await checkSenders() }
            done = true
        }
        if changes != before, query == wanted, !Task.isCancelled { return await refresh() }
        // The server says it has changed, or its old address no longer works.
        if jmap.isOutdated || !done && query == wanted && !Task.isCancelled { await resync() }
    }

    func loadMore() async {
        guard let jmap, loaded == query, !list.reachedEnd else { return }
        let wanted = query, next = list.next
        await attempt {
            let pages: [Page]
            do { pages = try await jmap.emails(next) }
            // The last message shown was deleted elsewhere, so there is no telling where to go on from.
            catch let error as JMAPError where error.type == "anchorNotFound" { return await refresh() }
            // The list may have been refreshed meanwhile; these pages only fit where they were asked for.
            guard query == wanted, list.next.map(\.after) == next.map(\.after) else { return }
            list.add(pages)
            isOffline = false; answers += 1
            Task { await checkSenders() }
        }
    }

    /// Mail proven to come from the address it shows. Only that gets a logo, or a fake bank would look like the real one.
    private(set) var genuine: Set<Email.ID> = []
    private var checked: Set<Email.ID> = []

    private func checkSenders() async {
        let new = emails.map(\.id).filter { !checked.contains($0) }
        guard let jmap, !new.isEmpty else { return }
        checked.formUnion(new)
        do {
            let found = try await jmap.genuine(new)
            guard self.jmap != nil else { return }
            genuine.formUnion(found)
            save()
        } catch { checked.subtract(new) } // asked again after the next check
    }

    /// Loads the selected message in full and marks it read.
    func openSelected() async {
        full = nil
        guard let id = emailID else { return }
        await persist("open") {
            guard let jmap else { return }
            let email: Email
            if var saved = SavedMail.load(id) {
                // The list's row is newer in what can change, and wins. The mail of a tapped notification may have no
                // row yet (the list showed a search, or is still empty): then as NotificationService saved it, a
                // moment ago, and the row's as soon as the list has it (Reader's `current`).
                if let shown = list.emails.first(where: { $0.id == id }) { saved.keywords = shown.keywords; saved.mailboxIds = shown.mailboxIds }
                else { Task { await confirm(id) } } // nothing vouches for where it is now, or that it still exists
                email = saved
            } else {
                // Not kept: the server's word. Kept from here on, so the next time it opens at once, from a search
                // or another mailbox too.
                email = try await jmap.email(id)
                if self.jmap != nil { SavedMail.save(email) } // not for a login that signed out meanwhile
            }
            guard emailID == id, self.jmap != nil else { return }
            full = email
            clearNotification(id)
            if asChanged(email).isUnread { Task { await setRead(email, true) } } // also if the message is closed meanwhile
        }
        if emailID == id, opened == nil, !Task.isCancelled { emailID = nil } // back to the list, not an endless spinner
    }

    /// A saved text opened without its row shows at once, as saved. Then the server says where the mail is now (in
    /// Spam no remote pictures load), or that it is gone. Without an answer it stays as saved.
    private func confirm(_ id: Email.ID) async {
        await persist("confirm") { // asked again while the server can't be reached, for as long as the mail is open
            guard emailID == id, let jmap else { return }
            guard let now = try await jmap.full([id]).first else {
                SavedMail.delete(id)
                if emailID == id { emailID = nil } // back to the list
                throw JMAPError("This message no longer exists.")
            }
            guard self.jmap != nil else { return }
            SavedMail.save(now) // so the next time it opens as it is now
            if full?.id == id { full?.mailboxIds = now.mailboxIds } // not the keywords: the mail has just been marked as read
        }
    }

    private func clearNotification(_ id: Email.ID) {
        Task {
            let center = UNUserNotificationCenter.current()
            let read = await center.deliveredNotifications().filter { Email.ID($0) == id }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: read)
        }
    }

    // MARK: Changes. They show at once, and are taken back if the server keeps refusing.

    /// How many have been made, and how often `showNews` found news, so a refresh can tell whether it was overtaken.
    private var changes = 0

    /// One email's change, not yet confirmed by the server.
    struct Change {
        enum Kind { case keyword(String, Bool), mailboxes([String: Any]) }
        let id: Email.ID, kind: Kind
        var before: Bool? // an earlier change of the same keyword, if the server hasn't confirmed that either
        var patch: [String: Any] {
            switch kind {
            case .keyword(let keyword, let on): ["keywords/\(keyword)": on ? true : NSNull()]
            case .mailboxes(let patch): patch
            }
        }
    }

    /// Changes of one kind that the server hasn't heard of yet, while the pop-up offers to take them back.
    struct Undo {
        let done, icon: String
        fileprivate(set) var changes: [Change] = []
        var text: String { changes.count == 1 ? done : "\(changes.count) \(done.lowercased())" }
    }
    private(set) var undo: Undo?
    private var countdown: Task<Void, Never>?

    /// More of the same kind joins what is already waiting. Another kind sends that on its way first.
    private func offer(_ done: String, _ icon: String, _ changes: [Change]) {
        let new = changes.filter { if case .mailboxes = $0.kind { !leaving.contains($0.id) } else { true } }
        guard !new.isEmpty else { return }
        if undo?.done != done { proceed() }
        withAnimation {
            if undo == nil { undo = Undo(done: done, icon: icon) }
            undo?.changes += new.map(show)
        }
        if let id = emailID, leaving.contains(id) { emailID = nil }
        AccessibilityNotification.Announcement("\(undo?.text ?? done). Undo is available.").post()
        countdown?.cancel()
        countdown = Task { // finding the button by ear takes longer
            if (try? await Task.sleep(for: .seconds(UIAccessibility.isVoiceOverRunning ? 15 : 5))) != nil { self.proceed() }
        }
    }

    func takeBack() {
        countdown?.cancel()
        withAnimation {
            for change in undo?.changes ?? [] {
                hide(change)
                // The earlier change stood aside for this one, so it has to be sent again.
                if case .keyword(let keyword, _) = change.kind, let before = change.before {
                    let earlier = show(Change(id: change.id, kind: .keyword(keyword, before)))
                    Task { await send([earlier], "changed") }
                }
            }
            undo = nil
        }
    }

    private func proceed() {
        countdown?.cancel()
        if let undo {
            for changes in Dictionary(grouping: undo.changes, by: \.id.account).values { Task { await send(changes, undo.done.lowercased()) } }
        }
        withAnimation { undo = nil }
    }

    /// Changes what is on screen.
    @discardableResult private func show(_ change: Change) -> Change {
        var change = change
        switch change.kind {
        case .keyword(let keyword, let on):
            change.before = marks[change.id]?[keyword]
            marks[change.id, default: [:]][keyword] = on
        case .mailboxes: leaving.insert(change.id)
        }
        return change
    }

    /// Whether it is still wanted: not taken back, nor changed again.
    private func isShown(_ change: Change) -> Bool {
        switch change.kind {
        case .keyword(let keyword, let on): marks[change.id]?[keyword] == on
        case .mailboxes: leaving.contains(change.id)
        }
    }

    /// What is on screen is the server's word again.
    private func hide(_ change: Change) {
        guard isShown(change) else { return }
        switch change.kind {
        case .keyword(let keyword, _):
            marks[change.id]?[keyword] = nil
            if marks[change.id]?.isEmpty == true { marks[change.id] = nil }
        case .mailboxes: leaving.remove(change.id)
        }
    }

    /// Sends changes in one account. Emails the server refuses get three tries; then only those are taken back, and reported.
    private func send(_ changes: [Change], _ done: String) async {
        guard let account = changes.first?.id.account else { return }
        var left = changes, tries = 3
        await persist(UUID().uuidString) {
            while true {
                left.removeAll { !isShown($0) }
                guard let jmap, !left.isEmpty else { return }
                let answer = try await jmap.update(in: account, Dictionary(left.map { ($0.id.email, $0.patch) }) { $1 })
                guard self.jmap != nil else { return }
                self.changes += 1
                if let mailboxes = answer.mailboxes { allMailboxes[account] = mailboxes }
                var gone = false, refused: [Change] = []
                for change in left {
                    let error = answer.refused[change.id.email]
                    if let error = error as? JMAPError, error.type == "notFound" { // deleted elsewhere
                        gone = true
                        list.emails.removeAll { $0.id == change.id }
                        SavedMail.delete(change.id)
                        if full?.id == change.id { Task { await confirm(change.id) } } // open: say so, and back to the list
                    } else if error != nil { refused.append(change); continue } else { settle(change) }
                    hide(change)
                }
                save()
                if gone { Task { await refresh() } }
                left = refused
                tries -= 1
                if tries == 0, let error = left.first.flatMap({ answer.refused[$0.id.email] }) {
                    withAnimation { left.forEach(hide) }
                    throw changes.count == 1 ? error
                        : JMAPError("\(left.count) of \(changes.count) emails couldn't be \(done). \(error.localizedDescription)", refused: true)
                }
                if !left.isEmpty { try await Task.sleep(for: .seconds(2)) }
            }
        }
    }

    /// The server agreed.
    private func settle(_ change: Change) {
        switch change.kind {
        case .keyword(let keyword, let on):
            if let index = list.emails.firstIndex(where: { $0.id == change.id }) { list.emails[index].keywords[keyword] = on ? true : nil }
            if full?.id == change.id { full?.keywords[keyword] = on ? true : nil }
        case .mailboxes: list.emails.removeAll { $0.id == change.id }
        }
    }

    private func asChanged(_ email: Email) -> Email {
        var email = email
        for (keyword, on) in marks[email.id] ?? [:] { email.keywords[keyword] = on ? true : nil }
        return email
    }

    /// The app is no longer on screen: stop waiting, and ask iOS for the time to finish (about half a minute).
    func leave() {
        guard undo != nil || !pending.isEmpty else { return }
        // Still held from last time if the app was left twice in a row.
        if extraTime == .invalid { extraTime = UIApplication.shared.beginBackgroundTask { self.endExtraTime() } }
        proceed()
    }
    private var extraTime = UIBackgroundTaskIdentifier.invalid
    private func endExtraTime() {
        UIApplication.shared.endBackgroundTask(extraTime)
        extraTime = .invalid
    }

    func flag(_ emails: [Email], _ on: Bool) {
        offer(on ? "Flagged" : "Unflagged", on ? "flag" : "flag.slash", emails.map { Change(id: $0.id, kind: .keyword("$flagged", on)) })
    }

    func markRead(_ emails: [Email], _ on: Bool) {
        offer(on ? "Marked as read" : "Marked as unread", on ? "envelope.open" : "envelope.badge",
              emails.filter { $0.isUnread == on }.map { Change(id: $0.id, kind: .keyword("$seen", on)) })
    }

    /// Without undo: opening a message does this by itself, and for a single one it is easy to turn back.
    func setRead(_ email: Email, _ on: Bool) async {
        await send([show(Change(id: email.id, kind: .keyword("$seen", on)))], "changed")
    }

    /// Archiving only takes mail out of the inbox, so other labels stay.
    func archive(_ emails: [Email]) {
        offer("Archived", "archivebox", emails.filter(canArchive).compactMap { email in
            guard let inbox = mailbox(role: "inbox", in: email.accountId), let archive = mailbox(role: "archive", in: email.accountId) else { return nil }
            return Change(id: email.id, kind: .mailboxes(["mailboxIds/\(inbox.id)": NSNull(), "mailboxIds/\(archive.id)": true]))
        })
    }

    func canArchive(_ email: Email) -> Bool {
        mailbox(role: "archive", in: email.accountId) != nil && mailbox(role: "inbox", in: email.accountId).map { email.mailboxIds[$0.id] == true } ?? false
    }

    func isSpam(_ email: Email) -> Bool {
        mailbox(role: "junk", in: email.accountId).map { email.mailboxIds[$0.id] == true } ?? false
    }

    /// The sign-in code a mail carries, for an hour after it came: by then the code has run out. Not in Spam, and not in
    /// Sent, Drafts or Trash. `text` is the whole text of an open mail; the list has only the preview. It is only
    /// asked for when the mail is fresh: taking the tags out of a long mail takes time.
    func code(in email: Email, text: @autoclosure () -> String? = nil, now: Date = .now) -> String? {
        guard now.timeIntervalSince(email.receivedAt) < 3600,
              !["junk", "sent", "drafts", "trash"].contains(where: { role in mailbox(role: role, in: email.accountId).map { email.mailboxIds[$0.id] == true } ?? false })
        else { return nil }
        return SignInCode.find(subject: email.subject ?? "", text: text() ?? email.preview)
    }

    /// How to leave the list a message came from. Not in Spam: it would tell a spammer that the address is read.
    func unsubscribeWay(_ email: Email) async -> Unsubscribe? {
        guard !isSpam(email) else { return nil }
        return try? await jmap?.unsubscribe(email.id) // a server that can't answer simply means no item
    }

    /// Leaves the list, or prepares what does. True when it is done or under way.
    func unsubscribe(_ email: Email, _ way: Unsubscribe) async -> Bool {
        switch way {
        case .oneClick(let url):
            do { try await JMAP.unsubscribe(oneClick: url) }
            catch { self.error = error.localizedDescription; return false }
        case .mail(let to, let subject, let body):
            guard let identity = identities(of: email.accountId).first else { return false }
            var message = Draft(from: identity)
            message.to = [Address(name: nil, email: to)]
            message.subject = subject
            message.body = body
            self.draft = message // the composer opens; the user sends it themselves, never automatically
        case .page(let url):
            await UIApplication.shared.open(url)
        }
        return true
    }

    /// Replaces every mailbox the message is in; `mailbox` must be in the message's account. Used for Trash (RFC 8621 section 4.6) and explicit moves.
    func move(_ email: Email, to mailbox: Mailbox) {
        offer("Moved", "folder", [Change(id: email.id, kind: .mailboxes(["mailboxIds": [mailbox.id: true]]))])
    }

    func canTrash(_ email: Email) -> Bool {
        mailbox(role: "trash", in: email.accountId).map { email.mailboxIds[$0.id] != true } ?? false
    }

    func trash(_ emails: [Email]) {
        offer("Deleted", "trash", emails.filter(canTrash).compactMap { email in
            mailbox(role: "trash", in: email.accountId).map { Change(id: email.id, kind: .mailboxes(["mailboxIds": [$0.id: true]])) }
        })
    }

    func send(_ draft: Draft) async throws {
        let account = draft.from.accountId
        guard let jmap, let drafts = mailbox(role: "drafts", in: account) else { throw JMAPError("This account has no Drafts mailbox.") }
        try await jmap.send(draft, drafts: drafts.id, sent: mailbox(role: "sent", in: account)?.id)
        self.draft = nil // closes the composer
    }

    /// Only what trying again can't fix is worth an alert. The rest shows as `isOffline`, and the result says to try again.
    @discardableResult func attempt(_ work: () async throws -> Void) async -> Bool {
        let wanted = query, before = answers
        do { try await work() }
        catch is CancellationError {}
        catch let error as URLError where error.code == .cancelled {}
        catch where error.isTemporary {
            if query == wanted, answers == before { isOffline = true }
            return true
        }
        catch { self.error = error.localizedDescription }
        return false
    }

    /// Keeps trying until the server has answered, or until something newer with the same key takes over.
    /// So only for work that may be repeated. Sending isn't: it could go out twice.
    // ponytail: only while the app runs. If iOS closes it first, the change is lost and the list shows the mail as it was.
    func persist(_ key: String, _ work: () async throws -> Void) async {
        let mine = UUID()
        pending[key] = mine
        while await attempt(work), (try? await Task.sleep(for: .seconds(5))) != nil, pending[key] == mine {}
        if pending[key] == mine { pending[key] = nil }
        if pending.isEmpty, extraTime != .invalid { endExtraTime() }
    }
    private var pending: [String: UUID] = [:]
}
