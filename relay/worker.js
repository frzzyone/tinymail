// Turns JMAP pushes (RFC 8620 section 7.2) into Apple pushes for Tinymail. Logs only failures and never sees mail:
// the server says only that something changed, and the phone fetches the rest itself.
// The app subscribes with https://<relay>/<its APNs token>. Production only, like the key: a token from a debug build is
// unknown there, so its subscription is dropped.
const TOPIC = "com.frzzy.tinymail";

const base64url = (bytes) => btoa(String.fromCharCode(...new Uint8Array(bytes))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

// ponytail: cached per Worker instance. Apple wants a token reused for 20-60 minutes; many busy instances would need a shared one.
let cached;
async function bearer(env, now = Math.floor(Date.now() / 1000)) {
	if (cached && now - cached.at < 2700) return cached.token;
	const der = Uint8Array.from(atob(env.APNS_KEY.replace(/-----[^-]+-----|\s/g, "")), (c) => c.charCodeAt(0));
	const key = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
	const text = [{ alg: "ES256", kid: env.APNS_KEY_ID }, { iss: env.APNS_TEAM_ID, iat: now }]
		.map((part) => base64url(new TextEncoder().encode(JSON.stringify(part)))).join(".");
	const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(text));
	cached = { at: now, token: `${text}.${base64url(signature)}` };
	return cached.token;
}

export default {
	async fetch(request, env) {
		const [, token] = new URL(request.url).pathname.match(/^\/([0-9a-f]{32,200})$/) ?? [];
		if (!token) return new Response(null, { status: 404 });
		if (request.method !== "POST") return new Response(null, { status: 405 });
		if (Number(request.headers.get("content-length")) > 4096) return new Response(null, { status: 413 });
		const body = await request.json().catch(() => null);

		let text, data;
		if (body?.["@type"] === "PushVerification") {
			// Not a silent push: Apple holds those back. The phone replaces the text once it has returned the code.
			text = "Open Tinymail to finish turning on notifications";
			data = { subscription: String(body.pushSubscriptionId), code: String(body.verificationCode) };
		} else if (body?.["@type"] === "StateChange") {
			// The text is what shows if the phone can't reach the mail server.
			text = "You have new mail";
		} else return new Response(null, { status: 400 });

		const response = await fetch(`https://api.push.apple.com/3/device/${token}`, {
			method: "POST",
			headers: {
				authorization: `bearer ${await bearer(env)}`, "apns-topic": TOPIC, "apns-push-type": "alert", "apns-priority": "10",
				"apns-expiration": String(Math.floor(Date.now() / 1000) + 86400),
			},
			// content-available also wakes the app for a moment, so the mail is fetched before the app is opened.
			body: JSON.stringify({ aps: { alert: { title: "Tinymail", body: text }, sound: "default", "mutable-content": 1, "content-available": 1 }, ...data }),
		});
		if (response.ok) return new Response(null, { status: 204 });
		const { reason } = await response.json().catch(() => ({}));
		console.warn("APNs refused a push", response.status, reason);
		// 410 makes the mail server drop the subscription; 503 makes it try again later.
		return new Response(null, { status: response.status === 410 || reason === "BadDeviceToken" ? 410 : 503 });
	},
};
