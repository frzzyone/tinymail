// node relay/check.mjs: runs the relay against a pretend Apple.
import assert from "node:assert/strict";
import relay from "./worker.js";

const { privateKey, publicKey } = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const pem = Buffer.from(await crypto.subtle.exportKey("pkcs8", privateKey)).toString("base64").match(/.{1,64}/g).join("\n");
const env = { APNS_KEY: `-----BEGIN PRIVATE KEY-----\n${pem}\n-----END PRIVATE KEY-----\n`, APNS_KEY_ID: "KEY", APNS_TEAM_ID: "TEAM" };
let sent, answer = [200];
globalThis.fetch = async (url, init) => { sent = { url, ...init, body: JSON.parse(init.body) }; return new Response(JSON.stringify(answer[1] ?? {}), { status: answer[0] }); };
const token = "ab".repeat(32);
const post = async (path, body, method = "POST", headers = {}) => (await relay.fetch(new Request(`https://relay.test${path}`, { method, headers, body: method === "POST" ? JSON.stringify(body) : undefined }), env)).status;
const change = { "@type": "StateChange", changed: { a1: { EmailDelivery: "d1" } } };

assert.equal(await post(`/${token}`, change), 204);
assert.equal(sent.url, `https://api.push.apple.com/3/device/${token}`);
assert.equal(sent.body.aps["mutable-content"], 1);
assert.equal(sent.body.aps["content-available"], 1);
assert.ok(!JSON.stringify(sent.body).includes("a1"), "nothing about the account goes to Apple");
const [head, claims, signature] = sent.headers.authorization.replace("bearer ", "").split(".");
assert.deepEqual(JSON.parse(Buffer.from(head, "base64url")), { alg: "ES256", kid: "KEY" });
assert.ok(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey, Buffer.from(signature, "base64url"), Buffer.from(`${head}.${claims}`)));

assert.equal(await post(`/${token}`, { "@type": "PushVerification", pushSubscriptionId: "s1", verificationCode: "c1" }), 204);
assert.equal(sent.body.subscription + sent.body.code, "s1c1");
assert.equal(sent.body.aps["mutable-content"], 1);
assert.equal(sent.body.aps["content-available"], 1);
assert.equal(sent.headers["apns-push-type"], "alert");

for (const [reply, status] of [[[410, { reason: "Unregistered" }], 410], [[400, { reason: "BadDeviceToken" }], 410], [[403, { reason: "InvalidProviderToken" }], 503], [[429], 503]]) {
	answer = reply;
	assert.equal(await post(`/${token}`, change), status);
}
sent = null;
assert.equal(await post("/nothex", change), 404);
assert.equal(await post(`/other/${token}`, change), 404);
assert.equal(await post(`/${token}`, { hello: 1 }), 400);
assert.equal(await post(`/${token}`, null, "GET"), 405);
assert.equal(await post(`/${token}`, change, "POST", { "content-length": "5000" }), 413);
assert.equal(sent, null);
console.log("relay: all good");
