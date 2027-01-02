// End-to-end check of Sources/JMAP.swift against dev/fakejmap.py, on macOS. Run: sh dev/check.sh
import Foundation

func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    print(ok ? "ok   \(what)" : "FAIL \(what) (check.swift:\(line))")
    if !ok { exit(1) }
}

func fails(_ what: String, containing text: String = "", _ body: () async throws -> Void) async {
    do { try await body(); expect(false, what) } catch {
        expect(text.isEmpty || error.localizedDescription.contains(text), "\(what): \(error.localizedDescription)")
    }
}

@main struct Check {
    static func main() async throws {
        let server = "http://localhost:8765"
        expect(try JMAP.sessionURL("example.com").absoluteString == "https://example.com/.well-known/jmap", "bare host")
        await fails("plain http refused", containing: "https") { _ = try JMAP.sessionURL("http://example.com") }
        await fails("bad token", containing: "credentials") { _ = try await JMAP(server: server, username: "", secret: "no") }
        do { _ = try await JMAP(server: server, username: "", secret: "no"); expect(false, "a bad token must fail") } catch { expect((error as? JMAPError)?.status == 401, "a refused login carries its status") }

        // Where a click in the Mac app leads.
        for (web, message, inbox) in [
            (nil, "https://mail.example.com/inbox/a%2Fb", "https://mail.example.com/inbox"),
            ("https://web.example.org/#/mail/{id}?x=1", "https://web.example.org/#/mail/a%2Fb?x=1", "https://web.example.org/#/mail"),
            ("web.example.org/m/{id}", "https://web.example.org/m/a%2Fb", "https://web.example.org/m"),
            ("", "https://mail.example.com/", "https://mail.example.com/"),
            ("file:///etc/{id}", nil, nil), ("javascript://x/{id}", nil, nil),
        ] as [(String?, String?, String?)] {
            let account = Account(server: "mail.example.com", web: web)
            expect(account.webPage("a/b")?.absoluteString == message && account.webPage()?.absoluteString == inbox, "web address \(web ?? "by default")")
        }
        // What is tried again, and what is worth an alert.
        var busy = JMAPError("busy"), broken = JMAPError("broken"); busy.status = 503; broken.status = 500
        expect(URLError(.timedOut).isTemporary && busy.isTemporary && JMAPError(["type": "serverUnavailable"]).isTemporary
            && !broken.isTemporary && !URLError(.serverCertificateUntrusted).isTemporary && !JMAPError.maybeSent.isTemporary
            && !JMAPError(["type": "notFound"]).isTemporary, "temporary errors told apart")
        let older = try JSONDecoder().decode(Account.self, from: Data(#"{"server":"s","username":"u","secret":"x"}"#.utf8))
        expect(older == Account(server: "s", username: "u", secret: "x"), "a login saved by an older version still loads")
        // Sign-in codes: what is offered for copying, and what only looks like one.
        let long = "We received a request to sign in to your Sample Shop account from a new device near Example City. "
        let codes: [(subject: String, text: String, code: String?)] = [
            ("Your sign-in code", "Use 482913 to finish signing in. It expires in 10 minutes.", "482913"),
            ("Mã xác thực của bạn", "Mã OTP của bạn là 70 52 18. Không chia sẻ mã này.", "705218"),
            ("Sample Shop", "Your verification code is 482-913.", "482913"),
            ("G-482913 is your Sample verification code", "Hello", "482913"),
            ("Confirm your email", "Enter the code X7K2P9 to confirm your address.", "X7K2P9"),
            ("731904 is your Sample Shop login code", "", "731904"),
            ("Mã xác thực".decomposedStringWithCanonicalMapping, "Mã xác thực của bạn là 264801.".decomposedStringWithCanonicalMapping, "264801"),
            ("YOUR ONE-TIME PASSCODE", "PASSCODE: 5310", "5310"),
            ("Sample Shop sign-in", long + "Your verification code is 482913. If this was not you, change your password now and tell us what hap", "482913"),
            ("Your sign-in code", "Hello,\n\nUse this code to finish signing in:\n\n482913\n\nIt expires in 10 minutes. If you didn't ask for it, you can ignore this email.", "482913"),
            ("Verify your account", "Your verification code is 660127. Or open https://id.example.com/verify?t=99887766 to continue.", "660127"),
            ("Ngân hàng Mẫu", "Mã OTP giao dịch của bạn là 705218 để thanh toán đơn hàng 88231 số tiền 150.000đ. Mã hết hạn sau 5 phút.", "705218"),
            ("Sample Bank security", "Your one-time PIN is 4471. Never share it with anyone.", "4471"),
            ("Sign in to Sample Cloud", "Enter this verification code to sign in: 39405512", "39405512"),
            ("Đăng nhập Mẫu", "482913 là mã xác minh của bạn.", "482913"),
            ("Your login code", "On 31/12/2026 at 10:30 you asked to log in. Your code: 907415. © 2026 Sample Inc.", "907415"),
            ("Security code", "Your security code is 482 913. It expires soon.", "482913"),
            ("Confirm sign-in", "Sample\nYour code\n118204\nVerify <https://example.com/v/555666>", "118204"),
            ("Sample", "Your OTP is 310477.", "310477"),
            ("Hello from Sample", "Your Sample account verification code is 552190.", "552190"),
            ("FB-48291 is your Sample confirmation code", "", "48291"),
            ("Booking 55120934 confirmed", "Your seats are 14 and 15 in coach 3.", nil),
            ("Your booking confirmation code", "Your booking is confirmed. Confirmation code: X7K2P9AB", nil),
            ("55120934 is your booking confirmation code", "Have a good trip.", nil),
            ("Your invoice is ready", "Invoice 48291 for December is ready. Please confirm the security code on file.", nil),
            ("Your discount code inside", "Use code 482913 at the till before it expires.", nil),
            ("Members only", "Confirm your spot: code 771204 gives you 20% off today.", nil),
            ("Ưu đãi cuối năm", "Nhập mã 482913 để xác nhận giảm giá cho bạn.", nil),
            ("Confirm your details", "Your verification code policy was updated in 2025.", nil),
            ("Verify your callback", "To get your code, call 18001234 and confirm your name.", nil),
            ("Security notice", "We never ask for your PIN. Hotline: 1900 6868.", nil),
            ("Xác thực tài khoản", "Cần hỗ trợ về mã OTP? Gọi +84 90 123 4567.", nil),
            ("Verify your email", "Click to verify, no code needed: https://example.com/verify/482913", nil),
            ("Your sign-in code", "We sent the code to 482913@example.com. Check that inbox.", nil),
            ("Your login codes", "Your login code is 482913. Your backup code is 771204.", nil),
            ("Happy shopping", "Your shopping basket 482913 is secured and saved.", nil),
            ("Cảm ơn bạn", "Chúng tôi mãi xác nhận số 482913 của bạn.", nil),
            ("Order update", "Thanks for your order 482913. Please verify the code on the box.", nil),
            ("Security deposit", "Your code for the deposit: pay $4821 today to confirm.", nil),
            ("Xác nhận thanh toán", "Mã giao dịch đã xác nhận. Số tiền 150000 VND.", nil),
            ("Confirm your appointment", "Your confirmation code will arrive on 12.31.2026 at 10:30.", nil),
            ("Security alert", "A new sign-in used the card ending in 4821. Your PIN was not changed.", nil),
            ("Sample Shop sign-in", long + "Your verification code is 4829", nil),
            ("Confirm your address", "Please confirm your zip code 90210 for security.", nil),
            ("Confirm your subscription", "Use code WINTER25 to confirm your plan today.", nil),
            ("Security check passed", "Your parcel code: tracking number 48291377.", nil),
            ("Your code", "The code is 482913.", nil),
            ("Verify your transfer", "Use code 4829137755 to verify.", nil),
            ("Bảo mật tài khoản", "Mã PIN của tài khoản 10293847 đã được thay đổi.", nil),
            ("Mã đơn hàng của bạn", "Xác nhận mã đơn 482913 đã được giao.", nil),
            ("Sign in", "the code x7k2p9 is not in capitals", nil),
            ("Your sign-in code", "ORDER-482913", nil),
            ("Sign in code", "482913\n771204", nil),
        ]
        for mail in codes {
            let found = SignInCode.find(subject: mail.subject, text: mail.text)
            expect(found == mail.code, "code: \(mail.subject) / \(mail.text.prefix(30).replacing("\n", with: " ")) -> \(found ?? "none")")
        }
        let moreCodes: [(subject: String, text: String, code: String?)] = [
            ("Xác nhận giao dịch", "Mã giao dịch: 12345678. Vui lòng xác nhận trong 24 giờ.", nil),
            ("Your bank details", "For your security, check your sort code 40-47-84 and account number 12345678.", nil),
            ("Verify it's you", "Enter the verification code we sent to •••• 4821.", nil),
            ("Verify it's you", "We sent a verification code to ******4821.", nil),
            ("Ngân hàng Mẫu", "Mã OTP cho giao dịch 500000 VND là 705218.", "705218"),
            ("Ngân hàng Mẫu", "Quý khách đang thực hiện giao dịch 500000 VND. Mã OTP: 705218", "705218"),
            ("Cảnh báo bảo mật", "Không chia sẻ mã OTP cho bất kỳ ai. Tổng đài 1900 1234.", nil),
            ("Security tip", "We will never ask for your PIN or code. Questions? Contact support 18005550.", nil),
            ("Course update", "Course code CS101A2 confirmed for the spring term. Login to view.", nil),
            ("Sample: mã xác nhận", "Nhập mã 482913 để đăng nhập.", "482913"),
            ("Sample Shop", "Use this code to reset your password: 482913", "482913"),
            ("Đặt lại mật khẩu", "Mã của bạn là 482913.", "482913"),
            ("Sign in", "Your code\r\n482913\r\nRequest 771204 was made today.", "482913"),
            ("Sign in", "Your code: B́12345 or 4́82913", nil),
            ("Sign in", "Your code: 1️⃣23456", nil),
        ]
        for mail in moreCodes {
            let found = SignInCode.find(subject: mail.subject, text: mail.text)
            expect(found == mail.code, "more code: \(mail.subject) / \(mail.text.prefix(30).replacing("\r\n", with: " ")) -> \(found ?? "none")")
        }
        // Mail can be hostile and the list asks for every fresh row: long text must cost next to nothing.
        let codesStart = Date()
        for hostile in ["code 482913 verify ", "12 34 56 ", "mã OTP 70 52 18 order ", "4821-", "a1 "] {
            _ = SignInCode.find(subject: "Your sign-in code", text: String(repeating: hostile, count: 50_000))
        }
        expect(Date().timeIntervalSince(codesStart) < 1, "codes are found quickly")

        let jmap = try await JMAP(server: server, username: "", secret: "test-token") // also follows the redirect
        let ids = try await jmap.identities()
        expect(ids.map(\.id) == ["i1"] && ids[0].accountId == "a1", "identities skip the wildcard and the account that can't send")

        let inbox: [String: Any] = ["inMailbox": "mb-in"]
        // One page of the first account.
        func mail(_ filter: [String: Any], after: String? = nil) async throws -> [Email] {
            try await jmap.emails([Source(account: "a1", filter: filter, after: after)])[0].emails
        }
        func id(_ email: String, in account: String = "a1") -> Email.ID { Email.ID(account: account, email: email) }

        func update(_ id: Email.ID, _ patch: [String: Any]) async throws -> [Mailbox] {
            let answer = try await jmap.update(in: id.account, [id.email: patch])
            if let error = answer.refused[id.email] { throw error }
            return answer.mailboxes ?? []
        }

        // First, while the mail is untouched: both inboxes as one list.
        var list = MailList([Source(account: "a1", filter: inbox), Source(account: "a2", filter: ["inMailbox": "t-in"])])
        list.add(try await jmap.emails(list.next))
        expect(list.emails.count == 51 && list.emails.prefix(3).map(\.emailId) == ["e1", "e2", "t1"], "all inboxes: merged by date")
        expect(!list.emails.contains { $0.title == "Team minutes" } && !list.reachedEnd, "all inboxes: mail older than the page waits")
        let shown = list.emails.map(\.id), shownFirst = Array(list.emails.prefix(50))
        list.add(try await jmap.emails(list.next))
        expect(list.emails.map(\.id).starts(with: shown), "all inboxes: the next page only adds below")
        expect(list.emails.count == 65 && list.reachedEnd && Set(list.emails.map(\.id)).count == 65, "all inboxes: same id in two accounts kept apart")
        expect(list.emails.map(\.receivedAt) == list.emails.map(\.receivedAt).sorted(by: >), "all inboxes: newest first throughout")
        // Two at a time, removing the row each account would continue from.
        var small = MailList([Source(account: "a1", filter: inbox), Source(account: "a2", filter: ["inMailbox": "t-in"])]), removed = 0
        while !small.reachedEnd {
            let before = small.emails.count
            small.add(try await jmap.emails(small.next, limit: 2))
            expect(small.emails.count > before || small.reachedEnd, "small page \(small.emails.count + removed) moves on")
            if removed == 0 { small.emails.removeLast(); removed = 1 }
        }
        expect(small.emails.count == 65 || small.emails.count == 64, "small pages reach everything: \(small.emails.count)")
        _ = try await update(id("e1", in: "a2"), ["keywords/$flagged": true])
        let untouched = try await jmap.email(id("e1")), flagged = try await jmap.email(id("e1", in: "a2"))
        expect(!untouched.isFlagged && flagged.isFlagged && flagged.title == "Team minutes", "a change stays in its own account")

        let first = try await mail(inbox)
        expect(first.count == 50 && first.prefix(3).map(\.emailId) == ["e1", "e2", "e3"], "first page is in query order")
        expect(first[1].receivedAt > first[2].receivedAt, "fractional-second date parsed")
        let second = try await mail(inbox, after: first.last!.emailId)
        expect(second.count == 13 && Set(first.map(\.id)).isDisjoint(with: second.map(\.id)), "second page")
        expect(try await mail(inbox, after: second.last!.emailId).isEmpty, "end of list")
        expect(try await mail(["text": "winter"]).map(\.emailId) == ["e2"], "search")
        for (filter, matches) in [(MailFilter.unread, \Email.isUnread), (.flagged, \.isFlagged), (.attachment, \.hasAttachment)] {
            let found = try await mail(filter.condition.merging(["inMailbox": "mb-in"]) { $1 })
            expect(found.allSatisfy { $0[keyPath: matches] && $0.mailboxIds["mb-in"] == true } && (filter == .flagged || !found.isEmpty), "filter: \(filter.rawValue), \(found.count)")
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
        let now = try Date("2026-12-30T10:00:00+07:00", strategy: .iso8601)
        let british = Locale(identifier: "en_GB")
        let ages: [Double] = [-20, 30, 300, 6300, 100_000, 259_200, 518_400, 604_800, 36_288_000]
        let dates: [String] = ages.map { now.addingTimeInterval(-$0).inList(now: now, calendar: calendar, locale: british) }
        print("     ", dates)
        expect(dates == ["Now", "Now", "5 min ago", "08:15", "Yesterday", "Sunday", "Thursday", "23 Dec", "5 Nov 2025"], "dates in the list")
        let midnight = try Date("2026-12-30T00:10:00+07:00", strategy: .iso8601)
        expect(midnight.addingTimeInterval(-1200).inList(now: midnight, calendar: calendar, locale: british) == "20 min ago", "just before midnight")
        await fails("method error surfaces", containing: "anchorNotFound") { _ = try await mail(inbox, after: "gone") }

        var boxes = try await update(id("e1"), ["keywords/$seen": true])
        expect(boxes.first { $0.role == "inbox" }?.unreadEmails == 1, "mark read updates the count")
        boxes = try await update(id("e4"), ["mailboxIds/mb-in": NSNull(), "mailboxIds/mb-ar": true])
        expect(try await mail(["inMailbox": "mb-ar"]).map(\.emailId) == ["e4"], "archive")
        await fails("notUpdated surfaces", containing: "notFound") { _ = try await update(id("gone"), [:]) }

        // Five at once: the server takes two at a time, refuses one and no longer has another.
        var many: [String: [String: Any]] = ["e10": [:], "e11": [:], "e12": [:]].mapValues { _ in ["keywords/$flagged": true] }
        many["e13"] = ["keywords/refuse": true]; many["gone"] = ["keywords/$flagged": true]
        let answer = try await jmap.update(in: "a1", many)
        expect(answer.refused.mapValues { ($0 as? JMAPError)?.type } == ["e13": "forbidden", "gone": "notFound"] && answer.mailboxes != nil, "several at once: refused ones told apart")
        expect(try await mail(["hasKeyword": "$flagged", "inMailbox": "mb-in"]).count == 3, "several at once: the rest went through")
        _ = try await jmap.update(in: "a1", ["e10", "e11", "e12"].reduce(into: [:]) { $0[$1] = ["keywords/$flagged": NSNull()] })

        let plain = try await jmap.email(id("e1")), html = try await jmap.email(id("e2"))
        expect(plain.page(remoteImages: false).contains("a &lt;new&gt; place &amp; it"), "plain text escaped")
        expect(!html.page(remoteImages: false).contains("<link"), "link tags disarmed")
        expect(try await jmap.email(id("w1")).page(remoteImages: false).contains("<x-meta name=\"viewport\""), "sender's viewport disarmed")
        expect(html.page(remoteImages: false).contains("img-src data: cid:;"), "remote images blocked unless asked for")
        expect(html.image("logo@shop")?.blobId == "b-logo" && html.image("nope") == nil, "picture found by Content-ID")
        expect(html.files.count == 2 && html.listedFiles.map(\.name) == ["extra.png"], "only pictures not shown in the text are listed")
        let photo = try await jmap.email(id("e3"))
        expect(photo.page(remoteImages: false).contains("<img src=\"cid:b%2Dphoto\">") && photo.image("b-photo") != nil, "picture in the body shown")
        let both = try await jmap.email(id("p1"))
        expect(both.files.count == 1 && both.listedFiles.count == 1 && both.forward(identities: ids)?.attachments.count == 1
               && both.page(remoteImages: false).contains("<img src=\"cid:b%2Dphoto\">"), "picture in both lists counted once, still shown")
        expect(try await jmap.data(html.image("logo@shop")!, account: "a1").starts(with: [0x89, 0x50]), "picture downloaded")

        let file = try await jmap.download(try await jmap.email(id("e3")).files[0], account: "a1")
        expect(file.lastPathComponent == "notes.txt" && !file.path.contains(".."), "attachment name sanitized")
        expect(try String(contentsOf: file, encoding: .utf8) == "Attachment contents\n", "attachment downloaded")

        var reply = plain.reply(all: true, identities: ids)!
        expect(reply.to.map(\.email) == ["ann@example.com"] && reply.cc.map(\.email) == ["bo@example.com"], "reply all recipients")
        expect(reply.references == ["root@example.com", "e1@example.com"] && reply.inReplyTo == ["e1@example.com"], "threading headers")
        expect(reply.body.contains("\n> Are you free at noon?\n> I found"), "quoting")
        let quoted = html.reply(all: false, identities: ids)!.body
        expect(quoted.hasSuffix("wrote:\n> Winter picks\n> Hello & welcome\n> [tracker] [logo]\n> See the sale <https://example.com/sale>"), "HTML quoting: \(quoted.debugDescription)")
        expect("<a href=\"https://x.test/a\">the sale</a>".htmlStripped == "the sale <https://x.test/a>", "link keeps its address: \("<a href=\"https://x.test/a\">the sale</a>".htmlStripped.debugDescription)")
        expect("<a href=\"https://x.test\">https://x.test</a>".htmlStripped == "https://x.test", "link text that is the address stays plain")
        expect("<a href=\"\">text</a>".htmlStripped == "text", "empty href stays plain")
        expect("<a href=\"#top\">text</a>".htmlStripped == "text", "fragment href stays plain")
        expect("<a href=\"mailto:a@x.test\">a@x.test</a>".htmlStripped == "a@x.test", "mailto equal to the text stays plain")
        expect("<a href=\"javascript:void(0)\">text</a>".htmlStripped == "text", "javascript href stays plain")
        expect("<ul><li>one</li><li>two</li></ul>".htmlStripped == "- one\n- two", "list items become - lines")
        expect("a<hr>b".htmlStripped == "a\n---\nb", "hr becomes ---")
        expect("<img alt=\"Logo\">".htmlStripped == "[Logo]", "img with alt becomes [alt]")
        expect("<img src=\"x.png\">".htmlStripped == "" && "<img alt=\"\">".htmlStripped == "", "img without or with empty alt becomes nothing")
        expect("&#8217;&#x2019;".htmlStripped == "’’", "numeric entities in decimal and hex")
        expect("&hellip;&nbsp;&copy;&mdash;".htmlStripped == "… ©—", "named entities")
        expect("&foo; &ampx".htmlStripped == "&foo; &ampx", "unknown or malformed entity stays as typed")
        expect("&amp;lt;".htmlStripped == "&lt;", "entity decoded once only")
        expect("a<!-- x -->b".htmlStripped == "ab", "comment dropped")
        expect("a<!-- x".htmlStripped == "a", "unclosed comment dropped")
        expect("<!-- a > b -->text".htmlStripped == "text", "comment with > inside dropped")
        expect("<STYLE>p{}</STYLE>Hello".htmlStripped == "Hello", "upper-case style end found")
        expect("<SCRIPT>x</SCRIPT>y".htmlStripped == "y" && "<HEAD>t</HEAD>hi".htmlStripped == "hi", "upper-case script and head ends found")
        expect("<A HREF='https://x.test'>go</A>".htmlStripped == "go <https://x.test>", "upper-case tag and single-quoted href")
        expect("<IMG ALT=Logo>".htmlStripped == "[Logo]", "unquoted attribute value")
        expect("<table><tr><td>A</td><td>B</td></tr><tr><th>C</th><td>D</td></tr></table>".htmlStripped == "A B\nC D", "table cells kept apart")
        expect("<blockquote>q</blockquote>after<h2>H</h2>t<div>d</div>".htmlStripped == "q\nafter\nH\nt\nd", "a block starts on its own line")
        expect("<p>One</p><p>Two</p><ul><li>a</li></ul><p>b</p>".htmlStripped == "One\nTwo\n- a\nb", "no empty lines between blocks")
        expect("a&#0;b &#x0;".htmlStripped == "a&#0;b &#x0;", "no NUL from an entity")
        expect("text\n<div>d</div> after <h2>H</h2> t <div>a <div>b</div></div>".htmlStripped == "text\nd\nafter\nH\nt\na\nb", "a block after a space starts on its own line too")
        let hostileStart = Date()
        _ = String(repeating: "<", count: 200_000).htmlStripped
        _ = String(repeating: "&", count: 200_000).htmlStripped
        _ = String(repeating: "<a href=\"", count: 50_000).htmlStripped
        expect(Date().timeIntervalSince(hostileStart) < 1.0, "hostile text stays linear")

        try await jmap.send(reply, drafts: "mb-dr", sent: "mb-se")
        let sent = try await mail(["inMailbox": "mb-se"])
        expect(sent.count == 1 && sent[0].keywords["$draft"] == nil && sent[0].subject == "Re: Lunch on Friday?", "sent and filed")
        var drafts = try await mail(["inMailbox": "mb-dr"])
        expect(drafts.isEmpty, "nothing left in Drafts")

        reply.to = [Address(name: nil, email: "reject@example.com")]
        await fails("rejected send surfaces", containing: "refused") { try await jmap.send(reply, drafts: "mb-dr", sent: "mb-se") }
        drafts = try await mail(["inMailbox": "mb-dr"])
        expect(drafts.isEmpty, "rejected send leaves no stray draft")
        reply.to = [Address(name: nil, email: "broken@example.com")]
        await fails("a failed submission surfaces", containing: "serverFail") { try await jmap.send(reply, drafts: "mb-dr", sent: "mb-se") }
        drafts = try await mail(["inMailbox": "mb-dr"])
        expect(drafts.isEmpty, "a failed submission leaves no stray draft")

        var forward = try await jmap.email(id("e3")).forward(identities: ids)!
        forward.to = try Address.parse("Bo B <bo@example.com>, ann@example.com;")
        expect(forward.to.map(\.display) == ["Bo B", "ann@example.com"], "address parsing")
        var ccOnly = Draft(from: Identity(id: "i1", name: "", email: "me@example.com", accountId: "a1"))
        ccOnly.cc = forward.to; ccOnly.subject = "Cc only"
        try await jmap.send(ccOnly, drafts: "mb-dr", sent: "mb-se")
        expect(true, "no To and no sender name")
        await fails("bad address refused") { _ = try Address.parse("ann@example.com, nope") }
        // Names as other mail apps write them: a comma inside quotes belongs to the name.
        func parsed(_ text: String) throws -> [String] { try Address.parse(text).map { "\($0.display)|\($0.email)" } }
        expect(try parsed(#""Doe, Jane" <jane@example.com>, bo@example.com"#) == ["Doe, Jane|jane@example.com", "bo@example.com|bo@example.com"], "comma in a quoted name")
        expect(try parsed(#""Ann \"The Boss\" Lee" <ann@example.com>"#) == [#"Ann "The Boss" Lee|ann@example.com"#], "escaped quotes in a name")
        expect(try parsed(#""Lee; Ann" <ann@example.com>;"O'Neil, Cy"<cy@example.com>"#) == ["Lee; Ann|ann@example.com", "O'Neil, Cy|cy@example.com"], "semicolon in a quoted name")
        expect(try parsed("Bo B <bo@example.com>;ann@example.com\n cy@example.com ,, ") == ["Bo B|bo@example.com", "ann@example.com|ann@example.com", "cy@example.com|cy@example.com"], "three kinds of separators")
        expect(try parsed("<ann@example.com>") == ["ann@example.com|ann@example.com"] && parsed(" \n ").isEmpty, "no name, and nothing at all")
        expect(try parsed("ann@example.com\r\nbo@example.com\r\n").count == 2, "line breaks pasted from Windows")
        expect(try parsed("Bo \"Bobby\" B <bo@example.com>") == ["Bo Bobby B|bo@example.com"], "quotes inside a name")
        await fails("unclosed quote refused", containing: "isn't an email address") { _ = try Address.parse(#""Doe, Jane <jane@example.com>"#) }
        await fails("text after the address refused", containing: "isn't an email address") { _ = try Address.parse("Bo <bo@example.com> extra") }
        await fails("two addresses without a comma refused", containing: "isn't an email address") { _ = try Address.parse("ann@example.com bo@example.com") }
        await fails("address in quotes only refused", containing: "isn't an email address") { _ = try Address.parse(#""ann@example.com""#) }
        try await jmap.send(forward, drafts: "mb-dr", sent: "mb-se")
        let forwarded = try await mail(["inMailbox": "mb-se"])
        expect(forwarded.contains { $0.subject == "Fwd: Notes from the call" }, "forward with attachment")

        expect(jmap.accounts.map(\.name) == ["me@example.com", "team@example.com"], "accounts listed")
        let all = try await jmap.mailboxes()
        expect(all["a1"]?.count == 8 && all["a2"]?.map(\.id) == ["t-in", "t-ar"], "mailboxes kept per account")

        let news = try await jmap.news(since: nil), later = try await jmap.news(since: .now.addingTimeInterval(86_400 * 3650))
        expect(news.mail.count == 1 && news.mail[0].isUnread, "newest unread inbox mail")
        expect(later.mail.isEmpty && later.unread == news.unread, "nothing newer")
        let unread = all.values.joined().filter { $0.role == "inbox" }.reduce(0) { $0 + $1.unreadEmails }
        expect(news.unread == unread && unread > 0, "unread in every inbox")
        let before = try await jmap.news(since: news.mail[0].receivedAt.addingTimeInterval(-86_400 * 3650)).mail
        expect(before.first?.id == news.mail[0].id && before.allSatisfy(\.isUnread) && before.count == unread, "all unread since a date, newest first")

        func post(_ path: String, _ body: [String: String] = [:]) async throws {
            var request = URLRequest(url: URL(string: server + path)!)
            request.httpMethod = "POST"
            request.setValue("Bearer test-token", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            _ = try await URLSession.shared.data(for: request)
        }

        let url = URL(string: "https://relay.example.com/abcd")!
        try await jmap.subscribe(device: "d1", url: url)
        await fails("wrong code refused") { try await jmap.verifyPush("push1", code: "nope") }
        try await jmap.subscribe(device: "d1", url: url) // never confirmed, so made anew
        await fails("unconfirmed subscription replaced", containing: "notFound") { try await jmap.verifyPush("push1", code: "code-push1") }
        try await jmap.verifyPush("push2", code: "code-push2")
        try await jmap.subscribe(device: "d1", url: url) // confirmed, so renewed: verifying it again still works
        try await jmap.verifyPush("push2", code: "code-push2")
        try await post("/twin")
        try await jmap.renewPush(device: "d1")
        try await jmap.verifyPush("push2", code: "code-push2")
        await fails("renewing drops a second subscription", containing: "notFound") { try await jmap.verifyPush("twin-push2", code: "code-push2") }
        try await jmap.renewPush(device: "d9")
        await fails("renewing makes none", containing: "notFound") { try await jmap.verifyPush("push3", code: "code-push3") }
        await fails("refused subscription surfaces", containing: "invalidProperties") {
            try await jmap.subscribe(device: "d2", url: URL(string: "http://relay.example.com")!)
        }
        try await jmap.unsubscribe(device: "d1")
        await fails("unsubscribed", containing: "notFound") { try await jmap.verifyPush("push2", code: "code-push2") }

        // Avatars.
        let genuine = try await jmap.genuine([id("e1"), id("e2"), id("e3"), id("t1", in: "a2")])
        expect(genuine == [id("e2")], "only mail our own server verified is genuine")
        expect(!Sender.passes("mx; spf=pass (dmarc=pass); dkim=pass header.i=\"; dmarc=pass\"") && !Sender.passes("dmarc=pass") && Sender.passes("mx; DMARC=pass (p=NONE) header.from=x.com"), "a sender can't write the verdict")
        expect(Sender.domains("a@e.mail.shop.com") == ["e.mail.shop.com", "mail.shop.com", "shop.com"] && Sender.domains("a@m.shop.com.vn") == ["m.shop.com.vn", "shop.com.vn"]
               && Sender.domains("a@shop.com") == ["shop.com"], "logo domains")
        expect(["a@gmail.com", "a@10.0.0.1", "a@x/../y.com", "a@localhost", "a@nas.local", "a", "a@b..com"].allSatisfy { Sender.domains($0).isEmpty }, "no logo for personal or odd addresses")
        expect(Sender.initials("Ann Lee") == "AL" && Sender.initials("Đào Huy Thành (Sales)") == "ĐT" && Sender.initials("billing@x.com") == "B" && Sender.initials("") == "", "initials")
        expect(Sender.logo(bimi: "v=BIMI1; l=https://x.com/a.svg; a=")?.absoluteString == "https://x.com/a.svg" && Sender.logo(bimi: "v=BIMI1; l=; a=") == nil && Sender.logo(bimi: "v=BIMI1; l=http://x.com/a.svg") == nil, "BIMI record")

        // Messages kept on the phone.
        SavedMail.folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        SavedMail.protection = []
        let both2 = try await jmap.full([id("e1"), id("e2"), id("e1", in: "a2")])
        both2.forEach(SavedMail.save)
        expect(both2.count == 3 && both2.allSatisfy { SavedMail.load($0.id) == $0 }, "kept messages read back the same, by account")
        // The text a notification leaves for the app: whole or not at all, given up on in time, and where the app looks.
        expect(SavedMail.shared == nil && SavedMail.old.path.hasSuffix("/Caches/Mail"), "text: no shared folder on the Mac, so the check never touches one")
        try await post("/deliver", ["account": "a1", "id": "big1", "name": "Big", "subject": "Big", "when": "2026-12-20T00:00:00Z", "box": "mb-ar",
                                    "html": "<p>" + String(repeating: "é", count: 3000) + "</p>"])
        let whole = try await jmap.full([id("big1"), id("e1")], ahead: true, upTo: 300_000)
        expect(Set(whole.map(\.id)) == [id("big1"), id("e1")] && whole.first { $0.emailId == "big1" }?.bodyValues?["html"]?.value.count == 3007,
               "text: under the limit, a text comes whole")
        whole.forEach(SavedMail.save)
        expect(whole.allSatisfy { SavedMail.load($0.id) == $0 }, "text: and reads back the same")
        SavedMail.delete(id("big1"))
        let cut = try await jmap.full([id("big1"), id("e1")], ahead: true, upTo: 1000)
        expect(cut.map(\.id) == [id("e1")], "text: over the limit, a message is left out, not kept cut short")
        expect(try await jmap.full([id("big1")]).first?.bodyValues?["html"]?.value.count == 3007, "text: without a limit, every text comes whole")
        try await post("/stall")
        let began = Date.now, slow = Task { try? await jmap.full([id("e1")], ahead: true, upTo: 300_000) }
        try await Task.sleep(for: .milliseconds(300))
        slow.cancel()
        let given = await slow.value, waited = Date.now.timeIntervalSince(began)
        expect(given == nil && waited < 1, "text: a slow server is given up on at once: \(waited.formatted()) s")
        // The move to the shared folder, with folders made up for it.
        let home = SavedMail.folder, oldPlace = URL.temporaryDirectory.appending(path: UUID().uuidString), shared = URL.temporaryDirectory.appending(path: UUID().uuidString + "/Library/Caches/Mail")
        SavedMail.old = home
        SavedMail.moveIn()
        expect(SavedMail.has(id("e1")), "text: where there is no shared folder, everything stays where it is")
        SavedMail.old = oldPlace; SavedMail.folder = oldPlace
        whole.forEach(SavedMail.save)
        SavedMail.folder = shared
        SavedMail.moveIn()
        expect(SavedMail.load(id("big1")) == whole.first { $0.emailId == "big1" } && !FileManager.default.fileExists(atPath: oldPlace.path), "text: what was kept moves to the shared folder")
        SavedMail.folder = oldPlace
        SavedMail.save(whole[0])
        SavedMail.folder = shared
        SavedMail.delete(id("e1"))
        SavedMail.moveIn()
        expect(!SavedMail.has(id("e1")) && SavedMail.has(id("big1")) && !FileManager.default.fileExists(atPath: oldPlace.path), "text: never onto what is there already, and nothing stays in the old place")
        SavedMail.deleteAll()
        SavedMail.folder = home; SavedMail.old = home
        // What is kept, and what is cleared. Dates are made up: a file's modification date is when it was last used.
        let day = 86400.0
        func keptFile(_ id: Email.ID, part: String? = nil) -> URL { SavedMail.folder.appending(path: id.account).appending(path: id.email + (part.map { "." + $0 } ?? "")) }
        func used(_ id: Email.ID, part: String? = nil, daysAgo days: Double) throws {
            try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-days * day)], ofItemAtPath: keptFile(id, part: part).path)
        }
        func keptSize() -> Int {
            (FileManager.default.enumerator(at: SavedMail.folder, includingPropertiesForKeys: [.fileSizeKey])?.compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } } ?? []).reduce(0, +)
        }
        let marked = try URL(fileURLWithPath: SavedMail.folder.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        expect(marked == true, "kept: the folder is left out of backups")
        // A part comes from the server once. The copy on the phone is changed here, to tell the two apart.
        let logo = html.image("logo@shop")!
        let fetched = try await jmap.data(logo, account: "a1", of: "e2")
        expect(fetched.starts(with: [0x89, 0x50]) && SavedMail.part("b-logo", of: id("e2")) == fetched, "kept: a part that was opened")
        await SavedMail.save(Data("from the phone".utf8), part: "b-logo", of: id("e2"))
        let notes = try await jmap.email(id("e3")).files[0]
        try await post("/drop") // and the server is not there
        expect(try await jmap.data(logo, account: "a1", of: "e2") == Data("from the phone".utf8), "kept: it opens again without the server")
        await SavedMail.save(Data("kept notes".utf8), part: notes.blobId!, of: id("e3"))
        expect(try String(contentsOf: try await jmap.download(notes, account: "a1", of: "e3"), encoding: .utf8) == "kept notes", "kept: an attachment too, under its own name")
        await fails("kept: the server was not asked meanwhile") { _ = try await update(id("e1"), ["keywords/$flagged": true]) }
        expect(try await jmap.data(logo, account: "a1").starts(with: [0x89, 0x50]) && !SavedMail.hasPart("b-logo", of: id("e1")), "kept: only for the message it was opened in")
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: SavedMail.folder.appending(path: "a1").path))
        expect(names == ["e1", "e2", "e2.b-logo", "e3.b-notes"], "kept: file names hold ids only: \(names.sorted())")
        SavedMail.largest = 10
        await SavedMail.save(Data(count: 11), part: "big", of: id("e2"))
        await SavedMail.save(Data(count: 10), part: "small", of: id("e2"))
        expect(!SavedMail.hasPart("big", of: id("e2")) && SavedMail.hasPart("small", of: id("e2")), "kept: not a part over the limit")
        SavedMail.largest = 50_000_000
        expect(!SavedMail.hasPart("../e1", of: id("e2")) && !SavedMail.hasPart("b.logo", of: id("e2")) && !SavedMail.hasPart(String(repeating: "b", count: 253), of: id("e2")), "kept: a part's id can't leave the folder either")
        // 30 days without use. Reading is using.
        try used(id("e1"), daysAgo: 31); try used(id("e2"), daysAgo: 31); try used(id("e2"), part: "b-logo", daysAgo: 29)
        try used(id("e3"), part: "b-notes", daysAgo: 31); try used(id("e1", in: "a2"), daysAgo: 400)
        expect(SavedMail.load(id("e2")) != nil, "kept: an old message is opened again")
        SavedMail.clear(SavedMail.folder, keeping: [id("e1", in: "a2")])
        expect(!SavedMail.has(id("e1")) && !SavedMail.hasPart("b-notes", of: id("e3")), "cleared: what was not used for 30 days")
        expect(SavedMail.has(id("e2")) && SavedMail.hasPart("b-logo", of: id("e2")) && SavedMail.hasPart("small", of: id("e2")), "cleared: not what was used since, however old")
        expect(SavedMail.has(id("e1", in: "a2")), "cleared: not the messages held ready, whatever their age")
        // Too much: the least recently used goes first, not the oldest mail.
        both2.forEach(SavedMail.save)
        await SavedMail.save(Data(count: 2000), part: "b-held", of: id("e1", in: "a2"))
        try used(id("e1"), daysAgo: 3); try used(id("e2"), daysAgo: 20); try used(id("e2"), part: "b-logo", daysAgo: 2); try used(id("e2"), part: "small", daysAgo: 1)
        try used(id("e1", in: "a2"), daysAgo: 25); try used(id("e1", in: "a2"), part: "b-held", daysAgo: 25)
        _ = SavedMail.load(id("e2")) // the older mail is used now, the newer one was not for three days
        SavedMail.clear(SavedMail.folder, keeping: [id("e1", in: "a2")], over: keptSize() - 1)
        expect(!SavedMail.has(id("e1")) && SavedMail.has(id("e2")) && SavedMail.hasPart("b-logo", of: id("e2")), "cleared: over the limit, the least recently used first")
        await SavedMail.save(Data(count: 10), part: "b-new", of: id("new1")) // just written, and no list knows it yet
        SavedMail.clear(SavedMail.folder, keeping: [id("e1", in: "a2")], over: keptSize() - 1)
        expect(!SavedMail.hasPart("b-logo", of: id("e2")) && SavedMail.has(id("e2")) && SavedMail.hasPart("b-new", of: id("new1")), "cleared: one at a time, and what was just saved goes last")
        SavedMail.clear(SavedMail.folder, keeping: [id("e1", in: "a2")], over: 0)
        expect(!SavedMail.has(id("e2")) && !SavedMail.hasPart("b-new", of: id("new1")) && SavedMail.has(id("e1", in: "a2")) && SavedMail.hasPart("b-held", of: id("e1", in: "a2")),
               "cleared: the messages held ready stay with their parts, whatever the limit")
        // A message that no longer exists takes its text and parts along, and only its own.
        both2.forEach(SavedMail.save)
        await SavedMail.save(Data(count: 1), part: "b1", of: id("e2")); await SavedMail.save(Data(count: 1), part: "b1", of: id("e21")); await SavedMail.save(Data(count: 1), part: "b1", of: id("gone1"))
        SavedMail.delete(id("e2"))
        expect(!SavedMail.has(id("e2")) && !SavedMail.hasPart("b1", of: id("e2")) && SavedMail.hasPart("b1", of: id("e21")) && SavedMail.has(id("e1")), "cleared: a deleted message, with its parts")
        await fails("a message that is gone says so", containing: "no longer exists") { _ = try await jmap.email(id("gone1")) }
        expect(!SavedMail.hasPart("b1", of: id("gone1")), "cleared: what the server no longer has")
        SavedMail.delete(id("e1")); SavedMail.delete(id("e1", in: "a2"))
        expect(!SavedMail.has(id("e1")) && !SavedMail.has(id("e1", in: "a2")) && SavedMail.has(id("e2")) == false && SavedMail.hasPart("b1", of: id("e21")), "only wanted messages stay")
        // Ahead: what the newest messages carry, pictures and attachments, within bounds.
        SavedMail.deleteAll()
        let carriers = try await jmap.full([id("e2"), id("e3")]).sorted { $0.emailId < $1.emailId }, two = carriers.map(\.id)
        carriers.forEach(SavedMail.save)
        let sizes = carriers.flatMap(\.files).compactMap(\.size)
        expect(sizes.count == 4 && sizes[2] == 20 && sizes.allSatisfy { $0 >= 20 }, "ahead: the server says how large each part is: \(sizes)")
        expect(try await jmap.keepParts(of: two, each: 20) == 1 && SavedMail.hasPart("b-notes", of: id("e3")) && !SavedMail.hasPart("b-logo", of: id("e2")), "ahead: a part that is too big is not fetched")
        expect(try await jmap.keepParts(of: two, total: sizes[0] + sizes[1] - 1) == 1 && SavedMail.hasPart("b-logo", of: id("e2")) && !SavedMail.hasPart("b-photo", of: id("e2")),
               "ahead: it stops where all of them together reach the limit")
        expect(try await jmap.keepParts(of: two) == 2 && SavedMail.hasPart("b-photo", of: id("e2")) && SavedMail.hasPart("b-photo", of: id("e3")), "ahead: then the rest")
        await SavedMail.save(Data("from the phone".utf8), part: "b-photo", of: id("e3"))
        expect(try await jmap.keepParts(of: two) == 0 && SavedMail.part("b-photo", of: id("e3")) == Data("from the phone".utf8), "ahead: nothing is fetched twice")
        try used(id("e3"), daysAgo: 31)
        try await jmap.keepParts(of: two)
        SavedMail.clear(SavedMail.folder, keeping: [])
        expect(!SavedMail.has(id("e3")) && SavedMail.has(id("e2")), "ahead: looking at a text is not using it")
        var sizeless = try JSONDecoder().decode(Email.self, from: Data(String(decoding: JSONEncoder().encode(carriers[1]), as: UTF8.self).replacing("\"size\"", with: "\"no size\"").utf8))
        sizeless.accountId = "a1"
        SavedMail.delete(id("e3")); SavedMail.save(sizeless)
        expect(sizeless.files.count == 2 && sizeless.files.allSatisfy { $0.size == nil } && SavedMail.load(id("e3")) == sizeless, "ahead: a text saved by an older build states no sizes")
        expect(try await jmap.keepParts(of: two) == 0 && !SavedMail.hasPart("b-notes", of: id("e3")), "ahead: so its parts wait to be opened")
        both2.filter { $0.emailId == "e2" }.forEach(SavedMail.save)
        expect(!SavedMail.has(id("../a1/e2")) && !SavedMail.has(id("a1/e2", in: "..")) && !SavedMail.has(id("e2/")), "ids can't leave the folder")
        SavedMail.deleteAll()
        expect(!SavedMail.has(id("e2")), "kept messages deleted")
        expect(!SavedMail.hasPart("b-logo", of: id("e2")) && !FileManager.default.fileExists(atPath: SavedMail.folder.path), "cleared: everything on signing out, parts too")

        // The saved start: same mail, still split by account, and usable without logging in again.
        // Not through the file: that is refused while the Mac is locked, as it should be.
        let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(
            Snapshot(jmap, mailboxes: all, identities: ids, emails: shownFirst, genuine: genuine)))
        expect(saved.emails == shownFirst && saved.genuine == genuine && saved.identities == ids && saved.mailboxes == all, "saved start reads back the same")
        let resumed = try JMAP(server: server, username: "", secret: "test-token", saved: saved)
        expect(try await resumed.mailboxes().count == 2 && resumed.accounts == jmap.accounts, "saved start talks to the server")
        await fails("saved start of another server refused") { _ = try JMAP(server: "https://example.com", username: "", secret: "x", saved: saved) }
        var again = MailList([Source(account: "a1", filter: inbox), Source(account: "a2", filter: ["inMailbox": "t-in"])], showing: saved.emails)
        while !again.reachedEnd { again.add(try await jmap.emails(again.next)) }
        expect(Set(again.emails.map(\.id)).count == again.emails.count && again.emails.count == 65, "saved start scrolls on: \(again.emails.count)")

        _ = try await jmap.mailboxes()
        expect(!jmap.isOutdated, "the session is current")
        try await post("/change")
        _ = try await jmap.mailboxes()
        let renewed = try await JMAP(server: server, username: "", secret: "test-token")
        _ = try await renewed.mailboxes()
        expect(jmap.isOutdated && !renewed.isOutdated, "a changed session is noticed, and a new one is current")

        // Security: the token stays with the server it was typed for.
        await fails("session on another host refused", containing: "127.0.0.1") { _ = try await JMAP(server: server + "/moved", username: "", secret: "test-token") }
        await fails("token not sent after two redirects", containing: "credentials") { _ = try await JMAP(server: server + "/chain", username: "", secret: "test-token") }

        try await post("/drop")
        expect(try await jmap.mailboxes()["a1"]?.count == 8, "a dropped connection: reading tries again")
        // Sent, but the answer is lost: say so, and leave the sent message alone.
        reply.to = [Address(name: nil, email: "ann@example.com")]
        let sentBefore = try await mail(["inMailbox": "mb-se"]).count
        try await post("/garble")
        await fails("a lost answer says to check Sent", containing: "Check Sent") { try await jmap.send(reply, drafts: "mb-dr", sent: "mb-se") }
        expect(try await mail(["inMailbox": "mb-se"]).count == sentBefore + 1, "a lost answer: the message stays in Sent")
        try await post("/drop")
        await fails("a dropped connection says to check Sent", containing: "Check Sent") { try await jmap.send(reply, drafts: "mb-dr", sent: "mb-se") }

        reply.typed = Draft.Typed(to: "ann@exam", cc: "", account: "a1", sending: false)
        let kept = Draft(saved: try JSONEncoder().encode(reply))
        expect(kept?.id == reply.id && kept?.from == reply.from && kept?.typed?.to == "ann@exam" && kept?.body == reply.body
               && kept?.inReplyTo == reply.inReplyTo && kept?.references == reply.references, "saved draft reads back the same")

        try await post("/drop")
        await fails("a dropped connection: changes don't repeat") { _ = try await update(id("e1"), ["keywords/$flagged": true]) }

        for (n, bad) in ["<style ", "<", "<head>", "<br"].enumerated() {
            try await post("/deliver", ["account": "a1", "id": "bad\(n)", "name": "Bad", "subject": "Bad", "when": "2026-12-26T00:00:00Z",
                                        "html": "Hi" + String(repeating: bad, count: 100_000)])
            let email = try await jmap.email(id("bad\(n)")), start = Date.now
            _ = email.reply(all: false, identities: ids)
            expect(Date.now.timeIntervalSince(start) < 3, "hostile HTML doesn't freeze a reply (\(bad): \(Date.now.timeIntervalSince(start).formatted()) s)")
        }
        // Leaving a mailing list.
        func way(_ list: String?, _ post: String? = nil) -> Unsubscribe? { Unsubscribe(list: list, post: post) }
        let click = " List-Unsubscribe=One-Click"
        expect(way("<mailto:a@x.test>, <https://x.test/u?a=1>", click) == .oneClick(URL(string: "https://x.test/u?a=1")!), "one click wins when the mail offers it")
        expect(way("<https://x.test/u>,\r\n <mailto:a@x.test?subject=Stop%20it&body=Now%21>") == .mail(to: "a@x.test", subject: "Stop it", body: "Now!"), "without one click, a message before a page")
        expect(way("<mailto:a%2Bb@x.test>") == .mail(to: "a+b@x.test", subject: "Unsubscribe", body: ""), "a message with nothing given")
        expect(way("<https://x.test/\r\n u>") == .page(URL(string: "https://x.test/u")!), "a folded address is put together")
        expect(way("<https://x.test/u>", "list-unsubscribe=one-click ") == .oneClick(URL(string: "https://x.test/u")!), "the post header in any case")
        expect(way("<mailto:a@x.test>", click) == .mail(to: "a@x.test", subject: "Unsubscribe", body: ""), "one click needs a web address")
        expect(way(nil) == nil && way("") == nil && way("https://x.test/u") == nil && way("<http://x.test/u>", click) == nil && way("<mailto:?subject=x>") == nil && way("<ftp://x.test>") == nil, "nothing usable means no way")
        expect(try await jmap.unsubscribe(id("e2")) == .oneClick(URL(string: "http://localhost:8765/leave?u=1")!), "the server's headers are read")
        expect(try await jmap.unsubscribe(id("e3")) == .mail(to: "leave@example.com", subject: "Unsubscribe", body: ""), "a list with only an address")
        expect(try await jmap.unsubscribe(id("e1")) == nil, "ordinary mail has no way")
        func left() async throws -> [String: Int] {
            var request = URLRequest(url: URL(string: server + "/left")!)
            request.httpMethod = "POST"; request.httpBody = Data("{}".utf8)
            request.setValue("Bearer test-token", forHTTPHeaderField: "Authorization")
            return try JSONSerialization.jsonObject(with: try await URLSession.shared.data(for: request).0) as? [String: Int] ?? [:]
        }
        try await JMAP.unsubscribe(oneClick: URL(string: server + "/leave?u=1")!)
        expect(try await left()["left"] == 1, "one click reaches the sender's server, without our login")
        await fails("a refusal says so", containing: "refused (HTTP 401)") { try await JMAP.unsubscribe(oneClick: URL(string: server + "/nowhere")!) }
        // News as they happen. Pings come every second here and must not count.
        var heard = 0
        let listening = Task { try await jmap.listen(ping: 1) { heard += 1 } }
        try await Task.sleep(for: .milliseconds(2500))
        expect(heard == 0, "pings aren't news")
        _ = try await update(id("e1"), ["keywords/$flagged": true])
        _ = try await update(id("e1"), ["keywords/$flagged": NSNull()])
        try await Task.sleep(for: .milliseconds(500))
        expect(heard == 2, "each change is heard at once: \(heard)")
        listening.cancel()
        let ended = Date.now
        _ = await listening.result
        expect(Date.now.timeIntervalSince(ended) < 1, "listening stops when cancelled")
        let other = try await JMAP(server: server + "/open", username: "", secret: "test-token")
        await fails("no event source says so", containing: "no event source") { try await other.listen {} }
        // What a notification hands to the app: its rows, kept as the Keychain keeps them, and shown without the server.
        let me = Account(server: "mail.example.com", username: "me", secret: "x")
        let inboxes = [Source(account: "a1", filter: inbox), Source(account: "a2", filter: ["inMailbox": "t-in"])]
        try await post("/deliver", ["account": "a1", "id": "n1", "name": "Nora", "subject": "News one", "when": "2027-01-01T10:00:00Z"])
        try await post("/deliver", ["account": "a2", "id": "n2", "name": "Nora", "subject": "News two", "when": "2027-01-01T11:00:00Z", "box": "t-in"])
        let pushed = try await jmap.news(since: try Date("2027-01-01T00:00:00Z", strategy: .iso8601)).mail
        expect(pushed.map(\.id) == [id("n2", in: "a2"), id("n1")], "news: what the push is about, newest first")
        let handed = try JSONDecoder().decode(News.self, from: JSONEncoder().encode(News(pushed, for: me)))
        expect(handed.emails(for: me) == pushed, "news: reads back the same, by account")
        expect(handed.emails(for: Account(server: "other.example.com", username: "me", secret: "x")).isEmpty
               && handed.emails(for: Account(server: "mail.example.com", username: "you", secret: "x")).isEmpty, "news: nothing for another login")
        expect(handed.emails(for: Account(server: "mail.example.com", username: "me", secret: "new", web: "/m/{id}")) == pushed, "news: a new password is the same login")
        let more = News(Array(pushed.prefix(1)), kept: pushed + shownFirst, for: me).emails(for: me)
        expect(more.count == 10 && more.prefix(2) == pushed.prefix(2) && Set(more.map(\.id)).count == 10
               && more.map(\.receivedAt) == more.map(\.receivedAt).sorted(by: >), "news: the newest ten, each once")
        // Not async: nothing in here can wait for the server.
        func opened(_ sources: [Source], showing emails: [Email], news: [Email]) -> MailList {
            var list = MailList(sources, showing: emails)
            list.insert(news, in: sources)
            return list
        }
        try await post("/drop") // and the server answers nothing, until after the rows are there
        var start = opened(inboxes, showing: saved.emails, news: handed.emails(for: me))
        expect(start.emails.count == 52 && start.emails.prefix(3).map(\.id) == [id("n2", in: "a2"), id("n1"), id("e1")], "news: on top of the saved start, before the server answers")
        await fails("news: the server did not answer meanwhile") { _ = try await update(id("n1"), ["keywords/$flagged": true]) }
        expect(!start.insert(pushed, in: inboxes) && start.emails.count == 52, "news: no row twice")
        while !start.reachedEnd { start.add(try await jmap.emails(start.next)) }
        expect(Set(start.emails.map(\.id)).count == start.emails.count && start.emails.count == 67
               && start.emails.map(\.receivedAt) == start.emails.map(\.receivedAt).sorted(by: >), "news: the list scrolls on below as before: \(start.emails.count)")
        expect(opened([inboxes[0]], showing: saved.emails, news: pushed).emails.prefix(2).map(\.id) == [id("n1"), id("e1")], "news: only the account that is shown")
        expect(opened([Source(account: "a9", filter: inbox)], showing: [], news: pushed).emails.isEmpty, "news: nothing of an account that is not shown")
        for (what, filter) in [("another mailbox", ["inMailbox": "mb-ar"]), ("a search", ["text": "news"]), ("a search in the inbox", ["inMailbox": "mb-in", "text": "news"]),
                               ("a filter", MailFilter.unread.condition.merging(inbox) { $1 })] as [(String, [String: Any])] {
            expect(opened([Source(account: "a1", filter: filter)], showing: [], news: pushed).emails.isEmpty, "news: not into \(what)")
        }
        expect(opened(inboxes, showing: [], news: pushed).emails == pushed, "news: into an empty inbox")
        let old = shownFirst[10]
        expect(opened(inboxes, showing: Array(shownFirst.prefix(5)), news: [old] + pushed).emails.map(\.id) == pushed.map(\.id) + shownFirst.prefix(5).map(\.id),
               "news: mail older than the last row waits for its page")
        expect(opened(inboxes, showing: shownFirst, news: [old, pushed[1], old]).emails.map(\.id) == [pushed[1].id] + shownFirst.map(\.id), "news: mail in the list stays where it is")
        var read = pushed[1]
        read.keywords["$seen"] = true
        let newer = opened(inboxes, showing: [read] + shownFirst, news: pushed).emails
        expect(newer.count == 52 && newer[1].id == read.id && !newer[1].isUnread, "news: the list's own copy is the newer one")
        try await post("/deliver", ["account": "a1", "id": "n3", "name": "Nora", "subject": String(repeating: "long ", count: 4000), "when": "2027-01-01T12:00:00Z"])
        let long3 = try await jmap.news(since: pushed[0].receivedAt).mail
        expect(long3.map(\.emailId) == ["n3"] && News(long3, kept: pushed, for: me).emails(for: me) == pushed, "news: a row too big for the Keychain is left to the server")
        let size = try JSONEncoder().encode(News(pushed + shownFirst, for: me)).count
        expect(size < 163_840, "news: what the Keychain holds is bounded")
        print("      10 rows take \(size) bytes")
        // Signing out while a part is on its way: nothing of it stays. The server takes half a second over this one.
        SavedMail.deleteAll()
        async let late = jmap.data(logo, account: "a1", name: "slow", of: "e2")
        try await Task.sleep(for: .milliseconds(100))
        SavedMail.deleteAll()
        expect(try await late == fetched && !SavedMail.hasPart("b-logo", of: id("e2")), "signed out: a part that arrives later is not kept")
        print("all good")
    }
}
