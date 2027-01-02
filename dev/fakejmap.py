"""Fake JMAP server for dev/check.swift and the simulator. In memory; resets on restart.

    python3 dev/fakejmap.py     then sign in with  http://localhost:8765  and token  test-token

Strict on purpose: rejects drafts that break RFC 8621 section 4.6 and returns Email/get in reverse order.
"""
import json
import struct
import zlib
import os, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from socketserver import TCPServer
from urllib.parse import urlparse, parse_qs

PORT, TOKEN, ACCT = 8765, "test-token", "a1"
MAX_SET = 2  # changes in one Email/set; low, so that the app has to split them
CORE, MAIL, SUB = ("urn:ietf:params:jmap:" + x for x in ("core", "mail", "submission"))
ME = {"name": "Test User", "email": "me@example.com"}



def png(r, g, b, size=60):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = (b"\0" + bytes((r, g, b)) * size) * size
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B", size, size, 8, 2, 0, 0, 0)) \
        + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


mailboxes = {i: {"id": i, "name": n, "parentId": p, "role": r, "sortOrder": o} for i, n, p, r, o in [
    ("mb-in", "Inbox", None, "inbox", 1), ("mb-dr", "Drafts", None, "drafts", 2), ("mb-se", "Sent", None, "sent", 3),
    ("mb-ar", "Archive", None, "archive", 4), ("mb-tr", "Trash", None, "trash", 5),
    ("mb-ju", "Spam", None, "junk", 6),
    ("mb-wo", "Work", None, None, 10), ("mb-iv", "Invoices", "mb-wo", None, 10)]}
blobs = {"b-notes": b"Attachment contents\n", "b-logo": png(200, 40, 40), "b-photo": png(40, 160, 60)}
emails = {}
subscriptions = {}


def add(eid, sender, subject, when, html=None, text=None, box="mb-in", seen=False, attachments=(), **extra):
    parts, values = {}, {}
    for kind, value in (("html", html), ("plain", text)):
        if value is not None:
            parts[kind] = {"partId": kind, "blobId": f"b-{eid}-{kind}", "name": None, "type": f"text/{kind}"}
            values[kind] = {"value": value}
    emails[eid] = {
        "id": eid, "mailboxIds": {box: True}, "keywords": {"$seen": True} if seen else {}, "from": [sender],
        "to": [ME], "cc": None, "replyTo": None, "subject": subject, "receivedAt": when,
        "preview": (text or "HTML message")[:100], "hasAttachment": bool(attachments),
        "messageId": [f"{eid}@example.com"], "references": None,
        "htmlBody": [parts.get("html") or parts["plain"]], "textBody": [parts.get("plain") or parts["html"]],
        "attachments": list(attachments), "bodyValues": values, **extra}


ann, bo = {"name": "Ann Lee", "email": "ann@example.com"}, {"name": None, "email": "bo@example.com"}
add("e1", ann, "Lunch on Friday?", "2026-12-26T09:30:00Z", text="Are you free at noon?\nI found a <new> place & it's good.",
    cc=[bo, ME], references=["root@example.com"])
add("e2", {"name": "Tiny Shop", "email": "news@example.com"}, "Your winter picks", "2026-12-26T08:00:00.250Z",
    html="""<html><head><style>h1{color:#b03020}</style><link rel="dns-prefetch" href="//leak.example.com"></head>
    <body><h1>Winter picks</h1><p>Hello &amp; welcome</p><img src="http://localhost:8765/pixel.png" alt="tracker">
    <img src="cid:logo%40shop" alt="logo">
    <p><a href="https://example.com/sale">See the sale</a></p><script>document.body.innerHTML='JS RAN'</script></body></html>""",
    attachments=[{"partId": None, "blobId": "b-logo", "name": "logo.png", "type": "image/png", "cid": "logo@shop"},
                 {"partId": None, "blobId": "b-photo", "name": "extra.png", "type": "image/png", "cid": None}])
add("j1", {"name": "Spammer", "email": "win@example.com"}, "You won", "2026-12-26T06:00:00Z", box="mb-ju",
    html='<p>Claim it</p><img src="http://localhost:8765/pixel.png" alt="spam tracker">')
# Wider than a phone, and asks not to be shrunk, as many newsletters do.
add("w1", {"name": "Wide News", "email": "a-rather-long-sender-address@newsletters.example.com"}, "Your year in numbers, and a subject that needs two lines",
    "2026-12-26T05:00:00Z", box="mb-wo",
    html='<head><meta name="viewport" content="width=device-width, initial-scale=1"><style>body{margin:0}</style></head>'
         '<table width="900" style="background:#dde"><tr><td>LEFT EDGE</td><td align="right">RIGHT EDGE</td></tr>'
         '<tr><td colspan="2">' + "Words that fill the whole line. " * 900 + "</td></tr></table>")
add("e3", bo, "Notes from the call", "2026-12-25T17:00:00Z", text="Notes attached.", seen=True,
    attachments=[{"partId": None, "blobId": "b-notes", "name": "../notes.txt", "type": "text/plain"}],
    # A photo between text, the way phones send them: part of the body, with no Content-ID.
    htmlBody=[{"partId": "plain", "blobId": "b-e3-plain", "name": None, "type": "text/plain"},
              {"partId": "photo", "blobId": "b-photo", "name": "photo.png", "type": "image/png", "cid": None}])
# A picture inside multipart/alternative: the same part is in both lists (RFC 8621 section 4.1.4).
both = {"partId": "3", "blobId": "b-photo", "name": "both.png", "type": "image/png", "cid": None}
add("p1", ann, "Picture in both lists", "2026-11-01T09:00:00Z", text="Look", seen=True, box="mb-iv", attachments=[both],
    htmlBody=[{"partId": "plain", "blobId": "b-p1-plain", "name": None, "type": "text/plain"}, both])
for n in range(4, 64):
    add(f"e{n}", ann if n % 2 else bo, f"Older message {n}", f"2026-11-{30 - n // 3:02d}T12:{59 - n % 60:02d}:00Z",
        text=f"Body of message {n}", seen=True)

PASS = "\r\n mx.example.com;\r\n spf=pass;\r\n dmarc=pass header.from=example.com"
emails["e2"]["header:Authentication-Results:asRaw:all"] = [PASS]
emails["e1"]["header:Authentication-Results:asRaw:all"] = [" mx.example.com; dmarc=fail", PASS]  # the second one is the sender's own
emails["e2"]["header:List-Unsubscribe:asRaw"] = " <mailto:leave@example.com?subject=Stop%20it&body=Please>,\r\n <http://localhost:8765/leave?u=1>"
emails["e2"]["header:List-Unsubscribe-Post:asRaw"] = " List-Unsubscribe=One-Click"
emails["e3"]["header:List-Unsubscribe:asRaw"] = " <mailto:leave@example.com>"

# A second account on the same login. `run` points the globals at the account each call names.
stores = {ACCT: (mailboxes, emails)}
mailboxes, emails = {"t-in": {**mailboxes["mb-in"], "id": "t-in"}, "t-ar": {**mailboxes["mb-ar"], "id": "t-ar"}}, {}
add("t1", ann, "Team hello", "2026-12-26T07:00:00Z", text="Hi team", box="t-in")
# Same id as a message in the first account, and older than that account's first page.
add("e1", bo, "Team minutes", "2026-11-12T12:30:00Z", text="Minutes attached to nothing", box="t-in")
stores["a2"] = (mailboxes, emails)


def patch(obj, changes):
    for path, value in changes.items():
        *parents, leaf = path.split("/")
        target = obj
        for key in parents:
            target = target[key]
        if value is None:
            target.pop(leaf, None)
        else:
            target[leaf] = value


def draft_error(e):
    text = e.get("textBody")
    if not (isinstance(text, list) and len(text) == 1 and text[0].get("type") == "text/plain"):
        return "textBody must be exactly one text/plain part"
    for part in text + e.get("attachments", []):
        if ("partId" in part) == ("blobId" in part) or "headers" in part:
            return "part needs a partId or a blobId, not both"
        if "partId" in part and (part["partId"] not in e.get("bodyValues", {}) or {"charset", "size"} & part.keys()):
            return "bad partId part"
        if "blobId" in part and part["blobId"] not in blobs:
            return "blobNotFound"
    if any(e.get(h) == [] for h in ("to", "cc")) or any(a["name"] == "" for h in ("from", "to", "cc") for a in e.get(h, [])):
        return "empty header or name"
    if "headers" in e or "bodyStructure" in e or not e.get("mailboxIds"):
        return "forbidden or missing property"


def email_set(a, created):
    if sum(len(a.get(k, [])) for k in ("create", "update", "destroy")) > MAX_SET:
        raise ValueError("requestTooLarge")
    out = {"created": {}, "notCreated": {}, "updated": {}, "notUpdated": {}, "destroyed": []}
    for cid, e in a.get("create", {}).items():
        if problem := draft_error(e):
            out["notCreated"][cid] = {"type": "invalidProperties", "description": problem}
            continue
        eid = f"n{len(emails) + 1}"
        text = e["bodyValues"][e["textBody"][0]["partId"]]["value"]
        add(eid, e["from"][0], e["subject"], "2026-12-26T12:00:00Z", text=text)
        for part in e.get("attachments", []):
            part.setdefault("partId", None)
        emails[eid]["to"] = None
        emails[eid].update({k: v for k, v in e.items() if k not in ("textBody", "bodyValues")})
        created[cid] = eid
        out["created"][cid] = {"id": eid}
    for eid, changes in a.get("update", {}).items():
        if "keywords/refuse" in changes:  # test only
            out["notUpdated"][eid] = {"type": "forbidden"}
        elif eid in emails:
            patch(emails[eid], changes)
            out["updated"][eid] = None
        else:
            out["notUpdated"][eid] = {"type": "notFound"}
    for eid in a.get("destroy", []):
        if emails.pop(eid, None):
            out["destroyed"].append(eid)
    return out


def sent_body(e):
    """The plain text of a mail: the value of the part its textBody names, as `add` and `email_set` store it."""
    part = (e.get("textBody") or [{}])[0].get("partId")
    return (e.get("bodyValues") or {}).get(part, {}).get("value")


def submit(a, created):
    out, follow_up = {"created": {}, "notCreated": {}}, {}
    for cid, s in a["create"].items():
        email = emails[created[s["emailId"][1:]]] if s["emailId"].startswith("#") else emails[s["emailId"]]
        rcpts = [r["email"] for r in (email["to"] or []) + (email["cc"] or [])]
        if not rcpts or any(r.startswith("reject@") for r in rcpts):
            out["notCreated"][cid] = {"type": "forbiddenToSend", "description": "Recipient refused."}
            continue
        if any(r.startswith("broken@") for r in rcpts):
            raise ValueError("serverFail")
        out["created"][cid] = {"id": "s1"}
        if changes := a.get("onSuccessUpdateEmail", {}).get("#" + cid):
            follow_up[email["id"]] = changes
    return out, follow_up


def query(a):
    f = a.get("filter") or {}
    hits = [e for e in emails.values()
            if ("inMailbox" not in f or f["inMailbox"] in e["mailboxIds"])
            and ("notKeyword" not in f or f["notKeyword"] not in e["keywords"])
            and ("hasKeyword" not in f or f["hasKeyword"] in e["keywords"])
            and ("hasAttachment" not in f or f["hasAttachment"] == e["hasAttachment"])
            and ("text" not in f or f["text"].lower() in json.dumps(e).lower())]
    ids = [e["id"] for e in sorted(hits, key=lambda e: e["receivedAt"], reverse=True)]
    start = a.get("position", 0)
    if "anchor" in a:
        if a["anchor"] not in ids:
            raise ValueError("anchorNotFound")
        start = max(0, ids.index(a["anchor"]) + a.get("anchorOffset", 0))
    return {"ids": ids[start:start + a.get("limit", 100)], "position": start}


def push(name, a):
    """PushSubscription methods. Prints the code instead of pushing it."""
    if "accountId" in a:
        raise ValueError("invalidArguments")
    if name.endswith("/get"):
        return {"list": [{k: v for k, v in s.items() if k not in ("url", "code")} for s in subscriptions.values()], "notFound": []}
    out = {"created": {}, "notCreated": {}, "updated": {}, "notUpdated": {}, "destroyed": []}
    for cid, s in a.get("create", {}).items():
        if not s["url"].startswith("https://") or not s.get("deviceClientId"):
            out["notCreated"][cid] = {"type": "invalidProperties"}
            continue
        push.count += 1
        sid = f"push{push.count}"
        subscriptions[sid] = {**s, "id": sid, "verificationCode": None, "code": f"code-{sid}"}
        print("PUSH", json.dumps({"subscription": sid, "code": f"code-{sid}", "url": s["url"]}), flush=True)
        out["created"][cid] = {"id": sid}
    for sid, changes in a.get("update", {}).items():
        s = subscriptions.get(sid)
        if not s or changes.get("verificationCode", s["code"]) != s["code"]:
            out["notUpdated"][sid] = {"type": "invalidProperties" if s else "notFound"}
            continue
        s.update(changes)
        print("PUSH", sid, "updated", sorted(changes), flush=True)
        out["updated"][sid] = None
    for sid in a.get("destroy", []):
        if subscriptions.pop(sid, None):
            print("PUSH", sid, "destroyed", flush=True)
            out["destroyed"].append(sid)
    return out


push.count = 0


def run(request):
    global mailboxes, emails
    responses, created = [], {}
    for name, a, cid in request["methodCalls"]:
        try:
            if name.startswith("PushSubscription/"):
                responses.append([name, push(name, a), cid])
                continue
            if (account := a.pop("accountId")) not in stores:
                raise ValueError("accountNotFound")
            mailboxes, emails = stores[account]
            if name.startswith(("Identity", "EmailSubmission")) and SUB not in request["using"]:
                raise ValueError("unknownMethod")
            if ref := a.pop("#ids", None):
                source = [r[1] for r in responses if r[2] == ref["resultOf"] and r[0] == ref["name"]]
                if not source:
                    raise ValueError("invalidResultReference")
                a["ids"] = source[0]["ids"]
            if name.endswith("/get") and "ids" not in a:
                raise ValueError("invalidArguments")
            extra = []
            if name == "Mailbox/get":
                result = {"list": [{**m, "unreadEmails": sum(i in e["mailboxIds"] and "$seen" not in e["keywords"]
                                                             for e in emails.values())} for i, m in mailboxes.items()]}
            elif name == "Identity/get":
                result = {"list": [{"id": "i0", "name": "", "email": "*@example.com"}, {"id": "i1", **ME}]}
            elif name == "Email/query":
                result = query(a)
            elif name == "Email/get":
                found = [emails[i] for i in reversed(a["ids"]) if i in emails]
                result = {"list": [{k: e.get(k, [] if k.endswith(":all") else None) if k.startswith("header:") else e[k]
                                    for k in a["properties"]} for e in found]}
                if (most := a.get("maxBodyValueBytes")) and "bodyValues" in a["properties"]:  # RFC 8621 section 4.2
                    for e in result["list"]:
                        e["bodyValues"] = {p: {"value": v["value"].encode()[:most].decode(errors="ignore"),
                                               "isTruncated": len(v["value"].encode()) > most} for p, v in e["bodyValues"].items()}
                if "size" in a.get("bodyProperties", ()):  # RFC 8621 section 4.1.4: how large each part is
                    for e in result["list"]:
                        for k in ("htmlBody", "textBody", "attachments"):
                            if k in e:
                                e[k] = [{**p, "size": len(blobs.get(p.get("blobId"), b""))} for p in e[k]]
            elif name == "Email/set":
                result = email_set(a, created)
            elif name == "EmailSubmission/set":
                result, follow_up = submit(a, created)
                if follow_up:
                    extra = [["Email/set", email_set({"update": follow_up}, created), cid]]
            else:
                raise ValueError("unknownMethod")
            responses += [[name, result, cid], *extra]
        except ValueError as e:
            responses.append(["error", {"type": str(e)}, cid])
    return {"methodResponses": responses, "sessionState": str(state)}


drops = 0
stall = False
garble = False
state = 0
left = 0  # test only: how many one-click unsubscribes arrived
DELAY = float(os.environ.get("DELAY", 0))  # seconds before each answer, like a real network
lock = threading.Lock()
# The event source waits on this: the counter says the mail changed since the last event.
changed = threading.Condition()
change_count = 0


def signal_changed():
    global change_count
    with changed:
        change_count += 1
        changed.notify_all()


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body=b"", kind="application/json", **headers):
        body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        for k, v in {"Content-Type": kind, "Content-Length": str(len(body)), **headers}.items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        time.sleep(DELAY)
        if self.path == "/.well-known/jmap":
            return self.reply(302, Location="/jmap/session")
        # Redirects through another host: a session served there, and one a second hop away that needs the token.
        away = f"http://127.0.0.1:{PORT}"
        if self.path in (hops := {"/moved": away + "/open", "/chain": away + "/hop", "/hop": "/jmap/session"}):
            return self.reply(302, Location=hops[self.path])
        if self.path == "/open":
            return self.reply(200, {"apiUrl": away + "/jmap/api", "downloadUrl": away, "primaryAccounts": {MAIL: ACCT},
                                    "accounts": {ACCT: {"name": "x", "accountCapabilities": {MAIL: {}}}}})
        if self.path == "/pixel.png":
            print("!! REMOTE IMAGE LOADED", flush=True)
            return self.reply(200, png(40, 80, 200), "image/png")
        if self.headers.get("Authorization") != f"Bearer {TOKEN}":
            return self.reply(401)
        if self.path.startswith("/events"):
            return self.events()
        if self.path == "/jmap/session":
            base = f"http://localhost:{PORT}"
            return self.reply(200, {
                "state": str(state),
                "apiUrl": f"{base}/jmap/api", "downloadUrl": base + "/dl/{accountId}/{blobId}/{name}?type={type}",
                "eventSourceUrl": f"{base}/events?types={{types}}&closeafter={{closeafter}}&ping={{ping}}",
                "primaryAccounts": {MAIL: ACCT, SUB: ACCT}, "capabilities": {CORE: {"maxObjectsInSet": MAX_SET}, MAIL: {}, SUB: {}},
                "accounts": {ACCT: {"name": ME["email"], "accountCapabilities": {MAIL: {}, SUB: {}}},
                             "a2": {"name": "team@example.com", "accountCapabilities": {MAIL: {}}}}})
        parts = self.path.split("/")
        if parts[1] == "dl" and (blob := blobs.get(parts[3].replace("%2D", "-"))):
            if parts[4].startswith("slow"):  # test only: a download that is still under way when something else happens
                time.sleep(0.5)
            return self.reply(200, blob, "text/plain")
        self.reply(404)

    def events(self):
        """The event source (RFC 8620 section 7.3): one open text/event-stream response."""
        query = parse_qs(urlparse(self.path).query)
        try:
            ping = int(query.get("ping", ["0"])[0])
        except ValueError:
            ping = 0
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.wfile.flush()
        seen = change_count
        try:
            while True:
                wait = ping if ping > 0 else None
                deadline = time.monotonic() + wait if wait else None
                with changed:
                    while True:
                        if change_count != seen:
                            break
                        if deadline is None:
                            changed.wait()
                        elif changed.wait(max(0.0, deadline - time.monotonic())) or time.monotonic() >= deadline:
                            break
                if change_count != seen:
                    seen = change_count
                    self.wfile.write(b'event: state\ndata: {"changed": {}}\n\n')
                elif ping > 0:
                    self.wfile.write(f'event: ping\ndata: {{"interval": {ping}}}\n\n'.encode())
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True  # the client has gone; stop quietly


    def do_POST(self):
        time.sleep(DELAY)
        body = self.rfile.read(int(self.headers["Content-Length"]))
        authorized = self.headers.get("Authorization") == f"Bearer {TOKEN}"
        global stall
        if self.path == "/stall":  # test only: the next request is answered three seconds late
            stall = True
            return self.reply(200, {})
        if stall:
            stall = False
            time.sleep(3)
        with lock:
            self.post(body)
        if authorized and (self.path == "/deliver"
                           or (self.path == "/jmap/api" and b'/set"' in body)):
            signal_changed()  # the mail changed; signal after the request has been handled

    def post(self, body):
        global drops, garble, state, left
        # One click (RFC 8058): the sender's server knows nothing of our token, so this comes before the check below.
        if self.path.startswith("/leave"):
            if body == b"List-Unsubscribe=One-Click" and self.headers.get("Authorization") is None \
                    and self.headers.get("Content-Type") == "application/x-www-form-urlencoded":
                left += 1
                return self.reply(200, {})
            return self.reply(400)
        if self.headers.get("Authorization") != f"Bearer {TOKEN}":
            return self.reply(401)
        if self.path == "/deliver":  # test only: {account, id, name, subject, when, box, html or text}
            m = json.loads(body)
            global mailboxes, emails
            mailboxes, emails = stores[m["account"]]
            add(m["id"], {"name": m["name"], "email": "new@example.com"}, m["subject"], m["when"], html=m.get("html"), text=None if m.get("html") else m.get("text", "Hello"), box=m.get("box", "mb-in"))
            return self.reply(200, {})
        if self.path == "/change":  # test only: accounts or addresses are different now
            state += 1
            return self.reply(200, {})
        if self.path == "/left":  # test only: how many one-click unsubscribes arrived
            return self.reply(200, {"left": left})
        if self.path == "/sent":  # test only: what the Sent mailbox of the first account holds, as stored
            sent = [e for e in stores[ACCT][1].values() if "mb-se" in e["mailboxIds"]]
            return self.reply(200, {"sent": [{"to": e.get("to"), "subject": e.get("subject"),
                                              "body": sent_body(e)} for e in sent]})
        if self.path == "/twin":  # test only: every push subscription exists twice
            for sid, s in list(subscriptions.items()):
                subscriptions["twin-" + sid] = {**s, "id": "twin-" + sid}
            return self.reply(200, {})
        if self.path == "/garble":  # test only: the next request is carried out, but answered with a 502
            garble = True
            return self.reply(200, {})
        if self.path == "/drop":  # test only: the next request gets no answer
            drops = 1
            return self.reply(200, {})
        if drops:
            drops = 0
            self.close_connection = True
            return
        answer = run(json.loads(body))
        if garble:
            garble = False
            return self.reply(502)
        self.reply(200, answer)


class Server(ThreadingHTTPServer):
    def server_bind(self):
        # HTTPServer's own looks up this computer's name first, which can take half a minute.
        TCPServer.server_bind(self)


if __name__ == "__main__":
    print(f"http://localhost:{PORT}  token: {TOKEN}", flush=True)
    Server(("127.0.0.1", PORT), Handler).serve_forever()
