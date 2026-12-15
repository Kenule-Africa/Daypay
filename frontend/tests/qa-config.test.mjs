import assert from "node:assert/strict";
import { test } from "node:test";
import { allowedDuringQa, qaConfig } from "../scripts/qa-config.mjs";

const valid = { DEYPAY_QA_BASE_URL: "https://deypay.app", DEYPAY_QA_EMAIL: "QA@Example.test", DEYPAY_QA_STORAGE_STATE: ".qa/state.json" };

test("real-backend QA needs an HTTPS origin, the QA account and a gitignored session file", () => {
  assert.deepEqual(qaConfig(valid), { origin: "https://deypay.app", email: "qa@example.test", state: ".qa/state.json", chrome: undefined });
  assert.throws(() => qaConfig({ ...valid, DEYPAY_QA_BASE_URL: "http://deypay.app" }), /HTTPS origin/);
  assert.throws(() => qaConfig({ ...valid, DEYPAY_QA_BASE_URL: "https://deypay.app/app" }), /no path/);
  assert.throws(() => qaConfig({ ...valid, DEYPAY_QA_EMAIL: "" }), /QA customer/);
  assert.throws(() => qaConfig({ ...valid, DEYPAY_QA_STORAGE_STATE: "state.json" }), /\.qa\//);
});

test("QA only reads: every non-GET request to the site is blocked", () => {
  const origin = "https://deypay.app";
  assert.ok(allowedDuringQa("GET", "https://deypay.app/api/v1/wallets", origin));
  assert.ok(allowedDuringQa("HEAD", "https://deypay.app/api/v1/me", origin));
  for (const method of ["POST", "PUT", "PATCH", "DELETE"]) {
    assert.ok(!allowedDuringQa(method, "https://deypay.app/api/v1/payments/bank", origin), method);
  }
  // Page posts (server actions) are blocked too; reading pages and other sites' assets is not.
  assert.ok(!allowedDuringQa("POST", "https://deypay.app/app", origin));
  assert.ok(allowedDuringQa("GET", "https://deypay.app/app/payments", origin));
  assert.ok(allowedDuringQa("GET", "https://fonts.example.test/font.woff2", origin));
});
