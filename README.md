# Tinymail

A small, fast mail app for iPhone, iPad and the Mac menu bar, for people whose mail server speaks [JMAP](https://jmap.io), the modern open standard for mail.

## What it does

- **One inbox for everything.** Every mail account of your login in a single list, and search across all your mail. A filter shows only what is unread, flagged or has attachments.
- **Opens at once.** The iPhone app shows your inbox as you left it, then catches up with the server. Your newest and unread inbox messages are kept on the phone, so they open without waiting. On Wi-Fi it fetches the attachments of the newest ones too. Anything else you open is kept until you haven't used it for 30 days, or until it all takes more than 500 MB.
- **The usual jobs, close at hand.** Reply, forward, archive, delete, flag and move. Hold a sender's picture to pick several emails at once, and undo if it was a mistake. An unfinished message is still there if iOS closes the app.
- **Sign-in codes, one tap away.** A mail with a one-time code shows it in the list, in the mail and in the notification, ready to copy. The phone finds it by itself, in English and Vietnamese, and offers it for an hour.
- **An assistant that keeps your mail on the phone.** It sums up a message, lists what you are asked to do and drafts a reply for you to check. It uses Apple Intelligence on the device, so it needs iOS 26 and an iPhone or iPad that has it.
- **Notifications without handing over your mail.** They show the sender and subject, and a tap opens the mail at once, but the relay that passes them on only learns that something changed. This needs a relay of your own, see below.
- **Your newest mail in the Mac menu bar.** The latest 15 messages, or only the unread ones. A click opens the message in your mail server's web app.

It has no ads or tracking code, and your login is kept in the Keychain.

## What you need

- An iPhone or iPad with iOS or iPadOS 18, or a Mac with macOS 15, or newer.
- A mail server that supports JMAP mail (RFC 8620 and 8621) over https, and an app password or API token for it. Gmail, Outlook.com and iCloud logins don't work, and neither do servers with only IMAP. So far Tinymail has been used with one real server, so others may turn up surprises.

## How to get it

- **Mac:** download [Tinymail.zip](https://github.com/frzzyone/tinymail/releases/latest/download/Tinymail.zip), unzip it and move Tinymail to Applications. It doesn't update itself; new versions are on the [releases page](https://github.com/frzzyone/tinymail/releases).
- **iPhone and iPad:** for now, only by building it yourself with Xcode, as described below. There is no App Store version or public TestFlight. It needs a paid Apple Developer account, because Apple requires one for notifications.

## Good to know

- Messages are written as plain text. There is no Bcc, and you can't attach files to a new message; forwarding keeps the attachments.
- A message you haven't finished stays on that device, not in the server's Drafts, and only one is kept at a time.
- JavaScript in mail never runs. Remote images load everywhere except in Spam, so senders can tell that you opened a message.
- Next to each message is the sender's photo from your contacts, the company's logo or initials. Logos come straight from the sender's own domain, and only for mail your server has verified (DMARC), so the company can tell that someone looked up its logo.
- One login at a time, with up to about eight mail accounts in it.
- The Mac app only lists mail: you read and write in the web app. It hears of new mail within seconds where the server offers JMAP's event stream, checks once a minute besides, and shows no notifications. JMAP has no standard for web links, so if a click opens the wrong page, sign out and enter your server's own web address when you sign in again.

## Build

SwiftUI, with no dependencies. The iPhone app is in `Sources`, its notifications in `Notify`, the Mac app in `Mac`, and the push relay, a Cloudflare Worker, in `relay`.

Needs a recent Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen). Create `Local.xcconfig` (git ignores it), without spaces or comments:

```
DEVELOPMENT_TEAM=your Apple team id
PUSH_RELAY=your-worker.workers.dev
ASC_KEY_ID=App Store Connect key id
ASC_ISSUER_ID=App Store Connect issuer id
```

Leave `PUSH_RELAY` empty to go without notifications. The last two are only for `dev/upload.sh`. Replace `com.frzzy.tinymail` with your own bundle id in `project.yml`, `Sources/Keychain.swift`, `Sources/JMAP.swift` and `relay/worker.js`, and register the App Group `group.` plus that id for your team, then run `xcodegen generate`.

To run your own relay, put your team id and APNs key id in `relay/worker.config.json`, sign in with `npx cf auth login`, then `sh relay/deploy.sh` and, once, `npx cf workers secrets update APNS_KEY --worker tinymail-push --text "$(cat AuthKey_XXXX.p8)"`.

## Scripts

| | |
|---|---|
| `sh dev/check.sh` | tests the JMAP client against a fake server |
| `sh dev/uitest.sh` | taps through the iPhone app in a simulator of its own, against the same fake server; `sh dev/uitest.sh ipad` does it on an iPad |
| `node relay/check.mjs` | tests the relay |
| `python3 dev/fakejmap.py` | the fake server alone; sign in to `http://localhost:8765` with token `test-token` |
| `sh dev/mac.sh` | builds the Mac app and installs it in Applications |
| `sh dev/release.sh` | makes the signed and notarized Mac download, without publishing it |
| `sh dev/upload.sh` | uploads the iPhone app to TestFlight |

## License and credits

[MIT](LICENSE). The app icon was drawn for Tinymail; the symbols inside the app are Apple's SF Symbols. Written with [Claude Code](https://claude.com/claude-code).
