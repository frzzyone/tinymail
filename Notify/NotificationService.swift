import UserNotifications

/// The push only says that something arrived. This asks the mail server what, before the notification shows.
// Unchecked: both are set before any task starts, and only the main actor touches them after that.
nonisolated final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private var deliver: ((UNNotificationContent) -> Void)?
    private var original: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
        deliver = handler; original = request.content
        let id = request.identifier
        Task { @MainActor in
            let content = try? await Self.content(for: original?.userInfo ?? [:])
            finish(content)
            // ponytail: hiding a push outright needs an entitlement Apple grants on request; a quiet one is taken back instead.
            guard content?.interruptionLevel == .passive else { return }
            try? await Task.sleep(for: .seconds(1))
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        }
    }

    /// Out of time: show the text that came with the push.
    override func serviceExtensionTimeWillExpire() { Task { @MainActor in finish(nil) } }

    @MainActor private func finish(_ content: UNNotificationContent?) {
        if let content = content ?? original { deliver?(content) }
        deliver = nil // it may be called only once
    }

    @MainActor private static func content(for push: [AnyHashable: Any]) async throws -> UNNotificationContent? {
        guard let account = Keychain.load() else { return nil }
        let started = ContinuousClock.now
        let jmap = try await JMAP(server: account.server, username: account.username, secret: account.secret)
        if let id = push["subscription"] as? String, let code = push["code"] as? String {
            // The mail server sends nothing until it gets this code back.
            try await jmap.verifyPush(id, code: code)
            let done = UNMutableNotificationContent()
            done.title = "Tinymail"
            done.body = "Notifications are on"
            return done
        }
        // Mail may come for weeks without the app being opened. At most hourly; a failure leaves it to the next push.
        let device = Date.now.timeIntervalSince(Keychain.renewed ?? .distantPast) > 3600 ? Keychain.device : nil
        async let renewal: Void? = if let device { try? jmap.renewPush(device: device) } else { nil }
        let news = try await jmap.news(since: Keychain.notified)
        if await renewal != nil { Keychain.renewed = .now } // before the notification shows: iOS may stop this right after
        // Asked again: another push may have announced some of it while this one was waiting for the server.
        let mail = news.mail.filter { $0.receivedAt > Keychain.notified ?? .distantPast }
        // For the app, which shows these rows when it is opened, before the server has answered it. Read and written
        // without a pause in between, so that pushes in a row each add theirs.
        // Not if the user signed out meanwhile: signing out has deleted them.
        if !mail.isEmpty, Keychain.load() == account { Keychain.add(news: mail, for: account) }
        // Their texts too, into the folder shared with the app, so that a tap opens the mail without the server. One
        // at a time, the newest first, while the rest of this goes on. No text of more than 300 KB, in the little
        // memory an extension gets, and nothing in Low Data Mode (`ahead`). What is missing, the app asks for as before.
        let texts = Task {
            for email in mail.prefix(3) where SavedMail.shared != nil && !SavedMail.has(email.id) {
                guard let found = try? await jmap.full([email.id], ahead: true, upTo: 300_000) else { return }
                if let text = found.first, Keychain.load() == account { SavedMail.save(text) } // not for a login that signed out
            }
        }
        let contents = mail.map { email in
            let content = UNMutableNotificationContent()
            content.title = email.from?.first?.display ?? "New mail"
            content.body = email.title
            content.sound = .default
            content.badge = news.unread as NSNumber
            content.threadIdentifier = email.accountId
            content.userInfo = ["account": email.accountId, "email": email.emailId]
            if Date.now.timeIntervalSince(email.receivedAt) < 3600, let code = SignInCode.find(subject: email.subject ?? "", text: email.preview) {
                content.body = "\(code) · \(email.title)"
                content.categoryIdentifier = "code-\(code)"
                content.userInfo["code"] = code
            }
            return content
        }
        // "Copy 482913": an action's title is fixed in its category, so each code gets a category of its own. Setting
        // them replaces them all: those of notifications still shown are kept, the rest (older codes) go.
        let codes = contents.compactMap { $0.userInfo["code"] as? String }
        if !codes.isEmpty {
            let center = UNUserNotificationCenter.current()
            let shown = Set(await center.deliveredNotifications().map(\.request.content.categoryIdentifier))
            let kept = await center.notificationCategories().filter { shown.contains($0.identifier) }
            // Foreground: it opens the app, because iOS may refuse the clipboard to an app that is not on screen.
            center.setNotificationCategories(kept.union(codes.map { code in
                UNNotificationCategory(identifier: "code-\(code)", actions: [
                    UNNotificationAction(identifier: "copy", title: "Copy \(code)", options: .foreground, icon: .init(systemImageName: "doc.on.doc")),
                ], intentIdentifiers: [])
            }))
            _ = await center.notificationCategories() // read back, so they are in place before the notification shows
        }
        guard let newest = contents.first else {
            // Nothing for the inbox: a copy of sent mail, or Spam. No banner or sound, but it needs a text, or the push's own shows.
            let quiet = UNMutableNotificationContent()
            quiet.interruptionLevel = .passive
            quiet.title = "Tinymail"
            quiet.body = "Nothing new in your inbox"
            quiet.badge = news.unread as NSNumber
            return quiet
        }
        Keychain.notified = mail[0].receivedAt
        // The notification waits for the texts, but never more than 3 seconds, and not at all once 20 of the 30 seconds
        // iOS allows are gone. `notified` is set above, so the wait can't make another push announce the same mail.
        let limit = Task { try? await Task.sleep(until: min(.now + .seconds(3), started + .seconds(20))); texts.cancel() }
        await texts.value
        limit.cancel()
        // One push can stand for several messages; this one can only become the newest.
        for older in contents.dropFirst().reversed() {
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: older, trigger: nil))
        }
        return newest
    }
}
