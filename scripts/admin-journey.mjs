// End-to-end administrator journey through the Docker HTTPS ingress, the
// real admin process and PostgreSQL (Batch 5). CI and workstation acceptance
// only: it uses a synthetic administrator created by `dp admin-invite` and
// performs no financial action.
//
// Usage:
//   NODE_EXTRA_CA_CERTS="$DEYPAY_DOCKER_CONFIG/ca.crt" node scripts/admin-journey.mjs INVITATION_LINK
import assert from "node:assert/strict";
import { createHmac, randomBytes } from "node:crypto";

const link = new URL(process.argv[2] ?? "");
const base = link.origin;
const invitation = link.hash.slice(1);
assert.match(invitation, /^[0-9a-f]{64}$/, "the invitation token travels in the fragment");
const ok = name => console.log(`ok - ${name}`);
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

async function call(path, { method = "GET", json, cookie, origin = base, extraCookie } = {}) {
  const headers = {};
  if (json !== undefined) headers["content-type"] = "application/json";
  if (method !== "GET" && origin) headers.origin = origin;
  const cookies = [cookie && `__Host-deypay_admin=${cookie}`, extraCookie].filter(Boolean);
  if (cookies.length) headers.cookie = cookies.join("; ");
  const response = await fetch(base + path, {
    method, headers, redirect: "manual", signal: AbortSignal.timeout(30000),
    body: json === undefined ? undefined : JSON.stringify(json),
  });
  const text = await response.text();
  const setCookies = response.headers.getSetCookie();
  const issued = setCookies.map(c => /^__Host-deypay_admin=([0-9a-f]{64});/.exec(c)?.[1]).find(Boolean);
  let body = null;
  try { body = text ? JSON.parse(text) : null; } catch {}
  return { status: response.status, body, setCookies, issued };
}

function base32(text) {
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
  let bits = 0, value = 0;
  const out = [];
  for (const c of text.replace(/=+$/, "")) {
    value = (value << 5) | alphabet.indexOf(c);
    bits += 5;
    if (bits >= 8) { out.push((value >>> (bits - 8)) & 255); bits -= 8; }
  }
  return Buffer.from(out);
}

function totp(secret, step) {
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(step));
  const mac = createHmac("sha1", base32(secret)).update(counter).digest();
  const offset = mac[19] & 15;
  return String((mac.readUInt32BE(offset) & 0x7fffffff) % 1_000_000).padStart(6, "0");
}
const currentStep = () => Math.floor(Date.now() / 1000 / 30);
async function nextStep(after) {
  while (currentStep() <= after) await sleep(1000);
  return currentStep();
}

const email = process.env.ADMIN_JOURNEY_EMAIL ?? "ci-admin@example.test";
const password = `Ci!${randomBytes(9).toString("base64url")}9a`;

let r = await call("/api/v1/admin/auth/session");
assert.equal(r.status, 200);
assert.equal(r.body.stage, "NONE");
ok("no session without the admin cookie");

r = await call("/api/v1/admin/auth/invitation", { method: "POST", json: { token: invitation, password: "short" } });
assert.equal(r.status, 422);
assert.equal(r.body.error.code, "PASSWORD_POLICY");
r = await call("/api/v1/admin/auth/invitation", { method: "POST", json: { token: invitation, password }, origin: "https://evil.example" });
assert.equal(r.status, 403);
ok("weak passwords and foreign origins are refused");

r = await call("/api/v1/admin/auth/invitation", { method: "POST", json: { token: invitation, password } });
assert.equal(r.status, 200, JSON.stringify(r.body));
assert.equal(r.body.stage, "ENROLLING");
const enrolling = r.issued;
assert.ok(enrolling);
const attributes = r.setCookies.find(c => c.startsWith("__Host-deypay_admin="));
assert.match(attributes, /; Path=\/; Secure; HttpOnly; SameSite=Strict$/);
r = await call("/api/v1/admin/auth/invitation", { method: "POST", json: { token: invitation, password } });
assert.equal(r.status, 401);
ok("the invitation is single-use and opens an enrollment-only session");

r = await call("/api/v1/admin/me", { cookie: enrolling });
assert.equal(r.status, 401);
ok("an enrolling session cannot act");

r = await call("/api/v1/admin/auth/enrollment", { method: "POST", cookie: enrolling });
assert.equal(r.status, 200, JSON.stringify(r.body));
const secret = r.body.secret;
assert.match(secret, /^[A-Z2-7]{32}$/);
assert.match(r.body.otpauth_uri, /^otpauth:\/\/totp\//);
assert.match(r.body.qr_svg, /^<svg /);
r = await call("/api/v1/admin/auth/enrollment/confirm", { method: "POST", cookie: enrolling, json: { code: "000000" === totp(secret, currentStep()) ? "111111" : "000000" } });
assert.equal(r.status, 401);
let step = currentStep();
r = await call("/api/v1/admin/auth/enrollment/confirm", { method: "POST", cookie: enrolling, json: { code: totp(secret, step) } });
assert.equal(r.status, 200, JSON.stringify(r.body));
assert.equal(r.body.recovery_codes.length, 10);
const recovery = r.body.recovery_codes;
let session = r.issued;
assert.ok(session && session !== enrolling);
assert.equal((await call("/api/v1/admin/me", { cookie: enrolling })).status, 401);
ok("enrollment confirms with a TOTP code, rotates the token and issues ten recovery codes");

r = await call("/api/v1/admin/me", { cookie: session });
assert.equal(r.status, 200, JSON.stringify(r.body));
assert.ok(Array.isArray(r.body.permissions));
r = await call("/api/v1/admin/me", { extraCookie: `__Host-deypay_session=${randomBytes(32).toString("hex")}` });
assert.equal(r.status, 401);
r = await call("/api/v1/admin/dashboard", { cookie: session });
assert.equal(r.status, 200, JSON.stringify(r.body));
r = await call("/api/v1/admin/emergency", { method: "POST", cookie: session, json: { scope: "ALL", reason: "journey" }, origin: null });
assert.equal(r.status, 403);
assert.equal(r.body.error.code, "ORIGIN_REFUSED");
ok("an active session reads its own account and the dashboard; the customer cookie and missing origin are refused");

r = await call("/api/v1/admin/auth/sign-out", { method: "POST", cookie: session });
assert.equal(r.status, 204);
assert.equal((await call("/api/v1/admin/me", { cookie: session })).status, 401);
ok("sign-out ends the session");

r = await call("/api/v1/admin/auth/sign-in", { method: "POST", json: { email, password: `${password}x` } });
assert.equal(r.status, 401);
r = await call("/api/v1/admin/auth/sign-in", { method: "POST", json: { email, password } });
assert.equal(r.status, 200, JSON.stringify(r.body));
assert.equal(r.body.stage, "MFA_REQUIRED");
let pending = r.issued;
assert.equal((await call("/api/v1/admin/me", { cookie: pending })).status, 401);
r = await call("/api/v1/admin/auth/mfa", { method: "POST", cookie: pending, json: { code: totp(secret, step) } });
assert.equal(r.status, 401, "the enrollment code cannot be replayed");
step = await nextStep(step);
const code = totp(secret, step);
r = await call("/api/v1/admin/auth/mfa", { method: "POST", cookie: pending, json: { code } });
assert.equal(r.status, 200, JSON.stringify(r.body));
session = r.issued;
r = await call("/api/v1/admin/auth/step-up", { method: "POST", cookie: session, json: { code } });
assert.equal(r.status, 401, "a used code cannot confirm a later action");
ok("sign-in needs the password and a fresh TOTP code; used codes are refused");

await call("/api/v1/admin/auth/sign-out", { method: "POST", cookie: session });
r = await call("/api/v1/admin/auth/sign-in", { method: "POST", json: { email, password } });
pending = r.issued;
r = await call("/api/v1/admin/auth/recovery", { method: "POST", cookie: pending, json: { recovery_code: recovery[0].toLowerCase() } });
assert.equal(r.status, 200, JSON.stringify(r.body));
assert.equal(r.body.recovery_codes_remaining, 9);
await call("/api/v1/admin/auth/sign-out", { method: "POST", cookie: r.issued });
r = await call("/api/v1/admin/auth/sign-in", { method: "POST", json: { email, password } });
pending = r.issued;
r = await call("/api/v1/admin/auth/recovery", { method: "POST", cookie: pending, json: { recovery_code: recovery[0] } });
assert.equal(r.status, 401);
ok("a recovery code completes one sign-in only");

if (process.env.ADMIN_JOURNEY_STATE) {
  const { writeFileSync } = await import("node:fs");
  writeFileSync(process.env.ADMIN_JOURNEY_STATE, JSON.stringify({ email, password, secret, step }));
}
