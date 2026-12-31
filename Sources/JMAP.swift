// JMAP client (RFC 8620 core, RFC 8621 mail). Foundation only, so dev/check.swift can run it on macOS.
import Foundation

// MARK: Model

struct Mailbox: Codable, Identifiable, Hashable {
    let id, name: String
    let parentId, role: String?
    let sortOrder, unreadEmails: Int
}

struct Address: Codable, Hashable {
    var name: String?
    let email: String
    var display: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? email }
    var json: [String: Any] { ["name": display == email ? NSNull() : display, "email": email] }
}

struct Part: Codable, Hashable {
    let partId, blobId, name, cid: String?
    let type: String
}

struct Email: Codable, Identifiable, Hashable {
    struct BodyValue: Codable, Hashable { let value: String }
    /// JMAP ids are only unique within an account.
    struct ID: Hashable { let account, email: String }
    var id: ID { ID(account: accountId, email: emailId) }
    var accountId = "" // filled in by the client, not part of the JSON
    let emailId: String
    var mailboxIds: [String: Bool]
    var keywords: [String: Bool]
    let from, to, cc, replyTo: [Address]?
    let subject: String?
    let receivedAt: Date
    let preview: String
    let hasAttachment: Bool
    let messageId, references: [String]?
    // Only present when fetched with `email(id:)`.
    let htmlBody, textBody, attachments: [Part]?
    let bodyValues: [String: BodyValue]?

    private enum CodingKeys: String, CodingKey {
        case emailId = "id", mailboxIds, keywords, from, to, cc, replyTo, subject, receivedAt, preview, hasAttachment
        case messageId, references, htmlBody, textBody, attachments, bodyValues
    }
    static let listProperties = ["id", "mailboxIds", "keywords", "from", "to", "cc", "replyTo", "subject",
                                 "receivedAt", "preview", "hasAttachment", "messageId", "references"]
    var isUnread: Bool { keywords["$seen"] != true }
    var isFlagged: Bool { keywords["$flagged"] == true }
    var title: String { subject.flatMap { $0.isEmpty ? nil : $0 } ?? "(No subject)" }
}

struct Identity: Codable, Hashable {
    let id, name, email: String
    var accountId = "" // filled in by the client, not part of the JSON
    private enum CodingKeys: String, CodingKey { case id, name, email }
}

/// One login can reach several accounts, each with its own mailboxes and identities.
struct MailAccount: Identifiable, Hashable {
    let id, name: String
    let canSend: Bool
}

struct Draft: Codable, Identifiable {
    var id = UUID()
    var from: Identity
    var to: [Address] = [], cc: [Address] = []
    var subject = "", body = ""
    var inReplyTo: [String]?, references: [String]?
    var attachments: [Part] = []
    /// What the composer held when the draft was saved: addresses as typed, finished or not.
    var typed: Typed?
    struct Typed: Codable {
        let to, cc: String
        let account: String // the sender's; an identity's own JSON leaves it out
        let sending: Bool
    }
}

/// The message being written, kept on the phone in case iOS closes the app.
extension Draft {
    // Not Caches: iOS may empty that.
    private static let file = URL.applicationSupportDirectory.appending(path: "draft.json")
    static func load() -> Draft? { (try? Data(contentsOf: file)).flatMap(Draft.init(saved:)) }
    static func delete() { try? FileManager.default.removeItem(at: file) }
    func save() {
        try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: Self.file, options: [.atomic, .completeFileProtection])
    }

    init?(saved data: Data) {
        guard var draft = try? JSONDecoder().decode(Draft.self, from: data), let typed = draft.typed else { return nil }
        draft.from.accountId = typed.account
        self = draft
    }
}

struct JMAPError: LocalizedError {
    let errorDescription: String?
    /// The server said no, so nothing was done.
    let refused: Bool
    let type: String?
    var status = 0 // HTTP, if that is what failed
    init(_ message: String, refused: Bool = false, type: String? = nil) { errorDescription = message; self.refused = refused; self.type = type }
    /// A method-level error or SetError object: `{type, description?}`.
    init(_ object: [String: Any]) {
        let type = object["type"] as? String
        self.init(object["description"] as? String ?? "Server error: \(type ?? "unknown")",
                  refused: type != nil && type != "serverPartialFail", type: type) // the one error that leaves changes behind (RFC 8620 section 3.6.2)
    }
    static let maybeSent = JMAPError("The connection to the server failed while sending, so your message may have been sent. Check Sent before trying again.")
}

extension Error {
    /// Trying again later can fix it: no signal, or a server that is busy or down. Not a bad certificate, login or request.
    var isTemporary: Bool {
        if let error = self as? URLError {
            return [.timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                    .dataNotAllowed, .internationalRoamingOff, .callIsActive].contains(error.code)
        }
        guard let error = self as? JMAPError else { return false }
        return error.type == "serverUnavailable" || error.type == "rateLimit"
            || [429, 502, 503, 504].contains(error.status) || 520...524 ~= error.status // Cloudflare's own for a server that is down
    }
}

// MARK: Client

struct JMAP {
    private static let core = "urn:ietf:params:jmap:core"
    private static let mail = "urn:ietf:params:jmap:mail"
    private static let submission = "urn:ietf:params:jmap:submission"
    // Ephemeral: no mail or credentials in the on-disk URL cache.
    private static let http = URLSession(configuration: .ephemeral, delegate: SameHostAuth(), delegateQueue: nil)

    private let authorization, downloadTemplate: String
    private let eventSource: String? // the event source template as the server sent it
    let apiURL, sessionURL: URL
    let session: Data // as the server sent it
    private let maxChanges: Int // in one Email/set
    private let state: String?
    private let latest = Latest()
    private final class Latest { var state: String? }
    /// The server's accounts or addresses are no longer what this client was made with (RFC 8620 section 3.4).
    var isOutdated: Bool { latest.state != nil && latest.state != state }
    let accounts: [MailAccount]
    let primaryAccountId: String

    /// `server` is a session URL or a bare host. An empty `username` means `secret` is an API token.
    init(server: String, username: String, secret: String) async throws {
        let start = try Self.sessionURL(server), authorization = Self.authorization(username, secret)
        var request = URLRequest(url: start)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        let (data, url) = try await Self.fetch(request)
        try self.init(server: start, session: data, from: url, authorization: authorization)
    }

    /// Picks up where the last run left off, without asking the server.
    init(server: String, username: String, secret: String, saved: Snapshot) throws {
        try self.init(server: Self.sessionURL(server), session: saved.session, from: saved.sessionURL,
                      authorization: Self.authorization(username, secret))
    }

    private static func authorization(_ username: String, _ secret: String) -> String {
        username.isEmpty ? "Bearer \(secret)" : "Basic " + Data("\(username):\(secret)".utf8).base64EncodedString()
    }

    private init(server start: URL, session data: Data, from finalURL: URL, authorization: String) throws {
        struct Session: Decodable {
            struct Account: Decodable {
                let name: String
                let accountCapabilities: [String: Ignored]
            }
            struct Ignored: Decodable { init(from decoder: Decoder) {} }
            struct Limits: Decodable { let maxObjectsInSet: Int? }
            let apiUrl, downloadUrl: String
            let eventSourceUrl: String?
            let state: String?
            let primaryAccounts: [String: String]
            let accounts: [String: Account]
            let capabilities: [String: Limits]?
        }
        // The session says where the credentials go next, so it must come from the server the user named.
        guard finalURL.origin == start.origin else {
            throw JMAPError("This server's mail is at \(finalURL.host() ?? "another address"). If you trust it, sign in with that address.")
        }
        guard let session = try? JSONDecoder().decode(Session.self, from: data) else {
            throw JMAPError("That address didn't return a JMAP session. Check the server URL.")
        }
        accounts = session.accounts.filter { $0.value.accountCapabilities[Self.mail] != nil }.map {
            MailAccount(id: $0.key, name: $0.value.name, canSend: $0.value.accountCapabilities[Self.submission] != nil)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        // A server may name no primary account.
        guard let account = session.primaryAccounts[Self.mail] ?? accounts.first?.id else {
            throw JMAPError("This login has no mail account, or the token lacks mail access.")
        }
        self.authorization = authorization
        self.session = data
        maxChanges = max(1, session.capabilities?[Self.core]?.maxObjectsInSet ?? 500) // what RFC 8620 suggests as the least
        state = session.state
        sessionURL = finalURL
        primaryAccountId = account
        downloadTemplate = session.downloadUrl
        eventSource = session.eventSourceUrl
        apiURL = try Self.secure(URL(string: session.apiUrl, relativeTo: finalURL))
    }

    static func sessionURL(_ input: String) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text.contains("://") ? text : "https://" + text) else {
            throw JMAPError("Invalid server URL.")
        }
        if parts.path.isEmpty || parts.path == "/" { parts.path = "/.well-known/jmap" }
        return try secure(parts.url)
    }

    /// Credentials only ever go over https, or to a dev server on this machine.
    private static func secure(_ url: URL?) throws -> URL {
        guard let url, let host = url.host(), !host.isEmpty,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1"].contains(host))
        else { throw JMAPError("The server URL must use https.") }
        return url
    }

    private static func fetch(_ request: URLRequest) async throws -> (Data, URL) {
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw JMAPError("Unexpected response.") }
        switch response.statusCode {
        case 200..<300: return (data, response.url ?? request.url!)
        case 401, 403:
            var error = JMAPError("The server rejected your credentials.", refused: true)
            error.status = response.statusCode
            throw error
        default:
            let problem = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            var error = JMAPError(problem?["detail"] as? String ?? "Server returned HTTP \(response.statusCode).",
                                  refused: 400..<500 ~= response.statusCode)
            error.status = response.statusCode
            throw error
        }
    }

    /// Calls `changed` each time the server says mail changed (RFC 8620 section 7.3), for as long as the connection lasts.
    /// Returns when the server ends it, throws when it breaks or when the server offers no event source.
    func listen(ping: Int = 30, _ changed: () async -> Void) async throws {
        guard let eventSource else { throw JMAPError("This server has no event source.") }
        var url = eventSource
        for (key, value) in ["types": "*", "closeafter": "no", "ping": String(ping)] {
            url = url.replacingOccurrences(of: "{\(key)}", with: value)
        }
        var request = URLRequest(url: try Self.secure(URL(string: url, relativeTo: sessionURL)))
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = Double(ping) * 3
        let (bytes, response) = try await Self.http.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw JMAPError("Unexpected response.") }
        switch response.statusCode {
        case 200: break
        case 401, 403:
            var error = JMAPError("The server rejected your credentials.", refused: true)
            error.status = response.statusCode
            throw error
        default:
            var error = JMAPError("Server returned HTTP \(response.statusCode).")
            error.status = response.statusCode
            throw error
        }
        var name = ""
        for try await line in bytes.lines {
            if line.hasPrefix("event:") { name = line.dropFirst(6).trimmingCharacters(in: .whitespaces) }
            else if line.hasPrefix("data:"), name == "state" { await changed() }
        }
    }

    // MARK: Requests

    /// Sends method calls, each naming its account if it has one, in one request. Results are read back by call index.
    // ponytail: never splits a request. RFC 8620 suggests servers take at least 16 calls, and `emails` makes two per
    // account, so read maxCallsInRequest and send in chunks if a login ever has more than 8.
    private func call(_ calls: [(name: String, account: String?, arguments: [String: Any])], using extra: [String] = [], ahead: Bool = false) async throws -> Results {
        var request = URLRequest(url: apiURL)
        request.httpMethod = "POST"
        request.allowsConstrainedNetworkAccess = !ahead // Low Data Mode
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "using": [Self.core, Self.mail] + extra,
            "methodCalls": calls.enumerated().map { index, call in
                [call.name, call.arguments.merging(call.account.map { ["accountId": $0] } ?? [:]) { $1 }, String(index)] as [Any]
            },
        ])
        let data: Data
        do { data = try await Self.fetch(request).0 }
        catch let error as URLError where error.code == .networkConnectionLost && calls.allSatisfy({ $0.name.hasSuffix("/get") || $0.name.hasSuffix("/query") }) {
            // iOS closes connections while the app is in the background. Only reads are safe to repeat.
            data = try await Self.fetch(request).0
        }
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responses = body["methodResponses"] as? [[Any]] else { throw JMAPError("Malformed response.") }
        latest.state = body["sessionState"] as? String
        return Results(responses: responses)
    }

    private struct Results {
        let responses: [[Any]]

        // First match by call id: onSuccessUpdateEmail appends a second response with the same id.
        func raw(_ index: Int) throws -> [String: Any] {
            guard let response = responses.first(where: { $0.count == 3 && $0[2] as? String == String(index) }),
                  let arguments = response[1] as? [String: Any] else { throw JMAPError("Malformed response.") }
            if response[0] as? String == "error" { throw JMAPError(arguments) }
            return arguments
        }

        func list<T: Decodable>(_ index: Int) throws -> [T] {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                let text = try decoder.singleValueContainer().decode(String.self)
                return (try? Date(text, strategy: .iso8601))
                    ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                    ?? .distantPast
            }
            let data = try JSONSerialization.data(withJSONObject: raw(index)["list"] ?? [])
            return try decoder.decode([T].self, from: data)
        }
    }

    // MARK: Reading

    /// Every account's mailboxes, by account id.
    func mailboxes() async throws -> [String: [Mailbox]] {
        let results = try await call(accounts.map { ("Mailbox/get", $0.id, ["ids": NSNull()]) })
        return try Dictionary(uniqueKeysWithValues: accounts.enumerated().map { ($1.id, try results.list($0)) })
    }

    /// Every account's sender addresses.
    func identities() async throws -> [Identity] {
        let senders = accounts.filter(\.canSend)
        if senders.isEmpty { return [] }
        let results = try await call(senders.map { ("Identity/get", $0.id, ["ids": NSNull()]) }, using: [Self.submission])
        return try senders.enumerated().flatMap { index, account in
            var list: [Identity] = try results.list(index)
            list.removeAll { $0.email.hasPrefix("*") } // "*@domain" is a wildcard, not a sendable address
            for i in list.indices { list[i].accountId = account.id }
            return list
        }
    }

    /// One page per source, newest first.
    func emails(_ sources: [Source], limit: Int = 50) async throws -> [Page] {
        let results = try await call(sources.enumerated().flatMap { index, source in
            var query: [String: Any] = ["filter": source.filter, "limit": limit,
                                        "sort": [["property": "receivedAt", "isAscending": false]]]
            if let after = source.after { query["anchor"] = after; query["anchorOffset"] = 1 }
            return [("Email/query", source.account, query),
                    ("Email/get", source.account, [
                        "#ids": ["resultOf": String(index * 2), "name": "Email/query", "path": "/ids"],
                        "properties": Email.listProperties])]
        })
        return try sources.enumerated().map { index, source in
            let query = try results.raw(index * 2)
            let ids = query["ids"] as? [String] ?? []
            let emails: [Email] = try results.list(index * 2 + 1)
            // Email/get may return any order; the query's order is the real one.
            let byID = Dictionary(emails.map { ($0.emailId, $0) }) { first, _ in first }
            return Page(account: source.account, emails: ids.compactMap {
                var email = byID[$0]
                email?.accountId = source.account
                return email
            }, isLast: ids.count < query["limit"] as? Int ?? limit) // a server that lowers the limit must say so
        }
    }

    /// What a push is about: unread mail in every account's inbox that arrived after `date` (the newest one if there is no
    /// date), newest first, and how much is unread there in all.
    func news(since date: Date?) async throws -> (mail: [Email], unread: Int) {
        let inboxes = try await mailboxes().compactMap { account, boxes in
            boxes.first { $0.role == "inbox" }.map { (account: account, box: $0) }
        }
        if inboxes.isEmpty { return ([], 0) }
        let mail = try await emails(inboxes.map {
            Source(account: $0.account, filter: ["inMailbox": $0.box.id, "notKeyword": "$seen"])
        }, limit: 5).flatMap(\.emails).sorted { $0.receivedAt > $1.receivedAt }
        return (date.map { date in mail.filter { $0.receivedAt > date } } ?? Array(mail.prefix(1)),
                inboxes.reduce(0) { $0 + $1.box.unreadEmails })
    }

    func email(_ id: Email.ID) async throws -> Email {
        guard let email = try await full([id]).first else { throw JMAPError("This message no longer exists.") }
        return email
    }

    /// Messages with their text. `ahead` is for before anyone asked for them.
    func full(_ ids: [Email.ID], ahead: Bool = false) async throws -> [Email] {
        let accounts = Dictionary(grouping: ids, by: \.account).map { (id: $0, emails: $1.map(\.email)) }
        let results = try await call(accounts.map { ("Email/get", $0.id, [
            "ids": $0.emails,
            "properties": Email.listProperties + ["htmlBody", "textBody", "attachments", "bodyValues"],
            "bodyProperties": ["partId", "blobId", "name", "type", "cid"],
            "fetchHTMLBodyValues": true, "fetchTextBodyValues": true,
        ]) }, ahead: ahead)
        return try accounts.enumerated().flatMap { index, account in
            var list: [Email] = try results.list(index)
            for i in list.indices { list[i].accountId = account.id }
            return list
        }
    }

    /// Which of these messages the mail server found to really come from the address they show. Asked for on its own,
    /// so a server that can't answer costs nothing but the logos.
    func genuine(_ ids: [Email.ID]) async throws -> Set<Email.ID> {
        let accounts = Dictionary(grouping: ids, by: \.account).map { (id: $0, emails: $1.map(\.email)) }
        let header = "header:Authentication-Results:asRaw:all"
        let results = try await call(accounts.map { ("Email/get", $0.id, ["ids": $0.emails, "properties": ["id", header]]) })
        return Set(try accounts.enumerated().flatMap { index, account in
            (try results.raw(index)["list"] as? [[String: Any]] ?? []).compactMap { email in
                // The topmost is the one our own server added last; the sender can have written the others.
                guard let id = email["id"] as? String, let first = (email[header] as? [String])?.first,
                      Sender.passes(first) else { return nil }
                return Email.ID(account: account.id, email: id)
            }
        })
    }

    /// How this message says its list can be left (RFC 2369, RFC 8058), if it does. Asked for on its own, like `genuine`.
    func unsubscribe(_ id: Email.ID) async throws -> Unsubscribe? {
        let list = "header:List-Unsubscribe:asRaw", post = "header:List-Unsubscribe-Post:asRaw"
        let answer = try await call([("Email/get", id.account, ["ids": [id.email], "properties": ["id", list, post]])])
        guard let object = (try answer.raw(0)["list"] as? [[String: Any]])?.first else { return nil }
        return Unsubscribe(list: object[list] as? String, post: object[post] as? String)
    }

    /// Tells the sender's server, which takes it from there (RFC 8058). Nothing of ours goes along: no login, no cookies.
    static func unsubscribe(oneClick url: URL) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("List-Unsubscribe=One-Click".utf8)
        let answer = try await URLSession(configuration: .ephemeral).data(for: request)
        let status = (answer.1 as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw JMAPError("The sender's server refused (HTTP \(status)). Try the link in the mail itself.")
        }
    }

    func data(_ part: Part, account: String, name: String = "attachment") async throws -> Data {
        guard let blobId = part.blobId else { throw JMAPError("This attachment can't be downloaded.") }
        var url = downloadTemplate
        for (key, value) in ["accountId": account, "blobId": blobId, "type": part.type, "name": name] {
            let escaped = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            url = url.replacingOccurrences(of: "{\(key)}", with: escaped)
        }
        var request = URLRequest(url: try Self.secure(URL(string: url, relativeTo: sessionURL)))
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return try await Self.fetch(request).0
    }

    /// Opened attachments. The app empties this at launch and on signing out.
    static let downloads = URL.temporaryDirectory.appending(path: "Attachments")

    /// Downloads to a fresh temporary folder and returns the file.
    func download(_ part: Part, account: String) async throws -> URL {
        // The name comes from the sender: keep only a last path component.
        let name = ((part.name ?? "") as NSString).lastPathComponent
        let safeName = ["", ".", "..", "/"].contains(name) ? "attachment" : name
        let data = try await data(part, account: account, name: safeName)
        let folder = Self.downloads.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: safeName)
        try data.write(to: file)
        return file
    }

    // MARK: Writing

    /// Applies JMAP patches, e.g. `["keywords/$seen": true]`, by email id. Returns the account's fresh mailboxes for unread counts,
    /// and why emails were refused. Throws only what trying again later can fix; what was done by then may be repeated.
    func update(in account: String, _ patches: [String: [String: Any]]) async throws -> (mailboxes: [Mailbox]?, refused: [String: any Error]) {
        var mailboxes: [Mailbox]?, refused: [String: any Error] = [:]
        let ids = Array(patches.keys)
        for start in stride(from: 0, to: ids.count, by: maxChanges) {
            let some = ids[start..<min(start + maxChanges, ids.count)]
            do {
                let results = try await call([("Email/set", account, ["update": patches.filter { some.contains($0.key) }]),
                                              ("Mailbox/get", account, ["ids": NSNull()])])
                for (id, error) in try results.raw(0)["notUpdated"] as? [String: [String: Any]] ?? [:] { refused[id] = JMAPError(error) }
                mailboxes = try results.list(1)
            } catch where !error.isTemporary { for id in some { refused[id] = error } }
        }
        return (mailboxes, refused)
    }

    /// Creates the message in Drafts, submits it, and has the server move it to Sent on success.
    /// Everything happens in the sender's account, so `drafts` and `sent` must be that account's mailboxes.
    func send(_ draft: Draft, drafts: String, sent: String?) async throws {
        var email: [String: Any] = [
            "mailboxIds": [drafts: true],
            "keywords": ["$draft": true, "$seen": true],
            "from": [Address(name: draft.from.name, email: draft.from.email).json],
            "subject": draft.subject,
            "textBody": [["partId": "body", "type": "text/plain"]],
            "bodyValues": ["body": ["value": draft.body]],
        ]
        // An empty list would be an empty header, which RFC 5322 doesn't allow.
        if !draft.to.isEmpty { email["to"] = draft.to.map(\.json) }
        if !draft.cc.isEmpty { email["cc"] = draft.cc.map(\.json) }
        if let ids = draft.inReplyTo { email["inReplyTo"] = ids }
        if let ids = draft.references { email["references"] = ids }
        if !draft.attachments.isEmpty {
            email["attachments"] = draft.attachments.map {
                ["blobId": $0.blobId ?? NSNull(), "type": $0.type, "name": $0.name ?? NSNull(),
                 "disposition": "attachment"] as [String: Any]
            }
        }
        var onSuccess: [String: Any] = ["keywords/$draft": NSNull()]
        if let sent, sent != drafts {
            onSuccess["mailboxIds/\(drafts)"] = NSNull()
            onSuccess["mailboxIds/\(sent)"] = true
        }

        let account = draft.from.accountId
        do {
            let results = try await call([
                ("Email/set", account, ["create": ["draft": email]]),
                ("EmailSubmission/set", account, [
                    "create": ["send": ["identityId": draft.from.id, "emailId": "#draft"]],
                    "onSuccessUpdateEmail": ["#send": onSuccess],
                ]),
            ], using: [Self.submission])
            let created = try results.raw(0)
            guard let id = ((created["created"] as? [String: Any])?["draft"] as? [String: Any])?["id"] as? String else {
                throw JMAPError((created["notCreated"] as? [String: [String: Any]])?["draft"] ?? [:])
            }
            // Past this point only the submission result decides success: a failed move to Sent must not invite a resend.
            do {
                let submitted = try results.raw(1)
                if (submitted["created"] as? [String: Any])?["send"] == nil {
                    throw JMAPError((submitted["notCreated"] as? [String: [String: Any]])?["send"] ?? [:])
                }
            } catch let error as JMAPError where error.refused {
                // The composer still has the text, so don't leave a copy behind on every retry.
                // Only when refused: otherwise this could be the sent message itself.
                _ = try? await call([("Email/set", account, ["destroy": [id]])])
                throw error
            }
        } catch let error as JMAPError where error.refused { throw error }
        catch let error as URLError where Self.neverSent.contains(error.code) { throw error }
        catch { throw JMAPError.maybeSent }
    }

    /// Failures from before a request leaves the phone.
    private static let neverSent: Set<URLError.Code> = [
        .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive, .cannotFindHost, .dnsLookupFailed,
        .cannotConnectToHost, .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
        .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .appTransportSecurityRequiresSecureConnection]
}

// MARK: Push (RFC 8620 section 7.2). Subscriptions belong to the login, not to an account.

extension JMAP {
    private func subscriptions(of device: String) async throws -> [[String: Any]] {
        let all = try await call([("PushSubscription/get", nil, ["ids": NSNull()])]).raw(0)["list"] as? [[String: Any]]
        return (all ?? []).filter { $0["deviceClientId"] as? String == device }
    }

    /// Asks the server to tell `url` about new mail for 30 days, or for 30 more. The server first sends a code there,
    /// which has to come back through `verifyPush`.
    func subscribe(device: String, url: URL) async throws {
        let mine = try await subscriptions(of: device)
        if try await renew(mine) { return }
        let expires = Self.pushExpiry
        // Without a code it was never confirmed, and the code is only sent once: start over.
        try await setSubscriptions(["destroy": mine.compactMap { $0["id"] }, "create": ["phone": [
            "deviceClientId": device, "url": url.absoluteString, "types": ["EmailDelivery"], "expires": expires]]])
    }

    /// The server may allow as little as 48 hours (RFC 8620 section 7.2), so this is also done when a push arrives.
    func renewPush(device: String) async throws { _ = try await renew(subscriptions(of: device)) }

    private static var pushExpiry: String { Date.now.addingTimeInterval(30 * 86_400).formatted(.iso8601) }

    /// Extends the confirmed subscription, if there is one, and drops any others: each would announce the same mail again.
    private func renew(_ mine: [[String: Any]]) async throws -> Bool {
        guard let id = mine.first(where: { $0["verificationCode"] is String })?["id"] as? String else { return false }
        try await setSubscriptions(["update": [id: ["expires": Self.pushExpiry]],
                                    "destroy": mine.compactMap { $0["id"] as? String }.filter { $0 != id }])
        return true
    }

    func verifyPush(_ id: String, code: String) async throws {
        try await setSubscriptions(["update": [id: ["verificationCode": code]]])
    }

    func unsubscribe(device: String) async throws {
        try await setSubscriptions(["destroy": subscriptions(of: device).compactMap { $0["id"] }])
    }

    private func setSubscriptions(_ changes: [String: Any]) async throws {
        let result = try await call([("PushSubscription/set", nil, changes)]).raw(0)
        for key in ["notCreated", "notUpdated"] {
            if let error = (result[key] as? [String: [String: Any]])?.values.first { throw JMAPError(error) }
        }
    }
}

/// A way to leave a mailing list, the best one a message offers.
enum Unsubscribe: Equatable {
    case oneClick(URL)                            // a POST is all it takes
    case mail(to: String, subject: String, body: String) // a message to send
    case page(URL)                                // a web page to finish it on

    /// From the raw `List-Unsubscribe` and `List-Unsubscribe-Post` headers.
    init?(list: String?, post: String?) {
        // The addresses between < and >, in order, with the folding a header may add taken out of each.
        let addresses = (list ?? "").components(separatedBy: "<").dropFirst().compactMap { part -> String? in
            guard let end = part.firstIndex(of: ">") else { return nil }
            return String(part[part.startIndex..<end]).filter { !$0.isWhitespace }
        }
        let links = addresses.compactMap(URLComponents.init(string:))
        let clicks = post?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "list-unsubscribe=one-click"
        // One click first, but only where a server can answer it: a web address.
        if clicks, let web = links.first(where: { $0.scheme == "https" || ($0.scheme == "http" && $0.host == "localhost") }), let url = web.url {
            self = .oneClick(url)
            return
        }
        // Then a message: it costs the user something to send, while a page can simply be opened.
        for address in addresses {
            guard let parts = URLComponents(string: address), parts.scheme == "mailto",
                  let recipient = parts.percentEncodedPath.removingPercentEncoding, !recipient.isEmpty else { continue }
            let answers = parts.queryItems ?? []
            self = .mail(to: recipient, subject: answers.first { $0.name == "subject" }?.value ?? "Unsubscribe",
                         body: answers.first { $0.name == "body" }?.value ?? "")
            return
        }
        // And last the web page, which is not plain http: that is a list that wants to be believed.
        guard let page = links.first(where: { $0.scheme == "https" }), let url = page.url else { return nil }
        self = .page(url)
    }
}

// MARK: Lists

/// One account's share of a list, and where its next page starts.
struct Source {
    let account: String
    let filter: [String: Any]
    var after: String? = nil
}

struct Page {
    let account: String
    let emails: [Email]
    let isLast: Bool
}

/// One newest-first list drawn from one or more accounts, a page at a time.
struct MailList {
    var emails: [Email] = []
    /// Loaded, but older than mail another account may still send, so showing it now could mean inserting above it later.
    private var waiting: [Email] = []
    private var unfinished: [Source]

    init(_ sources: [Source] = [], showing emails: [Email] = []) { unfinished = sources; self.emails = emails }

    var reachedEnd: Bool { unfinished.isEmpty }

    /// What to ask for next. Continues from mail still in the list: a message moved away can't be an anchor.
    var next: [Source] {
        unfinished.map { source in
            var source = source
            source.after = last(source.account)?.emailId
            return source
        }
    }

    private func last(_ account: String) -> Email? {
        waiting.last { $0.accountId == account } ?? emails.last { $0.accountId == account }
    }

    mutating func add(_ pages: [Page]) {
        let known = Set((emails + waiting).map(\.id))
        let fresh = pages.flatMap(\.emails).filter { !known.contains($0.id) }
        // The offset keeps the server's order between equal dates.
        waiting = (waiting + fresh).enumerated()
            .sorted { ($1.element.receivedAt, $0.offset) < ($0.element.receivedAt, $1.offset) }.map(\.element)
        unfinished.removeAll { source in pages.contains { $0.account == source.account && $0.isLast } }
        let horizon = unfinished.compactMap { last($0.account)?.receivedAt }.max() ?? .distantPast
        emails += waiting.prefix { $0.receivedAt >= horizon }
        waiting.removeAll { $0.receivedAt >= horizon }
    }
}

/// What the app shows first when it starts, so it needn't wait for the server. Holds mail previews but no credentials.
struct Snapshot: Codable {
    let session: Data, sessionURL: URL
    let mailboxes: [String: [Mailbox]]
    private let identityAccounts: [String], emailAccounts: [String] // their own JSON leaves the account out
    private let savedIdentities: [Identity], savedEmails: [Email]
    private let savedGenuine: [[String]]? // missing in a snapshot from before build 13

    init(_ jmap: JMAP, mailboxes: [String: [Mailbox]], identities: [Identity], emails: [Email], genuine: Set<Email.ID> = []) {
        session = jmap.session; sessionURL = jmap.sessionURL
        self.mailboxes = mailboxes
        savedIdentities = identities; identityAccounts = identities.map(\.accountId)
        savedEmails = Array(emails.prefix(50)); emailAccounts = savedEmails.map(\.accountId)
        savedGenuine = savedEmails.map(\.id).filter(genuine.contains).map { [$0.account, $0.email] }
    }

    var identities: [Identity] { zip(savedIdentities, identityAccounts).map { var item = $0; item.accountId = $1; return item } }
    var emails: [Email] { zip(savedEmails, emailAccounts).map { var item = $0; item.accountId = $1; return item } }

    var genuine: Set<Email.ID> {
        Set((savedGenuine ?? []).filter { $0.count == 2 }.map { Email.ID(account: $0[0], email: $0[1]) })
    }

    /// In Caches: never backed up, and losing it only costs one slow start.
    static let file = URL.cachesDirectory.appending(path: "start.json")
    static func load() -> Snapshot? { try? JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file)) }
    static func delete() { try? FileManager.default.removeItem(at: file) }
    func save() { // writable while the phone is locked (a push wakes the app then), unreadable until it is unlocked
        try? JSONEncoder().encode(self).write(to: Self.file, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}

/// The text of messages likely to be opened next, one file each. A message's text never changes (RFC 8621 section 4),
/// only its keywords and mailboxes, and those come from the list. In Caches, like the snapshot.
enum SavedMail {
    static var folder = URL.cachesDirectory.appending(path: "Mail")
    static var protection: Data.WritingOptions = .completeFileProtectionUnlessOpen // the check turns it off, to run on a locked Mac

    /// Ids come from the server, so nothing but the characters RFC 8620 section 1.2 allows may end up in a path.
    private static func file(_ id: Email.ID) -> URL? {
        let safe = [id.account, id.email].allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9_-]{1,255}/) != nil }
        return safe ? folder.appending(path: id.account).appending(path: id.email) : nil
    }

    static func has(_ id: Email.ID) -> Bool { file(id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    static func load(_ id: Email.ID) -> Email? {
        guard let file = file(id), var email = try? JSONDecoder().decode(Email.self, from: Data(contentsOf: file)) else { return nil }
        email.accountId = id.account
        return email
    }

    static func save(_ email: Email) {
        guard let file = file(email.id) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(email).write(to: file, options: [.atomic, protection])
    }

    static func deleteAll(except ids: Set<Email.ID> = []) {
        if ids.isEmpty { try? FileManager.default.removeItem(at: folder); return }
        for account in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            for email in (try? FileManager.default.contentsOfDirectory(atPath: folder.appending(path: account).path)) ?? []
            where !ids.contains(Email.ID(account: account, email: email)) {
                try? FileManager.default.removeItem(at: folder.appending(path: account).appending(path: email))
            }
        }
    }
}

/// Follows redirects (`/.well-known/jmap` usually is one) without handing credentials to another host.
nonisolated extension URL {
    fileprivate var origin: [String?] { [scheme, host(), port.map(String.init)] }
}

private nonisolated final class SameHostAuth: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest) async -> URLRequest? {
        var request = newRequest
        // Compared with the first request, not the last hop, or a second redirect would bring the header back.
        let same = task.originalRequest?.url?.origin == newRequest.url?.origin
        request.setValue(same ? task.originalRequest?.value(forHTTPHeaderField: "Authorization") : nil,
                         forHTTPHeaderField: "Authorization")
        return request
    }
}

// MARK: The list

/// Narrows the list down, in the whole mailbox: the server does the looking.
enum MailFilter: String, CaseIterable {
    case unread = "Unread", flagged = "Flagged", attachment = "Has Attachment"

    /// Goes into a FilterCondition (RFC 8621 section 4.4.1), where everything has to match.
    var condition: [String: Any] {
        switch self {
        case .unread: ["notKeyword": "$seen"]
        case .flagged: ["hasKeyword": "$flagged"]
        case .attachment: ["hasAttachment": true]
        }
    }
}

extension Date {
    /// "5 min ago", then the time today, "Yesterday", the weekday for a week, and the date.
    func inList(now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let age = now.timeIntervalSince(self)
        let relative = RelativeDateTimeFormatter()
        relative.locale = locale; relative.calendar = calendar
        relative.dateTimeStyle = .named; relative.unitsStyle = .short; relative.formattingContext = .beginningOfSentence
        if abs(age) < 60 { return relative.localizedString(from: DateComponents(second: 0)) } // a server's clock can be a little ahead
        if 60..<3600 ~= age { return relative.localizedString(from: DateComponents(minute: -Int(age / 60))) }
        var style = FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: self), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case 0: style = style.hour().minute()
        case 1: return relative.localizedString(from: DateComponents(day: -1))
        case 2..<7: style = style.weekday(.wide)
        default:
            style = style.day().month()
            if !calendar.isDate(self, equalTo: now, toGranularity: .year) { style = style.year() }
        }
        return formatted(style)
    }
}

// MARK: Senders

/// What an avatar is made from.
enum Sender {
    /// Whether an Authentication-Results header (RFC 8601) says DMARC passed: the domain in From is the real one.
    static func passes(_ header: String) -> Bool {
        // Comments and quoted text can hold what the sender wrote.
        let plain = header.replacing(/"(\\.|[^"\\])*"/, with: "").replacing(/\([^()]*\)/, with: "")
        return plain.split(separator: ";").dropFirst().contains {
            $0.lowercased().split(whereSeparator: \.isWhitespace).first == "dmarc=pass"
        }
    }

    /// Where to look for the logo of an address: its domain, then the ones above it. Empty for personal mail.
    static func domains(_ address: String) -> [String] {
        guard let at = address.lastIndex(of: "@") else { return [] }
        let domain = address[address.index(after: at)...].lowercased()
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        // It ends up in an address to load and in a file name, so nothing but a plain public domain name.
        guard labels.count > 1, domain.count < 254, labels.allSatisfy({ $0.wholeMatch(of: /[a-z0-9_-]{1,63}/) != nil }),
              labels.last!.contains(where: \.isLetter), !["local", "internal", "localhost"].contains(labels.last!),
              !personal.contains(domain) else { return [] }
        // ponytail: no public suffix list, only the usual "com.vn" and "co.uk" kind. A rarer one costs a useless lookup.
        let shared = labels.last!.count == 2 && ["com", "co", "net", "org", "gov", "edu", "ac"].contains(labels[labels.count - 2])
        return (shared ? [3] : [3, 2]).filter { $0 < labels.count }.reduce(into: [domain]) { $0.append(labels.suffix($1).joined(separator: ".")) }
    }

    /// Everyone's mail, so the provider's logo would say nothing about the sender.
    private static let personal: Set = ["gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com",
        "yahoo.com", "yahoo.com.vn", "ymail.com", "icloud.com", "me.com", "mac.com", "aol.com", "proton.me", "protonmail.com",
        "gmx.com", "gmx.net", "gmx.de", "web.de", "mail.ru", "yandex.ru", "yandex.com", "qq.com", "163.com", "126.com",
        "zoho.com", "fastmail.com", "hey.com", "tutanota.com"]

    /// The first letters of the first and last word, or of the only one.
    static func initials(_ name: String) -> String {
        let words = name.split(separator: "@").first.map { $0.split(whereSeparator: \.isWhitespace) } ?? []
        let letters = words.compactMap { $0.first { $0.isLetter || $0.isNumber } == $0.first ? $0.first : nil }
        return String([letters.first, letters.count > 1 ? letters.last : nil].compactMap(\.self)).uppercased()
    }

    /// The same for an address every time, unlike `hashValue`.
    static func color(_ address: String, of count: Int) -> Int {
        Int(address.lowercased().utf8.reduce(UInt32(5381)) { $0 &* 33 &+ UInt32($1) } % UInt32(count))
    }

    /// The logo in a BIMI record, the setting with which a domain names its official one.
    static func logo(bimi record: String) -> URL? {
        let tags = record.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard tags.first?.lowercased() == "v=bimi1", let tag = tags.first(where: { $0.lowercased().hasPrefix("l=") }),
              let url = URL(string: tag.dropFirst(2).trimmingCharacters(in: .whitespaces)), url.scheme == "https" else { return nil }
        return url
    }
}

// MARK: Rendering and replying

extension Email {
    var hasHTML: Bool { htmlBody?.contains { $0.type == "text/html" } ?? false }

    /// Attachments, plus media the server placed in the body. A picture can be in both lists (RFC 8621 section 4.1.4).
    var files: [Part] {
        let attached = attachments ?? []
        return attached + (htmlBody ?? []).filter { !$0.type.hasPrefix("text/") && !attached.contains($0) }
    }

    private var html: String {
        (htmlBody ?? []).filter { $0.type == "text/html" }.compactMap { $0.partId.flatMap { bodyValues?[$0]?.value } }.joined()
    }

    /// `files` without the pictures the message itself shows, such as a logo in a signature.
    var listedFiles: [Part] {
        let shown = Set(html.matches(of: /(?i)\bcid:([^"'\s>)]+)/).compactMap { String($0.1).removingPercentEncoding })
        return files.filter { part in !(part.type.hasPrefix("image/") && part.cid.map(shown.contains) ?? false) }
    }

    /// The picture behind a `cid:` address in `page`: a Content-ID from the sender's HTML, or a blob id for body pictures.
    func image(_ key: String) -> Part? {
        files.first { $0.type.hasPrefix("image/") && ($0.cid == key || $0.blobId == key) }
    }

    /// A page for a web view with JavaScript off. The policy blocks every remote load unless images are allowed.
    /// Pictures inside the message have `cid:` addresses, which the web view asks the app for.
    func page(remoteImages: Bool) -> String {
        let body = (htmlBody ?? []).compactMap { part -> String? in
            if part.type.hasPrefix("image/") {
                return part.blobId?.addingPercentEncoding(withAllowedCharacters: .alphanumerics).map { "<img src=\"cid:\($0)\">" }
            }
            guard let text = part.partId.flatMap({ bodyValues?[$0]?.value }) else { return nil }
            if part.type == "text/html" {
                // <link> is useless under the policy, but dns-prefetch would still leak that the mail was opened.
                // A <meta> could set its own viewport, which stops wide mail from shrinking to fit.
                return text.replacingOccurrences(of: "<(link|meta)\\b", with: "<x-$1", options: [.regularExpression, .caseInsensitive])
            }
            return "<div class=plain>\(text.htmlEscaped)</div>"
        }.joined(separator: "<hr>")
        let images = remoteImages ? "data: cid: https: http:" : "data: cid:"
        // HTML mail assumes a white page; plain text can follow dark mode.
        let scheme = hasHTML ? "light" : "light dark"
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; \
        img-src \(images); form-action 'none'; base-uri 'none'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width">
        <style>:root{color-scheme:\(scheme)\(hasHTML ? ";background:#fff" : "")}
        body{font:-apple-system-body;margin:16px;overflow-wrap:break-word}
        img{max-width:100%;height:auto}.plain{white-space:pre-wrap}</style></head><body>\(body)</body></html>
        """
    }

    var plainText: String {
        (textBody ?? []).compactMap { part in
            guard let text = part.partId.flatMap({ bodyValues?[$0]?.value }) else { return nil }
            return part.type == "text/html" ? text.htmlStripped : text
        }.joined(separator: "\n")
    }

    func reply(all: Bool, identities: [Identity]) -> Draft? {
        let mine = Set(identities.map { $0.email.lowercased() })
        let isMine = { (address: Address) in mine.contains(address.email.lowercased()) }
        let everyone = (to ?? []) + (cc ?? [])
        // Answer from the address the mail was sent to.
        guard let identity = identities.first(where: { id in
            everyone.contains { $0.email.lowercased() == id.email.lowercased() }
        }) ?? identities.first else { return nil }

        var draft = Draft(from: identity)
        let sentByMe = from?.contains(where: isMine) ?? false
        draft.to = (sentByMe ? to : replyTo.flatMap { $0.isEmpty ? nil : $0 } ?? from) ?? []
        if all {
            let taken = Set(draft.to.map { $0.email.lowercased() })
            draft.cc = everyone.filter { !isMine($0) && !taken.contains($0.email.lowercased()) }
        }
        draft.subject = title.lowercased().hasPrefix("re:") ? title : "Re: \(title)"
        draft.inReplyTo = messageId
        draft.references = messageId.map { (references ?? []) + $0 }
        let quoted = plainText.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }
        let when = receivedAt.formatted(date: .abbreviated, time: .shortened)
        draft.body = "\n\nOn \(when), \(from?.first?.display ?? "someone") wrote:\n" + quoted.joined(separator: "\n")
        return draft
    }

    func forward(identities: [Identity]) -> Draft? {
        guard let identity = identities.first else { return nil }
        var draft = Draft(from: identity)
        draft.subject = title.lowercased().hasPrefix("fwd:") ? title : "Fwd: \(title)"
        let sender = from?.first.map { $0.display == $0.email ? $0.email : "\($0.display) <\($0.email)>" } ?? "unknown"
        draft.body = """


            ---------- Forwarded message ----------
            From: \(sender)
            Date: \(receivedAt.formatted(date: .abbreviated, time: .shortened))
            Subject: \(title)

            \(plainText)
            """
        draft.attachments = files.filter { $0.blobId != nil }
        return draft
    }
}

extension Address {
    /// Parses "a@x.com, "Doe, Jane" <bo@y.com>". Throws on anything that isn't an address rather than dropping it.
    static func parse(_ text: String) throws -> [Address] {
        var out: [Address] = [], typed = "", name = "", inside = ""
        var quoted = false, escaped = false, angle = false, after = false, junk = false
        func end() throws {
            let item = typed.trimmingCharacters(in: .whitespaces), mail = after ? inside : item // no name: the item as typed is the address
            let who = after ? name.trimmingCharacters(in: .whitespaces) : "", broken = angle || quoted || junk
            typed = ""; name = ""; inside = ""; quoted = false; escaped = false
            angle = false; after = false; junk = false
            if item.isEmpty { return } // an empty item: two separators in a row, a trailing one, or only spaces
            guard !broken && mail.wholeMatch(of: /[^\s@<>"]+@[^\s@<>"]+/) != nil else {
                throw JMAPError("“\(item)” isn't an email address.")
            }
            out.append(Address(name: who.isEmpty ? nil : who, email: mail))
        }
        for ch in text {
            if escaped { escaped = false }                                              // a backslash makes the next character literal
            else if quoted && ch == "\\" { escaped = true; typed.append(ch); continue } // so \" is a quote in the name
            else if ch == "\"" && !after { quoted.toggle(); typed.append(ch); continue } // the quotes are not part of the name
            else if ch == "<" && !angle && !after && !quoted { angle = true; typed.append(ch); continue }
            else if ch == ">" && angle { angle = false; after = true; typed.append(ch); continue }
            else if !angle && !quoted && (ch == "," || ch == ";" || ch.isNewline) { try end(); continue }
            else if after && !ch.isWhitespace { junk = true }                            // text after the address
            typed.append(ch)
            if angle { inside.append(ch) } else if !after { name.append(ch) }
        }
        try end()
        return out
    }
}

extension String {
    fileprivate var htmlEscaped: String {
        replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
    }

    /// The plain text of an HTML mail, the text a reply quotes. One pass over the characters: mail can be
    /// hostile, so no step may rescan the rest of the text from a "<" or an "&".
    var htmlStripped: String {
        let chars = [Character](self)
        let named = ["nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "hellip": "…",
                     "mdash": "—", "ndash": "–", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
                     "copy": "©", "reg": "®", "trade": "™", "euro": "€", "bull": "•", "middot": "·",
                     "laquo": "«", "raquo": "»"]
        var out = [Character](), breaks = 0, space = false, cell = false, at = 0
        var link: (start: Int, href: String)?
        // Adds text, after the line breaks and the space that are owed.
        func add(_ text: String) {
            if breaks > 0 { out.append(contentsOf: String(repeating: "\n", count: breaks)); breaks = 0; space = false; cell = false }
            else if space || cell { out.append(" "); space = false; cell = false }
            out.append(contentsOf: text)
        }
        // A block ended: a line break, and never more than one empty line in a row.
        func lineBreak() { breaks = min(breaks + 1, 2); space = false }
        // This begins a line of its own: a list item, or a rule.
        func ownLine() { breaks = max(breaks, 1); space = false }
        // A block that opens after text starts a line of its own.
        func blockStart() { if !out.isEmpty { ownLine() } }
        // Where the next `what` starts at or after `from`, ignoring case, or nil when it isn't there.
        func find(_ what: String, from: Int) -> Int? {
            let what = [Character](what)
            guard !what.isEmpty, from < chars.count else { return nil }
            var j = from
            while j + what.count <= chars.count {
                var k = 0
                while k < what.count, chars[j + k].lowercased() == String(what[k]) { k += 1 }
                if k == what.count { return j }
                j += 1
            }
            return nil
        }
        // The name and the attributes of the tag at `at`, and where it ends. Names are case-insensitive.
        func tag(_ from: Int) -> (name: String, attrs: [String: String], end: Int, closing: Bool)? {
            var j = from + 1, closing = false
            if j < chars.count, chars[j] == "/" { closing = true; j += 1 }
            guard j < chars.count, chars[j].isLetter else { return nil }
            let nameStart = j
            while j < chars.count, chars[j] != ">", chars[j] != "/", !chars[j].isWhitespace { j += 1 }
            let name = String(chars[nameStart..<j]).lowercased()
            var attrs: [String: String] = [:]
            while j < chars.count {
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                guard j < chars.count, chars[j].isLetter else { break }
                let attrStart = j
                while j < chars.count, chars[j] != "=", chars[j] != ">", !chars[j].isWhitespace { j += 1 }
                let attr = String(chars[attrStart..<j]).lowercased()
                var value = ""
                if j < chars.count, chars[j] == "=" {
                    j += 1
                    while j < chars.count, chars[j].isWhitespace { j += 1 }
                    if j < chars.count, chars[j] == "\"" || chars[j] == "'" {
                        let quote = chars[j]
                        j += 1
                        let start = j
                        while j < chars.count, chars[j] != quote { j += 1 }
                        value = String(chars[start..<j])
                        if j < chars.count { j += 1 }
                    } else {
                        let start = j
                        while j < chars.count, chars[j] != ">", !chars[j].isWhitespace { j += 1 }
                        value = String(chars[start..<j])
                    }
                }
                attrs[attr] = value
            }
            while j < chars.count, chars[j] != ">" { j += 1 }
            return (name, attrs, min(j + 1, chars.count), closing)
        }
        while at < chars.count {
            let c = chars[at]
            if c == "<" {
                if at + 1 < chars.count, chars[at + 1] == "!" {
                    if at + 3 < chars.count, chars[at + 2] == "-", chars[at + 3] == "-" {
                        var j = at + 4 // a comment, closed or not
                        while j + 2 < chars.count, chars[j] != "-" || chars[j + 1] != "-" || chars[j + 2] != ">" { j += 1 }
                        at = j + 2 < chars.count ? j + 3 : chars.count
                    } else {
                        var j = at + 2 // a declaration such as <!DOCTYPE html>
                        while j < chars.count, chars[j] != ">" { j += 1 }
                        at = min(j + 1, chars.count)
                    }
                    continue
                }
                if let t = tag(at) {
                    at = t.end
                    switch t.name {
                    case "style", "script", "head": if !t.closing { at = find("</\(t.name)", from: at) ?? chars.count }
                    case "a":
                        if t.closing {
                            if let (start, href) = link {
                                link = nil
                                let text = String(out[start...])
                                if !href.isEmpty, !href.hasPrefix("#"), !href.lowercased().hasPrefix("javascript:"),
                                   text != href, href != "mailto:" + text { add(" <\(href)>") }
                            }
                        } else { link = (out.count, t.attrs["href"] ?? "") }
                    case "img": if !t.closing, let alt = t.attrs["alt"], !alt.isEmpty { add("[\(alt)]") }
                    case "br": if !t.closing { lineBreak() }
                    case "td", "th": if t.closing { cell = true }
                    case "blockquote": if t.closing { lineBreak() } else { blockStart() }
                    case "li": if t.closing { lineBreak() } else { ownLine(); add("- ") }
                    case "hr": if !t.closing { ownLine(); add("---"); lineBreak() }
                    case "table", "ul", "ol": if !t.closing { blockStart() }
                    case "tr": if t.closing { lineBreak() }
                    case "p", "div", "h1", "h2", "h3", "h4", "h5", "h6":
                        if t.closing { lineBreak() } else { blockStart() }
                    default: break
                    }
                    continue
                }
                add("<") // not a tag: keep the "<" as it was typed
                at += 1
                continue
            }
            if c == "&" {
                var j = at + 1, stop = at + 1
                var decoded: String?
                if j < chars.count, chars[j] == "#" {
                    var k = j + 1, hex = false
                    if k < chars.count, chars[k] == "x" || chars[k] == "X" { hex = true; k += 1 }
                    var digits = ""
                    while k < chars.count, (hex ? chars[k].isHexDigit : chars[k].isNumber) { digits.append(chars[k]); k += 1 }
                    if k < chars.count, chars[k] == ";", let value = UInt32(digits, radix: hex ? 16 : 10), value != 0,
                       let scalar = Unicode.Scalar(value) { decoded = String(scalar); stop = k + 1 }
                } else {
                    var name = ""
                    while j < chars.count, chars[j].isLetter { name.append(chars[j]); j += 1 }
                    if j < chars.count, chars[j] == ";", let value = named[name] { decoded = value; stop = j + 1 }
                }
                if let decoded { at = stop; add(decoded) }
                else { at += 1; add("&") } // unknown or malformed: keep it as it was typed
                continue
            }
            if c.isWhitespace { space = true } else { add(String(c)) }
            at += 1
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
