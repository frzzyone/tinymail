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
        expect(quoted.hasSuffix("wrote:\n> Winter picks\n> Hello & welcome\n> See the sale"), "HTML quoting: \(quoted.debugDescription)")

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
        SavedMail.deleteAll(except: [id("e2")])
        expect(!SavedMail.has(id("e1")) && !SavedMail.has(id("e1", in: "a2")) && SavedMail.has(id("e2")), "only wanted messages stay")
        expect(!SavedMail.has(id("../a1/e2")) && !SavedMail.has(id("a1/e2", in: "..")) && !SavedMail.has(id("e2/")), "ids can't leave the folder")
        SavedMail.deleteAll()
        expect(!SavedMail.has(id("e2")), "kept messages deleted")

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
        print("all good")
    }
}
