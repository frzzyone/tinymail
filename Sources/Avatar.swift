import SwiftUI
import Contacts
import ImageIO
import WebKit
import dnssd

/// The sender's photo from Contacts, their company's logo, or their initials. The ring is green while the message is unread.
struct Avatar: View {
    let address: Address?
    let isUnread, showsLogo: Bool
    @Environment(\.colorScheme) private var colorScheme

    // Dark enough for white letters. No green: that means unread.
    private static let colors: [Color] = [0x7A4FB5, 0xB4541A, 0x3F63A8, 0xB83A6B, 0x7D5F45, 0xA83C3C, 0x5B5FC7, 0x8A5A00].map { Color(hex: $0) }

    var body: some View {
        let email = address?.email ?? "", image = Avatars.shared.image(for: email, logo: showsLogo)
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill().background(.white)
            } else {
                Text(Sender.initials(address?.display ?? "")).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Self.colors[Sender.color(email, of: Self.colors.count)])
            }
        }
        .frame(width: 42, height: 42).clipShape(.circle)
        .padding(4.5)
        .overlay { Circle().strokeBorder(ring, lineWidth: 2.5) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Unread")
        .accessibilityHidden(!isUnread)
        .task(id: "\(showsLogo) \(email)") { await Avatars.shared.load(email, logo: showsLogo) }
    }

    private var ring: Color {
        if isUnread { return .icon(colorScheme) }
        return Color(white: colorScheme == .dark ? 0.15 : 0.91)
    }
}

extension Color {
    /// The app icon's green, lighter where the icon's own would be dull on black.
    static func icon(_ scheme: ColorScheme) -> Color { Color(hex: scheme == .dark ? 0x4DB89E : 0x2F7D6B) }

    fileprivate init(hex: Int) {
        self.init(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

/// Finds the pictures and keeps them. Logos come from the sender's own domain, so nobody else learns who writes to you.
@Observable final class Avatars {
    static let shared = Avatars()
    private var photos: [String: UIImage] = [:] // by address
    private var logos: [String: UIImage] = [:] // by the address's domain
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private let renderer = LogoRenderer()

    private static let folder = URL.cachesDirectory.appending(path: "Logos")
    private static let http = {
        let configuration = URLSessionConfiguration.ephemeral // no cookies or cache on disk
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = 20
        configuration.allowsConstrainedNetworkAccess = false // Low Data Mode
        return URLSession(configuration: configuration)
    }()

    func image(for email: String, logo: Bool) -> UIImage? {
        photos[email.lowercased()] ?? (logo ? Sender.domains(email).first.flatMap { logos[$0] } : nil)
    }

    func load(_ email: String, logo: Bool) async {
        let email = email.lowercased()
        if !email.isEmpty, asked.insert(email).inserted, let data = await Self.photo(of: email) { photos[email] = Self.image(data) }
        let domains = Sender.domains(email)
        guard logo, photos[email] == nil, let domain = domains.first, asked.insert("@" + domain).inserted else { return }
        // Not tied to the row, which may scroll away.
        Task { await loadLogo(domain, domains) }
    }

    func deleteAll() {
        photos = [:]; logos = [:]; asked = []
        try? FileManager.default.removeItem(at: Self.folder)
    }

    // MARK: Contacts

    @concurrent private nonisolated static func photo(of email: String) async -> Data? {
        let store = CNContactStore()
        guard (try? await store.requestAccess(for: .contacts)) == true else { return nil } // iOS asks once and remembers
        let found = try? store.unifiedContacts(matching: CNContact.predicateForContacts(matchingEmailAddress: email),
                                               keysToFetch: [CNContactThumbnailImageDataKey as CNKeyDescriptor])
        return found?.lazy.compactMap(\.thumbnailImageData).first
    }

    // MARK: Logos

    private func loadLogo(_ domain: String, _ domains: [String]) async {
        // An empty file means that there is none. Either answer is looked up again after a month.
        let file = Self.folder.appending(path: domain)
        if let data = try? Data(contentsOf: file),
           let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date > .now - 30 * 86400 {
            logos[domain] = Self.image(data)
            return
        }
        let generation = asked
        do {
            let image = try await findLogo(domains)
            guard asked.isSuperset(of: generation) else { return } // signed out meanwhile
            logos[domain] = image
            try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try? (image?.pngData() ?? Data()).write(to: file, options: [.atomic, .completeFileProtection])
        } catch { asked.remove("@" + domain) } // no signal: asked again when the row next appears
    }

    private func findLogo(_ domains: [String]) async throws -> UIImage? {
        for domain in domains { // the official logo, as Gmail shows it
            guard let record = await DNS.text("default._bimi." + domain), let url = Sender.logo(bimi: record),
                  let svg = try await Self.fetch(url), let image = await renderer.draw(svg) else { continue }
            return image
        }
        for domain in domains { // the icon for a website on the Home Screen
            if let url = URL(string: "https://\(domain)/apple-touch-icon.png"), let data = try await Self.fetch(url),
               let image = Self.image(data) { return image }
        }
        return nil
    }

    /// Nil if there is nothing usable there. Throws only if this device is offline.
    @concurrent private nonisolated static func fetch(_ url: URL) async throws -> Data? {
        do {
            let (bytes, response) = try await http.bytes(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength < 500_000 else { return nil }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > 500_000 { return nil }
            }
            return data
        } catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed].contains(error.code) {
            throw error
        } catch { return nil }
    }

    /// Decoded at the size it is shown, however large the picture claims to be.
    private static func image(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 126] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Draws an SVG, which iOS can only do in a web view. As an <img> it can't run scripts or load anything.
private final class LogoRenderer: NSObject, WKNavigationDelegate {
    private var waiting: CheckedContinuation<Bool, Never>?
    private var last: Task<UIImage?, Never>?

    /// One at a time, in one web view.
    func draw(_ svg: Data) async -> UIImage? {
        let previous = last
        let task = Task { _ = await previous?.value; return await render(svg) }
        last = task
        return await task.value
    }

    private lazy var view = {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 42, height: 42), configuration: configuration)
        view.navigationDelegate = self
        return view
    }()

    private func render(_ svg: Data) async -> UIImage? {
        guard svg.range(of: Data("<svg".utf8)) != nil else { return nil }
        let html = """
            <meta name="viewport" content="width=device-width"><style>*{margin:0}img{width:42px;height:42px;display:block}</style>
            <img src="data:image/svg+xml;base64,\(svg.base64EncodedString())">
            """
        let loaded = await withCheckedContinuation { waiting = $0; view.loadHTMLString(html, baseURL: nil) }
        return loaded ? try? await view.takeSnapshot(configuration: nil) : nil
    }

    private func finish(_ loaded: Bool) { waiting?.resume(returning: loaded); waiting = nil }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish(false) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(false) }
}

/// Looks up a text record with the device's own DNS, so no other service is asked.
private nonisolated enum DNS {
    private final class Query: @unchecked Sendable { // only touched on `queue`
        var service: DNSServiceRef?
        var answer: CheckedContinuation<String?, Never>?
        func finish(_ text: String?) {
            answer?.resume(returning: text); answer = nil
            if let service { DNSServiceRefDeallocate(service) }
            service = nil
        }
    }
    private static let queue = DispatchQueue(label: "dns")

    static func text(_ name: String) async -> String? {
        let query = Query()
        return await withCheckedContinuation { continuation in
            queue.async {
                query.answer = continuation
                let error = DNSServiceQueryRecord(
                    &query.service, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates), 0, name,
                    UInt16(kDNSServiceType_TXT), UInt16(kDNSServiceClass_IN), { _, _, _, error, _, type, _, length, data, _, context in
                        let query = Unmanaged<Query>.fromOpaque(context!).takeUnretainedValue()
                        guard error == kDNSServiceErr_NoError else { return query.finish(nil) }
                        guard type == kDNSServiceType_TXT, let data else { return } // an alias on the way there
                        // Pieces of up to 255 bytes, each after its length.
                        var rest = Data(bytes: data, count: Int(length))[...], text = Data()
                        while let size = rest.popFirst() { text += rest.prefix(Int(size)); rest = rest.dropFirst(Int(size)) }
                        query.finish(String(decoding: text, as: UTF8.self))
                    }, Unmanaged.passUnretained(query).toOpaque())
                guard error == kDNSServiceErr_NoError, let service = query.service else { return query.finish(nil) }
                DNSServiceSetDispatchQueue(service, queue)
                queue.asyncAfter(deadline: .now() + 5) { query.finish(nil) } // also keeps `query` alive until then
            }
        }
    }
}
