// Tinymail for the Mac: a menu of the newest mail. Picking one opens it in the web app.
import ServiceManagement
import SwiftUI

@main struct TinyMailMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    // Never shown. A scene is what gives the app its hidden menu bar, and with it ⌘V in the sign-in window.
    var body: some Scene {
        Settings { EmptyView() }.commands { CommandGroup(replacing: .appSettings) {} }
    }
}

/// An AppKit menu, not MenuBarExtra: macOS 27 hides pictures in menus, and only AppKit can ask for the unread dot.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let inbox = Inbox()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var signInWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.image = NSImage(resource: .menuBar)
        item.button?.imagePosition = .imageLeading
        item.menu = NSMenu()
        item.menu?.delegate = self
        showUnread()
        if inbox.account == nil { signIn() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if inbox.account == nil { signIn() }
        return false
    }

    private func showUnread() {
        withObservationTracking {
            let failing = inbox.failing, unread = inbox.unread
            item.button?.title = failing ? "!" : unread > 0 ? "\(unread)" : ""
            item.button?.setAccessibilityLabel(failing ? "Tinymail, can't check mail" : "Tinymail, \(unread) unread")
        } onChange: { Task { @MainActor in self.showUnread() } }
    }

    private func signIn() {
        if signInWindow?.isVisible != true { // a new one each time, so no password stays in its fields
            let window = NSWindow(contentViewController: NSHostingController(rootView: SignInView(inbox: inbox) { [weak self] in
                self?.signInWindow?.close()
                self?.signInWindow = nil
            }))
            window.title = "Sign In to Tinymail"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            signInWindow = window
        }
        NSApp.activate() // the app has no Dock icon to bring it forward
        signInWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: Menu, made anew each time it opens

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items = []
        if let account = inbox.account {
            if let problem = inbox.problem { menu.addItem(NSMenuItem(title: problem, action: nil, keyEquivalent: "")) }
            else if inbox.emails.isEmpty { menu.addItem(NSMenuItem(title: inbox.unreadOnly ? "No unread mail" : "No mail", action: nil, keyEquivalent: "")) }
            for email in inbox.emails {
                let row = menuItem(short(email.from?.first?.display ?? "(No sender)", 13)) { [inbox] in inbox.open(email) }
                row.subtitle = short(email.title, 11)
                row.image = email.isUnread ? Self.dot : Self.noDot
                if #available(macOS 27, *) { row.preferredImageVisibility = .visible }
                menu.addItem(row)
            }
            menu.addItem(.separator())
            menu.addItem(menuItem("Open Inbox") { [inbox] in inbox.open() })
            let settings = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
            settings.submenu = NSMenu()
            settings.submenu?.items = [
                NSMenuItem(title: account.username.isEmpty ? account.server : account.username, action: nil, keyEquivalent: ""),
                menuItem("Unread Only", on: inbox.unreadOnly) { [inbox] in inbox.unreadOnly.toggle() },
                menuItem("Open at Login", on: inbox.opensAtLogin) { [inbox] in inbox.openAtLogin(!inbox.opensAtLogin) },
                menuItem("Sign Out") { [inbox] in inbox.signOut() },
            ]
            menu.addItem(settings)
        } else {
            menu.addItem(menuItem("Sign In…") { [weak self] in self?.signIn() })
        }
        menu.addItem(menuItem("Quit Tinymail") { NSApp.terminate(nil) })
    }

    private static let dot = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Unread")?
        .withSymbolConfiguration(.init(pointSize: 7, weight: .regular).applying(.init(paletteColors: [.systemBlue]))) // as on the iPhone
    private static let noDot = NSImage(size: dot?.size ?? .zero) // keeps read mail lined up with unread

    /// Cut by width, not length: past about 300 points macOS gives a subtitle a second line, which looks like a gap.
    private func short(_ text: String, _ size: CGFloat) -> String {
        let font = [NSAttributedString.Key.font: NSFont.menuFont(ofSize: size)]
        let line = text.prefix(200).split(whereSeparator: \.isNewline).joined(separator: " ")
        var cut = line
        while (cut as NSString).size(withAttributes: font).width > 270 { cut.removeLast() }
        return cut == line ? line : cut + "…"
    }
}

/// What a menu item does when picked.
final class Action: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

private func menuItem(_ title: String, on: Bool = false, run: @escaping () -> Void) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: #selector(Action.fire), keyEquivalent: ""), action = Action(run)
    item.target = action
    item.representedObject = action // the target alone wouldn't keep it alive
    item.state = on ? .on : .off
    return item
}

@Observable final class Inbox {
    private(set) var account = Keychain.load()
    private(set) var emails: [Email] = [] // the newest from every account's inbox
    private(set) var unread = 0
    private(set) var problem: String?
    private(set) var failing = false // twice in a row: the first try after the Mac wakes is often before Wi-Fi is back
    private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled
    var unreadOnly = UserDefaults.standard.bool(forKey: "unreadOnly") {
        didSet { UserDefaults.standard.set(unreadOnly, forKey: "unreadOnly"); Task { await refresh() } }
    }
    private var jmap: JMAP?
    private var checks = 0 // counts refreshes, so an older answer never overwrites a newer one
    private var refusedAt: Date? // the login was refused then; asking every minute could lock the account

    private var listener: Task<Void, Never>?

    /// Hears of mail at once where the server has an event source. Started anew for each login.
    private func listen() {
        listener?.cancel()
        listener = Task {
            while !Task.isCancelled {
                try? await jmap?.listen { await refresh() }
                try? await Task.sleep(for: .seconds(60)) // no event source, no connection, or not signed in yet
            }
        }
    }

    init() {
        // Every minute, in case the server has no event source or the connection to it died quietly.
        Task { while true { await refresh(); try? await Task.sleep(for: .seconds(60)) } }
        listen()
    }

    func signIn(_ account: Account) async throws {
        guard account.webPage("x") != nil else { throw JMAPError("The web address for messages isn't valid.") }
        let client = try await JMAP(server: account.server, username: account.username, secret: account.secret)
        try Keychain.save(account)
        self.account = account; jmap = client; refusedAt = nil
        listen()
        await refresh()
    }

    func signOut() {
        Keychain.delete()
        account = nil; jmap = nil; emails = []; unread = 0; problem = nil; failing = false; refusedAt = nil
        listen() // the old login's connection is closed
    }

    /// macOS keeps the setting, and lists the app under Login Items in System Settings.
    func openAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { problem = error.localizedDescription }
        opensAtLogin = SMAppService.mainApp.status == .enabled
        if on, SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() } // turned off there before
    }

    func refresh() async {
        opensAtLogin = SMAppService.mainApp.status == .enabled // it may have been changed in System Settings
        guard let account else { return }
        if let refusedAt, refusedAt.timeIntervalSinceNow > -900 { return } // the login was refused not long ago
        checks += 1; let mine = checks
        let unreadOnly = unreadOnly
        do {
            let client = if let jmap { jmap } else {
                try await JMAP(server: account.server, username: account.username, secret: account.secret)
            }
            let inboxes = try await client.mailboxes().compactMap { id, boxes in
                boxes.first { $0.role == "inbox" }.map { (account: id, box: $0) }
            }
            let mail = inboxes.isEmpty ? [] : try await client.emails(inboxes.map {
                Source(account: $0.account, filter: ["inMailbox": $0.box.id].merging(unreadOnly ? ["notKeyword": "$seen"] : [:]) { $1 })
            }, limit: 15).flatMap(\.emails).sorted { $0.receivedAt > $1.receivedAt }
            guard mine == checks, self.account == account, self.unreadOnly == unreadOnly else { return } // an older check, or signed out or switched meanwhile
            jmap = client.isOutdated ? nil : client; problem = nil; failing = false; refusedAt = nil
            emails = Array(mail.prefix(15))
            unread = inboxes.reduce(0) { $0 + $1.box.unreadEmails }
        } catch where mine == checks && self.account == account {
            // The list stays. The next try starts from a fresh session, in case the server's details changed.
            failing = problem != nil
            // A refusal is no passing network trouble: say so at once, and don't ask every minute.
            if let error = error as? JMAPError, [401, 403].contains(error.status) { refusedAt = .now; failing = true }
            jmap = nil; problem = error.localizedDescription
        } catch {}
    }

    /// Opens a message, or the inbox, in the web app.
    func open(_ email: Email? = nil) {
        guard let url = account?.webPage(email?.emailId) else { return }
        NSWorkspace.shared.open(url)
        Task { try? await Task.sleep(for: .seconds(5)); await refresh() } // the web app has marked it read by then
    }
}

struct SignInView: View {
    let inbox: Inbox
    let done: () -> Void
    @State private var account = Account()
    @State private var busy = false
    @FocusState private var typing: Bool
    @State private var error: String?

    var body: some View {
        Form {
            Group {
                TextField("Server", text: $account.server)
                TextField("Username (optional)", text: $account.username)
                SecureField("App password or API token", text: $account.secret)
                TextField("Web address of a message", text: Binding { account.web ?? Account.defaultWeb } set: { account.web = $0 })
            }
            .focused($typing)
            Text(error ?? "Create an app password with JMAP access in your mail server's settings. Leave the username empty to send it as a token.\n\nThe web address is what a click on a message opens: a path on your server, or a full address, with {id} for the message.")
                .font(.callout).foregroundStyle(error == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .fixedSize(horizontal: false, vertical: true)
            Button("Sign In") { signIn() }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || account.server.isEmpty || account.secret.isEmpty)
        }
        .autocorrectionDisabled()
        .padding(20)
        .frame(width: 460)
    }

    private func signIn() {
        busy = true; error = nil
        typing = false // or macOS's "Passwords…" bubble, attached to the field, brings the window back after it closes
        account.secret = account.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                try await inbox.signIn(account)
                done()
            } catch { self.error = error.localizedDescription; busy = false }
        }
    }
}
