import XCTest
import Foundation
import UIKit

/// Taps through the iPhone app in the `Tinymail UITest` simulator, against dev/fakejmap.py. Run: sh dev/uitest.sh.
/// One test method: signing in is slow, so every step shares it.
final class TinymailUITests: XCTestCase {
    private var app: XCUIApplication!
    /// The fake server's newsletter, unread, near the top of the inbox.
    private let subject = "Your winter picks"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app = XCUIApplication()
        // The questions iOS asks about notifications and contacts are answered here. Left to XCUITest's own
        // handler, one of them gets answered by opening a web page, which leaves the app behind it, and taps
        // on the app go nowhere from there.
        addUIInterruptionMonitor(withDescription: "questions") { alert in
            guard let no = self.deny(alert.buttons) else { return false }
            no.tap(); return true
        }
    }

    func testMainPaths() {
        // 0. A mail with a sign-in code arrives just now: the code is only offered for an hour.
        deliver(["account": "a1", "id": "otp1", "name": "Sample Shop", "subject": "Your sign-in code",
                 "when": ISO8601DateFormatter().string(from: Date()), "text": "Use 482913 to finish signing in. It expires in 10 minutes."])

        // 1. Sign in. No username, so the token goes on its own.
        app.launch()
        let server = app.textFields["Server"]
        XCTAssertTrue(server.waitForExistence(timeout: 60), "the sign-in screen never came up")
        server.tap(); server.typeText("http://localhost:8765")
        let token = app.secureTextFields["App password or API token"]
        token.tap(); token.typeText("test-token")
        app.buttons["Sign In"].tap()
        dismissAlerts(until: 4)

        // 3. The inbox, with the fake server's mail in it.
        XCTAssertTrue(row(subject).waitForExistence(timeout: 60), "the inbox never showed \(subject)")
        dismissAlerts(until: 4)

        // 3a. The newest mail carries a sign-in code, at the end of its last line. Its row is as tall as any other,
        // and a tap on the code copies it without opening the mail. The code is hidden from the row's own
        // accessibility element (VoiceOver gets it as an action), so the tap goes to where it is drawn.
        let codeRow = row("Your sign-in code")
        XCTAssertTrue(codeRow.waitForExistence(timeout: 10), "the mail with the sign-in code is not in the list")
        XCTAssertEqual(codeRow.frame.height, row(subject).frame.height, accuracy: 0.5, "the row with a code is not as tall as the others")
        codeRow.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.8)).tap()
        XCTAssertFalse(app.webViews.firstMatch.waitForExistence(timeout: 3), "the tap on the code opened the mail")
        // What was copied: pasted with ⌘V into the To field of a new message.
        app.activate()
        app.typeKey("n", modifierFlags: .command)
        let pasted = app.textFields["To"].firstMatch
        XCTAssertTrue(pasted.waitForExistence(timeout: 10), "⌘N opened no composer")
        pasted.tap()
        app.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(pasted.value as? String, "482913", "the code was not copied: pasting gave \(pasted.value ?? "nothing")")
        cancelComposer()
        XCTAssertTrue(row(subject).waitForExistence(timeout: 10), "the composer stayed open")

        // 3b. The first account's inbox holds 63 mails and a page is 50, so the list has to ask for a second
        // one. A page is fetched only when the list's end is reached, so the list is scrolled there: the oldest
        // mail's row ("Older message 63", the fake server's last) must come, and with it the spinner must go —
        // no activity indicator may be left turning for good. Then back to the top, so the steps below find
        // the mail they open.
        let oldest = "Older message 63"
        // The scroll is XCUITest's own swipe on the list, which is a collection view on current iOS: a short
        // coordinate drag across the middle of the screen never moved the list at all, so the end was never
        // reached and the second page was never asked for. On an iPad the mailbox sidebar stands beside the
        // mail and both are collection views, so the mail's is the one that holds a row of mail.
        let list = app.collectionViews.allElementsBoundByIndex
            .first { $0.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", subject)).count > 0 }
            ?? app.collectionViews.firstMatch
        // The swipes stop as soon as the row is there. `row()` searches every descendant of the app, and
        // `waitForExistence` spends its whole timeout on a row that is not there, so waiting on the row between
        // every swipe cost more than the swipes themselves; `.exists` answers at once. A `for … where` loop
        // would not do: its condition is re-evaluated on every pass, so the loop always ran to its end.
        for _ in 0..<12 {
            if row(oldest).exists { break }
            list.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(row(oldest).waitForExistence(timeout: 10), "the oldest mail \(oldest) never came: the second page never loaded")
        XCTAssertEqual(app.activityIndicators.count, 0, "the spinner is still turning with the list at its end")
        // Back to the top in one action: a tap on the status bar scrolls the list to its top. Swiping back
        // took many swipes, each of which at the top was also a pull-to-refresh. The status bar belongs to
        // SpringBoard, so the tap is sent through it. If the tap did not scroll the list, swipe back instead,
        // stopping as soon as the row is there.
        XCUIApplication(bundleIdentifier: "com.apple.springboard").statusBars.firstMatch.tap()
        // The title is large only at the very top: the row alone can be there a little before that.
        for _ in 0..<20 {
            if row(subject).exists, titled().frame.height > 30 { break }
            list.swipeDown(velocity: .fast)
        }
        XCTAssertGreaterThan(titled().frame.height, 30, "the list is not at its very top")
        // The top is proved by the first mail's row being hittable, not by more swipes: the title's place
        // depends on where the list is scrolled, so the list must be really at its top before step 4.
        XCTAssertTrue(row(subject).waitForExistence(timeout: 10), "scrolling back to the top did not bring \(subject) back")
        XCTAssertTrue(row(subject).isHittable, "\(subject) is not hittable after scrolling back to the top")

        // 4. A filter must not move the title. The server has two accounts, so the list is All Inboxes.
        // The frame is kept as a value: `title` is an XCUIElement, which is looked up again every time it is
        // used, so comparing with it would compare the title with itself as it is now, and pass either way.
        let before = titled().frame
        XCTAssertFalse(before.isEmpty, "there is no navigation title to compare")
        choose("Unread")
        XCTAssertTrue(sameFrame(titled().frame, before), "the title moved when the filter came on")
        choose("Unread")
        XCTAssertTrue(sameFrame(titled().frame, before), "the title moved when the filter went away")

        // 5. Open it, and the page it carries says what it says.
        closeMenu() // a menu left open would swallow the tap
        app.activate()
        row(subject).tap()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 30), "tapping \(subject) opened no page")
        XCTAssertTrue(pageText("Winter picks").waitForExistence(timeout: 20), "the page shows nothing that says Winter picks")

        // 6. Leave the list the mail came from, and say so in the More menu.
        open("More"); tap("Unsubscribe")
        tap("Unsubscribe", waiting: 10) // the question's own, not the menu's
        open("More")
        let left = app.buttons["Unsubscribed"].firstMatch
        XCTAssertTrue(left.waitForExistence(timeout: 10), "the More menu has no Unsubscribed item")
        XCTAssertFalse(left.isEnabled, "Unsubscribed can still be tapped")
        closeMenu()

        // 6b. What closeMenu() must leave alone: the menu it closes still offers Flag, so no tap of its own has
        // flagged the mail on the way out.
        open("More")
        XCTAssertTrue(named("Flag"), "the More menu has no Flag item")
        XCTAssertFalse(named("Unflag"), "closing the menu flagged \(subject) by itself")
        closeMenu()

        // 7. Archive it, and take it back before the pop-up's own five seconds are up.
        tap("Archive")
        let undo = app.buttons["Undo"].firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 10), "archiving offered no Undo")
        undo.tap()
        XCTAssertTrue(row(subject).waitForExistence(timeout: 10), "Undo did not bring \(subject) back")

        // 8. ⌘N in the list writes a new message, the same as the Compose button.
        app.activate()
        app.typeKey("n", modifierFlags: .command)
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 10), "⌘N opened no composer")
        cancelComposer()
        XCTAssertTrue(row(subject).waitForExistence(timeout: 10), "the composer stayed open")

        // 9. ⌘R answers the sender, the same as holding the Reply All button.
        read(subject)
        app.activate()
        app.typeKey("r", modifierFlags: .command)
        let to = app.textFields["To"].firstMatch
        XCTAssertTrue(to.waitForExistence(timeout: 10), "⌘R opened no composer")
        XCTAssertTrue((to.value as? String)?.contains("news@example.com") == true, "the reply is not to the sender, but to \(to.value ?? "nothing")")
        cancelComposer()

        // 10. ⇧⌘L flags, and again unflags: the More menu's item says which way it goes. The reader is still open
        // behind the composer that ⌘R put away.
        app.activate()
        app.typeKey("l", modifierFlags: [.command, .shift])
        XCTAssertTrue(flagged("Unflag"), "⇧⌘L did not flag \(subject)")
        closeMenu()
        app.activate()
        app.typeKey("l", modifierFlags: [.command, .shift])
        XCTAssertTrue(flagged("Flag"), "⇧⌘L did not unflag \(subject)")
        closeMenu()

        // 11. ⌃⌘A archives it, the reader closes, and Undo brings it back. A flag change from step 10 shows at
        // once but leaves its own Undo pop-up for five seconds after, so the reader closing is what says the
        // archive is the one being taken back, and not a flag standing beside it.
        app.activate()
        app.typeKey("a", modifierFlags: [.command, .control])
        XCTAssertFalse(app.webViews.firstMatch.waitForExistence(timeout: 3), "⌃⌘A did not close the reader")
        let undoKey = app.buttons["Undo"].firstMatch
        XCTAssertTrue(undoKey.waitForExistence(timeout: 10), "⌃⌘A offered no Undo")
        undoKey.tap()
        XCTAssertTrue(row(subject).waitForExistence(timeout: 10), "Undo did not bring \(subject) back")

        // 12. A shortcut must never fire behind the composer: with a message being written, ⌘N, ⌃⌘A and ⇧⌘L
        // belong to the list and the reader hidden under the sheet, and must do nothing there.
        read(subject)
        app.activate()
        app.typeKey("r", modifierFlags: .command)
        let replyingTo = app.textFields["To"].firstMatch
        XCTAssertTrue(replyingTo.waitForExistence(timeout: 10), "⌘R opened no composer")
        let message = messageBody()
        XCTAssertTrue(message.waitForExistence(timeout: 10), "the composer has no message body; the fields it has: \(fieldLabels())")
        message.tap(); message.typeText("keep me")
        app.activate()
        app.typeKey("n", modifierFlags: .command)
        app.typeKey("a", modifierFlags: [.command, .control])
        app.typeKey("l", modifierFlags: [.command, .shift])
        let toNow = app.textFields["To"].firstMatch
        XCTAssertTrue(toNow.exists, "the composer closed while a shortcut fired behind it")
        XCTAssertTrue((toNow.value as? String)?.contains("news@example.com") == true,
                      "a shortcut behind the composer replaced the message: To holds \(toNow.value ?? "nothing")")
        XCTAssertTrue((message.value as? String)?.contains("keep me") == true,
                      "a shortcut behind the composer took the body: it holds \(message.value ?? "nothing")")
        cancelComposer()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 10), "the reader is gone: a shortcut fired behind the composer")
        XCTAssertTrue(pageText("Winter picks").waitForExistence(timeout: 10), "the reader no longer shows \(subject)")
        XCTAssertTrue(flagged("Flag"), "the More menu no longer offers Flag: a shortcut fired behind the composer")
        closeMenu()

        // 13. A reply to the HTML-only mail quotes it with its links, and a name with a comma in the To field
        // reaches the server as itself. Step 12 left the reader open on the mail; if anything closed it, open
        // it again, then answer the sender with ⌘R.
        if !app.webViews.firstMatch.waitForExistence(timeout: 2) { read(subject) }
        app.activate()
        app.typeKey("r", modifierFlags: .command)
        let toField = app.textFields["To"].firstMatch
        XCTAssertTrue(toField.waitForExistence(timeout: 10), "⌘R opened no composer")
        let quoted = "> See the sale <https://example.com/sale>"
        let body = messageBody()
        XCTAssertTrue(body.waitForExistence(timeout: 10), "the composer has no message body; the fields it has: \(fieldLabels())")
        XCTAssertTrue((body.value as? String)?.contains(quoted) == true,
                      "the reply does not quote the mail with its link; the body holds \(body.value ?? "nothing")")
        // The recipients are typed in, the same way on an iPhone and an iPad: tap the field, select what it holds
        // with ⌘A, and type over it. The paste this used to do needed the edit menu, and the edit menu looks
        // different on an iPad, where no Paste item was found; the software keyboard's delete key is not there
        // either. Typing can still turn the plain quote marks into typographic ones, so what arrives is compared
        // with what was asked for, exactly.
        let recipients = "\"Doe, Jane\" <jane@example.com>, bo@example.com"
        toField.tap()
        let selectAll = app.keys["Select All"]
        if selectAll.waitForExistence(timeout: 5) {
            selectAll.tap()
        } else {
            app.typeKey("a", modifierFlags: .command)
        }
        toField.typeText(recipients)
        XCTAssertEqual(toField.value as? String, recipients, "the To field does not hold the recipients that were typed")
        // The composer has two things named Send: the toolbar's button, and the keyboard shortcut's own hidden
        // one with no frame of its own (KeyButton in Views.swift). Tap the one with a frame.
        guard let send = app.buttons.matching(NSPredicate(format: "label == 'Send'")).allElementsBoundByIndex
            .first(where: { !$0.frame.isEmpty }) else {
            XCTFail("the composer has no Send button with a frame to tap")
            return
        }
        send.tap()
        // The composer closes once the server has the message. waitForExistence would answer true at once while
        // the composer is still open, so wait for the field to be gone instead.
        var waited = 0.0
        while toField.exists, waited < 20 {
            Thread.sleep(forTimeInterval: 0.5)
            waited += 0.5
        }
        XCTAssertFalse(toField.exists, "the composer stayed open after Send")
        XCTAssertFalse(app.alerts["Something went wrong"].exists, "sending raised an alert")

        // What the server received: ask it for the Sent mailbox's mail, and wait for the answer.
        let box = SentAnswer(expectation(description: "the server answers"))
        var request = URLRequest(url: URL(string: "http://localhost:8765/sent")!)
        request.httpMethod = "POST"
        request.setValue("Bearer test-token", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        URLSession.shared.dataTask(with: request) { data, _, _ in
            box.json = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]
            box.arrived.fulfill()
        }.resume()
        wait(for: [box.arrived], timeout: 30)
        let newest = (box.json?["sent"] as? [[String: Any]])?.last
        XCTAssertNotNil(newest, "the fake server holds no sent mail")
        guard let newest else { return }
        let tos = newest["to"] as? [[String: Any]] ?? []
        XCTAssertEqual(tos.count, 2, "the sent mail has \(tos.count) recipients, not two: \(tos)")
        XCTAssertTrue(tos.contains { ($0["name"] as? String) == "Doe, Jane" && ($0["email"] as? String) == "jane@example.com" },
                      "no recipient is named \"Doe, Jane\" <jane@example.com>: \(tos)")
        XCTAssertTrue(tos.contains { $0["email"] as? String == "bo@example.com" },
                      "no recipient is bo@example.com: \(tos)")
        XCTAssertTrue((newest["body"] as? String)?.contains(quoted) == true,
                      "the sent mail does not quote the mail with its link; its body holds \(newest["body"] ?? "nothing")")
    }

    /// Opens the mail whose row says `text`, and waits for its page.
    func read(_ text: String) {
        row(text).tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 30), "tapping \(text) opened no page")
    }

    /// Opens the More menu and says whether its flag item reads `name`.
    func flagged(_ name: String) -> Bool {
        open("More")
        return named(name)
    }

    /// Whether anything on the screen says `name`. A menu's items are buttons, the way step 6 finds
    /// `Unsubscribed`, and not menu items, so both are looked for.
    func named(_ name: String) -> Bool {
        for query in [app.buttons[name], app.menuItems[name]] where query.firstMatch.waitForExistence(timeout: 10) { return true }
        return false
    }

    /// Puts the composer away without sending, answering the question if the message was edited.
    func cancelComposer() {
        app.buttons["Cancel"].firstMatch.tap()
        if app.buttons["Discard"].firstMatch.waitForExistence(timeout: 2) { app.buttons["Discard"].firstMatch.tap() }
    }

    /// The composer's message body. Its field carries no label: the title is only a placeholder, and the reply
    /// it opens with fills the body, so the placeholder is hidden. The other fields say what they are, so the
    /// one that doesn't is the body.
    func messageBody() -> XCUIElement {
        let fields = app.textFields.allElementsBoundByIndex + app.textViews.allElementsBoundByIndex
        return fields.first { $0.label.isEmpty } ?? app.textFields["Message"].firstMatch
    }

    /// What the composer's editable fields are called, for a failure that says what was there instead.
    func fieldLabels() -> String {
        (app.textFields.allElementsBoundByIndex + app.textViews.allElementsBoundByIndex).map { $0.label }.joined(separator: ", ")
    }

    /// Has the fake server take in a mail, and waits until it has.
    func deliver(_ mail: [String: Any]) {
        let box = SentAnswer(expectation(description: "the server took the mail"))
        var request = URLRequest(url: URL(string: "http://localhost:8765/deliver")!)
        request.httpMethod = "POST"
        request.setValue("Bearer test-token", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: mail)
        URLSession.shared.dataTask(with: request) { _, answer, _ in
            box.json = ["status": (answer as? HTTPURLResponse)?.statusCode ?? 0]
            box.arrived.fulfill()
        }.resume()
        wait(for: [box.arrived], timeout: 30)
        XCTAssertEqual(box.json?["status"] as? Int, 200, "the fake server did not take the mail")
    }

    // MARK: Helpers

    /// The button in an alert that says no. iOS writes the apostrophe itself, so it is not the plain "Don't Allow".
    func deny(_ buttons: XCUIElementQuery) -> XCUIElement? {
        buttons.allElementsBoundByIndex.first { $0.label.hasPrefix("Don") || $0.label == "Cancel" }
    }

    /// iOS's own questions, for notifications and contacts, belong to SpringBoard, not to the app.
    func dismissAlerts(until wait: TimeInterval = 2) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<2 {
            let buttons = springboard.buttons
            guard buttons.firstMatch.waitForExistence(timeout: wait), let no = deny(buttons) else { return }
            no.tap()
        }
    }

    /// Chooses the filter `name`, or takes it away again: the menu's own label says which one is on.
    func choose(_ name: String) {
        open(app.buttons["Filter: \(name)"].firstMatch.exists ? "Filter: \(name)" : "Filter")
        tap(name)
    }

    /// Opens a menu in the toolbar, whichever way XCUITest types it. The app is brought forward first: a
    /// question answered on the way can have left it behind a web page.
    func open(_ name: String) {
        app.activate()
        dismissAlerts(until: 1)
        let queries = [app.buttons[name], app.menuItems[name], app.otherElements[name]]
        for query in queries where query.firstMatch.waitForExistence(timeout: 15) { query.firstMatch.tap(); return }
        XCTFail("nothing to open named \(name)")
    }

    /// Waits for the element named `name` and taps it: a menu's item, a question's button, a glass button.
    func tap(_ name: String, waiting wait: TimeInterval = 2) {
        let queries = [app.buttons[name], app.switches[name], app.menuItems[name], app.otherElements[name], app.staticTexts[name]]
        for query in queries where query.firstMatch.waitForExistence(timeout: wait) { query.firstMatch.tap(); return }
        XCTFail("nothing to tap named \(name)")
    }

    /// Closes an open menu with a tap far from the menu and from any control: a tap outside an open menu only
    /// closes it, so nothing else on the screen is touched. The bar is not that place. The open menu covers the
    /// bar at a third of its width, so the tap there landed on the menu's own `Flag` item and flagged the mail
    /// without the test asking for it.
    /// The screen has no point that is far from a control everywhere: on the list, anywhere is a row, and a tap
    /// on one opens that mail. So the tap is only sent while a menu is open, and then it closes the menu and no
    /// more. With none open there is nothing to close.
    func closeMenu() {
        guard menuIsOpen() else { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.6)).tap()
    }

    /// Whether a menu is open. These three are items of the More menu and of nothing else: the row of the list
    /// carries a longer label, and no control in the app is named like them.
    func menuIsOpen() -> Bool {
        for name in ["Move To", "Unsubscribe", "Unsubscribed"]
        where app.buttons[name].firstMatch.exists || app.menuItems[name].firstMatch.exists { return true }
        return false
    }

    /// Two frames are the same when every edge is within half a point. XCUITest reports the title's frame with
    /// differences of a hundredth of a point from one reading to the next, which no comparison of the numbers
    /// themselves can survive; the line under the title moves it far more than this.
    func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.origin.x - b.origin.x) < 0.5 && abs(a.origin.y - b.origin.y) < 0.5
            && abs(a.size.width - b.size.width) < 0.5 && abs(a.size.height - b.size.height) < 0.5
    }

    /// The navigation title, which iOS draws in more than one place.
    func titled() -> XCUIElement {
        let bar = app.navigationBars.firstMatch
        for element in [bar.staticTexts["All Inboxes"], app.staticTexts["All Inboxes"]] where element.exists { return element }
        return app.staticTexts["All Inboxes"].firstMatch
    }

    /// A row of the list, whose label holds `text`.
    func row(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
    }

    /// Text drawn inside the mail's page.
    func pageText(_ text: String) -> XCUIElement {
        let web = app.webViews.firstMatch
        let heading = web.staticTexts[text]
        return heading.exists ? heading : web.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }
}

/// What the fake server answered about the sent mail, with the expectation that says it arrived. A class, so
/// the data task's closure captures only something Sendable, whatever Swift 6 makes of XCTestExpectation.
private final class SentAnswer: @unchecked Sendable {
    let arrived: XCTestExpectation
    var json: [String: Any]?

    init(_ arrived: XCTestExpectation) { self.arrived = arrived }
}