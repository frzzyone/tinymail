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

    static func delete() { for key in ["account", "notified", "device", "renewed"] { SecItemDelete(item(key) as CFDictionary) } }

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
