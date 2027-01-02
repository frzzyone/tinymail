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
    @Environment(\.horizontalSizeClass) private var width

    var body: some View {
        @Bindable var store = store
        NavigationSplitView(preferredCompactColumn: $column) { MailboxList() } content: { MessageList(isAlone: width == .compact) } detail: {
            if let id = store.emailID { Reader(email: store.opened?.id == id ? store.opened : nil).id(id) }
            else {
                ContentUnavailableView("No message selected", systemImage: "envelope")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).overlay(alignment: .bottom) { UndoLabel() }
            }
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
    let isAlone: Bool // not beside the open message
    @Environment(Store.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    /// Hold an avatar to start picking emails to act on together. Not the list's own edit mode, which moves the rows aside.
    @State private var picked: Set<Email.ID> = []
    /// Those still in the list.
    private var chosen: [Email] { picked.isEmpty ? [] : store.emails.filter { picked.contains($0.id) } }

    var body: some View {
        @Bindable var store = store
        let chosen = chosen, isPicking = !chosen.isEmpty
        List(selection: $store.emailID) {
            ForEach(store.emails) { email in
                let isPicked = picked.contains(email.id)
                MessageRow(email: email, isPicked: isPicked) { picked.insert(email.id) }
                    .contentShape(Rectangle().inset(by: -20)) // the whole row, with its margins
                    .gesture(TapGesture().onEnded { picked.formSymmetricDifference([email.id]) }, isEnabled: isPicking)
                    .selectionDisabled(isPicking)
                    .listRowBackground(isPicked ? Color.icon(colorScheme).opacity(0.13) : nil)
                    .accessibilityAddTraits(isPicked ? .isSelected : [])
                    .accessibilityAction(named: isPicked ? "Deselect" : "Select") { picked.formSymmetricDifference([email.id]) }
                    .swipeActions(edge: .leading) {
                        if !isPicking {
                            Button(email.isUnread ? "Read" : "Unread", systemImage: email.isUnread ? "envelope.open" : "envelope.badge") {
                                Task { await store.setRead(email, email.isUnread) }
                            }.tint(.blue)
                        }
                    }
                    // Tinted, not role: .destructive, which would drop the row for good even if the server refuses.
                    .swipeActions(edge: .trailing) {
                        if store.canTrash(email), !isPicking {
                            Button("Delete", systemImage: "trash") { store.trash([email]) }.tint(.red)
                        }
                        if store.canArchive(email), !isPicking {
                            Button("Archive", systemImage: "archivebox") { store.archive([email]) }.tint(.purple)
                        }
                    }
            }
            if !store.list.reachedEnd, !store.isOffline {
                ProgressView().frame(maxWidth: .infinity)
                    .task(id: store.list.next.map(\.after)) { await store.loadMore() }
            }
        }
        .id(store.filter) // starts at the top again
        .listStyle(.plain)
        .contentMargins(.bottom, (store.isOffline ? OfflineLabel.floating : 0) + (isPicking ? 56 : 0), for: .scrollContent)
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) {
                if store.isOffline, !store.emails.isEmpty { OfflineLabel().float() }
                if isAlone { UndoLabel() }
                if isPicking { buttons(chosen) }
            }
        }
        .sensoryFeedback(.selection, trigger: picked)
        .onChange(of: store.query) { picked = [] }
        .onChange(of: store.emailID) { if store.emailID != nil { picked = [] } } // a notification was tapped
        .overlay {
            if store.emails.isEmpty, store.list.reachedEnd {
                if store.isOffline { OfflineLabel().foregroundStyle(.secondary) }
                else if store.isLoading { ProgressView() }
                else if !store.query.search.isEmpty { ContentUnavailableView.search(text: store.query.search) }
                else { ContentUnavailableView(store.filter?.none ?? "No messages", systemImage: store.filter?.icon ?? "tray") }
            }
        }
        .navigationTitle(isPicking ? "\(chosen.count) selected" : store.showsAllInboxes ? "All Inboxes" : store.mailboxes.first { $0.id == store.mailboxID }?.name ?? "Mail")
        // Behind the list, so it can go away without making the list anew. Only where it is at the bottom: above the rows, they would move up.
        .background {
            if #available(iOS 26, *), isPicking, isAlone {} else { Color.clear.searchable(text: $store.search, prompt: "Search all mail") }
        }
        .navigationBarBackButtonHidden(isPicking)
        .refreshable { await store.refresh() }
        .overlay(alignment: .topTrailing) {
            if store.defaultIdentity != nil { KeyButton(title: "New Message", shortcut: .init("n", modifiers: .command), action: compose) }
        }
        .toolbar {
            if isPicking {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel", systemImage: "xmark") { picked = [] } }
                ToolbarItem(placement: .primaryAction) { Button("Select All") { picked = Set(store.emails.map(\.id)) } }
            } else {
                ToolbarItem(placement: .primaryAction) { filterMenu }
                if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) } // two circles, not one capsule
                if store.defaultIdentity != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Compose", systemImage: "square.and.pencil") { compose() }
                    }
                }
            }
        }
    }

    /// What the Compose button and ⌘N both do.
    private func compose() {
        guard let identity = store.defaultIdentity else { return }
        store.draft = Draft(from: identity)
    }

    /// What can be done with the picked emails. Those that can't be archived or deleted stay picked, to show that nothing happened to them.
    private func buttons(_ chosen: [Email]) -> some View {
        let flags = chosen.contains { !$0.isFlagged }, reads = chosen.contains(where: \.isUnread)
        return HStack {
            if chosen.contains(where: store.canArchive) {
                HoldButton("Archive", "archivebox") { store.archive(chosen); picked.subtract(chosen.filter(store.canArchive).map(\.id)) }
                Spacer()
            }
            if chosen.contains(where: store.canTrash) {
                HoldButton("Delete", "trash") { store.trash(chosen); picked.subtract(chosen.filter(store.canTrash).map(\.id)) }
                Spacer()
            }
            HoldButton(flags ? "Flag" : "Unflag", flags ? "flag" : "flag.slash") { store.flag(chosen.filter { $0.isFlagged != flags }, flags); picked = [] }
            Spacer()
            HoldButton(reads ? "Mark as Read" : "Mark as Unread", reads ? "envelope.open" : "envelope.badge") { store.markRead(chosen, reads); picked = [] }
        }
        .padding(.horizontal, 28)
    }

    /// Its color is the only sign that a filter is on. A line under the title moved the title and the list as it came and went.
    @ViewBuilder private var filterMenu: some View {
        let menu = Menu(store.filter.map { "Filter: \($0.rawValue)" } ?? "Filter", systemImage: "line.3.horizontal.decrease") {
            ForEach(MailFilter.allCases, id: \.self) { filter in
                Toggle(filter.rawValue, systemImage: filter.icon,
                       isOn: Binding { store.filter == filter } set: { store.filter = $0 ? filter : nil })
            }
        }
        .tint(store.filter == nil ? nil : .icon(colorScheme))
        if #available(iOS 26, *) { menu } else { menu.symbolVariant(store.filter == nil ? .none : .circle.fill) }
    }
}

private extension MailFilter {
    var icon: String {
        switch self {
        case .unread: "envelope.badge"
        case .flagged: "flag"
        case .attachment: "paperclip"
        }
    }
    var none: String {
        switch self {
        case .unread: "No unread messages"
        case .flagged: "No flagged messages"
        case .attachment: "No messages with attachments"
        }
    }
}

/// Shown instead of an alert, since the app keeps trying by itself.
struct OfflineLabel: View {
    var body: some View {
        Label("Can't reach the server. Trying again…", systemImage: "wifi.exclamationmark")
            .font(.footnote)
    }

    /// Over the mail, so nothing moves when it comes and goes, and taps go through it.
    func float() -> some View {
        padding(.horizontal, 14).padding(.vertical, 9).modifier(Glass(shape: .capsule)).padding(.bottom, 10).allowsHitTesting(false)
    }
    /// How much further the mail under it scrolls, to get clear of it.
    static let floating: CGFloat = 48
}

/// Floats like the label above, for as long as the last change can be taken back.
struct UndoLabel: View {
    @Environment(Store.self) private var store
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let undo = store.undo {
            HStack(spacing: 14) {
                Label(undo.text, systemImage: undo.icon)
                Button("Undo") { store.takeBack() }
                    .buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(Color.icon(colorScheme))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Color.icon(colorScheme).opacity(0.16), in: .capsule)
                    .padding(.vertical, 6).contentShape(.rect).padding(.vertical, -6) // 44 points to tap, the look as it was
            }
            .font(.subheadline).lineLimit(1)
            .padding(.leading, 16).padding([.trailing, .vertical], 7)
            .modifier(Glass(shape: .capsule)).padding(.bottom, 10)
            .transition(.opacity)
        }
    }
}

struct MessageRow: View {
    let email: Email
    let isPicked: Bool
    let onHold: () -> Void // of the avatar
    @Environment(Store.self) private var store
    @Environment(\.colorScheme) private var colorScheme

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
                .overlay {
                    if isPicked {
                        Circle().fill(Color.icon(colorScheme)).overlay {
                            Image(systemName: "checkmark").font(.title3.bold()).foregroundStyle(colorScheme == .dark ? .black : .white)
                        }
                        .accessibilityHidden(true)
                    }
                }
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in onHold() }) // simultaneous, or a short tap would no longer open the message
            text
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .accessibilityElement(children: .combine)
        .accessibilityActions { if let code = store.code(in: email) { Button("Copy code \(code)") { copyCode(code) } } }
    }

    private var text: some View {
        // One clock for the date and for the code, which goes when the mail is an hour old.
        TimelineView(.everyMinute) { clock in
            let now = max(clock.date, .now)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(who).font(.headline).fontWeight(email.isUnread ? .bold : .regular)
                    Spacer()
                    if email.isFlagged { Image(systemName: "flag.fill").foregroundStyle(.orange).accessibilityLabel("Flagged") }
                    if email.hasAttachment { Image(systemName: "paperclip").accessibilityLabel("Has attachment") }
                    Text(email.receivedAt.inList(now: now))
                }
                .font(.subheadline)
                .foregroundStyle(.primary)
                Text(email.title).font(.subheadline)
                HStack(spacing: 8) {
                    Text(email.preview.replacing("\n", with: " ")).font(.subheadline).foregroundStyle(.secondary)
                    if let code = store.code(in: email, now: now) {
                        Spacer(minLength: 0)
                        CodeChip(code: code)
                    }
                }
            }
            .lineLimit(1)
        }
    }
}

/// A sign-in code at the end of a row's last line. A tap copies it without opening the mail.
private struct CodeChip: View {
    let code: String
    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false

    var body: some View {
        Button { copyCode(code); copied = true } label: {
            HStack(spacing: 4) {
                // The tick takes the icon's place, so the width stays.
                Image(systemName: "doc.on.doc").opacity(copied ? 0 : 1).overlay { if copied { Image(systemName: "checkmark") } }
                Text(code).monospacedDigit()
            }
            .font(.footnote.weight(.semibold)).foregroundStyle(Color.icon(colorScheme))
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(Color.icon(colorScheme).opacity(0.18), in: .capsule)
        }
        .buttonStyle(.borderless) // in a list, any other style hands the tap to the row
        // 44 points to tap, and lower than the line it is in: no row grows or shrinks when it comes or goes.
        .padding(.vertical, 10).contentShape(.rect).padding(.vertical, -14)
        .fixedSize()
        .sensoryFeedback(.success, trigger: copied) { _, now in now }
        .task(id: copied) { if copied, (try? await Task.sleep(for: .seconds(2))) != nil { copied = false } }
        .accessibilityHidden(true) // VoiceOver gets it as an action of the row
    }
}

/// Floats like UndoLabel, over an open mail that carries a sign-in code.
struct CodeLabel: View {
    let code: String
    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false

    var body: some View {
        HStack(spacing: 14) {
            Label(code, systemImage: "key").monospacedDigit().accessibilityLabel("Sign-in code \(code)")
            Button { copyCode(code); copied = true } label: {
                // As wide as the longer word, so nothing moves when it changes.
                Text("Copied").hidden().overlay { Text(copied ? "Copied" : "Copy") }
            }
            .buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(Color.icon(colorScheme))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(Color.icon(colorScheme).opacity(0.16), in: .capsule)
            .padding(.vertical, 6).contentShape(.rect).padding(.vertical, -6) // 44 points to tap, the look as it was
            .accessibilityLabel(copied ? "Copied" : "Copy code")
        }
        .font(.subheadline).lineLimit(1)
        .padding(.leading, 16).padding([.trailing, .vertical], 7)
        .modifier(Glass(shape: .capsule)).padding(.bottom, 10)
        .sensoryFeedback(.success, trigger: copied) { _, now in now }
        .task(id: copied) { if copied, (try? await Task.sleep(for: .seconds(2))) != nil { copied = false } }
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
    @State private var showsAssistant = false
    @State private var written: Draft? // by the assistant, opened once its sheet is gone
    @State private var leaving: Unsubscribe? // how this mail's list can be left, once known
    @State private var asksToLeave = false
    @State private var left = false
    @State private var code: String? // the sign-in code this mail carries, if it is fresh

    /// The list's copy, when it has one, carries the current flags.
    private var current: Email? { store.emails.first { $0.id == email?.id } ?? email }

    var body: some View {
        Group {
            if let email {
                VStack(spacing: 0) {
                    header(email)
                    Divider()
                    // Remote images tell the sender the mail was opened. Spammers shouldn't learn that.
                    MessageBody(html: email.page(remoteImages: remoteImages || !store.isSpam(email)), paper: email.hasHTML ? .white : .clear,
                                // The last lines can scroll clear of the buttons.
                                bottom: 72 + (store.isOffline ? OfflineLabel.floating : 0) + (code == nil ? 0 : OfflineLabel.floating)) { key in
                        guard let jmap = store.jmap, let part = email.image(key) else { throw URLError(.fileDoesNotExist) }
                        return (try await jmap.data(part, account: email.accountId, of: email.emailId), part.type)
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .overlay(alignment: .bottom) { buttons(email, current ?? email) }
                }
            } else {
                Group { if store.isOffline { OfflineLabel().foregroundStyle(.secondary) } else { ProgressView() } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).overlay(alignment: .bottom) { UndoLabel() }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if let email, let current { actions(email, current) } }
        .overlay(alignment: .topTrailing) { if let email, let current { keys(email, current) } }
        .quickLookPreview($preview)
        .sheet(isPresented: $showsAssistant) { if let written { store.draft = written; self.written = nil } } content: {
            if #available(iOS 26, *), let email {
                AssistantView(email: email, identities: store.identities(of: email.accountId)) { written = $0; showsAssistant = false }
            }
        }
        .task(id: email?.id) {
            leaving = nil; left = false
            code = email.flatMap { store.code(in: $0, text: $0.plainText) } // once: its text is long, and never changes
            if let email { leaving = await store.unsubscribeWay(email) }
        }
        .confirmationDialog("Unsubscribe from \(email?.from?.first?.display ?? "this list")?",
                            isPresented: $asksToLeave, titleVisibility: .visible) {
            Button("Unsubscribe", role: .destructive) {
                Task {
                    guard let email, let leaving, await store.unsubscribe(email, leaving) else { return }
                    if case .oneClick = leaving { left = true } // a draft or a page is not done yet
                }
            }
        }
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
            // The tap on the header, for VoiceOver.
            let to = Text("To \(((email.to ?? []) + (email.cc ?? [])).map(expanded ? \.email : \.display).joined(separator: ", "))")
                .accessibilityAction(named: expanded ? "Show Names Only" : "Show Addresses") { expanded.toggle() }
                .lineLimit(expanded ? nil : 1)
            if expanded {
                to.font(.caption)
                Text(date).font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    to // limited to one line where it is made, since it is no longer a Text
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
                                Task { await store.persist("download") { preview = try await store.jmap?.download(file, account: email.accountId, of: email.emailId) } }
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
        return VStack(spacing: 0) {
            if store.isOffline { OfflineLabel().float() }
            UndoLabel()
            if let code { CodeLabel(code: code) }
            HStack {
                if store.canArchive(current) {
                    HoldButton("Archive", "archivebox", hold: store.canTrash(current) ? "Delete" : nil) {
                        store.archive([current])
                    } onHold: { store.trash([current]) }
                } else if store.canTrash(current) {
                    HoldButton("Delete", "trash") { store.trash([current]) }
                }
                Spacer()
                if !identities.isEmpty {
                    HoldButton("Reply All", "arrowshape.turn.up.left.2", hold: "Reply") {
                        reply(email, all: true)
                    } onHold: { reply(email, all: false) }
                }
                Spacer()
                if !identities.isEmpty {
                    HoldButton("Forward", "arrowshape.turn.up.right") { forward(email) }
                }
            }
            .padding(.horizontal, 28)
            .background { Fade().padding(.top, -36).ignoresSafeArea(edges: .bottom).allowsHitTesting(false) }
            .environment(\.colorScheme, .dark)
        }
        // For the labels: HTML mail is drawn on white, also in dark mode.
        .environment(\.colorScheme, email.hasHTML ? .light : colorScheme)
    }

    // MARK: What the glass buttons, the More menu and the keyboard all do

    private func reply(_ email: Email, all: Bool) {
        guard let draft = email.reply(all: all, identities: store.identities(of: email.accountId)) else { return }
        store.draft = draft
    }

    private func forward(_ email: Email) {
        guard let draft = email.forward(identities: store.identities(of: email.accountId)) else { return }
        store.draft = draft
    }

    private func flag(_ current: Email) { store.flag([current], !current.isFlagged) }

    private func toggleRead(_ current: Email) { Task { await store.setRead(current, current.isUnread) } }

    /// The shortcuts, on buttons that are seen by nobody: the same actions as the buttons and menu items, under
    /// the same conditions, so nothing here can be reached that a tap can't.
    @ViewBuilder private func keys(_ email: Email, _ current: Email) -> some View {
        if !store.identities(of: email.accountId).isEmpty {
            KeyButton(title: "Reply", shortcut: .init("r", modifiers: .command)) { reply(email, all: false) }
            KeyButton(title: "Reply to All", shortcut: .init("r", modifiers: [.command, .shift])) { reply(email, all: true) }
            KeyButton(title: "Forward", shortcut: .init("f", modifiers: [.command, .shift])) { forward(email) }
        }
        if store.canArchive(current) {
            KeyButton(title: "Archive", shortcut: .init("a", modifiers: [.command, .control])) { store.archive([current]) }
        }
        if store.canTrash(current) {
            KeyButton(title: "Move to Trash", shortcut: .init(.delete, modifiers: .command)) { store.trash([current]) }
        }
        KeyButton(title: current.isFlagged ? "Unflag" : "Flag", shortcut: .init("l", modifiers: [.command, .shift])) { flag(current) }
        KeyButton(title: current.isUnread ? "Mark as Read" : "Mark as Unread", shortcut: .init("u", modifiers: [.command, .shift])) {
            toggleRead(current)
        }
    }

    @ToolbarContentBuilder private func actions(_ email: Email, _ current: Email) -> some ToolbarContent {
        // Not in Spam: a neat summary makes a scam look better than it is.
        if #available(iOS 26, *), Assistant.isReady, !store.isSpam(email) {
            ToolbarItem(placement: .topBarTrailing) { Button("Assistant", systemImage: "sparkles") { showsAssistant = true } }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu("More", systemImage: "ellipsis") {
                if email.hasHTML, !remoteImages, store.isSpam(email) {
                    Button("Load Remote Images", systemImage: "photo") { remoteImages = true }
                }
                Button(current.isFlagged ? "Unflag" : "Flag", systemImage: current.isFlagged ? "flag.slash" : "flag") {
                    flag(current)
                }
                Button(current.isUnread ? "Mark as Read" : "Mark as Unread", systemImage: "envelope.badge") {
                    toggleRead(current)
                }
                Menu("Move To", systemImage: "folder") {
                    ForEach((store.allMailboxes[current.accountId] ?? []).filter { current.mailboxIds[$0.id] != true }) { box in
                        Button(box.name, systemImage: box.icon) { store.move(current, to: box) }
                    }
                }
                if leaving != nil {
                    Button(left ? "Unsubscribed" : "Unsubscribe", systemImage: "bell.slash") { asksToLeave = true }
                        .disabled(left)
                }
            }
        }
    }
}

/// Darkens the mail behind the buttons, whatever its colors. Eased, so no edge shows where it starts.
private struct Fade: View {
    var body: some View {
        LinearGradient(stops: stride(from: 0, through: 1, by: 0.1).map {
            .init(color: .black.opacity(0.95 * UnitCurve.easeInOut.value(at: $0)), location: $0 * 0.85)
        }, startPoint: .top, endPoint: .bottom)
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
            .modifier(Glass(shape: .circle))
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

/// A button that exists for the keyboard alone: no frame of its own, nothing drawn, and out of VoiceOver's way, so
/// no screen changes and no element is added. A `Button` in the hierarchy is what SwiftUI needs to install the
/// shortcut at all — a plain view with `.keyboardShortcut` never fires.
private struct KeyButton: View {
    let title: String // what iOS shows in the list of shortcuts while ⌘ is held
    let shortcut: KeyboardShortcut
    let action: () -> Void

    var body: some View {
        Group {
            Button(title, action: action)
                .keyboardShortcut(shortcut)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityHidden(true)
    }
}

private struct Glass<S: Shape>: ViewModifier {
    let shape: S
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(), in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

/// Untrusted sender HTML: no JavaScript, nothing remote but images (see `Email.page`), and links open outside the app.
struct MessageBody: UIViewRepresentable {
    let html: String
    let paper: UIColor // the page's own background, for the space past its end
    let bottom: CGFloat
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
        view.isOpaque = false // no white flash in dark mode
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.image = image
        if view.scrollView.contentInset.bottom != bottom { view.scrollView.contentInset.bottom = bottom }
        guard context.coordinator.html != html else { return }
        context.coordinator.html = html
        view.backgroundColor = paper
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
    /// An address to send to, which is all the Send button and ⇧⌘D wait for.
    private var canSend: Bool { !(to + cc).trimmingCharacters(in: .whitespaces).isEmpty }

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
                            .disabled(!canSend)
                    }
                }
            }
            .alert("Something went wrong", isPresented: Binding { error != nil } set: { if !$0 { error = nil } }) {
            } message: { Text(error ?? "") }
        }
        .overlay(alignment: .topTrailing) {
            if !sending, canSend { KeyButton(title: "Send", shortcut: .init("d", modifiers: [.command, .shift]), action: send) }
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
