// Customer checks for scripts/production-upgrade-ci.sh, over the public HTTPS
// ingress of a disposable production stack. Synthetic data only.
//   register STATE  before the upgrade: a customer of the previous release
//   login STATE     before the upgrade: keep that customer's session
//   after STATE     after the upgrade: the session survives and every debit
//                   confirmation needs the transaction PIN (DEC-055)
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";

const [command, statePath] = process.argv.slice(2);
if (!["register", "login", "after"].includes(command) || !statePath) {
  throw Error("Expected register, login or after, and a state file");
}
const base = "https://deypay.app";
const customer = {
  first_name: "Upgrade", last_name: "Customer", country_code: "NG", email: "ci-upgrade@example.test",
  phone: "+2348012345679", username: "ciupgrade", password: "Ci-Disposable-Upgrade-9!",
  terms_version: "ci-1", privacy_version: "ci-1", accept_terms: true, acknowledge_privacy_notice: true,
};
const PIN = "4829";

async function call(path, { method = "GET", json, session } = {}) {
  const headers = {};
  if (json !== undefined) headers["content-type"] = "application/json";
  if (method !== "GET") headers.origin = base;
  if (session) headers.cookie = `__Host-deypay_session=${session}`;
  const response = await fetch(base + path, {
    method, headers, redirect: "manual", signal: AbortSignal.timeout(30000),
    body: json === undefined ? undefined : JSON.stringify(json),
  });
  const text = await response.text();
  const issued = response.headers.getSetCookie()
    .map(cookie => /^__Host-deypay_session=([0-9a-f]{64});/.exec(cookie)?.[1]).find(Boolean);
  let body = null;
  try { body = text ? JSON.parse(text) : null; } catch {}
  return { status: response.status, body, issued };
}
const code = result => result.body?.error?.code;
const ok = message => console.log(`ok - ${message}`);

if (command === "register") {
  const registered = await call("/api/v1/auth/register", { method: "POST", json: customer });
  assert.equal(registered.status, 202, JSON.stringify(registered.body));
  writeFileSync(statePath, JSON.stringify({ email: customer.email }));
  ok("a customer registered on the previous release");
} else if (command === "login") {
  const login = await call("/api/v1/auth/login", { method: "POST", json: { identifier: customer.email, password: customer.password } });
  assert.equal(login.status, 200, JSON.stringify(login.body));
  assert.ok(login.issued, "login issued a session");
  writeFileSync(statePath, JSON.stringify({ email: customer.email, session: login.issued }));
  ok("the customer signed in on the previous release");
  const session = login.issued;
  const status = await call("/api/v1/auth/transaction-pin", { session });
  assert.equal(status.status, 200, JSON.stringify(status.body));
  assert.deepEqual(status.body.data, { configured: false, locked_until: null });
  ok("the new customer has no PIN yet");

  // Both debit confirmations, with a challenge that does not exist: the PIN is
  // checked first, so a missing or wrong PIN never reaches the authorization.
  const routes = [
    `/api/v1/withdrawals/authorizations/${randomUUID()}/confirm`,
    `/api/v1/transaction-authorizations/${randomUUID()}/confirm`,
  ];
  for (const path of routes) {
    const bare = await call(path, { method: "POST", session, json: { confirm: true } });
    assert.deepEqual([bare.status, code(bare)], [422, "TRANSACTION_PIN_REQUIRED"], path);
    const unset = await call(path, { method: "POST", session, json: { confirm: true, pin: PIN } });
    assert.deepEqual([unset.status, code(unset)], [409, "TRANSACTION_PIN_NOT_SET"], path);
  }
  ok("without a PIN, both confirmation routes refuse before authorization");

  const created = await call("/api/v1/auth/transaction-pin", { method: "POST", session, json: { pin: PIN } });
  assert.equal(created.status, 200, JSON.stringify(created.body));
  assert.deepEqual(created.body.data, { configured: true });
} else {
  const { session } = JSON.parse(readFileSync(statePath, "utf8"));
  assert.ok(session, "the pre-upgrade session was recorded");

  const status = await call("/api/v1/auth/transaction-pin", { session });
  assert.equal(status.status, 200);
  assert.deepEqual(status.body.data, { configured: true, locked_until: null });
  ok("the previous session and configured PIN survived the upgrade");
  const routes = [
    '/api/v1/withdrawals/authorizations/' + randomUUID() + '/confirm',
    '/api/v1/transaction-authorizations/' + randomUUID() + '/confirm',
  ];
  const simple = await call("/api/v1/auth/transaction-pin", { method: "POST", session, json: { pin: "1234", current_pin: PIN } });
  assert.deepEqual([simple.status, simple.body?.error?.details?.reason], [422, "pin_too_simple"]);
  ok("the customer created a PIN; a sequence is refused");

  for (const path of routes) {
    const bare = await call(path, { method: "POST", session, json: { confirm: true } });
    assert.deepEqual([bare.status, code(bare)], [422, "TRANSACTION_PIN_REQUIRED"], path);
    const malformed = await call(path, { method: "POST", session, json: { confirm: true, pin: "48" } });
    assert.deepEqual([malformed.status, code(malformed)], [422, "TRANSACTION_PIN_REQUIRED"], path);
    const wrong = await call(path, { method: "POST", session, json: { confirm: true, pin: "5930" } });
    assert.deepEqual([wrong.status, code(wrong)], [422, "TRANSACTION_PIN_INCORRECT"], path);
    assert.equal(wrong.body.error.details.attempts_remaining, 4, path);
    // The right PIN passes the gate and reaches the unchanged authorization,
    // which refuses this unknown challenge (403), or reports the operation
    // switched off by policy (503). Never a PIN refusal.
    const right = await call(path, { method: "POST", session, json: { confirm: true, pin: PIN } });
    assert.ok([403, 503].includes(right.status), `${path}: ${right.status} ${JSON.stringify(right.body)}`);
    assert.ok(!String(code(right)).startsWith("TRANSACTION_PIN_"), `${path}: ${code(right)}`);
  }
  ok("a missing, malformed or wrong PIN is refused; only the right PIN reaches authorization");

  for (let guess = 1; guess <= 5; guess++) {
    const wrong = await call(routes[0], { method: "POST", session, json: { confirm: true, pin: "5930" } });
    assert.equal(wrong.status, guess < 5 ? 422 : 423, `guess ${guess}`);
  }
  const paused = await call(routes[0], { method: "POST", session, json: { confirm: true, pin: PIN } });
  assert.deepEqual([paused.status, code(paused)], [423, "TRANSACTION_PIN_LOCKED"]);
  ok("five wrong guesses pause the PIN, even for the right PIN");

  const reset = await call("/api/v1/auth/transaction-pin/reset", { method: "POST", session, json: {} });
  assert.deepEqual([reset.status, reset.body?.data], [202, { sent: true }]);
  ok("a PIN reset code was requested");

  const anonymous = await call(routes[0], { method: "POST", json: { confirm: true, pin: PIN } });
  assert.equal(anonymous.status, 401);
  ok("a confirmation without a session is refused");
}
