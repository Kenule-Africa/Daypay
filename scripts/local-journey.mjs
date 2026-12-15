// End-to-end customer journey through the Docker HTTPS ingress, the real API
// and the local email outbox. Workstation and CI acceptance only: it creates a
// synthetic sandbox customer and never touches financial operations.
//
// Usage (from the checkout, with the helper's DEYPAY_DOCKER_* settings):
//   NODE_EXTRA_CA_CERTS="$DEYPAY_DOCKER_CONFIG/ca.crt" node scripts/local-journey.mjs [https://localhost:8443]
// Optional: RESEND_WAIT_SECONDS (default 61) for the resend cooldown; JOURNEY_STATE
// names a private file that keeps the synthetic login for `--relogin` after a restart.
// With JOURNEY_STATE, `--degraded` checks the stack while the screening dataset is
// unavailable and `--restored` checks that enrollment recovers once it is restored.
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
const messageIds = address => helper("mail", "list").split("\n")
  .filter(line => line.split(/\s{2}/)[2] === address)
  .map(line => line.split(/\s+/)[0]);
/** Marks every message already in the outbox for an address, so only a new one is read next. */
function skipExisting(address) {
  for (const id of messageIds(address)) seen.add(id);
}
/** Waits for the Email workload to publish the next message for an address. */
async function nextMessage(address) {
  for (let i = 0; i < 90; i++) {
    const id = messageIds(address).find(candidate => !seen.has(candidate));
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

const saveState = state => writeFileSync(process.env.JOURNEY_STATE, JSON.stringify(state), { mode: 0o600 });
function newCustomer() {
  const suffix = randomBytes(4).toString("hex");
  return {
    first_name: "Ada", last_name: "Okafor", country_code: "NG", username: `j${suffix}`,
    email: `journey-${suffix}@example.test`, phone: `+234803${String(randomInt(0, 1e7)).padStart(7, "0")}`,
    // Leading and trailing spaces are part of the password: it is never trimmed.
    password: ` Journey ${suffix}1! `,
    terms_version: "1.0", privacy_version: "1.0", accept_terms: true, acknowledge_privacy_notice: true,
  };
}
async function signIn(identifier, password) {
  const login = () => call("/api/v1/auth/login", { method: "POST", json: { identifier, password } });
  let again = await login();
  if (again.status === 429) {
    // The approved policy admits 5 logins per identifier per minute; wait for the next window.
    ok("the per-identifier login limit is enforced");
    await sleep(61000);
    again = await login();
  }
  return again;
}

// After a restart: the synthetic customer from JOURNEY_STATE still signs in and sees its wallets.
if (process.argv.includes("--relogin")) {
  const state = JSON.parse(readFileSync(process.env.JOURNEY_STATE, "utf8"));
  const again = await signIn(state.email, state.password);
  assert.equal(again.status, 200);
  assert.equal((await call("/api/v1/wallets", { session: again.issued })).status, 200);
  saveState({ ...state, session: again.issued });
  ok("the customer, credentials and wallets persist across restarts");
  process.exit(0);
}

// Screening dataset missing or corrupted: only password enrollment is refused.
if (process.argv.includes("--degraded")) {
  const state = JSON.parse(readFileSync(process.env.JOURNEY_STATE, "utf8"));
  assert.equal((await call("/api/v1/me", { session: state.session })).status, 200);
  ok("an existing session keeps working while screening is degraded");
  const refused = await call("/api/v1/auth/register", { method: "POST", json: newCustomer() });
  assert.equal(refused.status, 503);
  assert.ok(!/screening|dataset|sha256/i.test(refused.text), "no internal detail is disclosed");
  ok("registration is refused with 503 while screening is degraded");
  const signedIn = await signIn(state.email, state.password);
  assert.equal(signedIn.status, 200);
  for (const path of ["/api/v1/me", "/api/v1/wallets", "/api/v1/auth/sessions", "/app", "/app/payments", "/app/profile"]) {
    assert.equal((await call(path, { session: signedIn.issued })).status, 200, path);
  }
  for (const page of ["/login", "/register"]) assert.equal((await call(page)).status, 200, page);
  ok("login, profile, wallets, sessions and pages keep working while screening is degraded");
  // The recovery cooldown is 60 seconds per account.
  await sleep(Math.max(0, state.forgot_at + 61000 - Date.now()));
  // Earlier messages for this customer (including the used reset link) stay unread.
  skipExisting(state.email);
  assert.equal((await call("/api/v1/auth/forgot-password", { method: "POST", json: { email: state.email } })).status, 202);
  const link = token(await nextMessage(state.email), "reset-password");
  const next = `Restored-${randomBytes(4).toString("hex")}3#`;
  const blocked = await call("/api/v1/auth/reset-password", { method: "POST", json: { token: link, password: next } });
  assert.equal(blocked.status, 503);
  assert.ok(!/screening|dataset|sha256/i.test(blocked.text), "no internal detail is disclosed");
  ok("password reset completion is refused with 503 while screening is degraded");
  saveState({ ...state, session: signedIn.issued, link, next });
  process.exit(0);
}

// Screening dataset restored: enrollment recovers without a restart.
if (process.argv.includes("--restored")) {
  const state = JSON.parse(readFileSync(process.env.JOURNEY_STATE, "utf8"));
  let status = 503;
  for (let attempt = 0; attempt < 15 && status === 503; attempt++) {
    if (attempt) await sleep(2000);
    status = (await call("/api/v1/auth/register", { method: "POST", json: newCustomer() })).status;
  }
  assert.equal(status, 202);
  ok("registration recovers once a valid dataset is restored");
  // Auth reloads its own copy at most every 5 seconds after its last degraded
  // attempt. Two spaced tries stay within 5 reset attempts per link per minute.
  let reset = 503;
  for (let attempt = 0; attempt < 2 && reset === 503; attempt++) {
    await sleep(6000);
    reset = (await call("/api/v1/auth/reset-password", { method: "POST", json: { token: state.link, password: state.next } })).status;
  }
  assert.equal(reset, 200);
  assert.equal((await call("/api/v1/me", { session: state.session })).status, 401);
  const signedIn = await signIn(state.email, state.next);
  assert.equal(signedIn.status, 200);
  ok("the reset link refused during degradation was not consumed and completes after restoration");
  saveState({ email: state.email, password: state.next, session: signedIn.issued, forgot_at: Date.now() });
  process.exit(0);
}

const customer = newCustomer();
const { email, password } = customer;
const changed = `Changed-${randomBytes(4).toString("hex")}2?`;

// Pages, the app icons and the brand and bank assets the built image must carry.
const served = ["/login", "/register", "/forgot-password", "/icon.png", "/apple-icon.png", "/brand/deypay-logo.png",
  "/brand/deypay-mark.png", "/banks/default.svg", "/banks/ng/000016.png"];
const pages = await Promise.all(served.map(p => call(p)));
pages.forEach((page, i) => assert.equal(page.status, 200, served[i]));
ok("frontend pages, app icons and brand and bank assets are served over HTTPS");

const legal = await call("/api/v1/legal/documents");
assert.equal(legal.status, 200);
assert.equal(legal.body.data.scope, "sandbox");
ok("sandbox legal documents are published");

for (const [name, invalid] of [
  ["missing legal acceptance", { ...customer, accept_terms: false }],
  ["missing privacy acknowledgement", { ...customer, acknowledge_privacy_notice: false }],
  ["invalid email", { ...customer, email: "not-an-email" }],
]) {
  assert.equal((await call("/api/v1/auth/register", { method: "POST", json: invalid })).status, 422, name);
}
ok("invalid registrations are rejected");

// The owner-approved enrollment policy: 8-128 characters with upper, lower, digit and special.
for (const [name, weak] of [
  ["7 characters", "Aa1!xyz"],
  ["129 characters", `Aa1!${"x".repeat(125)}`],
  ["no uppercase letter", "lowercase1!"],
  ["no lowercase letter", "UPPERCASE1!"],
  ["no number", "Uppercase!!"],
  ["no special character", "Uppercase11"],
  ["compliant but compromised", "Password1!"],
  ["compliant but compromised (leetspeak)", "P@ssw0rd123"],
  ["compliant but compromised (supplement)", "Welcome@123"],
]) {
  const refused = await call("/api/v1/auth/register", { method: "POST", json: { ...customer, password: weak } });
  assert.equal(refused.status, 422, name);
  assert.ok(!/screening|breach|dataset|hash/i.test(refused.text), `${name}: no internal detail is disclosed`);
}
ok("passwords outside the policy, and compliant compromised passwords, are rejected");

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

// The trimmed form is the incorrect credential: the password is never trimmed.
// (One wrong attempt keeps the journey within 5 sign-ins per identifier per minute.)
assert.equal((await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password: password.trim() } })).status, 401);
const foreign = await call("/api/v1/auth/login", {
  method: "POST", json: { identifier: email, password }, headers: { origin: "https://attacker.example.test" } });
assert.ok([401, 403].includes(foreign.status) && !foreign.issued, "cross-origin login is refused");
ok("an incorrect (trimmed) password and foreign origins are rejected");

const login =await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password } });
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
for (const page of ["/app", "/app/payments", "/app/trade", "/app/profile", "/app/security"]) {
  const response = await call(page, { session });
  assert.ok(response.status === 200, `${page} renders for the customer (HTTP ${response.status})`);
}
const walletsPage = await call("/app/wallets", { session });
assert.ok([307, 308].includes(walletsPage.status), `/app/wallets redirects to the wallet home (HTTP ${walletsPage.status})`);
ok("wallet home, payments, trade, profile and security pages load with zero balances");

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
const forgotAt = Date.now();
assert.equal((await call("/api/v1/auth/forgot-password", { method: "POST", json: { email } })).status, 202);
const reset =token(await nextMessage(email), "reset-password");
ok("password recovery message is published to the local outbox");

assert.equal((await call("/api/v1/auth/reset-password", { method: "POST", json: { token: reset, password: "weak" } })).status, 422);
assert.equal((await call("/api/v1/auth/reset-password", { method: "POST", json: { token: reset, password: "Password1!" } })).status, 422);
assert.equal((await call("/api/v1/auth/reset-password", { method: "POST", json: { token: reset, password: changed } })).status, 200);
assert.equal((await call("/api/v1/auth/reset-password", { method: "POST", json: { token: reset, password: changed } })).status, 422);
assert.equal((await call("/api/v1/me", { session: before })).status, 401);
assert.equal((await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password } })).status, 401);
const after = await call("/api/v1/auth/login", { method: "POST", json: { identifier: email, password: changed } });
assert.equal(after.status, 200);
ok("password reset applies the policy and screening, works once, signs out existing sessions and replaces the old password");

if (process.env.JOURNEY_STATE) saveState({ email, password: changed, session: after.issued, forgot_at: forgotAt });
