import SwiftUI
import QuickLook
import WebKit

// MARK: Sign in

struct LoginView: View {
    @Environment(Store.self) private var store
    @State private var account = Account()
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server", text: $account.server).keyboardType(.URL)
                    TextField("Username (optional)", text: $account.username).textContentType(.username)
                    SecureField("App password or API token", text: $account.secret)
                } footer: {
                    Text("Create an app password with JMAP access in your mail server's settings. Leave the username empty to send it as a token.")
                }
                Button { signIn() } label: {
                    if busy { ProgressView() } else { Text("Sign In") }
                }
                .disabled(busy || account.server.isEmpty || account.secret.isEmpty)
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("Tinymail")
        }
    }

    private func signIn() {
        busy = true
        account.secret = account.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do { try await store.connect(account) } catch { store.error = error.localizedDescription }
            busy = false
        }
    }
}

/// Launch with a saved account. Being offline must not sign anyone out.
struct ConnectingView: View {
    @Environment(Store.self) private var store
    @State private var failure: String?
    @State private var isTemporary = false

    var body: some View {
        if let failure {
            ContentUnavailableView {
                Label("Can't connect", systemImage: "wifi.exclamationmark")
            } description: { Text(failure) } actions: {
                Button("Try Again") { self.failure = nil }.buttonStyle(.borderedProminent)
                Button("Sign Out", role: .destructive) { store.signOut() }
            }
            .task { if isTemporary, (try? await Task.sleep(for: .seconds(10))) != nil { self.failure = nil } }
        } else {
            ProgressView().task {
                guard !store.restore(), let account = store.account else { return }
                do { try await store.connect(account) } catch { isTemporary = error.isTemporary; failure = error.localizedDescription }
            }
        }
    }
}

// MARK: Mail

struct MailView: View {
    @Environment(Store.self) private var store
    @State private var column = NavigationSplitViewColumn.content

    var body: some View {
        @Bindable var store = store
        NavigationSplitView(preferredCompactColumn: $column) { MailboxList() } content: { MessageList() } detail: {
            if let id = store.emailID { Reader(email: store.opened?.id == id ? store.opened : nil).id(id) }
            else { ContentUnavailableView("No message selected", systemImage: "envelope") }
        }
        // Loading lives here, not on the columns: on iPhone a column's own .task doesn't run again for the second
        // message opened, and does run again (losing the scroll position) each time you come back to the list.
        .task(id: store.query) {
            if !store.query.search.isEmpty {
                try? await Task.sleep(for: .milliseconds(300)) // debounce typing
                if Task.isCancelled { return }
            }
            await store.refresh()
        }
        .task(id: store.emailID) { await store.openSelected() }
        .task(id: store.isOffline) { while store.isOffline, (try? await Task.sleep(for: .seconds(10))) != nil { await store.refresh() } }
        .sheet(item: $store.draft) { ComposeView(draft: $0) }
    }
}

struct MailboxList: View {
    @Environment(Store.self) private var store
    @State private var confirmSignOut = false

    var body: some View {
        @Bindable var store = store
        List(selection: $store.mailboxID) {
            if let jmap = store.jmap, jmap.accounts.count > 1 {
                Section {
                    // Links, not tagged rows: those ignore a tap on a mailbox the app itself had opened.
                    NavigationLink(value: Store.allInboxes) {
                        Label("All Inboxes", systemImage: "tray.2")
                            .badge(store.unread)
                    }
                }
                Section {
                    Picker("Account", selection: Binding { store.accountID ?? "" } set: { store.show($0) }) {
                        ForEach(jmap.accounts) { Text($0.name).tag($0.id) }
                    }
                }
            }
            Section {
                ForEach(rows, id: \.box.id) { row in
                    NavigationLink(value: row.box.id) {
                        Label(row.box.name, systemImage: row.box.icon).badge(row.box.unreadEmails)
                    }
                    .padding(.leading, CGFloat(row.depth) * 16)
                }
            }
        }
        .navigationTitle("Mailboxes")
        .refreshable { await store.refresh() }
        .toolbar {
            Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") { confirmSignOut = true }
                .confirmationDialog("Sign out and remove the saved login?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                    Button("Sign Out", role: .destructive) { store.signOut() }
                }
        }
    }

    /// Depth-first, so children sit under their parent.
    private var rows: [(box: Mailbox, depth: Int)] {
        let visible = Set(store.mailboxes.map(\.id))
        // A shared folder's parent may be hidden from us; show the folder at the top level then.
        let children = Dictionary(grouping: store.mailboxes) { $0.parentId.flatMap { visible.contains($0) ? $0 : nil } }
        func walk(_ parent: String?, _ depth: Int) -> [(box: Mailbox, depth: Int)] {
            (children[parent] ?? []).sorted { ($0.sortOrder, $0.name) < ($1.sortOrder, $1.name) }
                .flatMap { [($0, depth)] + walk($0.id, depth + 1) }
        }
        return walk(nil, 0)
    }
}

extension Mailbox {
    var icon: String {
        switch role {
        case "inbox": "tray"
        case "drafts": "doc"
        case "sent": "paperplane"
        case "archive": "archivebox"
        case "trash": "trash"
        case "junk": "xmark.bin"
        default: "folder"
        }
    }
}

struct MessageList: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        List(selection: $store.emailID) {
            if store.isOffline, !store.emails.isEmpty {
                OfflineLabel()
            }
            ForEach(store.emails) { email in
                MessageRow(email: email)
                    .swipeActions(edge: .leading) {
                        Button(email.isUnread ? "Read" : "Unread", systemImage: email.isUnread ? "envelope.open" : "envelope.badge") {
                            Task { await store.set("$seen", email.isUnread, for: email) }
                        }.tint(.blue)
                    }
                    // Tinted, not role: .destructive, which would drop the row before the server agrees.
                    .swipeActions(edge: .trailing) {
                        if store.canTrash(email) {
                            Button("Delete", systemImage: "trash") { Task { await store.trash(email) } }.tint(.red)
                        }
                        if store.canArchive(email) {
                            Button("Archive", systemImage: "archivebox") { Task { await store.archive(email) } }.tint(.purple)
                        }
                    }
            }
            if !store.list.reachedEnd, !store.isOffline {
                ProgressView().frame(maxWidth: .infinity)
                    .task(id: store.list.next.map(\.after)) { await store.loadMore() }
            }
        }
        .listStyle(.plain)
        .overlay {
            if store.emails.isEmpty, store.list.reachedEnd {
                if store.isOffline { OfflineLabel() }
                else if store.isLoading { ProgressView() }
                else if !store.query.search.isEmpty { ContentUnavailableView.search(text: store.query.search) }
                else { ContentUnavailableView("No messages", systemImage: "tray") }
            }
        }
        .navigationTitle(store.showsAllInboxes ? "All Inboxes" : store.mailboxes.first { $0.id == store.mailboxID }?.name ?? "Mail")
        .searchable(text: $store.search, prompt: "Search all mail")
        .refreshable { await store.refresh() }
        .toolbar {
            if let identity = store.defaultIdentity {
                Button("Compose", systemImage: "square.and.pencil") { store.draft = Draft(from: identity) }
            }
        }
    }
}

/// Shown instead of an alert, since the app keeps trying by itself.
struct OfflineLabel: View {
    var body: some View {
        Label("Can't reach the server. Trying again…", systemImage: "wifi.exclamationmark")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

struct MessageRow: View {
    let email: Email
    @Environment(Store.self) private var store

    private var isMine: Bool {
        let sender = email.from?.first?.email.lowercased()
        return email.to?.isEmpty == false && store.identities(of: email.accountId).contains { $0.email.lowercased() == sender }
    }

    /// Who the message is with: the recipients when I sent it, otherwise the sender.
    private var who: String {
        if isMine, let to = email.to { return "To: " + to.map(\.display).joined(separator: ", ") }
        return email.from?.first?.display ?? "(No sender)"
    }

    var body: some View {
        HStack(spacing: 12) {
            // What I sent says nothing about whether its recipient is genuine, but I chose the address.
            Avatar(address: (isMine ? email.to : email.from)?.first, isUnread: email.isUnread,
                   showsLogo: !store.isSpam(email) && (isMine || store.genuine.contains(email.id)))
            text
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .accessibilityElement(children: .combine)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(who).font(.headline).fontWeight(email.isUnread ? .bold : .regular)
                Spacer()
                if email.isFlagged { Image(systemName: "flag.fill").foregroundStyle(.orange).accessibilityLabel("Flagged") }
                if email.hasAttachment { Image(systemName: "paperclip").accessibilityLabel("Has attachment") }
                Text(email.receivedAt, format: Calendar.current.isDateInToday(email.receivedAt)
                     ? .dateTime.hour().minute() : .dateTime.day().month())
            }
            .font(.subheadline)
            .foregroundStyle(.primary)
            Text(email.title).font(.subheadline)
            Text(email.preview.replacing("\n", with: " ")).font(.subheadline).foregroundStyle(.secondary)
            if store.showsAllInboxes, let account = store.jmap?.accounts.first(where: { $0.id == email.accountId }) {
                Text(account.name).font(.caption).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
    }
}

// MARK: Reader

struct Reader: View {
    let email: Email? // nil while loading
    @Environment(Store.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @State private var remoteImages = false // asked for by hand, in Spam
    @State private var expanded = false // the header's full addresses
    @State private var preview: URL?

    /// The list's copy, when it has one, carries the current flags.
    private var current: Email? { store.emails.first { $0.id == email?.id } ?? email }

    var body: some View {
        Group {
            if let email {
                VStack(spacing: 0) {
                    if store.isOffline { OfflineLabel().padding(.top, 8) }
                    header(email)
                    Divider()
                    // Remote images tell the sender the mail was opened. Spammers shouldn't learn that.
                    MessageBody(html: email.page(remoteImages: remoteImages || !store.isSpam(email))) { key in
                        guard let jmap = store.jmap, let part = email.image(key) else { throw URLError(.fileDoesNotExist) }
                        return (try await jmap.data(part, account: email.accountId), part.type)
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .overlay(alignment: .bottom) { buttons(email, current ?? email) }
                }
            } else if store.isOffline { OfflineLabel() } else { ProgressView() }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if let email, let current { actions(email, current) } }
        .quickLookPreview($preview)
    }

    private func header(_ email: Email) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(email.title).font(.headline).lineLimit(expanded ? nil : 2)
            if let sender = email.from?.first {
                // Show the real address too, and never cut it for the name: display names are easy to fake.
                let layout = expanded ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
                layout {
                    Text(sender.display).font(.subheadline.bold()).truncationMode(.middle)
                    if sender.display != sender.email {
                        Text(sender.email).font(.caption).truncationMode(.middle).layoutPriority(1)
                    }
                }
                .lineLimit(expanded ? nil : 1)
            }
            let date = email.receivedAt.formatted(date: .abbreviated, time: .shortened)
            let to = Text("To \(((email.to ?? []) + (email.cc ?? [])).map(expanded ? \.email : \.display).joined(separator: ", "))")
            if expanded {
                to.font(.caption)
                Text(date).font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    to.lineLimit(1)
                    Spacer()
                    Text(date).foregroundStyle(.secondary).layoutPriority(1)
                }
                .font(.caption)
            }
            if !email.listedFiles.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(email.listedFiles, id: \.self) { file in
                            Button(file.name ?? "Attachment", systemImage: "paperclip") {
                                Task { await store.persist("download") { preview = try await store.jmap?.download(file, account: email.accountId) } }
                            }
                        }
                    }
                }
                .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal).padding(.vertical, 8)
        .contentShape(.rect)
        .onTapGesture { expanded.toggle() }
    }

    /// Float over the mail, so there is no bar taking space from it.
    private func buttons(_ email: Email, _ current: Email) -> some View {
        let identities = store.identities(of: email.accountId)
        return HStack {
            if store.canArchive(current) {
                HoldButton("Archive", "archivebox", hold: store.canTrash(current) ? "Delete" : nil) {
                    Task { await store.archive(current) }
                } onHold: { Task { await store.trash(current) } }
            } else if store.canTrash(current) {
                HoldButton("Delete", "trash") { Task { await store.trash(current) } }
            }
            Spacer()
            if !identities.isEmpty {
                HoldButton("Reply All", "arrowshape.turn.up.left.2", hold: "Reply") {
                    store.draft = email.reply(all: true, identities: identities)
                } onHold: { store.draft = email.reply(all: false, identities: identities) }
            }
            Spacer()
            if !identities.isEmpty {
                HoldButton("Forward", "arrowshape.turn.up.right") { store.draft = email.forward(identities: identities) }
            }
        }
        .padding(.horizontal, 28)
        // HTML mail is drawn on white, also in dark mode.
        .environment(\.colorScheme, email.hasHTML ? .light : colorScheme)
    }

    private func actions(_ email: Email, _ current: Email) -> some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu("More", systemImage: "ellipsis") {
                if email.hasHTML, !remoteImages, store.isSpam(email) {
                    Button("Load Remote Images", systemImage: "photo") { remoteImages = true }
                }
                Button(current.isFlagged ? "Unflag" : "Flag", systemImage: current.isFlagged ? "flag.slash" : "flag") {
                    Task { await toggle("$flagged", !current.isFlagged, current) }
                }
                Button(current.isUnread ? "Mark as Read" : "Mark as Unread", systemImage: "envelope.badge") {
                    Task { await toggle("$seen", current.isUnread, current) }
                }
                Menu("Move To", systemImage: "folder") {
                    ForEach((store.allMailboxes[current.accountId] ?? []).filter { current.mailboxIds[$0.id] != true }) { box in
                        Button(box.name, systemImage: box.icon) { Task { await store.move(current, to: box) } }
                    }
                }
            }
        }
    }

    private func toggle(_ keyword: String, _ on: Bool, _ current: Email) async {
        await store.set(keyword, on, for: current)
    }
}

/// A round glass button with one action on tap and another on hold.
struct HoldButton: View {
    let title, icon: String
    let hold: String?
    let action, onHold: () -> Void
    @State private var holds = 0

    init(_ title: String, _ icon: String, hold: String? = nil, action: @escaping () -> Void, onHold: @escaping () -> Void = {}) {
        (self.title, self.icon, self.hold, self.action, self.onHold) = (title, icon, hold, action, onHold)
    }

    var body: some View {
        Image(systemName: icon).font(.title3)
            .frame(width: 48, height: 48)
            .contentShape(.circle)
            .modifier(Glass())
            .onTapGesture(perform: action)
            .onLongPressGesture {
                guard hold != nil else { return action() }
                holds += 1
                onHold()
            }
            .sensoryFeedback(.impact, trigger: holds)
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, action)
            .accessibilityActions { if let hold { Button(hold, action: onHold) } }
    }
}

private struct Glass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content.background(.regularMaterial, in: .circle)
        }
    }
}

/// Untrusted sender HTML: no JavaScript, nothing remote but images (see `Email.page`), and links open outside the app.
struct MessageBody: UIViewRepresentable {
    let html: String
    /// Loads a picture inside the message by its `cid:` address. Returns its bytes and type.
    let image: (String) async throws -> (Data, String)

    /// Zooms out until mail wider than the screen fits: when drawn, once its images are in, and when the view's width changes.
    private static let fit = """
        const viewport = document.querySelector('meta[name=viewport]'), page = document.documentElement;
        function fit() {
            // A wider page can switch to a layout that is wider still.
            for (let i = 0; i < 3 && page.scrollWidth > page.clientWidth; i++) viewport.content = 'width=' + page.scrollWidth;
        }
        fit();
        addEventListener('load', fit);
        let width = outerWidth;
        addEventListener('resize', () => {
            if (outerWidth === width) return;
            width = outerWidth;
            viewport.content = 'width=device-width';
            fit();
        });
        """

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile // iPad's desktop mode ignores the viewport
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(context.coordinator, forURLScheme: "cid")
        // The app's own script, apart from the page, still runs with JavaScript off for the mail.
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.fit, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false // a preview would load the page
        view.scrollView.contentInset.bottom = 56 // the last lines can scroll clear of the buttons
        view.isOpaque = false // no white flash in dark mode
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.image = image
        guard context.coordinator.html != html else { return }
        context.coordinator.html = html
        view.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        var html: String?
        var image: ((String) async throws -> (Data, String))?
        private var loads: [ObjectIdentifier: Task<Void, Never>] = [:]

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let id = ObjectIdentifier(task)
            loads[id] = Task {
                let result: Result<(Data, String), any Error>
                do {
                    guard let url = task.request.url, let image,
                          let key = String(url.absoluteString.dropFirst("cid:".count)).removingPercentEncoding
                    else { throw URLError(.badURL) }
                    result = .success(try await image(key))
                } catch { result = .failure(error) }
                // WebKit raises an exception if a task it has stopped is answered.
                guard loads.removeValue(forKey: id) != nil else { return }
                switch result {
                case .success(let (data, type)):
                    task.didReceive(URLResponse(url: task.request.url!, mimeType: type, expectedContentLength: data.count, textEncodingName: nil))
                    task.didReceive(data)
                    task.didFinish()
                case .failure(let error): task.didFailWithError(error)
                }
            }
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
            loads.removeValue(forKey: ObjectIdentifier(task))?.cancel()
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if action.navigationType == .linkActivated {
                if ["http", "https", "mailto", "tel"].contains(url.scheme?.lowercased()) { await UIApplication.shared.open(url) }
                return .cancel
            }
            // Only our own loadHTMLString; cancels meta refresh and frames.
            return url.absoluteString == "about:blank" && action.targetFrame?.isMainFrame == true ? .allow : .cancel
        }
    }
}

// MARK: Compose

struct ComposeView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Draft
    @State private var to: String
    @State private var cc: String
    @State private var sending = false
    @State private var unsent = false
    @State private var error: String?
    @State private var confirmDiscard = false
    private let original: [String]
    private let account: String

    init(draft: Draft) {
        let to = draft.typed?.to ?? draft.to.map(\.email).joined(separator: ", ")
        let cc = draft.typed?.cc ?? draft.cc.map(\.email).joined(separator: ", ")
        _draft = State(initialValue: draft)
        _to = State(initialValue: to)
        _cc = State(initialValue: cc)
        _error = State(initialValue: draft.typed?.sending == true ? JMAPError.maybeSent.errorDescription : nil)
        original = draft.typed == nil ? [to, cc, draft.subject, draft.body] : [] // a restored draft counts as edited
        account = draft.from.accountId
    }

    /// This account's addresses, then any others. Attachments live in one account, so with some it's only this one's.
    private var senders: [Identity] {
        let own = store.identities(of: account)
        return draft.attachments.isEmpty ? own + store.identities.filter { other in !own.contains { $0.email == other.email } } : own
    }

    private var fields: [String] { [to, cc, draft.subject, draft.body] }
    private var isEdited: Bool { fields != original }

    /// Saves the message in case iOS closes the app.
    private func keep() {
        guard store.draft?.id == draft.id, isEdited || sending else { return }
        var copy = draft
        copy.typed = Draft.Typed(to: to, cc: cc, account: draft.from.accountId, sending: sending)
        copy.save()
    }

    var body: some View {
        NavigationStack {
            Form {
                if unsent { Label("Can't reach the server. Your message is kept. Tap Send to try again.", systemImage: "wifi.exclamationmark").font(.footnote) }
                Group {
                    field("To", $to)
                    field("Cc", $cc)
                }
                .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                if senders.count > 1 {
                    Picker("From", selection: $draft.from) {
                        ForEach(senders, id: \.self) { Text($0.email).tag($0) }
                    }
                }
                field("Subject", $draft.subject)
                ForEach(draft.attachments, id: \.self) { Label($0.name ?? "Attachment", systemImage: "paperclip") }
                    .onDelete { draft.attachments.remove(atOffsets: $0) }
                TextField("Message", text: $draft.body, axis: .vertical).lineLimit(12...)
            }
            .disabled(sending)
            .navigationTitle(draft.subject.isEmpty ? "New Message" : draft.subject)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if isEdited { confirmDiscard = true } else { dismiss() } }
                        .disabled(sending)
                        .confirmationDialog("Discard this message?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                            Button("Discard", role: .destructive) { dismiss() }
                        }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if sending { ProgressView() } else {
                        Button("Send", systemImage: "paperplane") { send() }
                            .disabled((to + cc).trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .alert("Something went wrong", isPresented: Binding { error != nil } set: { if !$0 { error = nil } }) {
            } message: { Text(error ?? "") }
        }
        .interactiveDismissDisabled(isEdited || sending)
        .task(id: fields) {
            try? await Task.sleep(for: .seconds(1)) // not on every key
            if !Task.isCancelled { keep() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in keep() }
    }

    /// Keeps its label visible once filled in, so To and Cc can't be confused.
    private func field(_ label: String, _ text: Binding<String>) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("", text: text).accessibilityLabel(label)
        }
    }

    private func send() {
        sending = true; unsent = false; keep()
        Task {
            do {
                draft.to = try Address.parse(to)
                draft.cc = try Address.parse(cc)
                try await store.send(draft)
            } catch {
                // Only when it surely hasn't gone out: `send` reports anything less certain as maybeSent.
                if error.isTemporary { unsent = true } else { self.error = error.localizedDescription }
                sending = false; keep()
            }
        }
    }
}
