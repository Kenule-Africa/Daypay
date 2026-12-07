// End-to-end customer journey through the Docker HTTPS ingress, the real API
// and the local email outbox. Workstation and CI acceptance only: it creates a
// synthetic sandbox customer and never touches financial operations.
//
// Usage (from the checkout, with the helper's DEYPAY_DOCKER_* settings):
//   NODE_EXTRA_CA_CERTS="$DEYPAY_DOCKER_CONFIG/ca.crt" node scripts/local-journey.mjs [https://localhost:8443]
// Optional: RESEND_WAIT_SECONDS (default 61) for the resend cooldown; JOURNEY_STATE
// names a private file that keeps the synthetic login for `--relogin` after a restart.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes, randomInt } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";

const base = process.argv.slice(2).find(a => a.startsWith("https://")) ?? `https://localhost:${process.env.HTTPS_PORT ?? 8443}`;
const origin = new URL(base).origin;
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const ok = name => console.log(`ok - ${name}`);
const helper = (...args) =>
  execFileSync("bash", ["scripts/docker-local.sh", ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] });

async function call(path, { method = "GET", json, session, headers = {} } = {}) {
  const sent = { ...headers };
  if (json !== undefined) sent["content-type"] = "application/json";
  if (method !== "GET" && !("origin" in sent)) sent.origin = origin;
  if (session) sent.cookie = `__Host-deypay_session=${session}`;
  const response = await fetch(base + path, {
    method, headers: sent, redirect: "manual", signal: AbortSignal.timeout(30000),
    body: json === undefined ? undefined : JSON.stringify(json),
  });
  const text = await response.text();
  const cookies = response.headers.getSetCookie();
  const issued = cookies.map(c => /^__Host-deypay_session=([0-9a-f]{64});/.exec(c)?.[1]).find(Boolean);
  let body = null;
  try { body = text ? JSON.parse(text) : null; } catch {}
  return { status: response.status, text, body, cookies, issued };
}

const seen = new Set();
/** Waits for the Email workload to publish the next message for an address. */
async function nextMessage(address) {
  for (let i = 0; i < 90; i++) {
    const id = helper("mail", "list").split("\n")
      .filter(line => line.split(/\s{2}/)[2] === address)
      .map(line => line.split(/\s+/)[0])
      .find(candidate => !seen.has(candidate));
    if (id) {
      seen.add(id);
      return helper("mail", "show", id);
    }
    await sleep(1000);
  }
  throw Error("No outbox message arrived for the test address");
}
function token(message, page) {
  const match = message.match(new RegExp(`^${origin}/${page}#(\\S+)$`, "m"));
  assert.ok(match, `The message carries a ${page} link for ${origin}`);
  return match[1];
}

// After a restart: the synthetic customer from JOURNEY_STATE still signs in and sees its wallets.
if (process.argv.includes("--relogin")) {
  const state = JSON.parse(readFileSync(process.env.JOURNEY_STATE, "utf8"));
  const login = () => call("/api/v1/auth/login", { method: "POST", json: { identifier: state.email, password: state.password } });
  let again = await login();
  if (again.status === 429) {
    // The approved policy admits 5 logins per identifier per minute; wait for the next window.
    ok("the per-identifier login limit is enforced");
    await sleep(61000);
    again = await login();
  }
  assert.equal(again.status, 200);
  assert.equal((await call("/api/v1/wallets", { session: again.issued })).status, 200);
  ok("the customer, credentials and wallets persist across restarts");
  process.exit(0);
}

const suffix = randomBytes(4).toString("hex");
const email = `journey-${suffix}@example.test`;
const password = `Journey-${suffix}1!`;
const changed = `Changed-${suffix}2?`;
const customer = {
  first_name: "Ada", last_name: "Okafor", country_code: "NG", username: `j${suffix}`, email,
  phone: `+234803${String(randomInt(0, 1e7)).padStart(7, "0")}`, password,
  terms_version: "1.0", privacy_version: "1.0", accept_terms: true, acknowledge_privacy_notice: true,
};

const pages = await Promise.all(["/login", "/register", "/forgot-password", "/icon.svg"].map(p => call(p)));
pages.forEach((page, i) => assert.equal(page.status, 200, `page ${i}`));
ok("frontend pages and favicon are served over HTTPS");

const legal = await call("/api/v1/legal/documents");
assert.equal(legal.status, 200);
assert.equal(legal.body.data.scope, "sandbox");
ok("sandbox legal documents are published");

for (const [name, invalid] of [
  ["missing legal acceptance", { ...customer, accept_terms: false }],
  ["missing privacy acknowledgement", { ...customer, acknowledge_privacy_notice: false }],
  ["weak password", { ...customer, password: "short" }],
  ["invalid email", { ...customer, email: "not-an-email" }],
]) {
  assert.equal((await call("/api/v1/auth/register", { method: "POST", json: invalid })).status, 422, name);
}
ok("invalid registrations are rejected");

const registered = await call("/api/v1/auth/register", { method: "POST", json: customer });
assert.equal(registered.status, 202);
assert.equal(registered.issued, undefined);
ok("registration is accepted without a session");

const first = token(await nextMessage(email), "verify-email");
ok("verification message is published to the local outbox");

const early = await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password } });
assert.equal(early.status, 401);
assert.equal(early.issued, undefined);
ok("an unverified account cannot sign in");

assert.equal((await call("/api/v1/auth/verify-email", { method: "POST", json: { token: `${first.split(".")[0]}.${"00".repeat(32)}` } })).status, 422);
ok("a forged verification token is rejected");

const wait = Number(process.env.RESEND_WAIT_SECONDS ?? 61);
await sleep(wait * 1000);
assert.equal((await call("/api/v1/auth/resend-verification", { method: "POST", json: { email } })).status, 202);
const second = token(await nextMessage(email), "verify-email");
assert.notEqual(first, second);
assert.equal((await call("/api/v1/auth/verify-email", { method: "POST", json: { token: first } })).status, 422);
ok("resend publishes a new message and supersedes the earlier link");

assert.equal((await call("/api/v1/auth/verify-email", { method: "POST", json: { token: second } })).status, 200);
assert.equal((await call("/api/v1/auth/verify-email", { method: "POST", json: { token: second } })).status, 422);
ok("email verification succeeds once and the link cannot be reused");

assert.equal((await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password: "Wrong-Password1!" } })).status, 401);
const foreign = await call("/api/v1/auth/login", {
  method: "POST", json: { identifier: email, password }, headers: { origin: "https://attacker.example.test" } });
assert.ok([401, 403].includes(foreign.status) && !foreign.issued, "cross-origin login is refused");
ok("incorrect credentials and foreign origins are rejected");

const login = await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password } });
assert.equal(login.status, 200);
assert.ok(login.issued);
assert.match(login.cookies.join(";"), /Secure/);
assert.match(login.cookies.join(";"), /HttpOnly/);
assert.match(login.cookies.join(";"), /SameSite=Lax/);
let session = login.issued;
ok("a verified customer signs in with a Secure, HttpOnly, SameSite=Lax host cookie");

const me = await call("/api/v1/me", { session });
assert.equal(me.status, 200);
assert.equal((await call("/api/v1/me")).status, 401);
const wallets = await call("/api/v1/wallets", { session });
assert.equal(wallets.status, 200, wallets.text.slice(0, 200));
const balances = JSON.stringify(wallets.body);
for (const asset of ["USDC", "USDT"]) assert.ok(balances.includes(asset), `${asset} wallet is listed`);
assert.ok(!/"(available|balance|amount)[a-z_]*":\s*"?[1-9]/i.test(balances), "new wallets hold no funds");
for (const page of ["/app", "/app/wallets", "/app/profile", "/app/security"]) {
  const response = await call(page, { session });
  assert.ok(response.status === 200, `${page} renders for the customer (HTTP ${response.status})`);
}
ok("dashboard, profile, security and wallet pages load with zero balances");

const refreshed = await call("/api/v1/auth/refresh", { method: "POST", json: {}, session });
assert.equal(refreshed.status, 200);
assert.ok(refreshed.issued && refreshed.issued !== session);
assert.equal((await call("/api/v1/me", { session })).status, 401);
session = refreshed.issued;
assert.equal((await call("/api/v1/auth/sessions", { session })).status, 200);
ok("refresh rotates the session and retires the previous cookie");

assert.equal((await call("/api/v1/auth/logout", { method: "POST", json: {}, session })).status, 200);
assert.equal((await call("/api/v1/me", { session })).status, 401);
ok("logout revokes the session");

const before = (await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password } })).issued;
assert.ok(before);
assert.equal((await call("/api/v1/auth/forgot-password", { method: "POST", json: { email } })).status, 202);
const reset = token(await nextMessage(email), "reset-password");
ok("password recovery message is published to the local outbox");

assert.equal((await call("/api/v1/auth/reset-password", { method: "POST", json: { token: reset, password: "weak" } })).status, 422);
assert.equal((await call("/api/v1/auth/reset-password", { method: "POST", json: { token: reset, password: changed } })).status, 200);
assert.equal((await call("/api/v1/auth/reset-password", { method: "POST", json: { token: reset, password: changed } })).status, 422);
assert.equal((await call("/api/v1/me", { session: before })).status, 401);
assert.equal((await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password } })).status, 401);
const after = await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password: changed } });
assert.equal(after.status, 200);
ok("password reset works once, signs out existing sessions and replaces the old password");

if (process.env.JOURNEY_STATE) writeFileSync(process.env.JOURNEY_STATE, JSON.stringify({ email, password: changed }), { mode: 0o600 });
