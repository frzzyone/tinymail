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
                Task { await store.refresh() }
                Task { await store.enablePush() } // also keeps the subscription from running out
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let store = Store()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        try? FileManager.default.removeItem(at: JMAP.downloads)
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Task { await store.subscribe(token) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        Task { await store.refresh() }
        return Email.ID(notification) == nil ? [] : [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if let id = Email.ID(response.notification) { store.open(id) }
    }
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
    private(set) var opened: Email?
    /// The account whose mailboxes are shown. Messages carry their own: act on that one, not this.
    private(set) var accountID: String?
    var mailboxID: String?
    var emailID: Email.ID?
    var search = ""
    var error: String?
    /// The message being written. Kept here so opening another message, say from a notification, can't lose it.
    var draft: Draft? { didSet { if draft == nil { Draft.delete() } } }

    /// What the list shows. Loads compare it before and after awaiting, so a slow reply can't fill the wrong mailbox.
    struct Query: Hashable { let accountID, mailboxID: String?, search: String }
    var query: Query { Query(accountID: accountID, mailboxID: mailboxID, search: search.trimmingCharacters(in: .whitespaces)) }
    private var loaded: Query?

    /// The mailbox id that stands for every account's inbox. "*" can't be a real one (RFC 8620 section 1.2).
    static let allInboxes = "*"
    var showsAllInboxes: Bool { mailboxID == Self.allInboxes }

    var emails: [Email] { list.emails }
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
        showStart()
        list = MailList(sources, showing: saved.emails); loaded = query
        if let id = tapped { tapped = nil; open(id) }
        Task { await resync() }
        return true
    }

    /// Brings back the message being written when iOS closed the app. Setting nil would delete one that can't be read yet.
    private func restoreDraft() {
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
        guard isLive, let jmap, loaded == query, query.search.isEmpty, accountID == jmap.primaryAccountId || showsAllInboxes,
              mailboxID == startMailbox else { return }
        Snapshot(jmap, mailboxes: allMailboxes, identities: identities, emails: emails).save()
    }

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
        search = ""
        emailID = id
    }
    private var tapped: Email.ID?

    func signOut() {
        if let jmap, let device = Keychain.device { Task { try? await jmap.unsubscribe(device: device) } }
        UIApplication.shared.unregisterForRemoteNotifications() // stops them even if the server didn't hear
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        tapped = nil
        Keychain.delete(); Snapshot.delete()
        try? FileManager.default.removeItem(at: JMAP.downloads)
        account = nil; jmap = nil; loaded = nil
        identities = []; allMailboxes = [:]; list = MailList()
        accountID = nil; mailboxID = nil; emailID = nil; opened = nil; draft = nil; search = ""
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
        } catch where !(error is URLError || error is CancellationError || pushFailed) { // offline: the next launch tries again
            pushFailed = true
            self.error = "New mail notifications are off. \(error.localizedDescription)"
        } catch {}
    }

    // MARK: List

    /// One source per account the list draws from.
    private var sources: [Source] {
        let accounts = showsAllInboxes ? jmap?.accounts.map(\.id) ?? [] : accountID.map { [$0] } ?? []
        return accounts.compactMap { account in
            // Search covers all mail, not just the open mailbox.
            if !query.search.isEmpty { return Source(account: account, filter: ["text": query.search]) }
            let box = showsAllInboxes ? mailbox(role: "inbox", in: account)?.id : mailboxID
            return box.map { Source(account: account, filter: ["inMailbox": $0]) }
        }
    }

    func refresh() async {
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
            isLive = true
            allMailboxes = boxes; list = fresh; loaded = wanted
            save()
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
        }
    }

    /// Loads the selected message in full and marks it read.
    func openSelected() async {
        opened = nil
        guard let jmap, let id = emailID else { return }
        do {
            let email = try await jmap.email(id)
            guard emailID == id, self.jmap != nil else { return }
            opened = email
            clearNotification(id)
            if email.isUnread { await set("$seen", true, for: email) }
        } catch {
            await attempt { throw error }
            if emailID == id, !Task.isCancelled { emailID = nil } // back to the list, not an endless spinner
        }
    }

    private func clearNotification(_ id: Email.ID) {
        Task {
            let center = UNUserNotificationCenter.current()
            let read = await center.deliveredNotifications().filter { Email.ID($0) == id }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: read)
        }
    }

    // MARK: Changes. The server goes first; the list changes only once it agrees.

    /// How many have been made, so a refresh can tell whether it was overtaken.
    private var changes = 0

    func set(_ keyword: String, _ on: Bool, for email: Email) async {
        guard let jmap else { return }
        await attempt {
            let boxes = try await jmap.update(email.id, ["keywords/\(keyword)": on ? true : NSNull()])
            guard self.jmap != nil else { return }
            changes += 1
            allMailboxes[email.accountId] = boxes
            if let index = emails.firstIndex(where: { $0.id == email.id }) {
                list.emails[index].keywords[keyword] = on ? true : nil
            }
            if opened?.id == email.id { opened?.keywords[keyword] = on ? true : nil }
            save()
        }
    }

    /// Archiving only takes mail out of the inbox, so other labels stay.
    func archive(_ email: Email) async {
        guard let inbox = mailbox(role: "inbox", in: email.accountId),
              let archive = mailbox(role: "archive", in: email.accountId) else { return }
        await change(email, ["mailboxIds/\(inbox.id)": NSNull(), "mailboxIds/\(archive.id)": true])
    }

    func canArchive(_ email: Email) -> Bool {
        mailbox(role: "archive", in: email.accountId) != nil && mailbox(role: "inbox", in: email.accountId).map { email.mailboxIds[$0.id] == true } ?? false
    }

    func isSpam(_ email: Email) -> Bool {
        mailbox(role: "junk", in: email.accountId).map { email.mailboxIds[$0.id] == true } ?? false
    }

    /// Replaces every mailbox the message is in; `mailbox` must be in the message's account. Used for Trash (RFC 8621 section 4.6) and explicit moves.
    func move(_ email: Email, to mailbox: Mailbox) async {
        await change(email, ["mailboxIds": [mailbox.id: true]])
    }

    func canTrash(_ email: Email) -> Bool {
        mailbox(role: "trash", in: email.accountId).map { email.mailboxIds[$0.id] != true } ?? false
    }

    func trash(_ email: Email) async {
        if let trash = mailbox(role: "trash", in: email.accountId) { await move(email, to: trash) }
    }

    private func change(_ email: Email, _ patch: [String: Any]) async {
        guard let jmap else { return }
        await attempt {
            let boxes = try await jmap.update(email.id, patch)
            guard self.jmap != nil else { return }
            changes += 1
            allMailboxes[email.accountId] = boxes
            list.emails.removeAll { $0.id == email.id }
            if emailID == email.id { emailID = nil }
            save()
        }
    }

    func send(_ draft: Draft) async throws {
        let account = draft.from.accountId
        guard let jmap, let drafts = mailbox(role: "drafts", in: account) else { throw JMAPError("This account has no Drafts mailbox.") }
        try await jmap.send(draft, drafts: drafts.id, sent: mailbox(role: "sent", in: account)?.id)
        self.draft = nil // closes the composer
    }

    func attempt(_ work: () async throws -> Void) async {
        do { try await work() }
        catch is CancellationError {}
        catch let error as URLError where error.code == .cancelled {}
        catch { self.error = error.localizedDescription }
    }
}
