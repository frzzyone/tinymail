import Foundation
import Security

struct Account: Codable, Equatable {
    var server = "", username = "", secret = ""
    /// Where the server's web app shows a message, for the Mac app. Missing from logins saved before it existed.
    var web: String?
    static let defaultWeb = "/inbox/{id}"

    /// The web page of a message, or of the inbox: the address up to where the id would go.
    func webPage(_ email: String? = nil) -> URL? {
        guard let server = try? JMAP.sessionURL(server) else { return nil }
        var text = (web ?? Self.defaultWeb).trimmingCharacters(in: .whitespaces)
        if let email {
            guard let id = email.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(["-", "_"])) else { return nil }
            text = text.replacing("{id}", with: id)
        } else if let id = text.firstRange(of: "{id}") {
            text = String(text[..<id.lowerBound])
            while text.hasSuffix("/") { text.removeLast() }
        }
        if !text.isEmpty, !text.hasPrefix("/"), !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text.isEmpty ? "/" : text, relativeTo: server)?.absoluteURL,
              ["http", "https"].contains(url.scheme), url.host() != nil else { return nil }
        return url
    }
}

/// Mail a notification announced, as rows for the list: the app shows them when it is opened, before the server has
/// answered it. No texts, and a bound on what the Keychain holds: the newest ten, each under 16 KB.
struct News: Codable {
    private let owner: String, mail: [Email], accounts: [String] // Email's own JSON leaves the account out

    /// `new` on top of what was `kept`, each mail once.
    init(_ new: [Email], kept: [Email] = [], for account: Account) {
        owner = Self.owner(account)
        let all = new + kept.filter { old in !new.contains { $0.id == old.id } }
        mail = Array(all.filter { ((try? JSONEncoder().encode($0))?.count ?? .max) < 16_384 }.sorted { $0.receivedAt > $1.receivedAt }.prefix(10))
        accounts = mail.map(\.accountId)
    }

    /// Nothing for another login: account ids are only unique within one server.
    func emails(for account: Account) -> [Email] {
        guard owner == Self.owner(account) else { return [] }
        return zip(mail, accounts).map { var email = $0; email.accountId = $1; return email }
    }

    private static func owner(_ account: Account) -> String { account.username + "\n" + account.server }
}

/// What the app and its notification extension both need, as JSON in generic-password items.
enum Keychain {
    private static func item(_ key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.frzzy.tinymail", kSecAttrAccount: key]
    }

    static func load() -> Account? { read("account") }
    static func save(_ account: Account) throws { try write(account, "account") }

    /// When the newest mail a notification was shown for arrived.
    static var notified: Date? {
        get { read("notified") }
        set { try? write(newValue, "notified") } // at worst a mail is announced twice
    }

    /// This app on this phone, as the mail server knows it for pushes.
    static var device: String? {
        get { read("device") }
        set { try? write(newValue, "device") }
    }

    /// When the push subscription was last extended.
    static var renewed: Date? {
        get { read("renewed") }
        set { try? write(newValue, "renewed") }
    }

    /// Mail that notifications announced and that no answer of the server to the app has overtaken yet (`seen`).
    static func news(for account: Account) -> [Email] {
        let seen = seen ?? .distantPast
        return (read("news") as News?)?.emails(for: account).filter { $0.receivedAt > seen } ?? []
    }

    /// NotificationService adds what it is about to announce. Only it writes this, and only the app writes `seen`.
    static func add(news mail: [Email], for account: Account) {
        try? write(News(mail, kept: news(for: account), for: account), "news") // at worst the app asks the server first, as before
    }

    /// When the newest announced mail arrived that an answer of the server to the app has overtaken: the list has it
    /// from there, or it is read or gone, so the Keychain's copy is never shown again.
    static var seen: Date? {
        get { read("seen") }
        set { try? write(newValue, "seen") }
    }

    static func delete() { for key in ["account", "notified", "device", "renewed", "news", "seen"] { SecItemDelete(item(key) as CFDictionary) } }

    private static func read<T: Decodable>(_ key: String) -> T? {
        var result: CFTypeRef?
        SecItemCopyMatching(item(key).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        return (result as? Data).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private static func write<T: Encodable>(_ value: T, _ key: String) throws {
        SecItemDelete(item(key) as CFDictionary)
        // Not WhenUnlocked: mail also arrives while the phone is locked.
        let values: [CFString: Any] = [kSecValueData: try JSONEncoder().encode(value),
                                       kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemAdd(item(key).merging(values) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw JMAPError("Couldn't save to the Keychain: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")")
        }
    }
}
