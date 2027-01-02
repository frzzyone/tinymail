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
    var size: Int? // in bytes, as the server states it. Missing in a text saved before build 24.
}

struct Email: Codable, Identifiable, Hashable {
    struct BodyValue: Codable, Hashable {
        let value: String
        var isTruncated: Bool? // true when the server cut the text short, which only `full(_:ahead:upTo:)` asks for
    }
    /// JMAP ids are only unique within an account. Nonisolated, so that `SavedMail.clear` can use it off the main actor.
    nonisolated struct ID: Hashable { let account, email: String }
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
        guard let email = try await full([id]).first else {
            SavedMail.delete(id) // nothing of it stays on the phone either
            throw JMAPError("This message no longer exists.")
        }
        return email
    }

    /// Messages with their text. `ahead` is for before anyone asked for them. With `bytes`, the server sends no more
    /// than that of each text (RFC 8621 section 4.2), and a message with a longer one is left out: half a text is
    /// never kept as the whole.
    func full(_ ids: [Email.ID], ahead: Bool = false, upTo bytes: Int? = nil) async throws -> [Email] {
        let accounts = Dictionary(grouping: ids, by: \.account).map { (id: $0, emails: $1.map(\.email)) }
        let results = try await call(accounts.map { ("Email/get", $0.id, [
            "ids": $0.emails,
            "properties": Email.listProperties + ["htmlBody", "textBody", "attachments", "bodyValues"],
            "bodyProperties": ["partId", "blobId", "name", "type", "cid", "size"],
            "fetchHTMLBodyValues": true, "fetchTextBodyValues": true,
        ].merging(bytes.map { ["maxBodyValueBytes": $0] } ?? [:]) { $1 }) }, ahead: ahead)
        return try accounts.enumerated().flatMap { index, account in
            var list: [Email] = try results.list(index)
            for i in list.indices { list[i].accountId = account.id }
            return list.filter { $0.bodyValues?.values.contains { $0.isTruncated == true } != true }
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

    /// A part's bytes: an inline picture, an attachment. With `email`, the message it is in, they are kept on the phone
    /// and come from there the next time. They are never asked for again to see whether they are still right: what
    /// a blob id stands for does not change (RFC 8620 section 6).
    /// `ahead` is for before anyone asked for them: only on a network that costs nothing (not mobile data, not Low
    /// Data Mode), and behind everything the user is waiting for.
    func data(_ part: Part, account: String, name: String = "attachment", of email: String? = nil, ahead: Bool = false) async throws -> Data {
        guard let blobId = part.blobId else { throw JMAPError("This attachment can't be downloaded.") }
        let message = email.map { Email.ID(account: account, email: $0) }, emptied = SavedMail.emptied
        if let message, let kept = SavedMail.part(blobId, of: message) { return kept }
        var url = downloadTemplate
        for (key, value) in ["accountId": account, "blobId": blobId, "type": part.type, "name": name] {
            let escaped = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            url = url.replacingOccurrences(of: "{\(key)}", with: escaped)
        }
        var request = URLRequest(url: try Self.secure(URL(string: url, relativeTo: sessionURL)))
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        if ahead {
            request.allowsExpensiveNetworkAccess = false; request.allowsConstrainedNetworkAccess = false
            request.networkServiceType = .background
        }
        let data = try await Self.fetch(request).0
        if let message, emptied == SavedMail.emptied { await SavedMail.save(data, part: blobId, of: message) } // not after signing out
        return data
    }

    /// Downloads ahead what these messages carry, inline pictures and attachments, so that they too open at once:
    /// for the newest messages, whose texts are kept, in that order, one part at a time. Only parts the server says
    /// are no larger than `each` (10 MB), and only until those of the messages so far come to `total` (200 MB), on
    /// the phone already or not: so what is fetched ahead stays bounded, leaves room for what the user opened
    /// (`SavedMail.clear`), and is never fetched twice. A text saved before build 24 states no sizes: its parts
    /// wait to be opened, as before. Returns how many parts it fetched.
    @discardableResult func keepParts(of ids: [Email.ID], each: Int = 10_000_000, total: Int = 200_000_000) async throws -> Int {
        var room = total, fetched = 0
        for id in ids {
            await Task.yield() // reading a text takes a moment of the main actor: never fifty in a row
            for part in SavedMail.load(id, used: false)?.files ?? [] {
                guard let blob = part.blobId, let size = part.size, size <= each, (id.email + blob).utf8.count < 255 else { continue }
                room -= size
                if room < 0 { return fetched }
                if SavedMail.hasPart(blob, of: id) { continue }
                try Task.checkCancellation()
                do { _ = try await data(part, account: id.account, of: id.email, ahead: true) }
                catch let error as JMAPError where error.status == 404 { continue } // the server no longer has this one: the others are still wanted
                // Not kept (no room on the phone, or larger than the server said): stop, or the next part would go the same way.
                guard SavedMail.hasPart(blob, of: id) else { return fetched }
                fetched += 1
            }
        }
        return fetched
    }

    /// Opened attachments under the names their senders gave them, for the preview. The app empties this at launch
    /// and on signing out; what stays on the phone is `SavedMail`'s copy, named by ids only.
    static let downloads = URL.temporaryDirectory.appending(path: "Attachments")

    /// Downloads to a fresh temporary folder and returns the file. `email` as for `data`.
    func download(_ part: Part, account: String, of email: String? = nil) async throws -> URL {
        // The name comes from the sender: keep only a last path component.
        let name = ((part.name ?? "") as NSString).lastPathComponent
        let safeName = ["", ".", "..", "/"].contains(name) ? "attachment" : name
        let data = try await data(part, account: account, name: safeName, of: email)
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

    /// Puts mail that is known before its page was asked for where it belongs by date: what a notification announced.
    /// Only mail of a mailbox that one of `sources` shows whole (a search or a filter might not match it), not yet in
    /// the list (whose own copy is newer), and not older than the last row, which is as far as the list is known.
    /// Returns whether anything was added.
    @discardableResult mutating func insert(_ news: [Email], in sources: [Source]) -> Bool {
        var known = Set((emails + waiting).map(\.id))
        let count = emails.count, end = emails.last?.receivedAt ?? .distantPast
        for email in news where email.receivedAt >= end && sources.contains(where: {
            $0.account == email.accountId && $0.filter.count == 1 && email.mailboxIds[$0.filter["inMailbox"] as? String ?? ""] == true
        }) && known.insert(email.id).inserted {
            emails.insert(email, at: emails.firstIndex { $0.receivedAt < email.receivedAt } ?? emails.endIndex)
        }
        return emails.count != count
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

/// What was downloaded of messages, so that it opens again at once and without the server: a message's text, one file
/// each, and beside it every part of it that was opened (an inline picture, an attachment). Neither ever changes
/// (RFC 8621 section 4, RFC 8620 section 6); a message's keywords and mailboxes do, and those come from the list.
/// In the folder the app shares with its notification extension (an App Group): NotificationService saves the text
/// of new mail there before its notification shows, so that a tap opens the mail without the server. In that
/// folder's Library/Caches, and marked as left out of backups: unlike the app's own Caches, a shared folder is
/// backed up unless told otherwise. File names hold ids only: `<account>/<email>` for
/// a text, `<account>/<email>.<blob>` for a part. A file's modification date says when it was last used, which is
/// all `clear` needs, so there is no index to keep.
enum SavedMail {
    /// Where all this was before the folder was shared, and still is where there is none: the app then works as it did.
    static var old = URL.cachesDirectory.appending(path: "Mail")
    #if os(iOS)
    /// Nil when the app was signed without the App Group.
    static let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.frzzy.tinymail")
    #else
    static let shared: URL? = nil // the Mac app keeps no mail, and dev/check.swift names a folder of its own
    #endif
    static var folder = shared?.appending(path: "Library/Caches/Mail") ?? old

    /// Brings what the old place holds to the shared folder, once, at launch. Not onto what NotificationService has
    /// begun there before the app was first opened: then the old goes, and only costs downloads.
    static func moveIn() {
        guard folder != old else { return }
        try? FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.moveItem(at: old, to: folder)
        try? FileManager.default.removeItem(at: old)
    }
    static var protection: Data.WritingOptions = .completeFileProtectionUnlessOpen // the check turns it off, to run on a locked Mac
    /// A part larger than this is not kept: 50 MB.
    static var largest = 50_000_000

    /// Ids come from the server, so nothing but the characters RFC 8620 section 1.2 allows may end up in a path.
    /// A dot is not among them: it can only be the one between a message and its part.
    private static func file(_ id: Email.ID, part: String? = nil) -> URL? {
        let safe = ([id.account, id.email] + (part.map { [$0] } ?? [])).allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9_-]{1,255}/) != nil }
        let name = id.email + (part.map { "." + $0 } ?? "")
        return safe && name.utf8.count <= 255 ? folder.appending(path: id.account).appending(path: name) : nil // a longer name is no file name
    }

    /// Reading is using, unless it is only a look: the file's date becomes now.
    private static func read(_ file: URL?, used: Bool = true) -> Data? {
        guard let file, let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        if used { try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path) }
        return data
    }

    private nonisolated static func write(_ data: Data, to file: URL, in folder: URL, _ protection: Data.WritingOptions) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Each time: `deleteAll` takes the folder away, and the mark with it.
        var top = folder, mark = URLResourceValues()
        mark.isExcludedFromBackup = true
        try? top.setResourceValues(mark)
        try? data.write(to: file, options: [.atomic, protection])
    }

    static func has(_ id: Email.ID) -> Bool { file(id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    /// `used` is false for a look that is not the user's: it must not make the text seem wanted.
    static func load(_ id: Email.ID, used: Bool = true) -> Email? {
        guard var email = read(file(id), used: used).flatMap({ try? JSONDecoder().decode(Email.self, from: $0) }) else { return nil }
        email.accountId = id.account
        return email
    }

    static func save(_ email: Email) {
        if let file = file(email.id), let data = try? JSONEncoder().encode(email) { write(data, to: file, in: folder, protection) }
    }

    static func hasPart(_ blob: String, of id: Email.ID) -> Bool { file(id, part: blob).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    static func part(_ blob: String, of id: Email.ID) -> Data? { read(file(id, part: blob)) }

    /// Written off the main actor: a part can be many megabytes, and the list may be scrolling.
    static func save(_ data: Data, part blob: String, of id: Email.ID) async {
        guard data.count <= largest, let file = file(id, part: blob) else { return }
        let folder = folder, protection = protection
        let before = emptied
        await Task.detached { write(data, to: file, in: folder, protection) }.value
        if emptied != before { try? FileManager.default.removeItem(at: file) } // signed out while it was written
    }

    /// A message's text and parts, when it no longer exists.
    static func delete(_ id: Email.ID) {
        let account = folder.appending(path: id.account)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: account.path)) ?? [] where name == id.email || name.hasPrefix(id.email + ".") {
            try? FileManager.default.removeItem(at: account.appending(path: name))
        }
    }

    /// Everything, on signing out.
    static func deleteAll() { emptied += 1; try? FileManager.default.removeItem(at: folder) }
    /// How often everything was deleted, so that a download that ends after signing out leaves nothing behind.
    private(set) static var emptied = 0

    /// Makes room. What was not used for `age` (30 days) goes; then, while everything together takes more than
    /// `limit` (500 MB), what was used least recently goes first. The messages in `keeping` stay whatever their age
    /// and size, with their parts: the newest and the unread ones, which the app holds ready.
    /// Off the main actor (`folder` is passed in for that): it looks at every file, and nothing waits for it.
    nonisolated static func clear(_ folder: URL, keeping: Set<Email.ID>, olderThan age: TimeInterval = 30 * 86400,
                                  over limit: Int = 500_000_000, now: Date = .now) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        var rest: [(file: URL, used: Date, size: Int)] = [], total = 0
        for account in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            for file in (try? FileManager.default.contentsOfDirectory(at: folder.appending(path: account), includingPropertiesForKeys: Array(keys))) ?? [] {
                let values = try? file.resourceValues(forKeys: keys)
                let used = values?.contentModificationDate ?? now, size = values?.fileSize ?? 0
                let email = String(file.lastPathComponent.prefix { $0 != "." })
                if keeping.contains(Email.ID(account: account, email: email)) { total += size }
                else if now.timeIntervalSince(used) > age { try? FileManager.default.removeItem(at: file) }
                else { total += size; rest.append((file, used, size)) }
            }
        }
        for old in rest.sorted(by: { $0.used < $1.used }) where total > limit {
            try? FileManager.default.removeItem(at: old.file)
            total -= old.size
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

// MARK: Sign-in codes

/// Finds the one-time code of a sign-in mail, by plain rules. A wrong code is worse than none: when in doubt, nil.
enum SignInCode {
    // MARK: - The pieces

    private struct Word {
        let start: Int
        let end: Int // one past the last character
        let text: String
        let lower: String
    }

    private struct Candidate {
        let first: Int // the word index of F
        let last: Int // the word index of L
        let value: String
    }

    private static let codeWords: Set<String> = ["code", "otp", "pin", "passcode", "mã"]

    private static let offerTerms: [[String]] = [
        ["discount*"], ["coupon*"], ["voucher*"], ["promo*"], ["offer*"], ["sale"], ["checkout"],
        ["giảm", "giá"], ["khuyến", "mãi"], ["khuyến", "mại"], ["ưu", "đãi"],
    ]

    private static let beforeCode: Set<String> = [
        "zip", "postal", "area", "country", "promo", "discount", "coupon", "voucher",
        "referral", "qr", "error", "tracking", "booking", "order", "product",
        "sort", "bank", "branch", "swift", "reference", "invite", "gift", "course", "tax", "item", "model", "store",
    ]

    /// "mã" is the code of anything (mã giao dịch, mã khách hàng, mã vé): it counts only with one of these after it, or the number itself.
    private static let afterMa: Set<String> = ["xác", "otp", "pin", "bảo", "đăng", "dùng", "truy", "của", "là", "này"]

    private static let signInTerms: [[String]] = [
        ["verif*"], ["confirm*"], ["expir*"], ["authenticat*"], ["secur*"],
        ["login"], ["signin"], ["otp"], ["2fa"],
        ["sign", "in"], ["signing", "in"], ["log", "in"], ["logging", "in"],
        ["one", "time"], ["two", "factor"], ["two", "step"], ["password"], ["mật", "khẩu"],
        ["xác", "thực"], ["xác", "minh"], ["xác", "nhận"],
        ["đăng", "nhập"], ["hết", "hạn"], ["bảo", "mật"], ["một", "lần"],
    ]

    private static let orderTerms: [[String]] = [
        ["order*"], ["booking*"], ["reservation*"], ["invoice*"], ["receipt*"], ["tracking"],
        ["shipment*"], ["ticket*"], ["flight*"], ["parcel*"],
        ["đơn", "hàng"], ["hóa", "đơn"], ["hoá", "đơn"],
        ["đặt", "chỗ"], ["đặt", "phòng"], ["đặt", "vé"],
        ["vận", "đơn"], ["mã", "đơn"],
    ]

    private static let otherTerms: [[String]] = [
        ["account"], ["card"], ["ending"], ["phone"], ["tel"], ["call"], ["hotline"], ["fax"],
        ["ref"], ["reference"], ["id"], ["zip"], ["amount"], ["total"], ["price"], ["balance"],
        ["customer"], ["member"],
        ["tài", "khoản"], ["thẻ"], ["số", "tiền"], ["số", "dư"],
        ["gọi"], ["điện", "thoại"], ["sđt"], ["đuôi"],
        ["contact"], ["support"], ["helpline"], ["dial"], ["tổng", "đài"], ["liên", "hệ"],
    ]

    // MARK: - The search

    static func find(subject: String, text: String) -> String? {
        // Step 1, the characters.
        let chars = Array((subject + "\n" + String(text.prefix(2000))).precomposedStringWithCanonicalMapping)
        // Step 2, the words.
        let words = wordList(chars)
        guard !words.isEmpty else { return nil }
        // Step 3, the offers.
        guard !isOffer(words, chars) else { return nil }
        // Step 4, the anchors.
        let anchors = anchorWords(words, signIn: signInSpans(words))
        guard !anchors.isEmpty else { return nil }
        // Step 5, the candidates.
        let found = candidates(words, chars)
        // Steps 6 and 7, the score of each candidate and the choice.
        var lowest: [String: Int] = [:]
        for cand in found {
            guard let kept = score(cand, words: words, chars: chars, anchors: anchors, text: text) else { continue }
            if let old = lowest[cand.value] { lowest[cand.value] = min(old, kept) } else { lowest[cand.value] = kept }
        }
        let ranked = lowest.sorted { $0.value < $1.value }
        if ranked.count > 1, ranked[1].value < ranked[0].value + 3 { return nil } // two codes about as good
        return ranked.first?.key
    }

    // MARK: - The helpers

    /// Step 2: the longest runs of letters and ASCII digits.
    private static func wordList(_ chars: [Character]) -> [Word] {
        var words: [Word] = []
        var i = 0
        while i < chars.count {
            guard isWordChar(chars[i]) else { i += 1; continue }
            var j = i
            while j < chars.count, isWordChar(chars[j]) { j += 1 }
            let text = String(chars[i..<j])
            words.append(Word(start: i, end: j, text: text, lower: text.lowercased()))
            i = j
        }
        return words
    }

    /// A term begins at word `i` when its words match the lowercased words one by one; a `*` only has to begin.
    private static func termBegins(_ words: [Word], at i: Int, _ term: [String]) -> Bool {
        var k = i
        for tw in term {
            guard k < words.count else { return false }
            let w = words[k].lower
            if tw.hasSuffix("*") {
                guard w.hasPrefix(String(tw.dropLast())) else { return false }
            } else {
                guard w == tw else { return false }
            }
            k += 1
        }
        return true
    }

    /// Step 3: an offer mail has no code we would copy.
    private static func isOffer(_ words: [Word], _ chars: [Character]) -> Bool {
        for (i, w) in words.enumerated() {
            for term in offerTerms where termBegins(words, at: i, term) { return true }
            if isAllDigits(w.text) {
                if w.end < chars.count, chars[w.end] == "%" { return true }
                if w.end + 1 < chars.count, chars[w.end] == " ", chars[w.end + 1] == "%" { return true }
            }
        }
        return false
    }

    /// The first word of every sign-in term, as character spans.
    private static func signInSpans(_ words: [Word]) -> [(Int, Int)] {
        var spans: [(Int, Int)] = []
        for i in words.indices {
            if signInTerms.contains(where: { termBegins(words, at: i, $0) }) {
                spans.append((words[i].start, words[i].end))
            }
        }
        return spans
    }

    /// Step 4: the code words that really belong to a sign-in.
    private static func anchorWords(_ words: [Word], signIn: [(Int, Int)]) -> [Int] {
        var anchors: [Int] = []
        for (i, w) in words.enumerated() where codeWords.contains(w.lower) {
            if w.lower == "code", i > 0, beforeCode.contains(words[i - 1].lower) { continue }
            if w.lower == "mã", i + 1 < words.count, !afterMa.contains(words[i + 1].lower),
               !words[i + 1].text.contains(where: isASCIIDigit) { continue }
            for (s, e) in signIn {
                let gap = s >= w.start ? s - w.end : w.start - e
                if gap <= 80 {
                    anchors.append(i)
                    break
                }
            }
        }
        return anchors
    }

    /// Step 5: every word or chain of words that could be a code.
    private static func candidates(_ words: [Word], _ chars: [Character]) -> [Candidate] {
        var out: [Candidate] = []
        var i = 0
        while i < words.count {
            let w = words[i]
            if isAllDigits(w.text) {
                // a chain of digit words, each joined to the one before by one space, no-break space or "-"?
                var chain = [w]
                var j = i + 1
                while j < words.count, isAllDigits(words[j].text),
                      words[j].start - words[j - 1].end == 1, isChainSeparator(chars[words[j - 1].end]) {
                    chain.append(words[j])
                    j += 1
                }
                if chain.count > 1 {
                    let len = chain[0].text.count
                    if chain.allSatisfy({ $0.text.count == len }), (2...4).contains(len),
                       (6...8).contains(chain.reduce(0) { $0 + $1.text.count }) {
                        out.append(Candidate(first: i, last: j - 1, value: chain.map(\.text).joined()))
                    }
                    i = j // either way, go on after the chain
                    continue
                }
                // a plain code: 4 to 8 digits, not a year
                let n = w.text.count
                var isYear = false
                if n == 4, let v = Int(w.text) { isYear = (1900...2099).contains(v) }
                guard !isYear, (4...8).contains(n) else { i += 1; continue }
                // a prefix of 1 to 3 capital letters, joined to it by exactly "-"?
                var first = i
                if i > 0, words[i - 1].end + 1 == w.start, chars[words[i - 1].end] == "-",
                   isCapsLetters(words[i - 1].text) {
                    first = i - 1
                }
                out.append(Candidate(first: first, last: i, value: w.text))
                i += 1
            } else if isMixedCode(w.text) {
                out.append(Candidate(first: i, last: i, value: w.text))
                i += 1
            } else {
                i += 1
            }
        }
        return out
    }

    /// Step 6: the score of a candidate, or nil when it is not a code.
    private static func score(_ cand: Candidate, words: [Word], chars: [Character], anchors: [Int], text: String) -> Int? {
        let a = words[cand.first].start
        let b = words[cand.last].end
        // 1. the character before it.
        if a > 0 {
            let before = chars[a - 1]
            if "-_#+$€£¥₫/\\@=".contains(before) || before.isNumber { return nil } // isNumber: a digit that is not ASCII, so this is half a number
            // A hidden number ("•••• 4821", "******4821") is where a code was sent, not the code.
            if let shown = chars[..<a].last(where: { !$0.isWhitespace }), "*•●".contains(shown) { return nil }
            if ".,:".contains(before), a >= 2, isASCIIDigit(chars[a - 2]) { return nil }
        }
        // 2. the character after it.
        if b < chars.count {
            let after = chars[b]
            if "-_/\\@=%$€£¥₫".contains(after) || after.isNumber { return nil }
            if ".,:".contains(after), b + 1 < chars.count, isASCIIDigit(chars[b + 1]) { return nil }
        }
        // 3. web and mail addresses.
        var s = a
        while s > 0, !chars[s - 1].isWhitespace { s -= 1 }
        var e = b
        while e < chars.count, !chars[e].isWhitespace { e += 1 }
        let piece = String(chars[s..<e]).lowercased()
        if piece.contains("@") || piece.contains("://") || piece.contains("www.") { return nil }
        // Money ("500000 VND", "USD 500000"), and Vietnam's hotlines (1800…, 1900…).
        for k in [cand.first - 1, cand.last + 1] where words.indices.contains(k) {
            if ["đ", "vnd", "vnđ", "đồng", "usd", "eur"].contains(words[k].lower) { return nil }
        }
        if cand.value.count == 8, cand.value.hasPrefix("1800") || cand.value.hasPrefix("1900") { return nil }
        // 4. numbers of an order.
        if cand.first > 0 {
            for k in max(0, cand.first - 6)...(cand.first - 1) {
                if orderTerms.contains(where: { termBegins(words, at: k, $0) }) { return nil }
            }
        }
        if cand.last + 1 < words.count {
            for k in (cand.last + 1)...min(words.count - 1, cand.last + 3) {
                if orderTerms.contains(where: { termBegins(words, at: k, $0) }) { return nil }
            }
        }
        // 5. numbers of something else.
        var k = cand.first - 1
        var looked = 0
        while k >= 0, looked < 4 {
            if codeWords.contains(words[k].lower) { break } // a code word: keep the candidate
            if otherTerms.contains(where: { termBegins(words, at: k, $0) }) { return nil }
            k -= 1
            looked += 1
        }
        // 6. cut off.
        if text.count >= 100, cand.last == words.count - 1 { return nil }
        // 7. too far from every anchor.
        var best: Int?
        for anchor in anchors {
            if anchor < cand.first {
                let count = cand.first - anchor - 1
                if count <= 10 { best = min(best ?? .max, count) }
            } else if anchor > cand.last {
                let count = anchor - cand.last - 1
                if count <= 6 { best = min(best ?? .max, count + 3) }
            }
        }
        guard var kept = best else { return nil }
        // alone on its line?
        var ls = a
        while ls > 0, !chars[ls - 1].isNewline { ls -= 1 } // isNewline: "\r\n" is one Character, and not equal to "\n"
        var le = b
        while le < chars.count, !chars[le].isNewline { le += 1 }
        var alone = true
        for x in ls..<a where isWordChar(chars[x]) { alone = false; break }
        if alone {
            for x in b..<le where isWordChar(chars[x]) { alone = false; break }
        }
        if alone { kept -= 3 }
        return kept
    }

    private static func isWordChar(_ c: Character) -> Bool { c.isLetter || isASCIIDigit(c) }

    // Not ("0"..."9").contains(c): that compares as text, and lets "1️⃣" and a digit with an accent through.
    private static func isASCIIDigit(_ c: Character) -> Bool { c.isASCII && c.isNumber }

    private static func isAllDigits(_ text: String) -> Bool { !text.isEmpty && text.allSatisfy { isASCIIDigit($0) } }

    private static func isChainSeparator(_ c: Character) -> Bool { c == " " || c == "\u{a0}" || c == "-" }

    private static func isCapsLetters(_ text: String) -> Bool {
        (1...3).contains(text.count) && text.allSatisfy { $0.isASCII && $0.isUppercase }
    }

    /// 6 to 8 characters of capital letters and digits, with at least one of each, not a name of an offer.
    private static func isMixedCode(_ text: String) -> Bool {
        guard (6...8).contains(text.count) else { return false }
        var hasDigit = false
        var letters = 0
        for c in text {
            if isASCIIDigit(c) { hasDigit = true }
            else if c.isASCII && c.isUppercase { letters += 1 }
            else { return false }
        }
        guard hasDigit, letters > 0 else { return false }
        if letters >= 3 { // 3 or more letters followed only by digits: WINTER25, SAVE10
            let rest = text.drop(while: { !isASCIIDigit($0) })
            if !rest.isEmpty, rest.allSatisfy(isASCIIDigit) { return false }
        }
        return true
    }
}
