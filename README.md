# TinyMail

A small mail app for servers that speak [JMAP](https://jmap.io) (RFC 8620 and 8621). SwiftUI, no dependencies.

- **iPhone and iPad** (`Sources`, `Notify`): all accounts of one login, a unified inbox, search, reply, forward, archive, notifications and a badge. JavaScript in mail never runs, and remote images are blocked in Spam.
- **Mac** (`Mac`): a menu in the menu bar with the newest mail. A click opens the message in the server's web app at `/inbox/<email id>`; JMAP has no standard for that address, so change `Inbox.open` if yours differs.
- **Push relay** (`relay`): a Cloudflare Worker that turns JMAP pushes into Apple ones. It only learns that something changed, never what.

## Build

Needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen). Create `Local.xcconfig` (git ignores it), without spaces or comments:

```
DEVELOPMENT_TEAM=your Apple team id
PUSH_RELAY=your-worker.workers.dev
ASC_KEY_ID=App Store Connect key id
ASC_ISSUER_ID=App Store Connect issuer id
```

Leave `PUSH_RELAY` empty to go without notifications. The last two are only for `dev/upload.sh`. Replace `com.frzzy.tinymail` with your own bundle id in `project.yml`, `Sources/Keychain.swift` and `relay/worker.js`, then run `xcodegen generate`.

To run your own relay, put your team id and APNs key id in `relay/wrangler.jsonc`, then in `relay`: `wrangler deploy` and `wrangler secret put APNS_KEY < AuthKey_XXXX.p8`.

## Scripts

| | |
|---|---|
| `sh dev/check.sh` | tests the JMAP client against a fake server |
| `node relay/check.mjs` | tests the relay |
| `python3 dev/fakejmap.py` | the fake server alone; sign in to `http://localhost:8765` with token `test-token` |
| `sh dev/mac.sh` | builds the Mac app and installs it in Applications |
| `sh dev/upload.sh` | uploads the iPhone app to TestFlight |
