// Runs the production build against a local HTTP test double of the DEYPAY
// API. The double exists only in this test and answers with the real response
// contracts, so the server-side session guard, redirects and rendering are
// exercised exactly as they run in production. Requires `npm run build`.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { createServer, request as httpRequest } from "node:http";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, beforeEach, test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { chromium } from "playwright-core";
import { decode, modulesFromPath } from "./qr.mjs";

const SESSION = "__Host-deypay_session";
const TOKEN = "a".repeat(64);

const profile = {
  id: "0b6f6f9e-4d1c-4f4e-9a4e-6f1f7f5a2b11",
  username: "adaokafor",
  first_name: "Ada",
  last_name: "Okafor",
  email: "ada@example.test",
  email_verified: true,
  phone: "+2348012345678",
  phone_verified: false,
  country_code: "NG",
  account_status: "contact_verified",
  names_editable: true,
  profile_image: null,
  created_at: "2026-11-25T10:00:00Z",
  updated_at: "2026-11-25T10:00:00Z",
};

const legalDocuments = [
  { document_id: "DEP-LEG-001", title: "DEYPAY TERMS OF SERVICE", version: "1.0", sha256: "x", status: "sandbox_draft", url: "/api/v1/legal/documents/DEP-LEG-001/1.0" },
  { document_id: "DEP-LEG-002", title: "DEYPAY PRIVACY NOTICE", version: "1.0", sha256: "y", status: "sandbox_draft", url: "/api/v1/legal/documents/DEP-LEG-002/1.0" },
];

const usdcWallet = {
  ngn_rate: "1500",
  id: "6f1c0e2a-1b2c-4d3e-8f90-0123456789ab",
  asset: "USDC",
  asset_name: "USD Coin",
  status: "active",
  balance: { available: "1234567.500000", reserved: "2.000000", total: "1234569.500000" },
  restrictions: ["kyc_required", "financial_activity_not_enabled"],
  capabilities: { deposit: false, send: false, withdraw: true, add_money: true, cash_out: true, pay_anyone: true, convert: true },
  created_at: "2026-11-26T10:00:00.000000Z",
  updated_at: "2026-11-26T10:00:00.000000Z",
};
const usdtWallet = {
  ...usdcWallet,
  id: "7f1c0e2a-1b2c-4d3e-8f90-0123456789ab",
  asset: "USDT",
  asset_name: "Tether USD",
  balance: { available: "0.000000", reserved: "0.000000", total: "0.000000" },
};
const VERIFIED_ADDRESS = "0x00000000000000000000000000000000000000a1";
const network = (code, status, address) => ({
  network: code,
  name: code + " fixture",
  chain_family: "evm",
  token_contract: "0x1111111111111111111111111111111111111111",
  token_decimals: 6,
  memo_required: false,
  required_confirmations: 12,
  deposit: { available: status !== "unavailable", address_status: status, address },
  withdrawal: { available: false },
});

const sent = {
  id: "3f7cf7a9-1f2d-4d6b-a830-8cf41a1e9ad4",
  reference: "DP-3F7CF7A91F2D4D6B",
  type: "internal_transfer",
  status: "completed",
  direction: "debit",
  source_asset: "USDT",
  source_amount: "25.500000",
  destination_asset: "USDT",
  destination_amount: "25.500000",
  fee: "0.000000",
  description: "Lunch",
  counterparty: { id: "5c07fb70-71f6-43d8-95b3-a987304679b9", username: "bobmensah", display_name: "Bob Mensah" },
  created_at: "2026-11-27T10:00:00.000000Z",
  completed_at: "2026-11-27T10:00:00.100000Z",
};
const received = {
  ...sent,
  id: "4a7cf7a9-1f2d-4d6b-a830-8cf41a1e9ad5",
  reference: "DP-4A7CF7A91F2D4D6C",
  direction: "credit",
  source_amount: "3.000000",
  destination_amount: "3.000000",
  description: null,
  counterparty: { id: "6c07fb70-71f6-43d8-95b3-a987304679b9", username: "chidiobi", display_name: "Chidi Obi" },
};

const creditedDeposit = {
  id: "9a1c0e2a-1b2c-4d3e-8f90-0123456789ab",
  reference: "DP-0A1B2C3D4E5F6A7B",
  type: "deposit",
  status: "completed",
  stage: "credited",
  asset: "USDC",
  amount: "250.000000",
  network: "base-fixture",
  network_name: "base-fixture fixture",
  chain_family: "evm",
  transaction_hash: "0x" + "ab".repeat(32),
  address: VERIFIED_ADDRESS,
  memo: null,
  confirmations: 12,
  required_confirmations: 12,
  detected_at: "2026-12-02T09:00:00.000000Z",
  credited_at: "2026-12-02T09:20:00.000000Z",
  updated_at: "2026-12-02T09:20:00.000000Z",
};
const confirmingDeposit = {
  ...creditedDeposit,
  id: "8b1c0e2a-1b2c-4d3e-8f90-0123456789ab",
  reference: "DP-1B2C3D4E5F6A7B8C",
  status: "pending",
  stage: "confirming",
  amount: "12.500000",
  transaction_hash: "0x" + "cd".repeat(32),
  confirmations: 3,
  detected_at: "2026-12-02T10:00:00.000000Z",
  credited_at: null,
};
const heldDeposit = {
  ...confirmingDeposit,
  id: "7c1c0e2a-1b2c-4d3e-8f90-0123456789ab",
  reference: "DP-2C3D4E5F6A7B8C9D",
  status: "under_review",
  stage: "under_review",
  amount: null,
  transaction_hash: "0x" + "ef".repeat(32),
};

const RECIPIENT = "0x2C7536E3605D9C16a7a3D7b1898e529396a65c23";
const processingWithdrawal = {
  id: "2d1c0e2a-1b2c-4d3e-8f90-0123456789ab",
  reference: "DP-5D6E7F8091A2B3C4",
  type: "withdrawal",
  stage: "processing",
  asset: "USDC",
  network: "polygon",
  network_name: "Polygon PoS",
  chain_family: "evm",
  destination_address: RECIPIENT,
  amount: "10.000000",
  network_fee: "0.199174",
  service_fee: "0.060000",
  total: "10.259174",
  transaction_hash: "0x" + "12".repeat(32),
  // Provider-supplied; the page must build its own explorer link instead.
  explorer_url: "https://explorer.invalid/tx/1",
  failure_code: null,
  cancellable: false,
  created_at: "2026-12-03T10:00:00.000000Z",
  submitted_at: "2026-12-03T10:00:05.000000Z",
  completed_at: null,
  updated_at: "2026-12-03T10:00:05.000000Z",
};
const pendingWithdrawal = {
  ...processingWithdrawal,
  id: "1e1c0e2a-1b2c-4d3e-8f90-0123456789ab",
  reference: "DP-6E7F8091A2B3C4D5",
  stage: "pending",
  transaction_hash: null,
  explorer_url: null,
  cancellable: true,
  submitted_at: null,
};
const activityItems = [
  {
    id: processingWithdrawal.id, type: "withdrawal", direction: "out", reference: processingWithdrawal.reference,
    status: "processing", asset: "USDC", network: "polygon", amount: "10.000000", fee: "0.259174",
    counterparty: RECIPIENT, transaction_hash: processingWithdrawal.transaction_hash, occurred_at: processingWithdrawal.created_at,
  },
  {
    id: creditedDeposit.id, type: "deposit", direction: "in", reference: creditedDeposit.reference, status: "credited",
    asset: "USDC", network: "base-fixture", amount: "250.000000", fee: "0", counterparty: null,
    transaction_hash: creditedDeposit.transaction_hash, occurred_at: creditedDeposit.detected_at,
  },
  {
    // An earlier ledger-only transfer: its receipt stays on the payments page.
    id: sent.id, type: "ledger_transfer", direction: "out", reference: sent.reference, status: "completed",
    asset: "USDT", network: null, amount: "25.500000", fee: "0.000000", counterparty: "bobmensah",
    transaction_hash: null, occurred_at: sent.created_at,
  },
];
const ACTIVITY_CURSOR = { before: sent.created_at, before_id: sent.id };

let state;
// Batch 2 NGN payments. The browser drives the real flows; these are the
// server-rendered reads (saved accounts and receipts) behind them.
const ownAccount = {
  id: "5b0f3d1e-2a4c-4b6d-8e9f-0a1b2c3d4e5f", type: "bank", relationship: "self", bank_code: "000013",
  bank_name: "Guaranty Trust Bank", account_number_masked: "******1234", account_name: "ADA OKAFOR", holder_type: "individual",
  display_label: null, verified_at: "2026-12-09T09:00:00Z", verification_current: true, created_at: "2026-12-09T09:00:00Z",
};
const otherAccount = {
  ...ownAccount, id: "6c1f4e2f-3b5d-4c7e-9f0a-1b2c3d4e5f60", relationship: "third_party",
  account_number_masked: "******6789", account_name: "CHIDI OBI",
};
const bankOrder = {
  id: "7d2a5f30-4c6e-4d8f-a01b-2c3d4e5f6071", reference: "DP-7D2A5F304C6E4D8F", type: "bank_payment", status: "processing",
  source: { currency: "USDC", network: "base-fixture", amount: "10.000000" },
  destination: { currency: "NGN", network: null, amount: "15000.00" },
  delivered_amount: null, rate: "1500.00", fee: { rate_bps: 50, amount: "0.050000", currency: "USDC" },
  execution_cost: "0.200000", actual_execution_cost: null, total_debit: "10.250000",
  beneficiary: { bank_code: "000013", bank_name: "Guaranty Trust Bank", account_number_masked: "******6789", account_name: "CHIDI OBI" },
  payment_instructions: null, instructions_expire_at: null, transaction_hash: null, explorer_url: null, credited: null,
  bank_session_id: "184729305611082934715600428391",
  provider_status: "processing", settlement_status: null, refund: null,
  failure_code: null, created_at: "2026-12-09T10:00:00.000000Z", completed_at: null, updated_at: "2026-12-09T10:00:00.000000Z",
};
// Funded, then failed by the partner: the stablecoin is due back, not yet credited.
const refundingOrder = {
  ...bankOrder, id: "9f4c7152-6e80-4fa1-8c23-4e5f60718293", reference: "DP-9F4C71526E804FA1", status: "failed",
  bank_session_id: null,
  provider_status: "failed", failure_code: "PROVIDER_FAILED_REFUND_EXPECTED", actual_execution_cost: "0.181067",
  refund: { status: "expected", expected_amount: "10.000000", credited_amount: "0.000000" },
  completed_at: "2026-12-09T11:00:00.000000Z",
};
// The partner reports a conversion complete; the deposit pipeline has not credited it yet.
const settlingConversion = {
  ...bankOrder, id: "a05d8263-7f91-40b2-9d34-5f6071829304", reference: "DP-A05D82637F9140B2", type: "conversion",
  status: "finalizing", provider_status: "completed", settlement_status: "awaiting_credit", credited: false,
  destination: { currency: "USDT", network: "base-fixture", amount: "9.990000" }, fee: { rate_bps: 0, amount: null, currency: null },
  beneficiary: null, transaction_hash: "0x" + "ab".repeat(32), bank_session_id: null,
};
const onrampOrder = {
  ...bankOrder, id: "8e3b6041-5d7f-4e90-b12c-3d4e5f607182", reference: "DP-8E3B60415D7F4E90", type: "onramp",
  status: "awaiting_payment", bank_session_id: null,
  source: { currency: "NGN", network: null, amount: "15000.00" },
  destination: { currency: "USDC", network: "base-fixture", amount: "9.950000" },
  execution_cost: null, total_debit: null, beneficiary: null, fee: { rate_bps: 50, amount: "0.050000", currency: "USDC" },
  payment_instructions: {
    account_number: "0123456789", account_name: "Fixture Collections", bank_name: "Providus Bank", bank_code: "000023",
    amount_minor: "1500000", currency: "NGN", precision: 2,
  },
  instructions_expire_at: "2030-01-01T00:30:00Z", credited: false,
};

let api;
let web;
let origin;
let output = "";

function reset() {
  state = {
    transferStatus: null, ready: true, me: 200, legal: 200, wallets: 200, transactions: 200, deposits: 200, activity: 200,
    send: false, withdraw: false, setup: null, custody: null, seen: [], beneficiaries: 200, activityRows: null,
    verification: null, usdcAvailable: null, extraBeneficiaries: [],
  };
}

// React reveals streamed Suspense content in batches, possibly after the load
// event; until then it sits in hidden containers beside the fallback.
async function revealed(page) {
  await page.waitForFunction(() => !document.querySelector('[aria-label="Loading transactions"], [hidden][id^="S:"]'));
}

function json(res, status, body) {
  res.writeHead(status, { "content-type": "application/json", "cache-control": "no-store" });
  res.end(JSON.stringify(body));
}

async function listen(server) {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  return server.address().port;
}

before(async () => {
  reset();
  api = createServer((req, res) => {
    state.seen.push({ url: req.url, cookie: req.headers.cookie ?? null });
    if (req.url.startsWith("/api/v1/wallets")) {
      if (req.headers.cookie !== `${SESSION}=${TOKEN}`) return json(res, 401, { error: { code: "AUTHENTICATION_REQUIRED" } });
      if (state.wallets !== 200) return json(res, state.wallets, { error: { code: "SERVICE_UNAVAILABLE" } });
      if (req.url === "/api/v1/wallets") {
        const capabilities = { deposit: false, send: state.send, withdraw: true, add_money: true, cash_out: true, pay_anyone: true, convert: true };
        const usdc = state.usdcAvailable ? { ...usdcWallet, balance: { ...usdcWallet.balance, available: state.usdcAvailable } } : usdcWallet;
        return json(res, 200, { data: [usdc, usdtWallet].map(wallet => ({ ...wallet, capabilities })) });
      }
      if (req.url === `/api/v1/wallets/${usdcWallet.id}`) {
        return json(res, 200, {
          data: {
            ...usdcWallet,
            capabilities: { deposit: false, send: state.send, withdraw: true, add_money: true, cash_out: true, pay_anyone: true, convert: true },
            networks: [
              network("base-fixture", "active", { address: VERIFIED_ADDRESS, memo: null }),
              { ...network("polygon-fixture", "pending", null), withdrawal: { available: state.withdraw } },
              network("solana-fixture", "unavailable", null),
            ],
          },
        });
      }
      if (req.url === "/api/v1/wallets/custody-status") {
        if (!state.custody) return json(res, 503, { error: { code: "SERVICE_UNAVAILABLE" } });
        return json(res, 200, { data: state.custody });
      }
      if (req.url === "/api/v1/wallets/setup") {
        if (!state.setup) return json(res, 404, { error: { code: "NOT_FOUND" } });
        return json(res, 200, { data: state.setup });
      }
      if (req.url === `/api/v1/wallets/${usdtWallet.id}`) {
        return json(res, 200, { data: { ...usdtWallet, capabilities: { deposit: false, send: state.send, withdraw: true, add_money: true, cash_out: true, pay_anyone: true, convert: true }, networks: [] } });
      }
      return json(res, 404, { error: { code: "NOT_FOUND", message: "Wallet not found", details: {} } });
    }
    if (req.url.startsWith("/api/v1/deposits")) {
      if (req.headers.cookie !== `${SESSION}=${TOKEN}`) return json(res, 401, { error: { code: "AUTHENTICATION_REQUIRED" } });
      if (state.deposits !== 200) return json(res, state.deposits, { error: { code: "SERVICE_UNAVAILABLE" } });
      if (req.url === "/api/v1/deposits?limit=20") {
        return json(res, 200, { data: [heldDeposit, confirmingDeposit, creditedDeposit], meta: { next_cursor: null } });
      }
      for (const deposit of [creditedDeposit, confirmingDeposit, heldDeposit]) {
        if (req.url === `/api/v1/deposits/${deposit.id}`) return json(res, 200, { data: deposit });
      }
      return json(res, 404, { error: { code: "TRANSACTION_NOT_FOUND", message: "Deposit not found", details: {} } });
    }
    if (req.url.startsWith("/api/v1/activity") || req.url.startsWith("/api/v1/withdrawals")) {
      if (req.headers.cookie !== `${SESSION}=${TOKEN}`) return json(res, 401, { error: { code: "AUTHENTICATION_REQUIRED" } });
      if (state.activity !== 200) return json(res, state.activity, { error: { code: "SERVICE_UNAVAILABLE" } });
      if (req.url === "/api/v1/activity?limit=20") {
        if (state.activityRows) return json(res, 200, { data: state.activityRows, meta: { next: null } });
        return json(res, 200, { data: activityItems.map(item => item.id === sent.id && state.transferStatus ? { ...item, status: state.transferStatus } : item), meta: { next: ACTIVITY_CURSOR } });
      }
      if (req.url === "/api/v1/activity?limit=10&asset=USDC") {
        return json(res, 200, { data: activityItems.filter(item => item.asset === "USDC"), meta: { next: null } });
      }
      const older = new URLSearchParams({ limit: "20", ...ACTIVITY_CURSOR }).toString();
      if (req.url === `/api/v1/activity?${older}`) return json(res, 200, { data: [], meta: { next: null } });
      for (const withdrawal of [processingWithdrawal, pendingWithdrawal]) {
        if (req.url === `/api/v1/withdrawals/${withdrawal.id}`) return json(res, 200, { data: withdrawal });
      }
      if (req.url.startsWith("/api/v1/activity")) return json(res, 400, { error: { code: "VALIDATION_ERROR" } });
      return json(res, 404, { error: { code: "TRANSACTION_NOT_FOUND", message: "Withdrawal not found", details: {} } });
    }
    if (req.url.startsWith("/api/v1/transactions")) {
      if (req.headers.cookie !== `${SESSION}=${TOKEN}`) return json(res, 401, { error: { code: "AUTHENTICATION_REQUIRED" } });
      if (state.transactions !== 200) return json(res, state.transactions, { error: { code: "SERVICE_UNAVAILABLE" } });
      if (req.url === "/api/v1/transactions?limit=20") {
        return json(res, 200, { data: [sent, received], meta: { next_cursor: null } });
      }
      if (req.url === `/api/v1/transactions/${sent.id}`) return json(res, 200, { data: { ...sent, status: state.transferStatus ?? sent.status } });
      return json(res, 404, { error: { code: "TRANSACTION_NOT_FOUND", message: "Transaction not found", details: {} } });
    }
    if (req.url.startsWith("/api/v1/beneficiaries") || req.url.startsWith("/api/v1/payments/bank/")
        || req.url.startsWith("/api/v1/onramp/") || req.url.startsWith("/api/v1/fx/")) {
      if (req.headers.cookie !== `${SESSION}=${TOKEN}`) return json(res, 401, { error: { code: "AUTHENTICATION_REQUIRED" } });
      if (req.url === "/api/v1/beneficiaries") {
        if (state.beneficiaries !== 200) return json(res, state.beneficiaries, { error: { code: "SERVICE_UNAVAILABLE" } });
        return json(res, 200, { data: [ownAccount, otherAccount, ...state.extraBeneficiaries] });
      }
      if (req.url === `/api/v1/payments/bank/${bankOrder.id}`) return json(res, 200, { data: bankOrder });
      if (req.url === `/api/v1/onramp/orders/${onrampOrder.id}`) {
        return json(res, 200, { data: { ...onrampOrder, verification: state.verification ?? null } });
      }
      if (req.url === `/api/v1/payments/bank/${refundingOrder.id}`) return json(res, 200, { data: refundingOrder });
      if (req.url === `/api/v1/fx/conversions/${settlingConversion.id}`) return json(res, 200, { data: settlingConversion });
      return json(res, 404, { error: { code: "TRANSACTION_NOT_FOUND", message: "Payment not found", details: {} } });
    }
    switch (req.url) {
      case "/health/ready":
        return json(res, state.ready ? 200 : 503, { status: state.ready ? "ready" : "unavailable" });
      case "/api/v1/me":
        if (req.headers.cookie !== `${SESSION}=${TOKEN}`) return json(res, 401, { error: { code: "AUTHENTICATION_REQUIRED" } });
        if (state.me === 200) return json(res, 200, { data: profile });
        return json(res, state.me, { error: { code: state.me === 401 ? "AUTHENTICATION_REQUIRED" : "SERVICE_UNAVAILABLE" } });
      case "/api/v1/me/preferences":
        return json(res, 200, {
          data: { phone_discoverable: false, email_notifications: true, push_notifications: false, marketing_consent: false, updated_at: null },
        });
      case "/api/v1/legal/documents":
        if (state.legal !== 200) return json(res, 503, {});
        return json(res, 200, { data: { scope: "sandbox", documents: legalDocuments } });
      case "/api/v1/legal/documents/DEP-LEG-001/1.0":
        res.writeHead(200, { "content-type": "text/markdown; charset=utf-8", "x-deypay-legal-status": "sandbox_draft" });
        return res.end("# DEYPAY TERMS OF SERVICE\n\n**Document ID:** DEP-LEG-001  \nPlain <script>alert(1)</script> text.\n\n- First item\n");
      default:
        return json(res, 404, { error: { code: "NOT_FOUND" } });
    }
  });
  const apiPort = await listen(api);
  const probe = createServer();
  const webPort = await listen(probe);
  await new Promise(resolve => probe.close(resolve));
  origin = `http://127.0.0.1:${webPort}`;
  // DEYPAY_WEB_DIR serves another build (the deployed baseline) against the
  // same test double, for before-and-after screenshots only.
  const webDir = process.env.DEYPAY_WEB_DIR ?? process.cwd();
  web = spawn(process.execPath, [join(webDir, "node_modules/next/dist/bin/next"), "start", "-H", "127.0.0.1", "-p", String(webPort)], {
    cwd: webDir,
    env: { ...process.env, API_BASE_URL: `http://127.0.0.1:${apiPort}`, NEXT_TELEMETRY_DISABLED: "1" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  for (const stream of [web.stdout, web.stderr]) stream.on("data", chunk => { output = (output + chunk).slice(-4000); });
  for (let attempt = 0; attempt < 160; attempt++) {
    if (web.exitCode !== null) throw new Error(output);
    try { if ((await fetch(`${origin}/status`, { signal: AbortSignal.timeout(1000) })).ok) return; } catch {}
    await delay(250);
  }
  throw new Error("Frontend did not start. " + output);
});

beforeEach(reset);

after(async () => {
  if (web && web.exitCode === null && web.signalCode === null) {
    const closed = once(web, "exit");
    web.kill();
    await closed;
  }
  if (api?.listening) await new Promise(resolve => api.close(resolve));
});

const get = (path, cookie) =>
  fetch(origin + path, { redirect: "manual", headers: cookie ? { cookie } : {} });

const signedIn = `${SESSION}=${TOKEN}`;

test("the status page follows API readiness on successive requests", async () => {
  for (const [ready, label] of [[true, "Available"], [false, "Unavailable"]]) {
    state.ready = ready;
    const response = await get("/status");
    assert.equal(response.status, 200);
    assert.ok((await response.text()).includes(`>${label}</dd>`));
  }
});

test("the landing page renders with a nonce CSP and anti-framing headers", async () => {
  const response = await get("/");
  assert.equal(response.status, 200);
  const csp = response.headers.get("content-security-policy") ?? "";
  assert.match(csp, /script-src 'self' 'nonce-[A-Za-z0-9+/=]+' 'strict-dynamic'/);
  assert.match(csp, /frame-ancestors 'none'/);
  assert.equal(response.headers.get("x-frame-options"), "DENY");
  const html = await response.text();
  assert.ok(html.includes('href="/register"'));
  assert.ok(html.includes("Coming soon"), "unreleased features are labelled");
  assert.equal(state.seen.length, 0, "the landing page makes no API calls");
});

test("the account area redirects to sign-in without a session cookie", async () => {
  for (const path of ["/app", "/app/profile", "/app/security", "/app/preferences?section=notifications"]) {
    const response = await get(path);
    assert.equal(response.status, 307);
    const location = new URL(response.headers.get("location"), origin);
    assert.equal(location.pathname, "/login");
    assert.equal(location.searchParams.get("next"), new URL(path, origin).pathname);
    assert.equal(response.headers.get("cache-control"), "no-store");
  }
  assert.equal(state.seen.length, 0);
});

test("a rejected session is sent to sign-in without rendering private data", async () => {
  state.me = 401;
  const response = await get("/app", signedIn);
  assert.equal(response.status, 307);
  const location = new URL(response.headers.get("location"), origin);
  assert.equal(location.pathname, "/login");
  assert.equal(location.searchParams.get("reason"), "expired");
  const body = await response.text();
  for (const field of ["id", "email", "phone", "username"]) {
    assert.ok(!body.includes(profile[field]), `rejected HTML response exposed ${field}`);
  }
});

test("profile navigation stops exposing customer data when the API expires a session", async () => {
  const navigate = () => fetch(origin + "/app/profile", {
    redirect: "manual",
    headers: { cookie: signedIn, rsc: "1" },
  });
  const active = await navigate();
  assert.equal(active.status, 200);
  assert.match(active.headers.get("content-type") ?? "", /text\/x-component/);
  assert.ok((await active.text()).includes(profile.email));

  state.me = 401;
  const expired = await navigate();
  // Client navigation carries the redirect in the Flight stream.
  assert.equal(expired.status, 200);
  assert.match(expired.headers.get("content-type") ?? "", /text\/x-component/);
  const body = await expired.text();
  assert.match(body, /NEXT_REDIRECT;replace;\/login\?/);
  for (const field of ["id", "email", "phone", "username"]) {
    assert.ok(!body.includes(profile[field]), `rejected RSC response exposed ${field}`);
  }
});

// Requests as the HTTPS ingress forwards them: the browser's Host and scheme.
function viaIngress(path, cookie) {
  return new Promise((resolve, reject) => {
    const target = new URL(path, origin);
    const headers = { host: "127.0.0.2:8443", "x-forwarded-proto": "https", "x-forwarded-host": "127.0.0.2:8443" };
    if (cookie) headers.cookie = cookie;
    const req = httpRequest({ hostname: target.hostname, port: target.port, path: target.pathname, headers }, res => {
      res.resume();
      res.on("end", () => resolve({ status: res.statusCode, location: res.headers.location }));
    });
    req.on("error", reject);
    req.end();
  });
}

test("sign-in redirects stay on the browser's origin behind the HTTPS ingress", async () => {
  for (const path of ["/app", "/app/security"]) {
    const { status, location } = await viaIngress(path);
    assert.equal(status, 307);
    const target = new URL(location);
    assert.equal(target.origin, "https://127.0.0.2:8443");
    assert.equal(target.pathname, "/login");
    assert.equal(target.searchParams.get("next"), path);
  }
});

test("the session token never appears in rendered pages or RSC payloads", async () => {
  for (const path of ["/", "/login", "/register", "/app", "/app/profile", "/app/preferences", "/app/security"]) {
    for (const rsc of [false, true]) {
      const response = await fetch(origin + path, {
        redirect: "manual",
        headers: rsc ? { cookie: signedIn, rsc: "1" } : { cookie: signedIn },
      });
      const body = await response.text();
      assert.ok(!body.includes(TOKEN), `${path}${rsc ? " (RSC)" : ""} exposed the session token`);
    }
  }
});

test("a valid session renders the customer's own profile and is never cached", async () => {
  const response = await get("/app", `${signedIn}; tracking=1`);
  assert.equal(response.status, 200);
  assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  const html = await response.text();
  assert.ok(html.includes("Ada"));
  assert.ok(html.includes("@adaokafor"));
  // Available balances only: the naira estimate first, exact dollars beneath.
  assert.ok(html.includes("₦1,851,851,250.00"));
  assert.ok(html.includes("$1,234,567.50 USD"));
  const lookups = state.seen.filter(entry => entry.url === "/api/v1/me");
  assert.ok(lookups.length >= 1);
  for (const lookup of lookups) assert.equal(lookup.cookie, signedIn, "only the session cookie is forwarded");
});

const DISCLOSURE_OPENING = "DeyPay is a financial technology platform operated by Kenule Africa Limited (RC: 8380017).";
const DISCLOSURE_CLOSING = "DeyPay does not independently provide any regulated banking or financial service for which it does not hold the required licence or authorisation.";

test("the regulatory disclosure appears in the website footer and under Profile → Legal, and nowhere else", async () => {
  // Count rendered markup only: the inline React payload scripts repeat the text.
  const home = (await (await get("/")).text()).replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, "");
  for (const text of [DISCLOSURE_OPENING, DISCLOSURE_CLOSING, "other authorised partners, where applicable,"]) {
    assert.equal(home.split(text).length - 1, 1, `footer shows once: ${text}`);
  }
  const hub = await (await get("/app/profile", signedIn)).text();
  assert.ok(hub.includes("Regulatory Disclosure"));
  assert.ok(hub.includes('href="/app/profile/regulatory-disclosure"'));
  assert.ok(!hub.includes(DISCLOSURE_OPENING), "the profile links to the disclosure instead of repeating it");
  const page = await get("/app/profile/regulatory-disclosure", signedIn);
  assert.equal(page.status, 200);
  const html = await page.text();
  assert.ok(html.includes(DISCLOSURE_OPENING) && html.includes(DISCLOSURE_CLOSING));
  for (const path of ["/app", "/login", "/register"]) {
    assert.ok(!(await (await get(path, signedIn)).text()).includes(DISCLOSURE_OPENING), `no disclosure on ${path}`);
  }
  const signedOut = await get("/app/profile/regulatory-disclosure");
  assert.ok([302, 303, 307].includes(signedOut.status), "the app page needs a session");
});

test("the footer disclosure is set smaller than the footer text and fits every width", async () => {
  const browser = await chromium.launch();
  try {
    for (const [width, height] of [[360, 780], [768, 1024], [1440, 900]]) {
      const page = await browser.newPage({ viewport: { width, height } });
      await page.goto(origin + "/");
      const disclosure = page.getByRole("region", { name: "Regulatory Disclosure" });
      await disclosure.scrollIntoViewIfNeeded();
      const sizes = await page.evaluate(() => {
        const size = element => parseFloat(getComputedStyle(element).fontSize);
        const footer = document.querySelector("footer");
        const region = footer.querySelector('section[aria-label="Regulatory Disclosure"]');
        const link = footer.querySelector("nav a");
        const copyright = [...footer.querySelectorAll("p")].find(p => p.textContent.includes("All rights reserved"));
        const below = region.compareDocumentPosition(copyright) & Node.DOCUMENT_POSITION_FOLLOWING;
        const above = footer.querySelector("nav").compareDocumentPosition(region) & Node.DOCUMENT_POSITION_FOLLOWING;
        return { disclosure: size(region.querySelector("p")), link: size(link), copyright: size(copyright), below: !!below, above: !!above };
      });
      assert.ok(sizes.disclosure < sizes.copyright && sizes.disclosure < sizes.link, `smaller than the footer text at ${width}px`);
      assert.ok(sizes.disclosure >= 11, "still readable");
      assert.ok(sizes.above && sizes.below, "below the footer navigation and above the copyright");
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      assert.ok(overflow <= 0, `no horizontal overflow at ${width}px`);
      await page.close();
    }
  } finally {
    await browser.close();
  }
});

test("an unavailable account service shows a safe error state", async () => {
  state.me = 503;
  const response = await get("/app/profile", signedIn);
  assert.equal(response.status, 200);
  const html = await response.text();
  assert.ok(html.includes("load your account right now"));
  assert.ok(!html.includes(profile.email));
});

test("preferences render from the API for the signed-in customer", async () => {
  const response = await get("/app/preferences", signedIn);
  assert.equal(response.status, 200);
  assert.ok(state.seen.some(entry => entry.url === "/api/v1/me/preferences" && entry.cookie === signedIn));
});

test("signed-in customers skip sign-in, and only internal destinations are honoured", async () => {
  for (const [next, expected] of [[null, "/app"], ["/app/profile", "/app/profile"], ["https://evil.test/", "/app"], ["//evil.test", "/app"]]) {
    const query = next ? `?next=${encodeURIComponent(next)}` : "";
    const response = await get(`/login${query}`, signedIn);
    assert.equal(response.status, 307);
    assert.equal(new URL(response.headers.get("location"), origin).pathname, expected);
    assert.equal(new URL(response.headers.get("location"), origin).origin, origin);
  }
  const anonymous = await get("/login");
  assert.equal(anonymous.status, 200);
});

test("registration shows the current legal versions or a safe unavailable state", async () => {
  let html = await (await get("/register")).text();
  assert.ok(html.includes("confirm your email next"));
  assert.ok(!html.includes("Registration is temporarily unavailable"));
  state.legal = 503;
  html = await (await get("/register")).text();
  assert.ok(html.includes("Registration is temporarily unavailable"));
});

test("token pages send no referrer and are never stored", async () => {
  for (const path of ["/reset-password", "/verify-email"]) {
    const response = await get(path);
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("referrer-policy"), "no-referrer");
    assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  }
});

test("legal documents render Markdown as text, never as markup", async () => {
  const response = await get("/legal/DEP-LEG-001/1.0");
  assert.equal(response.status, 200);
  const html = await response.text();
  assert.ok(html.includes("DEYPAY TERMS OF SERVICE</h1>"));
  assert.ok(html.includes("Sandbox draft"));
  assert.ok(!html.includes("<script>alert(1)</script>"));
  assert.ok(html.includes("&lt;script&gt;alert(1)&lt;/script&gt;"));
  assert.equal((await get("/legal/not-a-document/1.0")).status, 404);
});

test("the wallet home shows only the spendable ledger balance", async () => {
  const redirect = await get("/app/wallets", signedIn);
  assert.equal(redirect.status, 307);
  assert.equal(new URL(redirect.headers.get("location"), origin).pathname, "/app");
  const response = await get("/app", signedIn);
  assert.equal(response.status, 200);
  assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  const html = await response.text();
  for (const shown of [
    "Available balance",
    "1,234,567.50",
    "USDT",
    "Verify your identity",
  ]) {
    assert.ok(html.includes(shown), shown);
  }
  assert.doesNotMatch(html, />Reserved(?: balance)?<|Total balance|1,234,569\.50/i);
  // The home shows no transaction list: History is one tap away (DEC-057).
  assert.ok(!html.includes(sent.reference), "no transactions on the wallet home");
  assert.match(html, /<img[^>]*data-balance-watermark[^>]*src="\/brand\/deypay-mark\.png"|<img[^>]*src="\/brand\/deypay-mark\.png"[^>]*data-balance-watermark/);
  const reads = state.seen.filter(entry => entry.url === "/api/v1/wallets");
  assert.ok(reads.length >= 1);
  for (const read of reads) assert.equal(read.cookie, signedIn, "only the session cookie is forwarded");
});

test("a committed change reaches the open wallet through the live stream, with no page reload", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext();
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    const streams = [];
    let release;
    const opened = new Promise(resolve => { release = resolve; });
    await page.route("**/api/v1/events", route => {
      streams.push(route);
      release();
    });
    await page.goto(origin + "/app");
    await page.getByText("1,234,567.50").first().waitFor();
    await page.evaluate(() => { window.__sameDocument = true; });
    await opened;
    assert.equal(streams[0].request().method(), "GET");
    // The deposit is credited and committed: the API now reports the new
    // balance and the stream says only that something changed.
    state.usdcAvailable = "1234667.500000";
    await streams[0].fulfill({
      status: 200,
      headers: { "content-type": "text/event-stream", "cache-control": "no-store" },
      body: "retry: 60000\nid: 1\nevent: ready\ndata: {}\n\nid: 2\nevent: change\ndata: {}\n\n",
    });
    await page.getByText("1,234,667.50").first().waitFor({ timeout: 10_000 });
    assert.equal(await page.evaluate(() => window.__sameDocument), true, "updated in place, not reloaded");
    assert.equal(await page.getByText("1,234,567.50").count(), 0);
  } finally {
    await browser.close();
  }
});

test("a deposit credited after the page rendered but before the stream subscribed is shown once the stream is ready", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext();
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    let release;
    const opened = new Promise(resolve => { release = resolve; });
    await page.route("**/api/v1/events", route => release(route));
    await page.goto(origin + "/app");
    await page.getByText("1,234,567.50").first().waitFor();
    await page.evaluate(() => { window.__sameDocument = true; });
    const stream = await opened;
    // Committed in the gap: the change notification went out before this
    // stream existed, so the stream says only that it is ready.
    state.usdcAvailable = "1234667.500000";
    await stream.fulfill({
      status: 200,
      headers: { "content-type": "text/event-stream", "cache-control": "no-store" },
      body: "retry: 60000\nid: 1\nevent: ready\ndata: {}\n\n",
    });
    await page.getByText("1,234,667.50").first().waitFor({ timeout: 10_000 });
    assert.equal(await page.evaluate(() => window.__sameDocument), true, "updated in place, not reloaded");
  } finally {
    await browser.close();
  }
});

test("an unavailable wallet service never shows a substitute balance", async () => {
  state.wallets = 503;
  const response = await get("/app", signedIn);
  assert.equal(response.status, 200);
  const html = await response.text();
  assert.ok(html.includes("Your balance isn&#x27;t available right now"));
  assert.ok(!html.includes("Total balance"));
  assert.ok(!html.includes("1,234,569.50"));
});

test("an asset has its own page: exact balance, reserved amount, networks, asset-preselected actions and its own history", async () => {
  const response = await get(`/app/wallets/${usdcWallet.id}`, signedIn);
  assert.equal(response.status, 200);
  const html = await response.text();
  // The exact balance, never cut to the home's three decimals.
  assert.ok(html.includes("1,234,567.50"));
  assert.ok(html.includes("reserved for transactions in progress"));
  for (const name of ["base-fixture fixture", "polygon-fixture fixture", "solana-fixture fixture"]) assert.ok(html.includes(name), name);
  assert.ok(html.includes("One balance, whichever network"));
  for (const href of ["/app/cash-out?asset=USDC", "/app/convert?asset=USDC", "/app/pay-anyone?asset=USDC"]) {
    assert.ok(html.includes(`href="${href}"`), href);
  }
  // The live OnSwitch naira rate replaces any chart; no chart is drawn.
  assert.match(html, /1 <!-- -->USDC<!-- --> = <!-- -->₦1,500\.00|1 USDC = ₦1,500\.00/);
  assert.ok(!html.includes("Price charts") && !html.includes("market-title"));
  // Only USDC activity is asked for and shown.
  assert.ok(state.seen.some(entry => entry.url === "/api/v1/activity?limit=10&asset=USDC"));
  assert.ok(html.includes("USDC transactions"));
  assert.ok(!html.includes("bobmensah"), "no USDT transfer in the USDC history");
});

test("unknown and malformed wallets are not found without leaking anything", async () => {
  const unknown = await get("/app/wallets/42e0fca0-5942-4ef0-974e-ef84594a35ef", signedIn);
  assert.equal(unknown.status, 404);
  const before = state.seen.length;
  const malformed = await get("/app/wallets/not-a-wallet", signedIn);
  assert.equal(malformed.status, 404);
  assert.ok(!state.seen.slice(before).some(entry => entry.url.startsWith("/api/v1/wallets/")), "no API call for a malformed id");
});

test("payments show both directions exactly, with the reference both customers share", async () => {
  const response = await get("/app/payments", signedIn);
  assert.equal(response.status, 200);
  assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  const html = await response.text();
  for (const shown of [
    "Sent to Bob Mensah (@bobmensah)",
    "−25.50",
    "Received from Chidi Obi (@chidiobi)",
    "+3.00",
    sent.reference,
    received.reference,
    "To DeyPay",
  ]) {
    assert.ok(html.includes(shown), shown);
  }
  for (const read of state.seen.filter(entry => entry.url.startsWith("/api/v1/transactions"))) {
    assert.equal(read.cookie, signedIn, "only the session cookie is forwarded");
  }
});

test("an unavailable payment service never shows an invented history", async () => {
  state.transactions = 503;
  const html = await (await get("/app/payments", signedIn)).text();
  assert.ok(html.includes("Payments aren&#x27;t loading"));
  assert.ok(!html.includes(sent.reference));
});

test("payment details render for a participant; unknown and malformed ids are not found", async () => {
  const response = await get(`/app/payments/${sent.id}`, signedIn);
  assert.equal(response.status, 200);
  const html = await response.text();
  for (const shown of [sent.reference, "Lunch", "Bob Mensah (@bobmensah)", "same reference"]) {
    assert.ok(html.includes(shown), shown);
  }
  assert.equal((await get(`/app/payments/${received.counterparty.id}`, signedIn)).status, 404);
  const before = state.seen.length;
  assert.equal((await get("/app/payments/not-a-payment", signedIn)).status, 404);
  assert.ok(
    !state.seen.slice(before).some(entry => entry.url.startsWith("/api/v1/transactions/")),
    "no API call for a malformed id",
  );
});

test("sending stays closed until a wallet may send, then shows the confirmation flow", async () => {
  const closed = await (await get("/app/payments/send", signedIn)).text();
  assert.ok(closed.includes("Sending to DeyPay users isn"), "the closed state is explained");
  assert.ok(!closed.includes("Review transfer"));
  state.send = true;
  const open = await (await get("/app/payments/send", signedIn)).text();
  for (const shown of ["Review transfer", "username", "Available: 1,234,567.50 USDC"]) {
    assert.ok(open.includes(shown), shown);
  }
  const selected = await (await get("/app/payments/send?asset=USDT", signedIn)).text();
  assert.ok(selected.includes("Available: 0.00 USDT"));
  assert.ok(!open.includes("paused for review") && !open.includes("synchronising"), "no custody state was claimed");
  state.custody = [
    { asset: "USDC", network: "polygon", observed_at: "2026-12-09T10:00:00.000000Z", synchronized: true, under_review: true },
    { asset: "USDC", network: "solana", observed_at: null, synchronized: false, under_review: true },
  ];
  const paused = await (await get("/app/payments/send", signedIn)).text();
  assert.ok(paused.includes("Sending is paused for review") && paused.includes("your USDC balance"));
  state.custody = [{ asset: "USDT", network: "polygon", observed_at: null, synchronized: false, under_review: false }];
  const syncing = await (await get("/app/payments/send", signedIn)).text();
  assert.ok(syncing.includes("Balances are synchronising") && !syncing.includes("paused for review"));
});

test("the browser confirms the quoted route and fees and retries an uncertain payment with its original key", async () => {
  state.send = true;
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext();
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    const recipient = sent.counterparty;
    const terms = {
      asset: "USDC", network: "polygon", network_name: "Polygon PoS", chain_family: "evm",
      recipient_username: recipient.username, amount: "2.500000", network_fee: "0.010000", service_fee: "0.000000",
      total: "2.510000", receive: "2.500000", available: "1234567.500000",
    };
    const quote = "6a0b6ad2-23c1-4f0d-9a52-6d8e2d0e7c11";
    const challenge = "58ff51bd-4fa0-4eb3-a676-2162123bd994";
    const proof = "b".repeat(64);
    const calls = [];
    await page.route("**/api/v1/**", async route => {
      const req = route.request();
      const url = new URL(req.url());
      // The live sync stream (DEC-061) is not part of the flow under test.
      if (url.pathname === "/api/v1/events") return route.abort();
      const path = url.pathname + url.search;
      const key = await req.headerValue("idempotency-key");
      calls.push({ path, method: req.method(), key, body: req.postDataJSON() });
      if (path.startsWith("/api/v1/recipients/resolve?")) {
        return route.fulfill({ json: { data: { recipient_id: recipient.id, username: recipient.username, display_name: recipient.display_name, can_receive: true } } });
      }
      if (path === "/api/v1/transfers/internal/quotes") {
        return route.fulfill({ status: 201, json: { data: { quote_id: quote, challenge_id: challenge, operation_type: "internal_transfer", verification_method: "confirmation", expires_at: "2030-01-01T00:05:00Z", terms } } });
      }
      if (path === `/api/v1/withdrawals/authorizations/${challenge}/confirm`) {
        return route.fulfill({ json: { data: { authorization_token: proof, expires_at: "2030-01-01T00:02:00Z" } } });
      }
      if (path === "/api/v1/withdrawals") {
        if (calls.filter(call => call.path === path).length === 1) return route.abort("connectionreset");
        return route.fulfill({ status: 202, headers: { "Idempotency-Replayed": "true" }, json: { data: {
          id: sent.id, reference: sent.reference, type: "internal_transfer", recipient_username: recipient.username,
          stage: "pending", asset: "USDC", network: "polygon", network_name: "Polygon PoS", chain_family: "evm",
          destination_address: VERIFIED_ADDRESS, amount: terms.amount, network_fee: terms.network_fee,
          service_fee: terms.service_fee, total: terms.total, transaction_hash: null, explorer_url: null,
          failure_code: null, cancellable: true, created_at: "2026-12-09T10:00:00.000000Z", submitted_at: null,
          completed_at: null, updated_at: "2026-12-09T10:00:00.000000Z",
        } } });
      }
      return route.abort();
    });
    await page.goto(origin + "/app/payments/send");
    await page.getByPlaceholder("@username").fill("@" + recipient.username);
    await page.getByRole("button", { name: "Find", exact: true }).click();
    await page.getByLabel("Amount", { exact: true }).fill("2.5");
    await page.getByRole("button", { name: "Review transfer" }).click();
    await page.getByRole("heading", { name: "Check and confirm" }).waitFor();
    const review = await page.locator("dl").innerText();
    for (const shown of ["Polygon PoS", "0.01 USDC", "2.51 USDC", "@" + recipient.username]) {
      assert.ok(review.includes(shown), shown);
    }
    await page.getByRole("button", { name: "Confirm and send" }).click();
    await page.getByLabel("PIN", { exact: true }).fill("4829");
    await page.getByRole("button", { name: "Retry payment" }).waitFor();
    assert.ok(await page.getByRole("button", { name: "Edit" }).isDisabled());
    await page.getByRole("button", { name: "Retry payment" }).click();
    await page.getByRole("link", { name: "Track transfer" }).waitFor();
    assert.deepEqual(calls.map(c => [c.method, c.path]), [
      ["GET", "/api/v1/recipients/resolve?username=" + recipient.username],
      ["POST", "/api/v1/transfers/internal/quotes"],
      ["POST", `/api/v1/withdrawals/authorizations/${challenge}/confirm`],
      ["POST", "/api/v1/withdrawals"], ["POST", "/api/v1/withdrawals"],
    ]);
    assert.deepEqual(calls[1].body, { recipient_id: recipient.id, asset: "USDC", amount: "2.5" });
    assert.deepEqual(calls[2].body, { confirm: true, pin: "4829" });
    assert.match(calls[3].key, /^[A-Za-z0-9_.:-]{8,128}$/);
    assert.deepEqual(calls[3].body, { quote_id: quote, authorization_token: proof });
    assert.deepEqual(calls[4], calls[3]);
  } finally {
    await browser.close();
  }
});

/** The deposit address QR in a rendered page: the value it claims and what a reader decodes. */
function renderedQr(html) {
  const match = /data-qr-value="([^"]+)"[^>]*>.*?<path d="([^"]+)"/s.exec(html);
  if (!match) return null;
  const size = Number(/viewBox="0 0 (\d+) \d+"[^>]*data-qr-value/.exec(html)[1]);
  return { value: match[1], decoded: decode(modulesFromPath(match[2], size)) };
}

test("deposits show the verified address, a QR code that decodes to it, and exact history", async () => {
  const response = await get("/app/deposits", signedIn);
  assert.equal(response.status, 200);
  assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  const html = await response.text();
  for (const shown of [
    VERIFIED_ADDRESS,
    "Copy address",
    "Send only USDC on base-fixture fixture",
    "after 12 network confirmations",
    "+250.00",
    "+12.50",
    "Amount under review",
    "Credited",
    "Confirming",
    "Under review",
    "This page updates automatically",
    "Not available",
  ]) {
    assert.ok(html.includes(shown), shown);
  }
  assert.deepEqual(renderedQr(html), { value: VERIFIED_ADDRESS, decoded: VERIFIED_ADDRESS });
  for (const read of state.seen.filter(entry => entry.url.startsWith("/api/v1/deposits"))) {
    assert.equal(read.cookie, signedIn, "only the session cookie is forwarded");
  }
});

test("a network without a verified address never shows an address or a QR code", async () => {
  for (const [network, shown] of [["polygon-fixture", "is being prepared"], ["solana-fixture", "aren&#x27;t available"]]) {
    const html = await (await get(`/app/deposits?asset=USDC&network=${network}`, signedIn)).text();
    assert.ok(html.includes(shown), `${network}: ${shown}`);
    assert.equal(renderedQr(html), null, network);
    assert.ok(!html.includes('data-testid="deposit-address"'), network);
    assert.ok(!html.includes("Copy address"), network);
  }
});

test("an unavailable deposit service never shows an invented history", async () => {
  state.deposits = 503;
  const html = await (await get("/app/deposits", signedIn)).text();
  assert.ok(html.includes("load your deposits right now"));
  for (const deposit of [creditedDeposit, confirmingDeposit, heldDeposit]) assert.ok(!html.includes(deposit.reference));
  state.deposits = 200;
  state.wallets = 503;
  const noWallets = await (await get("/app/deposits", signedIn)).text();
  assert.ok(noWallets.includes("load your deposit details right now"));
  assert.equal(renderedQr(noWallets), null);
});

test("deposit pages require a session, and an expired session leaves for sign-in", async () => {
  const anonymous = await get("/app/deposits");
  assert.equal(anonymous.status, 307);
  assert.equal(new URL(anonymous.headers.get("location"), origin).pathname, "/login");
  state.deposits = 401;
  const expired = await get("/app/deposits", signedIn);
  assert.equal(expired.status, 307);
  const location = new URL(expired.headers.get("location"), origin);
  assert.equal(location.pathname, "/login");
  assert.equal(location.searchParams.get("reason"), "expired");
  assert.ok(!(await expired.text()).includes(VERIFIED_ADDRESS));
});

test("deposit details render for the owner; unknown and malformed ids are not found", async () => {
  const html = await (await get(`/app/deposits/${confirmingDeposit.id}`, signedIn)).text();
  for (const shown of [confirmingDeposit.reference, confirmingDeposit.transaction_hash, "3 of 12 confirmations", "Only credited deposits are part of your balance"]) {
    assert.ok(html.includes(shown), shown);
  }
  assert.ok(!html.includes("View on explorer"), "no explorer link for a network without a verified explorer");
  const held = await (await get(`/app/deposits/${heldDeposit.id}`, signedIn)).text();
  assert.ok(held.includes("DeyPay is reviewing this deposit"));
  assert.equal((await get("/app/deposits/42e0fca0-5942-4ef0-974e-ef84594a35ef", signedIn)).status, 404);
  const before = state.seen.length;
  assert.equal((await get("/app/deposits/not-a-deposit", signedIn)).status, 404);
  assert.ok(!state.seen.slice(before).some(entry => entry.url.startsWith("/api/v1/deposits/")), "no API call for a malformed id");
});

test("the deposit page fits phones and lays out a table on desktop; copying uses the exact address", async () => {
  const browser = await chromium.launch();
  try {
    for (const [width, height, desktop] of [[360, 780, false], [768, 1024, false], [1440, 900, true]]) {
      const context = await browser.newContext({ viewport: { width, height } });
      await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
      const page = await context.newPage();
      await page.addInitScript(() => {
        Object.defineProperty(navigator, "clipboard", {
          configurable: true,
          value: { writeText: async text => { window.__copied = text; } },
        });
      });
      await page.goto(origin + "/app/deposits");
      await page.getByTestId("deposit-address").waitFor();
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      // Name the widest offenders, so a failure says what to fix.
      const offenders = await page.evaluate(() =>
        [...document.querySelectorAll("body *")]
          .filter(element => element.getBoundingClientRect().right > window.innerWidth + 0.5)
          .slice(-6)
          .map(element => `${element.tagName.toLowerCase()}[${String(element.className).slice(0, 80)}] ${Math.round(element.getBoundingClientRect().width)}px`),
      );
      assert.ok(overflow <= 0, `no horizontal overflow at ${width}px (${overflow}px): ${offenders.join(" | ")}`);
      assert.equal(await page.locator("table").isVisible(), desktop, `table at ${width}px`);
      await page.getByRole("button", { name: "Copy address" }).click();
      await page.getByRole("button", { name: "Copied" }).waitFor();
      assert.equal(await page.evaluate(() => window.__copied), VERIFIED_ADDRESS);
      await context.close();
    }
  } finally {
    await browser.close();
  }
});

test("withdrawing stays closed until a network is open, then shows the form with exact balances", async () => {
  const closed = await (await get("/app/withdraw", signedIn)).text();
  assert.ok(closed.includes("Withdrawals aren"), "the closed state is explained");
  assert.ok(!closed.includes("Review withdrawal"));
  state.withdraw = true;
  const open = await (await get("/app/withdraw", signedIn)).text();
  for (const shown of ["Review withdrawal", "polygon-fixture fixture", "Available: 1,234,567.50 USDC", "USDC"]) {
    assert.ok(open.includes(shown), shown);
  }
  state.wallets = 503;
  const down = await (await get("/app/withdraw", signedIn)).text();
  assert.ok(down.includes("load your wallets right now"));
  assert.ok(!down.includes("Review withdrawal") && !down.includes("1,234,567.50"));
});

test("an asset opens its page; deposit and sending stay unavailable until the wallet allows them", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 } });
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    await page.goto(origin + "/app");
    await page.locator('a[data-asset="USDC"]').click();
    await page.waitForURL(`**/app/wallets/${usdcWallet.id}`);
    const actions = page.getByRole("navigation", { name: "USDC actions" });
    assert.equal(await actions.getByRole("link", { name: "Convert" }).getAttribute("href"), "/app/convert?asset=USDC");
    await actions.getByRole("button", { name: "Deposit" }).click();
    const deposit = page.getByRole("dialog", { name: "Deposit USDC" });
    assert.equal(await deposit.locator('a[href="/app/deposits?asset=USDC"]').count(), 0, "deposit is not offered while unavailable");
    assert.equal(await deposit.getByText("Not available yet").count(), 1);
    await page.keyboard.press("Escape");
    await actions.getByRole("button", { name: "Send" }).click();
    const send = page.getByRole("dialog", { name: "Send USDC" });
    assert.equal(await send.locator('a[href="/app/payments/send?asset=USDC"]').count(), 0, "sending is not offered while unavailable");
    assert.equal(await send.locator('a[href="/app/withdraw?asset=USDC"]').count(), 1);
    await page.keyboard.press("Escape");
    state.send = true;
    await page.reload();
    await actions.getByRole("button", { name: "Send" }).click();
    await page.getByRole("dialog", { name: "Send USDC" }).locator('a[href="/app/payments/send?asset=USDC"]').click();
    await page.waitForURL("**/app/payments/send?asset=USDC");
  } finally {
    await browser.close();
  }
});

test("wallet cards and withdrawal choices display the corresponding local logos, served as files", async () => {
  state.withdraw = true;
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext();
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    for (const path of ["/app", "/app/withdraw"]) {
      await page.goto(origin + path);
      assert.ok(!(await page.content()).includes("CoinGecko"), `no third-party attribution on ${path}`);
      for (const { asset } of [usdcWallet, usdtWallet]) {
        const choice = path === "/app"
          ? page.locator(`a[data-asset="${asset}"]`)
          : page.getByRole("radio", { name: asset, exact: true });
        assert.ok((await choice.innerText()).includes(asset));
        const logo = choice.locator("img");
        assert.ok(await logo.isVisible(), `${asset} logo on ${path}`);
        const { src, width } = await logo.evaluate(async img => {
          await img.decode();
          return { src: img.currentSrc, width: img.naturalWidth };
        });
        const url = new URL(src);
        assert.equal(url.origin, origin);
        // The file itself, not the image optimizer (the container is read-only).
        assert.equal(url.pathname, `/tokens/${asset.toLowerCase()}.png`);
        assert.ok(width > 0, `${asset} logo decoded on ${path}`);
      }
    }
    for (const file of ["usdc", "usdt", "sol", "pol"]) {
      const response = await get(`/tokens/${file}.png`);
      assert.equal(response.status, 200, file);
      assert.match(response.headers.get("content-type") ?? "", /^image\/png/, file);
    }
  } finally {
    await browser.close();
  }
});

test("the browser validates the address, confirms the quoted terms and retries an uncertain withdrawal with its original key", async () => {
  state.withdraw = true;
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext();
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    const quote = {
      quote_id: "7a3e2f10-5b6c-4d7e-8f90-a1b2c3d4e5f6",
      challenge_id: "68ff51bd-4fa0-4eb3-a676-2162123bd995",
      operation_type: "withdrawal",
      expires_at: new Date(Date.now() + 5 * 60 * 1000).toISOString(),
      verification_method: "confirmation",
      terms: {
        asset: "USDC", network: "polygon-fixture", network_name: "polygon-fixture fixture", chain_family: "evm",
        destination_address: RECIPIENT, amount: "10.000000", network_fee: "0.199174", service_fee: "0.060000",
        total: "10.259174", receive: "10.000000", available: "1234567.500000",
      },
    };
    const proof = "c".repeat(64);
    const calls = [];
    await page.route("**/api/v1/**", async route => {
      const req = route.request();
      const url = new URL(req.url());
      // The live sync stream (DEC-061) is not part of the flow under test.
      if (url.pathname === "/api/v1/events") return route.abort();
      const path = url.pathname + url.search;
      calls.push({ path, method: req.method(), key: await req.headerValue("idempotency-key"), body: req.postDataJSON() });
      if (path === "/api/v1/withdrawals/quotes") return route.fulfill({ status: 201, json: { data: quote } });
      if (path === `/api/v1/withdrawals/authorizations/${quote.challenge_id}/confirm`) {
        return route.fulfill({ json: { data: { authorization_token: proof, expires_at: quote.expires_at } } });
      }
      if (path === "/api/v1/withdrawals") {
        if (calls.filter(call => call.path === path).length === 1) return route.abort("connectionreset");
        return route.fulfill({ status: 202, headers: { "Idempotency-Replayed": "true" }, json: { data: { ...pendingWithdrawal, network: "polygon-fixture", network_name: "polygon-fixture fixture" } } });
      }
      return route.abort();
    });
    await page.goto(origin + "/app/withdraw");
    await page.getByLabel(/Recipient's/).fill("0x1234");
    await page.getByLabel("Amount to send").fill("10");
    await page.getByRole("button", { name: "Review withdrawal" }).click();
    await page.getByText("Enter a valid polygon-fixture fixture address").waitFor();
    assert.equal(calls.length, 0, "an impossible address never reaches the API");
    await page.getByLabel(/Recipient's/).fill(RECIPIENT);
    await page.getByRole("button", { name: "Review withdrawal" }).click();
    await page.getByRole("heading", { name: "Check and confirm" }).waitFor();
    assert.equal(await page.getByTestId("quote-recipient").textContent(), RECIPIENT);
    assert.match(await page.getByTestId("quote-total").textContent(), /10\.259174\s*USDC/);
    await page.getByText(/Quote valid for \d:\d\d/).waitFor();
    await page.getByRole("button", { name: "Confirm withdrawal" }).click();
    await page.getByLabel("PIN", { exact: true }).fill("4829");
    await page.getByRole("button", { name: "Retry withdrawal" }).waitFor();
    assert.ok(await page.getByRole("button", { name: "Edit" }).isDisabled());
    await page.getByRole("button", { name: "Retry withdrawal" }).click();
    await page.getByRole("link", { name: "Track withdrawal" }).waitFor();
    assert.equal(await page.getByRole("link", { name: "Track withdrawal" }).getAttribute("href"), `/app/withdrawals/${pendingWithdrawal.id}`);
    assert.deepEqual(calls.map(c => [c.method, c.path]), [
      ["POST", "/api/v1/withdrawals/quotes"],
      ["POST", `/api/v1/withdrawals/authorizations/${quote.challenge_id}/confirm`],
      ["POST", "/api/v1/withdrawals"], ["POST", "/api/v1/withdrawals"],
    ]);
    assert.deepEqual(calls[0].body, { asset: "USDC", network: "polygon-fixture", destination_address: RECIPIENT, amount: "10" });
    assert.deepEqual(calls[1].body, { confirm: true, pin: "4829" });
    assert.match(calls[2].key, /^[A-Za-z0-9_.:-]{8,128}$/);
    assert.deepEqual(calls[2].body, { quote_id: quote.quote_id, authorization_token: proof });
    assert.deepEqual(calls[3], calls[2]);
  } finally {
    await browser.close();
  }
});

test("activity and the payment receipt agree on the recorded transfer outcome", async () => {
  for (const [status, label] of Object.entries({
    pending: "Pending", processing: "Processing", completed: "Successful", failed: "Failed",
    reversed: "Reversed", refunded: "Refunded",
  })) {
    state.transferStatus = status;
    for (const path of ["/app/activity", `/app/payments/${sent.id}`]) {
      const html = await (await get(path, signedIn)).text();
      assert.ok(html.includes(sent.reference));
      assert.ok(html.includes(`>${label}<`), `${path} should show ${label}`);
    }
  }
});

test("activity lists deposits, withdrawals and transfers exactly, each linked to its own details", async () => {
  const html = await (await get("/app/activity", signedIn)).text();
  for (const shown of [
    processingWithdrawal.reference, creditedDeposit.reference, sent.reference, "10.00", "250.00", "25.50",
    "Withdrawal", "Deposit", "To @bobmensah", "Processing", "Credited", "Successful",
    `/app/withdrawals/${processingWithdrawal.id}`, `/app/deposits/${creditedDeposit.id}`, `/app/payments/${sent.id}`,
    `before=${encodeURIComponent(ACTIVITY_CURSOR.before)}`,
  ]) {
    assert.ok(html.includes(shown), shown);
  }
  const older = await (await get(`/app/activity?before=${encodeURIComponent(ACTIVITY_CURSOR.before)}&before_id=${sent.id}`, signedIn)).text();
  assert.ok(older.includes("No older transactions.") && !older.includes(sent.reference));
  state.activity = 503;
  const down = await (await get("/app/activity", signedIn)).text();
  assert.ok(down.includes("Transactions aren&#x27;t loading"));
  for (const hidden of [processingWithdrawal.reference, creditedDeposit.reference, "250.00"]) assert.ok(!down.includes(hidden), hidden);
});

test("History names who or what each transaction was with, and an empty history says so plainly", async () => {
  const now = new Date().toISOString();
  state.activityRows = [
    { ...activityItems[2], status: "completed", occurred_at: now },
    { ...activityItems[2], id: received.id, direction: "in", counterparty: "tolu", amount: "25.000000", status: "completed", occurred_at: now },
    {
      id: bankOrder.id, type: "pay_anyone", direction: "out", reference: bankOrder.reference, status: "processing", asset: "USDC",
      network: "base-fixture", amount: "10.250000", fee: "0.050000", counterparty: "Guaranty Trust Bank ******6789",
      transaction_hash: null, occurred_at: now, bank_code: "000013",
      counterparty_name: "ADA OBI", counterparty_relationship: "third_party", fiat_amount: "15000.00", fiat_currency: "NGN",
    },
    {
      id: "7d0c2f53-5b64-4d55-9b1d-1f0a8f3c2a10", type: "pay_anyone", direction: "out", reference: "DP-FIXTURE-NONAME",
      status: "completed", asset: "USDC", network: "base-fixture", amount: "5.000000", fee: "0.050000",
      counterparty: "Fixture Bank ******4321", transaction_hash: null, occurred_at: now, bank_code: null,
    },
    {
      id: "2b9d1c7e-0f3a-4c8e-8f61-5a7e9d3b4c21", type: "offramp", direction: "out", reference: "DP-FIXTURE-CASHOUT",
      status: "completed", asset: "USDT", network: "base-fixture", amount: "20.000000", fee: "0.100000",
      counterparty: "Opay ******1111", transaction_hash: null, occurred_at: now, bank_code: null,
      counterparty_name: "TEST CUSTOMER", counterparty_relationship: "self", fiat_amount: "30000.00", fiat_currency: "NGN",
    },
    {
      id: onrampOrder.id, type: "onramp", direction: "in", reference: onrampOrder.reference, status: "failed", asset: "USDC",
      network: "base-fixture", amount: "9.950000", fee: "0.050000", counterparty: "NGN bank transfer", transaction_hash: null, occurred_at: now,
    },
  ];
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 375, height: 812 } });
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    await page.goto(origin + "/app/activity");
    await revealed(page);
    const list = page.locator(`section[aria-labelledby="activity-title"] ul`).first();
    await list.waitFor();
    const text = await list.innerText();
    for (const shown of [
      "To @bobmensah", "From @tolu", "Paid Ada Obi", "Guaranty Trust Bank · Today", "Paid Fixture Bank ••4321",
      "Bank payment · Today", "Cash out to Opay ••1111", "Your account · Today", "Added USDC from naira", "Transfer · Today",
    ]) {
      assert.ok(text.includes(shown), shown);
    }
    // Incoming and final is green; outgoing carries a minus sign; unfinished ones say where they are.
    const incoming = list.locator("li", { hasText: "From @tolu" });
    assert.match(await incoming.innerText(), /\+25\.00/);
    assert.match(await incoming.locator("[data-activity-amount].text-positive").first().innerText(), /\+25\.00/);
    assert.match(await list.locator("li", { hasText: "To @bobmensah" }).innerText(), /−25\.50/);
    // A bank payment leads with the naira paid out; a stablecoin row keeps its code.
    const named = await list.locator("li", { hasText: "Paid Ada Obi" }).innerText();
    assert.ok(named.includes("In progress") && named.includes("₦15,000.00") && !named.includes("10.25"), named);
    assert.ok((await list.locator("li", { hasText: "Cash out to Opay" }).innerText()).includes("−₦30,000.00"));
    assert.ok(!text.includes("TEST CUSTOMER"), "a cash out never shows the customer's own name as a payee");
    assert.ok((await list.locator("li", { hasText: "Added USDC" }).innerText()).includes("Failed"));
    assert.equal(await page.getByTestId("history-empty").count(), 0);

    state.activityRows = [];
    await page.reload();
    await page.getByTestId("history-empty").waitFor();
    assert.ok((await page.getByTestId("history-empty").innerText()).includes("No transactions yet"));
    assert.ok((await page.getByTestId("history-empty").innerText()).includes("Your transactions will appear here once you start using DeyPay."));

    state.activityRows = null;
    state.activity = 503;
    await page.reload();
    await page.getByText("Transactions aren't loading").waitFor();
    assert.equal(await page.getByTestId("history-empty").count(), 0, "a failed load is never shown as an empty history");
  } finally {
    await browser.close();
  }
});

test("withdrawal details show the exact terms and a self-built explorer link; only unsent ones can be cancelled", async () => {
  const processing = await (await get(`/app/withdrawals/${processingWithdrawal.id}`, signedIn)).text();
  for (const shown of [processingWithdrawal.reference, RECIPIENT, "0.199174", "0.06", "10.259174", "Processing",
    `https://polygonscan.com/tx/${processingWithdrawal.transaction_hash}`]) {
    assert.ok(processing.includes(shown), shown);
  }
  assert.ok(!processing.includes("explorer.invalid"), "provider links are never rendered");
  assert.ok(!processing.includes("Cancel withdrawal"));
  const pending = await (await get(`/app/withdrawals/${pendingWithdrawal.id}`, signedIn)).text();
  assert.ok(pending.includes("Cancel withdrawal") && pending.includes("Pending"));
  for (const id of ["00000000-0000-4000-8000-000000000000", "not-a-uuid"]) {
    assert.equal((await get(`/app/withdrawals/${id}`, signedIn)).status, 404, id);
  }
  assert.equal((await get(`/app/withdrawals/${processingWithdrawal.id}`)).status, 307);
});

test("activity, withdrawal and withdraw pages fit phones and lay out tables only on desktop", async () => {
  state.withdraw = true;
  const browser = await chromium.launch();
  try {
    for (const [width, height, desktop] of [[360, 780, false], [768, 1024, false], [1440, 900, true]]) {
      const context = await browser.newContext({ viewport: { width, height } });
      await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
      const page = await context.newPage();
      for (const path of ["/app/activity", `/app/withdrawals/${processingWithdrawal.id}`, "/app/withdraw"]) {
        await page.goto(origin + path);
        await page.locator("main h1, main h2").first().waitFor();
        await revealed(page);
        const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
        const offenders = await page.evaluate(() =>
          [...document.querySelectorAll("body *")]
            .filter(element => element.getBoundingClientRect().right > window.innerWidth + 0.5)
            .slice(-6)
            .map(element => `${element.tagName.toLowerCase()}[${String(element.className).slice(0, 80)}] ${Math.round(element.getBoundingClientRect().width)}px`),
        );
        assert.ok(overflow <= 0, `no horizontal overflow on ${path} at ${width}px (${overflow}px): ${offenders.join(" | ")}`);
        if (path === "/app/activity") assert.equal(await page.locator("main table:not([hidden])").isVisible(), desktop, `table at ${width}px`);
      }
      await context.close();
    }
  } finally {
    await browser.close();
  }
});

const setupAt = (stage, ready = 0, required = 2, visible = false) => ({
  stage, required_routes: required, ready_routes: ready, addresses_visible: visible, retry_at: null,
});

test("after sign-in, wallet setup progress is accessible from the account overview", async () => {
  state.setup = setupAt("wallet");
  const overview = await get("/app", signedIn);
  assert.equal(overview.status, 200);
  assert.match(await overview.text(), /View wallet setup/);
  // The customer may continue meanwhile; nothing is requested on their behalf.
  assert.equal((await get("/app?setup=later", signedIn)).status, 200);
  const html = await (await get("/app/setup", signedIn)).text();
  for (const shown of ["Creating your account", "Setting up your secure wallet", "Preparing your wallet addresses",
    "Your wallet is ready", 'data-step="wallet" data-state="current"']) {
    assert.ok(html.includes(shown), shown);
  }
  for (const hidden of ["Get an address", "Request address", 'data-step="ready" data-state="done"']) {
    assert.ok(!html.includes(hidden), hidden);
  }
  assert.equal(state.seen.filter(entry => entry.url.includes("deposit-addresses")).length, 0);
});

test("nothing to set up, or a settled setup, never holds the account area", async () => {
  state.setup = setupAt("unavailable", 0, 0);
  assert.equal((await get("/app", signedIn)).status, 200);
  const setup = await get("/app/setup", signedIn);
  assert.equal(setup.status, 307);
  assert.equal(new URL(setup.headers.get("location"), origin).pathname, "/app");
  state.setup = setupAt("ready", 2, 2);
  assert.equal((await get("/app", signedIn)).status, 200);
  state.setup = null;
  assert.equal((await get("/app", signedIn)).status, 200, "an unavailable setup service never blocks the account");
});

test("the setup screen follows confirmed backend progress, then opens the wallet dashboard", async () => {
  state.setup = setupAt("wallet");
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 360, height: 780 } });
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    const answers = [setupAt("addresses", 1), setupAt("retrying", 1), setupAt("ready", 2)];
    const polled = [];
    await page.route("**/api/v1/wallets/setup", async route => {
      const answer = answers[Math.min(polled.length, answers.length - 1)];
      polled.push(answer.stage);
      return route.fulfill({ json: { data: answer } });
    });
    await page.goto(origin + "/app/setup");
    const step = key => page.locator(`[data-step="${key}"]`);
    assert.equal(await step("wallet").getAttribute("data-state"), "current");
    for (const width of [360, 768, 1024, 1440]) {
      await page.setViewportSize({ width, height: 780 });
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      assert.ok(overflow <= 0, `wallet setup overflows at ${width}px`);
    }
    await page.getByText("1 of 2 routes ready").waitFor();
    assert.equal(await step("ready").getAttribute("data-state"), "pending", "never ready early");
    await page.locator('[data-step="addresses"][data-state="retrying"]').waitFor();
    await page.getByRole("heading", { name: "Your wallet is ready" }).waitFor();
    await page.waitForURL(url => new URL(url).pathname === "/app");
    assert.deepEqual(polled.slice(0, 3), ["addresses", "retrying", "ready"]);
  } finally {
    await browser.close();
  }
});

// Real-browser checks of the shared new-password fields. Only the HTTP answers
// are fixtures; the checklist, gating and request body are the production page.
async function passwordRuleStates(page) {
  return Object.fromEntries(
    await page.locator("[data-rule]").evaluateAll(items => items.map(item => [item.dataset.rule, item.dataset.met === "true"])),
  );
}
const noneMet = { length: false, upper: false, lower: false, digit: false, special: false };

test("the reset page validates a new password live and submits it exactly as typed", async () => {
  const browser = await chromium.launch();
  try {
    for (const [width, height] of [[360, 780], [1440, 900]]) {
      const context = await browser.newContext({ viewport: { width, height } });
      await context.grantPermissions(["clipboard-read", "clipboard-write"], { origin });
      const page = await context.newPage();
      const sent = [];
      await page.route("**/api/v1/auth/reset-password", async route => {
        sent.push(JSON.parse(route.request().postData()));
        await route.fulfill({ json: { data: {} } });
      });
      await page.goto(origin + "/reset-password#link-token");
      const password = page.getByLabel("New password", { exact: true });
      const confirmation = page.getByLabel("Confirm new password", { exact: true });
      const submit = page.getByRole("button", { name: "Reset password" });
      await password.waitFor();
      assert.deepEqual(await passwordRuleStates(page), noneMet);
      assert.ok(await submit.isDisabled(), "submit starts disabled");
      // The checklist is part of the password's accessible description.
      const described = (await password.getAttribute("aria-describedby")).split(" ");
      assert.ok(await page.evaluate(ids => ids.some(id => document.getElementById(id)?.querySelector("[data-rule]")), described));

      // Typing turns each requirement green as it is met.
      await password.pressSequentially("aB3");
      assert.deepEqual(await passwordRuleStates(page), { length: false, upper: true, lower: true, digit: true, special: false });
      await password.pressSequentially("!xyz9");
      assert.ok(Object.values(await passwordRuleStates(page)).every(Boolean), "all requirements met at 8 characters");
      // Deleting returns a requirement to neutral.
      await password.press("Backspace");
      assert.equal((await passwordRuleStates(page)).length, false);
      for (let i = 0; i < 4; i++) await password.press("Backspace");
      assert.equal((await passwordRuleStates(page)).special, false);

      // Pasting from the clipboard is accepted and never truncated.
      const tooLong = `Aa1!${"x".repeat(125)}`;
      await password.fill("");
      await page.evaluate(text => navigator.clipboard.writeText(text), tooLong);
      await password.focus();
      await page.keyboard.press("ControlOrMeta+V");
      assert.equal(await password.inputValue(), tooLong);
      assert.equal((await passwordRuleStates(page)).length, false);
      assert.match(await page.getByTestId("password-too-long").innerText(), /129 characters.*no more than 128/);
      assert.ok(await submit.isDisabled(), "submit stays disabled above the maximum");

      // A password-manager style fill; leading and trailing spaces are kept.
      const chosen = " Strong#Pass9 ";
      await password.fill(chosen);
      assert.ok(Object.values(await passwordRuleStates(page)).every(Boolean));
      assert.equal(await page.getByTestId("password-too-long").count(), 0);
      assert.ok(await submit.isDisabled(), "submit waits for the confirmation");

      // A mismatch is reported as soon as it is typed.
      await confirmation.pressSequentially(" Sx");
      await page.getByText("The passwords don't match.").waitFor();
      await confirmation.fill(chosen);
      assert.equal(await page.getByText("The passwords don't match.").count(), 0);
      assert.ok(await submit.isEnabled());

      // The visibility toggle shows the password without changing it.
      await page.getByRole("button", { name: "Show password" }).first().click();
      assert.equal(await password.getAttribute("type"), "text");
      assert.equal(await password.inputValue(), chosen);

      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      assert.ok(overflow <= 0, `no horizontal overflow at ${width}px`);
      await submit.click();
      await page.getByText("Password updated").waitFor();
      assert.deepEqual(sent, [{ token: "link-token", password: chosen }]);
      await context.close();
    }
  } finally {
    await browser.close();
  }
});

test("registration gates account creation on the password requirements and reports unavailability", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 } });
    // The phone introduction has been seen; it is covered by its own test.
    await context.addCookies([{ name: "deypay_intro", value: "seen", domain: "127.0.0.1", path: "/" }]);
    const page = await context.newPage();
    const sent = [];
    await page.route("**/api/v1/usernames/availability**", route => route.fulfill({ json: { data: { available: true } } }));
    await page.route("**/api/v1/auth/register", async route => {
      sent.push(JSON.parse(route.request().postData()));
      if (sent.length === 1) return route.fulfill({ status: 503, json: { error: { code: "SERVICE_UNAVAILABLE" } } });
      return route.fulfill({ status: 202, json: { data: {} } });
    });
    await page.goto(origin + "/register");
    await page.getByLabel("First name").fill("Ada");
    await page.getByLabel("Last name").fill("Okafor");
    await page.getByRole("button", { name: "Continue" }).click();
    await page.getByLabel("Email address").fill("ada@example.test");
    await page.getByLabel("Mobile number").fill("+234 801 234 5678");
    await page.getByRole("button", { name: "Continue" }).click();
    await page.getByLabel("Username").fill("adaokafor");
    const create = page.getByRole("button", { name: "Create account" });
    const password = page.getByLabel("Password", { exact: true });
    await password.waitFor();
    assert.deepEqual(await passwordRuleStates(page), noneMet);
    assert.ok(await create.isDisabled());
    await password.pressSequentially("Naira€9x");
    assert.ok(Object.values(await passwordRuleStates(page)).every(Boolean));
    assert.ok(await create.isDisabled(), "disabled until the confirmation matches");
    const confirmation = page.getByLabel("Confirm password", { exact: true });
    await confirmation.pressSequentially("Naira€9y");
    await page.getByText("The passwords don't match.").waitFor();
    await confirmation.fill("Naira€9x");
    assert.ok(await create.isEnabled());
    // Clickwrap: no legal checkboxes; the notice links both documents beside the button.
    assert.equal(await page.getByRole("checkbox").count(), 0);
    await page.getByText("By creating an account, you agree to our").waitFor();
    assert.ok(await page.getByRole("link", { name: "Terms and Conditions" }).isVisible());
    assert.ok(await page.getByRole("link", { name: "Privacy Notice" }).isVisible());
    await create.click();
    await page.getByText("Registration is temporarily unavailable").waitFor();
    await create.click();
    await page.getByText("ada@example.test").waitFor();
    assert.equal(sent.length, 2);
    assert.equal(sent[1].password, "Naira€9x");
    assert.equal(sent[1].terms_version, "1.0");
    assert.equal(sent[1].privacy_version, "1.0");
    assert.equal(sent[1].accept_terms, true);
    assert.equal(sent[1].acknowledge_privacy_notice, true);
    assert.ok(!("password_confirmation" in sent[1]), "the confirmation never leaves the browser");
    await context.close();
  } finally {
    await browser.close();
  }
});

// ---------------------------------------------------------------------------
// Batch 2: NGN payments, conversion and saved bank accounts
// ---------------------------------------------------------------------------

/** A signed-in browser whose client-side API calls are answered by `answer` and recorded. */
async function paymentBrowser(answer) {
  const browser = await chromium.launch();
  const context = await browser.newContext();
  await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
  const page = await context.newPage();
  const calls = [];
  await page.route("**/api/v1/**", async route => {
    const req = route.request();
    const url = new URL(req.url());
    // The live sync stream (DEC-061) is not part of the flow under test.
    if (url.pathname === "/api/v1/events") return route.abort();
    const path = url.pathname + url.search;
    const call = { path, method: req.method(), key: await req.headerValue("idempotency-key"), body: req.postDataJSON() };
    calls.push(call);
    return answer(route, call, calls);
  });
  return { browser, page, calls };
}

const bankQuote = {
  quote_id: "9f4c7152-6e80-4fa1-b23d-4e5f60718293", challenge_id: "a05d8263-7f91-40b2-834e-5f6071829304",
  operation_type: "bank_payment", expires_at: "2030-01-01T00:05:00Z", verification_method: "confirmation",
  terms: {
    source: bankOrder.source, destination: bankOrder.destination, exact_output: false, rate: "1500.00",
    fee: bankOrder.fee, provider_fee: "0.000000", execution_cost: "0.200000", total_debit: "10.250000",
    beneficiary: { id: otherAccount.id, bank_code: "000013", bank_name: "Guaranty Trust Bank", account_number_masked: "******6789", account_name: "CHIDI OBI" },
  },
};

/** Pay: the amount first (in the stablecoin for "You send"), then the recipient, then the quote. */
async function payTo(page, recipient, label, amount) {
  if (label === "You send") {
    await page.getByRole("radiogroup", { name: "Enter the amount in" }).getByRole("radio", { name: "USDC" }).click();
  }
  await page.getByLabel(label, { exact: true }).fill(amount);
  await page.getByRole("button", { name: "Choose recipient" }).click();
  await page.getByRole("radio", { name: recipient }).click();
}

test("Pay Anyone confirms the quoted fee and recipient and retries an uncertain payment with its original key", async () => {
  const proof = "c".repeat(64);
  const { browser, page, calls } = await paymentBrowser((route, call, all) => {
    if (call.path === "/api/v1/payments/bank/quotes") return route.fulfill({ status: 201, json: { data: bankQuote } });
    if (call.path === `/api/v1/withdrawals/authorizations/${bankQuote.challenge_id}/confirm`) {
      return route.fulfill({ json: { data: { authorization_token: proof, expires_at: "2030-01-01T00:02:00Z" } } });
    }
    if (call.path === "/api/v1/payments/bank") {
      if (all.filter(c => c.path === call.path).length === 1) return route.abort("connectionreset");
      return route.fulfill({ status: 202, headers: { "Idempotency-Replayed": "true" }, json: { data: bankOrder } });
    }
    return route.abort();
  });
  try {
    await page.goto(origin + "/app/pay-anyone");
    await payTo(page, /CHIDI OBI/, "You send", "10");
    await page.getByRole("button", { name: "Review payment" }).click();
    await page.getByRole("heading", { name: "Check and confirm" }).waitFor();
    const review = await page.locator("dl").innerText();
    for (const shown of ["CHIDI OBI", "******6789", "0.05 USDC", "(0.5%)", "10.25 USDC", "15,000.00 NGN", "0.20 USDC"]) {
      assert.ok(review.includes(shown), shown);
    }
    // No approved logo for this code, so the confirmation shows the default bank icon.
    assert.equal(await page.getByTestId("quote-recipient").locator("[data-bank-logo]").getAttribute("data-bank-logo"), "default");
    await page.getByRole("button", { name: "Confirm payment" }).click();
    await page.getByLabel("PIN", { exact: true }).fill("4829");
    await page.getByRole("button", { name: "Retry payment" }).waitFor();
    assert.ok(await page.getByRole("button", { name: "Edit" }).isDisabled());
    await page.getByRole("button", { name: "Retry payment" }).click();
    await page.waitForURL(`**/app/orders/bank_payment/${bankOrder.id}`);
    await page.getByText(bankOrder.reference).waitFor();
    assert.deepEqual(calls.map(c => [c.method, c.path]), [
      ["POST", "/api/v1/payments/bank/quotes"],
      ["POST", `/api/v1/withdrawals/authorizations/${bankQuote.challenge_id}/confirm`],
      ["POST", "/api/v1/payments/bank"], ["POST", "/api/v1/payments/bank"],
    ]);
    assert.deepEqual(calls[0].body, {
      funding_asset: "USDC", network: "base-fixture", beneficiary_id: otherAccount.id, destination_currency: "NGN",
      source_amount: "10",
    });
    assert.match(calls[2].key, /^[A-Za-z0-9_.:-]{8,128}$/);
    assert.deepEqual(calls[2].body, { quote_id: bankQuote.quote_id, authorization_token: proof });
    assert.deepEqual(calls[3], calls[2]);
  } finally {
    await browser.close();
  }
});

test("a payment asks for the transaction PIN, can create one on the spot, and can be cancelled", async () => {
  const proof = "d".repeat(64);
  let confirms = 0;
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path === "/api/v1/payments/bank/quotes") return route.fulfill({ status: 201, json: { data: bankQuote } });
    if (call.path === `/api/v1/withdrawals/authorizations/${bankQuote.challenge_id}/confirm`) {
      confirms += 1;
      if (confirms === 1) {
        return route.fulfill({ status: 409, json: { error: { code: "TRANSACTION_PIN_NOT_SET", message: "Create a transaction PIN to continue", details: {} } } });
      }
      if (call.body.pin !== "5930") {
        return route.fulfill({ status: 422, json: { error: { code: "TRANSACTION_PIN_INCORRECT", message: "Incorrect PIN", details: { attempts_remaining: 4 } } } });
      }
      return route.fulfill({ json: { data: { authorization_token: proof, expires_at: "2030-01-01T00:02:00Z" } } });
    }
    if (call.path === "/api/v1/auth/transaction-pin") return route.fulfill({ json: { data: { configured: true } } });
    if (call.path === "/api/v1/payments/bank") return route.fulfill({ status: 202, json: { data: bankOrder } });
    return route.abort();
  });
  try {
    await page.goto(origin + "/app/pay-anyone");
    await payTo(page, /CHIDI OBI/, "You send", "10");
    await page.getByRole("button", { name: "Review payment" }).click();
    await page.getByRole("heading", { name: "Check and confirm" }).waitFor();

    // Closing the prompt sends nothing and leaves the review as it was.
    await page.getByRole("button", { name: "Confirm payment" }).click();
    await page.getByRole("dialog", { name: "Enter your PIN" }).waitFor();
    await page.getByRole("button", { name: "Cancel" }).click();
    await page.getByRole("dialog").waitFor({ state: "detached" });
    assert.equal(confirms, 0);
    assert.ok(await page.getByRole("button", { name: "Confirm payment" }).isEnabled());

    // No PIN yet: create one right here (repeats and sequences are refused), then continue.
    await page.getByRole("button", { name: "Confirm payment" }).click();
    await page.getByLabel("PIN", { exact: true }).fill("5930");
    await page.getByRole("dialog", { name: "Create your PIN" }).waitFor();
    await page.getByLabel("New PIN", { exact: true }).fill("1234");
    await page.getByText("Avoid repeats and sequences").waitFor();
    await page.getByLabel("New PIN", { exact: true }).fill("5930");
    await page.getByLabel("Repeat PIN", { exact: true }).fill("5930");
    await page.waitForURL(`**/app/orders/bank_payment/${bankOrder.id}`);
    const pinCalls = calls.filter(c => c.path === "/api/v1/auth/transaction-pin");
    assert.deepEqual(pinCalls.map(c => c.body), [{ pin: "5930" }]);
    const confirmBodies = calls.filter(c => c.path.endsWith("/confirm")).map(c => c.body);
    assert.deepEqual(confirmBodies, [{ confirm: true, pin: "5930" }, { confirm: true, pin: "5930" }]);
  } finally {
    await browser.close();
  }
});

test("a wrong transaction PIN says how many tries are left and keeps the prompt open", async () => {
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path === "/api/v1/payments/bank/quotes") return route.fulfill({ status: 201, json: { data: bankQuote } });
    if (call.path.endsWith("/confirm")) {
      return route.fulfill({ status: 422, json: { error: { code: "TRANSACTION_PIN_INCORRECT", message: "Incorrect PIN", details: { attempts_remaining: 2 } } } });
    }
    return route.abort();
  });
  try {
    await page.goto(origin + "/app/pay-anyone");
    await payTo(page, /CHIDI OBI/, "You send", "10");
    await page.getByRole("button", { name: "Review payment" }).click();
    await page.getByRole("button", { name: "Confirm payment" }).click();
    await page.getByLabel("PIN", { exact: true }).fill("1111");
    await page.getByText("Incorrect PIN. 2 tries left.").waitFor();
    assert.equal(await page.getByLabel("PIN", { exact: true }).inputValue(), "");
    assert.equal(await page.getByRole("link", { name: "Forgot PIN?" }).getAttribute("href"), "/app/profile/transaction-pin");
    assert.equal(calls.filter(c => c.path === "/api/v1/payments/bank").length, 0);
  } finally {
    await browser.close();
  }
});

test("Pay takes the amount first in naira and keeps it while a new recipient is verified for this payment only; nothing is deleted", async () => {
  const proof = "e".repeat(64);
  const lookupId = "d38fb596-ac24-43e5-b671-829304152637";
  const newAccount = {
    ...otherAccount, id: "8e3b6a41-5d7f-4e9a-b12c-3d4e5f607182", account_number_masked: "******4321", account_name: "EMEKA NWOSU",
  };
  const quote = { ...bankQuote, terms: { ...bankQuote.terms, beneficiary: { ...bankQuote.terms.beneficiary, id: newAccount.id, account_name: "EMEKA NWOSU", account_number_masked: "******4321" } } };
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path === "/api/v1/banks?country=NG") return route.fulfill({ json: { data: [{ code: "000013", name: "Guaranty Trust Bank" }] } });
    if (call.path === "/api/v1/banks/resolve-account") {
      return route.fulfill({ json: { data: { lookup_id: lookupId, bank_code: "000013", bank_name: "Guaranty Trust Bank",
        account_number_masked: "******4321", account_name: "EMEKA NWOSU", verification_status: "verified" } } });
    }
    // The server records the account as verified for payment, not saved.
    if (call.path === "/api/v1/beneficiaries" && call.method === "POST") {
      return route.fulfill({ status: 201, json: { data: { ...newAccount, saved: call.body.save !== false } } });
    }
    if (call.path === "/api/v1/payments/bank/quotes") return route.fulfill({ status: 201, json: { data: quote } });
    if (call.path.endsWith("/confirm")) return route.fulfill({ json: { data: { authorization_token: proof, expires_at: "2030-01-01T00:02:00Z" } } });
    if (call.path === "/api/v1/payments/bank") return route.fulfill({ status: 202, json: { data: bankOrder } });
    return route.abort();
  });
  try {
    await page.goto(origin + "/app/pay-anyone");
    // Naira is the default, and the amount comes before any recipient.
    const denomination = page.getByRole("radiogroup", { name: "Enter the amount in" });
    assert.equal(await denomination.getByRole("radio", { name: "Naira (NGN)" }).getAttribute("aria-checked"), "true");
    assert.equal(await page.getByTestId("payee").count(), 0);
    const amountLabel = () => page.locator("label").filter({ hasText: /^(They receive|You send)$/ }).first().innerText();
    assert.equal(await amountLabel(), "They receive");
    await denomination.getByRole("radio", { name: "USDC" }).click();
    assert.equal(await amountLabel(), "You send");
    await denomination.getByRole("radio", { name: "Naira (NGN)" }).click();
    assert.ok(await page.getByRole("button", { name: "Choose recipient" }).isDisabled());
    await page.getByLabel("They receive", { exact: true }).fill("15000");
    await page.getByRole("button", { name: "Choose recipient" }).click();
    await page.getByText("15,000.00").first().waitFor();
    assert.equal(calls.filter(c => c.path === "/api/v1/payments/bank/quotes").length, 0, "no quote before the recipient is confirmed");

    // A new recipient is verified with the bank on the spot and used for this payment only.
    await page.getByRole("button", { name: "New recipient" }).click();
    await page.getByRole("radio", { name: "Guaranty Trust Bank", exact: true }).click();
    await page.getByLabel("Account number").fill("0987654321");
    assert.equal(await page.getByTestId("verified-name").innerText(), "EMEKA NWOSU");
    await page.getByLabel("Save to my bank accounts for next time").uncheck();
    await page.getByRole("button", { name: "Use this account" }).click();
    const chosen = page.getByRole("radio", { name: /EMEKA NWOSU/ });
    assert.equal(await chosen.getAttribute("aria-checked"), "true");
    assert.ok((await chosen.innerText()).includes("This payment only"));
    // The amount entered first is kept and quoted for this recipient.
    assert.equal(await page.getByLabel("They receive", { exact: true }).inputValue(), "15000");

    await page.getByRole("button", { name: "Review payment" }).click();
    await page.getByRole("heading", { name: "Check and confirm" }).waitFor();
    assert.ok((await page.locator("dl").innerText()).includes("EMEKA NWOSU"));
    await page.getByRole("button", { name: "Confirm payment" }).click();
    await page.getByLabel("PIN", { exact: true }).fill("4829");
    await page.waitForURL(`**/app/orders/bank_payment/${bankOrder.id}`);

    const quoteCalls = calls.filter(c => c.path === "/api/v1/payments/bank/quotes");
    assert.ok(quoteCalls.length >= 1);
    assert.deepEqual(quoteCalls[0].body, {
      funding_asset: "USDC", network: "base-fixture", beneficiary_id: newAccount.id, destination_currency: "NGN", receive_amount: "15000",
    });
    assert.deepEqual(calls.find(c => c.path === "/api/v1/beneficiaries").body, { type: "bank", lookup_id: lookupId, holder_type: "individual", save: false });
    assert.equal(calls.filter(c => c.method === "DELETE").length, 0, "the server never lists a one-time recipient, so nothing is deleted");
  } finally {
    await browser.close();
  }
});

test("paying a saved recipient never removes it; the amount stays while saved accounts are searched on Pay and on the accounts page", async () => {
  const extra = ["TUNDE BAKARE", "NGOZI EZE", "FOLAKE ADEYEMI"].map((name, i) => ({
    ...otherAccount, id: `9f4c7152-6e80-4fa1-b23d-4e5f6071829${i}`, account_name: name, account_number_masked: `******55${i}${i}`,
  }));
  state.extraBeneficiaries = extra;
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path === "/api/v1/payments/bank/quotes") return route.fulfill({ status: 201, json: { data: bankQuote } });
    if (call.path.endsWith("/confirm")) return route.fulfill({ json: { data: { authorization_token: "f".repeat(64), expires_at: "2030-01-01T00:02:00Z" } } });
    if (call.path === "/api/v1/payments/bank") return route.fulfill({ status: 202, json: { data: bankOrder } });
    return route.abort();
  });
  try {
    await page.goto(origin + "/app/pay-anyone");
    await page.getByLabel("They receive", { exact: true }).fill("15000");
    await page.getByRole("button", { name: "Choose recipient" }).click();
    const search = page.getByRole("searchbox", { name: "Search saved bank accounts" });
    await search.fill("ngozi");
    assert.deepEqual((await page.getByTestId("payee").allInnerTexts()).map(t => t.split("\n")[0]), ["NGOZI EZE"]);
    await page.getByRole("radio", { name: /NGOZI EZE/ }).click();
    assert.equal(await page.getByLabel("They receive", { exact: true }).inputValue(), "15000");

    // Changing the recipient keeps the amount; the chosen account stays visible while searching.
    await page.getByRole("button", { name: "Change" }).click();
    await page.getByRole("searchbox", { name: "Search saved bank accounts" }).fill("5511");
    await page.getByRole("radio", { name: /FOLAKE ADEYEMI/ }).waitFor({ state: "detached" });
    assert.equal(await page.getByRole("radio", { name: /NGOZI EZE/ }).getAttribute("aria-checked"), "true");
    await page.getByRole("radio", { name: /NGOZI EZE/ }).click();
    assert.equal(await page.getByLabel("They receive", { exact: true }).inputValue(), "15000");
    await page.getByRole("button", { name: "Review payment" }).click();
    await page.getByRole("button", { name: "Confirm payment" }).click();
    await page.getByLabel("PIN", { exact: true }).fill("4829");
    await page.waitForURL(`**/app/orders/bank_payment/${bankOrder.id}`);
    const quoteCall = calls.find(c => c.path === "/api/v1/payments/bank/quotes");
    assert.equal(quoteCall.body.beneficiary_id, extra[1].id);
    assert.equal(quoteCall.body.receive_amount, "15000");
    assert.equal(calls.filter(c => c.method === "DELETE").length, 0, "a saved recipient is never removed by paying it");

    await page.goto(origin + "/app/beneficiaries");
    await page.getByRole("searchbox", { name: "Search saved bank accounts" }).fill("zz-nobody");
    await page.getByText("No saved account matches").waitFor();
    await page.getByRole("searchbox", { name: "Search saved bank accounts" }).fill("tunde");
    await page.getByText("TUNDE BAKARE").waitFor();
    assert.equal(await page.getByText("CHIDI OBI").count(), 0);
  } finally {
    await browser.close();
  }
});

test("security sessions keep their details readable at 320px; PIN and password have their own screens", async () => {
  const session = (id, current, device) => ({
    session_id: id, is_current: current, remembered: false, device,
    created_at: "2026-12-15T22:40:00Z", last_active_at: "2026-12-15T22:49:00Z", expires_at: "2026-12-15T23:04:00Z",
  });
  const { browser, page } = await paymentBrowser((route, call) => {
    if (call.path === "/api/v1/auth/sessions") {
      return route.fulfill({ json: { data: [session("a", true, "Chrome on Android"), session("b", false, "Safari on iPhone 15 Pro Max")] } });
    }
    if (call.path === "/api/v1/auth/activity") return route.fulfill({ json: { data: [] } });
    return route.abort();
  });
  try {
    await page.setViewportSize({ width: 320, height: 720 });
    await page.goto(origin + "/app/security");
    const rows = page.locator("[data-session]");
    await rows.first().waitFor();
    for (const row of await rows.all()) {
      const width = await row.locator("dl").evaluate(element => element.getBoundingClientRect().width);
      assert.ok(width >= 180, `session details are ${width}px wide`);
    }
    assert.ok((await rows.first().innerText()).includes("Last active"));
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth), 0);
    assert.equal(await page.getByRole("link", { name: /Transaction PIN/ }).getAttribute("href"), "/app/profile/transaction-pin");
    assert.equal(await page.getByRole("link", { name: /^Password/ }).getAttribute("href"), "/app/security/password");
    assert.equal(await page.locator("#transaction-pin").count(), 1, "older #transaction-pin links still land on the PIN row");
    await page.goto(origin + "/app/profile");
    assert.equal(await page.getByRole("link", { name: "Transaction PIN" }).getAttribute("href"), "/app/profile/transaction-pin");
  } finally {
    await browser.close();
  }
});

test("changing the password goes step by step and returns to the first step when the current one is wrong", async () => {
  let attempts = 0;
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path === "/api/v1/auth/password") {
      attempts += 1;
      if (attempts === 1) {
        return route.fulfill({ status: 422, json: { error: { code: "VALIDATION_ERROR", message: "Refused", details: { reason: "current_password_incorrect" } } } });
      }
      return route.fulfill({ status: 200, json: { data: { changed: true } } });
    }
    return route.abort();
  });
  try {
    await page.goto(origin + "/app/security/password");
    const next = page.getByRole("button", { name: "Continue" });
    assert.ok(await next.isDisabled());
    await page.getByLabel("Current password").fill("wrong-password-1");
    await next.click();
    await page.getByRole("heading", { name: "Choose a new password" }).waitFor();
    await page.getByLabel("New password", { exact: true }).fill("Correct-Horse-Battery-9");
    await page.getByLabel("Confirm new password").fill("Correct-Horse-Battery-9");
    await page.getByRole("button", { name: "Change password" }).click();
    await page.getByText("That isn't your current password.").waitFor();
    await page.getByLabel("Current password").fill("right-password-1");
    await page.getByRole("button", { name: "Continue" }).click();
    // The new password was kept while the current one was corrected.
    assert.equal(await page.getByLabel("New password", { exact: true }).inputValue(), "Correct-Horse-Battery-9");
    await page.getByRole("button", { name: "Change password" }).click();
    await page.getByRole("heading", { name: "Password changed" }).waitFor();
    const bodies = calls.filter(c => c.path === "/api/v1/auth/password").map(c => c.body);
    assert.deepEqual(bodies, [
      { current_password: "wrong-password-1", new_password: "Correct-Horse-Battery-9" },
      { current_password: "right-password-1", new_password: "Correct-Horse-Battery-9" },
    ]);
  } finally {
    await browser.close();
  }
});

test("manual verification turns a PNG into a JPEG under the limit and keeps every field when the server refuses one", async () => {
  const status = {
    kyc_case_id: null, status: "not_started", financial_access_enabled: false, session_url: null, session_expires_at: null,
    manual: { eligible: true, document_types: ["NATIONAL_ID_CARD", "INTERNATIONAL_PASSPORT"], reason: null }, can_start: false, updated_at: null,
  };
  let submissions = 0;
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path === "/api/v1/kyc/status") return route.fulfill({ json: { data: status } });
    if (call.path === "/api/v1/kyc/manual") {
      submissions += 1;
      return route.fulfill({ status: 422, json: { error: { code: "INVALID_MANUAL_KYC", message: "Check", details: { field: "selfie" } } } });
    }
    return route.abort();
  });
  try {
    await page.goto(origin + "/app/verification");
    await page.getByLabel("Legal name").waitFor();
    // Document names and countries read as words, never codes.
    assert.ok(await page.getByRole("radio", { name: "International passport" }).isVisible());
    assert.equal(await page.getByLabel("Country of residence").inputValue(), "NG");
    assert.ok((await page.getByLabel("Country of residence").innerText()).includes("Nigeria"));

    // A large PNG, drawn in the browser so the test needs no image files.
    const png = await page.evaluate(async () => {
      const canvas = document.createElement("canvas");
      canvas.width = 3000;
      canvas.height = 2000;
      const context = canvas.getContext("2d");
      for (let x = 0; x < 3000; x += 50) {
        context.fillStyle = `hsl(${x % 360} 70% 50%)`;
        context.fillRect(x, 0, 50, 2000);
      }
      const blob = await new Promise(resolve => canvas.toBlob(resolve, "image/png"));
      return [...new Uint8Array(await blob.arrayBuffer())];
    });
    const file = name => ({ name, mimeType: "image/png", buffer: Buffer.from(png) });
    await page.getByLabel("Document photo: choose a photo").setInputFiles(file("id.png"));
    await page.getByTestId("document-photo-size").waitFor();
    await page.getByLabel("Selfie: choose a photo").setInputFiles(file("me.png"));
    await page.getByTestId("selfie-photo-size").waitFor();

    await page.getByRole("button", { name: "Submit for review" }).click();
    assert.equal(submissions, 0, "incomplete details are caught before anything is sent");
    await page.getByLabel("Legal name").fill("Ada Okafor");
    await page.getByLabel("Date of birth").fill("1990-05-01");
    await page.getByLabel("Residential address").fill("12 Marina, Lagos Island");
    await page.getByRole("radio", { name: "International passport" }).click();
    await page.getByRole("button", { name: "Submit for review" }).click();
    await page.getByText("We couldn't read the selfie.").waitFor();

    const body = calls.find(c => c.path === "/api/v1/kyc/manual").body;
    assert.deepEqual(
      { ...body, document: undefined, selfie: undefined },
      { legal_name: "Ada Okafor", date_of_birth: "1990-05-01", residential_address: "12 Marina, Lagos Island", country: "NG",
        document_type: "INTERNATIONAL_PASSPORT", document: undefined, selfie: undefined },
    );
    for (const photo of [body.document, body.selfie]) {
      const bytes = Buffer.from(photo, "base64");
      assert.deepEqual([...bytes.subarray(0, 3)], [0xff, 0xd8, 0xff], "sent as a JPEG");
      assert.ok(bytes.length <= 520 * 1024, `photo is ${bytes.length} bytes`);
    }
    // Nothing entered is lost to the refusal.
    assert.equal(await page.getByLabel("Legal name").inputValue(), "Ada Okafor");
    assert.equal(await page.getByLabel("Residential address").inputValue(), "12 Marina, Lagos Island");
    assert.equal(await page.getByTestId("document-photo-size").count(), 1);
  } finally {
    await browser.close();
  }
});

test("opening the scanner from Payments loads a document whose policy allows the camera", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 } });
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    await page.goto(origin + "/app/payments");
    const allowed = () => page.evaluate(() => (document.permissionsPolicy ?? document.featurePolicy)?.allowsFeature("camera") ?? null);
    const before = await allowed();
    // Chromium reports the document's policy; where it can't, the response header is the evidence.
    if (before !== null) assert.equal(before, false, "other screens keep the camera off");
    const scanner = page.waitForResponse(response => new URL(response.url()).pathname === "/app/scan" && response.request().isNavigationRequest());
    await page.getByRole("link", { name: "Scan to pay" }).click();
    const response = await scanner;
    assert.match(response.headers()["permissions-policy"] ?? "", /camera=\(self\)/);
    await page.getByRole("button", { name: /Scan with camera/ }).waitFor();
    if (before !== null) assert.equal(await allowed(), true, "the scanner's own document allows the camera");
  } finally {
    await browser.close();
  }
});

test("Add Money needs no confirmation and shows the exact transfer details", async () => {
  const quote = {
    ...bankQuote, operation_type: "onramp", challenge_id: null, verification_method: "none",
    terms: { ...bankQuote.terms, source: onrampOrder.source, destination: onrampOrder.destination, beneficiary: null,
      execution_cost: "0.000000", total_debit: "0.000000" },
  };
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path === "/api/v1/onramp/quotes") return route.fulfill({ status: 201, json: { data: quote } });
    if (call.path === "/api/v1/onramp/orders") return route.fulfill({ status: 201, json: { data: onrampOrder } });
    return route.abort();
  });
  try {
    await page.goto(origin + "/app/add-money");
    await page.getByLabel("You pay", { exact: true }).fill("15000");
    // The quote arrives by itself after typing: no "Get a quote" step.
    await page.getByTestId("quote-countdown").waitFor();
    assert.match(await page.getByTestId("quote-destination").inputValue(), /^\d/);
    await page.getByRole("button", { name: "Continue" }).click();
    await page.getByRole("heading", { name: "Check and confirm" }).waitFor();
    const review = await page.locator("dl").innerText();
    assert.ok(review.includes("0.05 USDC"));
    assert.ok(!review.includes("Network cost"), "an on-ramp debits nothing");
    await page.getByRole("button", { name: "Get payment details" }).click();
    await page.waitForURL(`**/app/orders/onramp/${onrampOrder.id}`);
    assert.equal(await page.getByTestId("pay-account").innerText(), "0123456789");
    assert.match(await page.getByTestId("pay-amount").innerText(), /15,000\.00\s+NGN/);
    assert.deepEqual(calls.map(c => [c.method, c.path]), [["POST", "/api/v1/onramp/quotes"], ["POST", "/api/v1/onramp/orders"]]);
    assert.deepEqual(calls[0].body, { source_currency: "NGN", destination_asset: "USDC", network: "base-fixture", source_amount: "15000" });
    assert.deepEqual(calls[1].body, { quote_id: quote.quote_id });
    assert.match(calls[1].key, /^[A-Za-z0-9_.:-]{8,128}$/);
  } finally {
    await browser.close();
  }
});

test("'I've made the payment' asks DeyPay to check, then shows the verification state without claiming receipt", async () => {
  const declared = {
    declared_at: "2026-12-16T10:00:00Z", confirmation_status: "queued", confirmation_provider_status: null,
    confirmation_answered_at: null, reason: null, last_checked_at: null, delayed: false, under_investigation: false,
    watch_until: null, issue: null,
  };
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path === `/api/v1/onramp/orders/${onrampOrder.id}/payment-declaration`) {
      state.verification = declared;
      return route.fulfill({ status: 202, json: { data: { order_id: onrampOrder.id, declared_at: declared.declared_at, confirmation_status: "queued", replayed: false } } });
    }
    if (call.path === `/api/v1/onramp/orders/${onrampOrder.id}/issues`) {
      state.verification = { ...declared, issue: { case_reference: "SC-0001", status: "open", reported_at: declared.declared_at } };
      return route.fulfill({ status: 201, json: { data: { id: onrampOrder.id, order_id: onrampOrder.id, case_reference: "SC-0001", status: "open", reported_at: declared.declared_at, replayed: false } } });
    }
    return route.abort();
  });
  try {
    await page.goto(origin + `/app/orders/onramp/${onrampOrder.id}`);
    assert.equal(await page.getByRole("button", { name: "Report a payment issue" }).count(), 0, "no issue before the customer says they paid");
    await page.getByTestId("declare-payment").click();
    await page.getByText("Checking your payment").waitFor();
    assert.ok(await page.getByText("We're verifying your bank transfer. You don't need to send the money again.").isVisible());
    assert.equal(await page.getByTestId("declare-payment").count(), 0, "declared once");
    assert.equal(await page.getByTestId("pay-account").innerText(), "0123456789", "the account details stay available");
    // The issue form never asks for secrets and sends only the accepted fields.
    await page.getByRole("button", { name: "Report a payment issue" }).click();
    const form = page.getByTestId("issue-form");
    assert.equal(await form.locator('input[type="password"]').count(), 0);
    assert.doesNotMatch((await form.innerText()).replace(/never ask for[^.]*\./i, ""), /\b(PIN|password|OTP)\b/i);
    await page.getByLabel("When you sent it").fill("2026-12-16T10:30");
    await page.getByLabel("Bank you sent from").fill("GTBank");
    await page.getByRole("button", { name: "Send report" }).click();
    await page.getByText("SC-0001").waitFor();
    const report = calls.find(c => c.path.endsWith("/issues"));
    assert.match(report.key, /^[A-Za-z0-9_.:-]{8,128}$/);
    assert.deepEqual(Object.keys(report.body).sort(), ["amount", "originating_bank", "transferred_at"]);
    assert.equal(report.body.amount, "15000.00");
    const html = await page.content();
    assert.ok(!/Money don land|has been added/.test(html), "nothing claims the money arrived");
  } finally {
    state.verification = null;
    await browser.close();
  }
});

test("a conversion quote is requested without fee fields and shows no DEYPAY fee", async () => {
  const quote = {
    ...bankQuote, operation_type: "conversion",
    terms: { ...bankQuote.terms, beneficiary: null, destination: { currency: "USDT", network: "base-fixture", amount: "4.990000" },
      source: { currency: "USDC", network: "base-fixture", amount: "5.000000" }, rate: "0.998",
      fee: { rate_bps: 0, amount: null, currency: null }, total_debit: "5.200000" },
  };
  const { browser, page, calls } = await paymentBrowser((route, call) =>
    call.path === "/api/v1/fx/quotes" ? route.fulfill({ status: 201, json: { data: quote } }) : route.abort());
  try {
    await page.goto(origin + "/app/convert");
    await page.getByLabel("You convert", { exact: true }).fill("5");
    await page.getByRole("button", { name: "Review conversion" }).click();
    await page.getByRole("heading", { name: "Check and confirm" }).waitFor();
    assert.equal(await page.getByTestId("quote-fee").innerText(), "None");
    assert.deepEqual(calls[0].body, { source_asset: "USDC", destination_asset: "USDT", network: "base-fixture", source_amount: "5" });
    await page.getByRole("button", { name: "Edit" }).click();
    await page.getByRole("button", { name: "Review conversion" }).waitFor();
    assert.equal(calls.length, 1, "nothing is submitted without confirmation");
  } finally {
    await browser.close();
  }
});

test("Cash Out quotes live in both directions: debounced, server-timed, and never a second order while typing", async () => {
  const quotes = [];
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path !== "/api/v1/offramp/quotes") return route.abort();
    quotes.push(call.body);
    // The server's clock is an hour ahead of the device's; 30 seconds remain either way.
    const serverNow = Date.now() + 3_600_000;
    const byReceive = "receive_amount" in call.body;
    const source = byReceive ? "20.000000" : `${call.body.source_amount}.000000`;
    const destination = byReceive ? `${call.body.receive_amount}.00` : "187500.00";
    return route.fulfill({
      status: 201,
      json: {
        data: {
          ...bankQuote, operation_type: "offramp", server_time: new Date(serverNow).toISOString(),
          expires_at: new Date(serverNow + 30_000).toISOString(),
          terms: { ...bankQuote.terms, source: { ...bankOrder.source, amount: source }, destination: { ...bankOrder.destination, amount: destination },
            beneficiary: { ...bankQuote.terms.beneficiary, account_name: "ADA OKAFOR", account_number_masked: "******1234" } },
        },
      },
    });
  });
  try {
    await page.goto(origin + "/app/cash-out");
    assert.equal(await page.getByRole("button", { name: "Get a quote" }).count(), 0, "no separate quote step");
    const review = page.getByRole("button", { name: "Review payment" });
    assert.ok(await review.isDisabled(), "nothing to review before a quote");

    // Several keystrokes become one request for the final amount.
    await page.getByLabel("You send", { exact: true }).pressSequentially("125", { delay: 60 });
    await page.getByTestId("quote-countdown").waitFor();
    assert.deepEqual(quotes.map(body => body.source_amount), ["125"]);
    assert.equal(await page.getByTestId("quote-destination").inputValue(), "187,500");
    assert.match(await page.getByTestId("quote-countdown").innerText(), /^Rate expires in 00:(2\d|30)$/);

    // Typing the amount to receive reverses the direction: the other field is filled only from the quote.
    await page.getByLabel("You receive", { exact: true }).fill("30000");
    await page.waitForFunction(() => document.querySelector('[data-testid="quote-source"]')?.value === "20");
    const last = quotes.at(-1);
    assert.equal(last.receive_amount, "30000");
    assert.ok(!("source_amount" in last), "only the edited side is sent");

    // The countdown ticks on its own, without asking again.
    const before = quotes.length;
    await page.waitForTimeout(2_200);
    assert.equal(quotes.length, before);
    assert.match(await page.getByTestId("quote-countdown").innerText(), /^Rate expires in 00:(1\d|2\d)$/);
    assert.ok(calls.every(call => call.path === "/api/v1/offramp/quotes"), "no order or reservation while typing");
    assert.ok(await review.isEnabled());
  } finally {
    await browser.close();
  }
});

test("Cash Out fits a 320px phone: long account names truncate instead of widening the page", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 320, height: 720 } });
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    for (const path of ["/app/cash-out", "/app/pay-anyone", "/app/add-money", "/app/convert"]) {
      await page.goto(origin + path);
      if (path === "/app/pay-anyone") {
        // Pay lists recipients after the amount.
        await page.getByLabel("They receive", { exact: true }).fill("15000");
        await page.getByRole("button", { name: "Choose recipient" }).click();
        await page.getByTestId("payee").first().waitFor();
      }
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      assert.ok(overflow <= 0, `${path} overflows by ${overflow}px`);
      for (const payee of await page.getByTestId("payee").all()) {
        const box = await payee.boundingBox();
        assert.ok(box && box.x >= 0 && box.x + box.width <= 320.5, `${path} payee row leaves the screen`);
      }
    }
  } finally {
    await browser.close();
  }
});

test("a bank account is verified as soon as it is complete; a stale answer is never shown", async () => {
  const lookups = { "0123456789": "b16e9374-8a02-41c3-945f-607182930415", "0123456788": "c27fa485-9b13-42d4-a560-718293041526" };
  const names = { "0123456789": "STALE NAME", "0123456788": "CHIDI OBI" };
  let releaseFirst;
  const firstHeld = new Promise(resolve => { releaseFirst = resolve; });
  const { browser, page, calls } = await paymentBrowser(async (route, call) => {
    if (call.path === "/api/v1/banks?country=NG") {
      return route.fulfill({ json: { data: [{ code: "000013", name: "Guaranty Trust Bank" }, { code: "090267", name: "Kuda Microfinance Bank" }] } });
    }
    if (call.path === "/api/v1/banks/resolve-account") {
      const number = call.body.account_number;
      if (number === "0123456789") await firstHeld;
      return route.fulfill({ json: { data: { lookup_id: lookups[number], bank_code: call.body.bank_code, bank_name: "Guaranty Trust Bank",
        account_number_masked: "******" + number.slice(-4), account_name: names[number], verification_status: "verified" } } }).catch(() => {});
    }
    if (call.path === "/api/v1/beneficiaries" && call.method === "POST") {
      return route.fulfill({ status: 201, json: { data: otherAccount } });
    }
    return route.abort();
  });
  try {
    await page.goto(origin + "/app/beneficiaries");
    await page.getByRole("button", { name: "Add", exact: true }).click();
    await page.getByRole("radio", { name: "Guaranty Trust Bank", exact: true }).click();
    // Picking a bank closes the list at once; the field shows the bank and the number is next.
    await page.getByRole("dialog", { name: "Choose your bank" }).waitFor({ state: "detached" });
    assert.ok((await page.getByRole("button", { name: /Bank Guaranty Trust Bank/ }).innerText()).includes("Guaranty Trust Bank"));
    await page.waitForFunction(() => document.activeElement?.getAttribute("inputmode") === "numeric");
    assert.ok(await page.getByRole("button", { name: "Save bank account" }).isDisabled(), "nothing unverified can be saved");
    await page.getByLabel("Account number").fill("01234x56789");
    await page.getByTestId("lookup-checking").waitFor();
    // The customer corrects the number while the first lookup is still out.
    await page.getByLabel("Account number").fill("0123456788");
    await page.getByTestId("verified-name").waitFor();
    releaseFirst();
    await delay(300);
    assert.equal(await page.getByTestId("verified-name").innerText(), "CHIDI OBI");
    assert.ok(!(await page.content()).includes("STALE NAME"));
    // Going back to a number already verified in this form doesn't look it up again.
    await page.getByLabel("Account number").fill("012345678");
    await page.getByLabel("Account number").fill("0123456788");
    await page.getByTestId("verified-name").waitFor();
    await page.getByRole("button", { name: "Save bank account" }).click();
    await page.getByRole("button", { name: "Add", exact: true }).waitFor();
    // Back on the list, the new account is shown and marked.
    await page.getByText("Added", { exact: true }).waitFor();
    const lookupsMade = calls.filter(c => c.path === "/api/v1/banks/resolve-account");
    assert.deepEqual(lookupsMade.map(c => c.body), [
      { bank_code: "000013", account_number: "0123456789" }, { bank_code: "000013", account_number: "0123456788" },
    ]);
    const saved = calls.find(c => c.path === "/api/v1/beneficiaries");
    assert.deepEqual(saved.body, { type: "bank", lookup_id: lookups["0123456788"], holder_type: "individual" });
  } finally {
    await browser.close();
  }
});

test("institution codes keep their leading zeros; a logo needs its code and institution; anything else shows the bank icon", async () => {
  // Codes and names as OnSwitch issues them. 000017 is Wema Bank's code: under
  // another institution's name it must not show Wema's logo.
  const banks = [
    { code: "000016", name: "First Bank" },
    { code: "090267", name: "Kuda Microfinance Bank" },
    { code: "000013", name: "Guaranty Trust Bank" },
    { code: "000017", name: "Orokam Microfinance Bank" },
  ];
  const { browser, page } = await paymentBrowser(route => route.fulfill({ json: { data: banks } }));
  try {
    await page.route("**/banks/default.svg", route => route.abort());
    await page.route("**/banks/ng/090267.png", route => route.abort());
    await page.goto(origin + "/app/beneficiaries");
    await page.getByRole("button", { name: "Add", exact: true }).click();
    const option = name => page.getByRole("radiogroup", { name: "Banks" }).getByRole("radio", { name, exact: true }).locator("[data-bank-logo]");
    await option("First Bank").waitFor();
    // The approved logo for exactly this code and institution loads.
    assert.equal(await option("First Bank").getAttribute("data-bank-logo"), "000016");
    const first = option("First Bank").locator("img");
    assert.equal(new URL(await first.evaluate(image => image.src)).pathname, "/banks/ng/000016.png");
    await page.waitForFunction(() => document.querySelector('[data-bank-logo="000016"] img')?.complete);
    assert.ok(await first.evaluate(image => image.naturalWidth > 0), "the First Bank logo is served");
    // A logo that fails to load, no approved logo, and a code under another
    // institution's name all end on the drawn icon; nothing is left broken.
    for (const name of ["Kuda Microfinance Bank", "Guaranty Trust Bank", "Orokam Microfinance Bank"]) {
      await option(name).locator("[data-bank-logo-drawn]").waitFor();
      assert.equal(await option(name).getAttribute("data-bank-logo"), "default", name);
      assert.equal(await option(name).locator("img").count(), 0, `${name}: no broken image is left on screen`);
    }
  } finally {
    await browser.close();
  }
});

test("cash out offers only the customer's own accounts; an unavailable list sends nothing", async () => {
  let html = await (await get("/app/cash-out", signedIn)).text();
  assert.ok(html.includes("ADA OKAFOR"));
  assert.ok(!html.includes("CHIDI OBI"), "a third party's account is never offered for cash out");
  html = visibleMarkup(await (await get("/app/pay-anyone", signedIn)).text());
  // Pay asks for the amount first; recipients (any verified account) are offered after it.
  assert.ok(html.includes("Choose recipient") && !html.includes("CHIDI OBI"));
  state.beneficiaries = 503;
  html = await (await get("/app/cash-out", signedIn)).text();
  assert.ok(html.includes("load your bank accounts right now"));
  assert.ok(!html.includes("Review payment"));
});

test("payment receipts render for their own kind; other kinds and malformed ids are not found", async () => {
  const response = await get(`/app/orders/bank_payment/${bankOrder.id}`, signedIn);
  assert.equal(response.status, 200);
  assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  const html = await response.text();
  for (const shown of [bankOrder.reference, "CHIDI OBI", "0.05", "10.25", "Network cost (at most)", "Bank session ID", bankOrder.bank_session_id]) {
    assert.ok(html.includes(shown), shown);
  }
  // The branded frame: the official logo in the header and the mark as a faint watermark beneath the details.
  assert.match(html, /<section[^>]*data-receipt/);
  assert.match(html, /src="\/brand\/deypay-logo\.png"/);
  const watermark = /<img[^>]*data-receipt-watermark[^>]*>/.exec(html)?.[0] ?? "";
  assert.match(watermark, /src="\/brand\/deypay-mark\.png"/);
  assert.match(watermark, /aria-hidden="true"/);
  assert.match(watermark, /-z-10/);
  assert.match(watermark, /opacity-\[0\.05\]/);
  assert.ok(html.indexOf("data-receipt-watermark") < html.indexOf(bankOrder.reference), "the watermark sits beneath the content");
  for (const path of [
    `/app/orders/conversion/${bankOrder.id}`, `/app/orders/withdrawal/${bankOrder.id}`, "/app/orders/bank_payment/not-an-id",
  ]) {
    assert.equal((await get(path, signedIn)).status, 404, path);
  }
  assert.equal((await get(`/app/orders/bank_payment/${bankOrder.id}`)).status, 307, "a receipt needs a session");
});

test("receipts keep the partner's status apart and never show success or a refund before the credit", async () => {
  let html = await (await get(`/app/orders/conversion/${settlingConversion.id}`, signedIn)).text();
  for (const shown of ["Finalizing", "Awaiting network confirmation", "Payment partner status", "Reported complete"]) {
    assert.ok(html.includes(shown), shown);
  }
  assert.ok(!html.includes("Successful"), "a settling conversion is not successful");
  html = await (await get(`/app/orders/bank_payment/${refundingOrder.id}`, signedIn)).text();
  for (const shown of ["Failed", "Refund expected", "Due back", "Returned to your balance", "Taken from your balance"]) {
    assert.ok(html.includes(shown), shown);
  }
  assert.ok(/data-testid="refund"/.test(html));
  assert.ok(!html.includes("has been returned"), "a funded failure never claims the funds came back");
  assert.ok(!html.includes(">Refunded<"), "nothing is refunded before the deposit pipeline credits it");
  assert.ok(!html.includes("Bank session ID"), "no bank reference is shown when the partner stated none");
});

test("the official DeyPay logo assets are served and used across public and account pages", async () => {
  for (const [path, type] of [
    ["/brand/deypay-logo.png", "image/png"], ["/brand/deypay-mark.png", "image/png"], ["/logo1.png", "image/png"],
    ["/logo2.png", "image/png"], ["/banks/default.svg", "image/svg+xml"],
  ]) {
    const response = await get(path);
    assert.equal(response.status, 200, path);
    assert.match(response.headers.get("content-type") ?? "", new RegExp(type.replace("+", "\\+")), path);
  }
  for (const [path, cookie] of [["/", undefined], ["/login", undefined], ["/app", signedIn]]) {
    const html = await (await get(path, cookie)).text();
    assert.match(html, /src="\/brand\/deypay-logo\.png"/, path);
    assert.ok(!/>DEYPAY<\/span>/.test(html), `${path} has no improvised text logo`);
  }
  const head = await (await get("/")).text();
  assert.match(head, /rel="icon"[^>]*href="\/icon\.png/);
  assert.match(head, /rel="apple-touch-icon"[^>]*href="\/apple-icon\.png/);
});

test("logos keep their proportions and cause no horizontal overflow on a phone", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 360, height: 740 }, deviceScaleFactor: 3 });
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    for (const path of ["/", "/login", "/app", `/app/orders/bank_payment/${bankOrder.id}`]) {
      await page.goto(origin + path);
      const { overflow, offenders } = await page.evaluate(() => ({
        overflow: document.documentElement.scrollWidth - window.innerWidth,
        // The innermost elements crossing the right edge, to name the cause.
        offenders: [...document.querySelectorAll("body *")]
          .filter(element => element.getBoundingClientRect().right > window.innerWidth + 0.5
            && ![...element.children].some(child => child.getBoundingClientRect().right > window.innerWidth + 0.5))
          .slice(0, 6)
          .map(element => `${element.tagName.toLowerCase()}.${String(element.className).slice(0, 80)} "${(element.textContent ?? "").trim().slice(0, 40)}"`)
          .concat((() => {
            // Where the width comes from: the widest elements whose parent is narrower.
            return [...document.querySelectorAll("body *")]
              .map(element => ({ element, width: element.getBoundingClientRect().width }))
              .filter(({ element, width }) => width > window.innerWidth && element.parentElement
                && element.parentElement.getBoundingClientRect().width <= window.innerWidth)
              .slice(0, 4)
              .map(({ element, width }) => `WIDE ${element.tagName.toLowerCase()}.${String(element.className).slice(0, 100)} w=${Math.round(width)} min=${getComputedStyle(element).minWidth}`);
          })()),
      }));
      assert.ok(overflow <= 0, `${page.url()} overflows by ${overflow}px: ${offenders.join(" | ")}`);
      const visible = page.locator('img[src="/brand/deypay-logo.png"]:visible');
      const count = await visible.count();
      // Inside the app the phone bar greets the customer instead of showing the logo.
      const inApp = new URL(page.url()).pathname.startsWith("/app");
      assert.ok(inApp || count > 0, `${path} shows the logo`);
      const logos = [];
      for (let index = 0; index < count; index++) {
        // Logos below the fold are lazy-loaded (next/image without priority), so the load event
        // does not wait for them. Bring each into view, then wait at most 10 s for it to decode;
        // decode() rejects if the image fails, so a broken logo still fails the test.
        const image = visible.nth(index);
        await image.scrollIntoViewIfNeeded();
        logos.push(await image.evaluate(async element => {
          const decoded = await Promise.race([
            element.decode().then(() => true, () => false),
            new Promise(resolve => setTimeout(() => resolve(false), 10_000)),
          ]);
          const box = element.getBoundingClientRect();
          return { ratio: box.width / box.height, loaded: decoded && element.complete && element.naturalWidth > 0 };
        }));
      }
      for (const logo of logos) {
        assert.ok(logo.loaded, `${path} logo loaded`);
        assert.ok(Math.abs(logo.ratio - 904 / 144) < 0.1, `${path} logo ratio ${logo.ratio}`);
      }
    }
  } finally {
    await browser.close();
  }
});

// ---------------------------------------------------------------------------
// Customer UI redesign: install metadata and the phone introduction
// ---------------------------------------------------------------------------

test("the app can be installed with the DeyPay icon and previews its links", async () => {
  const manifest = await (await get("/manifest.webmanifest")).json();
  assert.equal(manifest.name, "DeyPay");
  assert.equal(manifest.start_url, "/app");
  assert.equal(manifest.display, "standalone");
  for (const icon of manifest.icons) {
    const response = await get(icon.src);
    assert.equal(response.status, 200, icon.src);
    assert.match(response.headers.get("content-type") ?? "", /^image\/png/, icon.src);
  }
  assert.ok(manifest.icons.some(icon => icon.purpose === "maskable"));
  const head = await (await get("/")).text();
  assert.match(head, /rel="manifest" href="\/manifest\.webmanifest"/);
  assert.match(head, /property="og:image" content="[^"]*\/opengraph-image\.png/);
  assert.match(head, /name="twitter:card" content="summary_large_image"/);
  assert.equal((await get("/opengraph-image.png")).status, 200);
});

test("the phone introduction shows once, and never covers a sign-in with a destination", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 } });
    const page = await context.newPage();
    await page.goto(origin + "/register");
    const intro = page.getByRole("region", { name: "Welcome to DeyPay" });
    await intro.waitFor();
    assert.ok(!(await page.getByLabel("First name").isVisible()), "the form waits behind the introduction");
    for (let step = 0; step < 3; step++) await intro.getByRole("button", { name: "Continue" }).click();
    await intro.getByRole("button", { name: "Get started" }).click();
    await page.getByLabel("First name").waitFor();
    assert.ok((await context.cookies()).some(cookie => cookie.name === "deypay_intro" && cookie.value === "seen"));
    await page.reload();
    await page.getByLabel("First name").waitFor();
    assert.equal(await intro.count(), 0, "shown only once");

    const fresh = await browser.newContext({ viewport: { width: 390, height: 844 } });
    const direct = await fresh.newPage();
    await direct.goto(origin + "/login?next=%2Fapp%2Fprofile");
    await direct.getByLabel("Email address").waitFor();
    assert.equal(await direct.getByRole("region", { name: "Welcome to DeyPay" }).count(), 0, "never interrupts a destination");
    const overflow = await direct.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
    assert.ok(overflow <= 0, "sign-in fits the phone");
  } finally {
    await browser.close();
  }
});

test("notification pop-ups show during a payment, never block it, leave after three seconds and queue in order", async () => {
  const note = n => ({
    id: `0000000${n}-1f2d-4d6b-a830-8cf41a1e9ad4`, type: "PAYMENT_RECEIVED", category: "payment_activity", tone: "positive",
    title: `Payment ${n}`, body: `Notice number ${n}`, link: null, reference: null, required: false, email_status: null,
    created_at: `2026-12-15T10:00:0${n}Z`, read_at: null,
  });
  let unread = 1;
  const { browser, page, calls } = await paymentBrowser((route, call) => {
    if (call.path === "/api/v1/notifications/summary") return route.fulfill({ json: { data: { unread } } });
    if (call.path === "/api/v1/notifications?limit=10&unread=true") return route.fulfill({ json: { data: [5, 4, 3, 2, 1].map(note) } });
    return route.abort();
  });
  try {
    await page.clock.install();
    await page.goto(origin + "/app/pay-anyone");
    await page.getByLabel("They receive", { exact: true }).waitFor();
    // The first reading is history: it stays in the notification centre and never pops up.
    await page.clock.runFor(30_000);
    for (let i = 0; i < 100 && !calls.some(c => c.path === "/api/v1/notifications/summary"); i++) await delay(50);
    unread = 5;
    await page.clock.runFor(30_000);

    const popups = page.getByRole("region", { name: "New notifications" });
    await popups.getByText("Notice number 4").waitFor();
    const shown = () => popups.getByRole("status").allInnerTexts();
    assert.deepEqual((await shown()).map(text => text.match(/Notice number \d/)[0]), ["Notice number 2", "Notice number 3", "Notice number 4"]);
    assert.equal(await page.getByText("Notice number 1").count(), 0, "history is never replayed");
    assert.equal(await popups.evaluate(el => getComputedStyle(el).pointerEvents), "none", "the stack never blocks the page");
    await page.getByLabel("They receive", { exact: true }).click();

    // Three seconds later the first three leave together and the queued one gets its own turn.
    await page.clock.runFor(3_000);
    await popups.getByText("Notice number 5").waitFor();
    assert.equal(await popups.getByRole("status").count(), 1);
    await popups.getByRole("button", { name: "Dismiss" }).click();
    await popups.waitFor({ state: "detached" });

    // Pop-ups only read: nothing is marked read, so the notification centre keeps every one.
    assert.deepEqual(calls.filter(c => c.method !== "GET"), []);
  } finally {
    await browser.close();
  }
});

// ---------------------------------------------------------------------------
// Customer UI refinement (DEC-054): one header per screen, Deposit, assets, layout
// ---------------------------------------------------------------------------

/** Rendered markup without the scripts that carry the RSC payload. */
const visibleMarkup = html => html.replace(/<script[\s\S]*?<\/script>/g, "");
const count = (text, pattern) => (text.match(pattern) ?? []).length;

test("every account screen but the wallet home has exactly one header, one back control and one title", async () => {
  const screens = [
    "/app/activity", "/app/payments", "/app/payments/send", "/app/deposits", "/app/receive", "/app/add-money",
    "/app/convert", "/app/cash-out", "/app/pay-anyone", "/app/withdraw", "/app/beneficiaries", "/app/profile", "/app/global",
    "/app/profile/transaction-pin", "/app/security/password",
    "/app/security", "/app/preferences", "/app/trade", "/app/trade/predictions", "/app/trade/gift-cards",
    "/app/verification", `/app/orders/bank_payment/${bankOrder.id}`, `/app/payments/${sent.id}`,
    `/app/deposits/${creditedDeposit.id}`,
  ];
  for (const path of screens) {
    const response = await get(path, signedIn);
    assert.equal(response.status, 200, path);
    const html = visibleMarkup(await response.text());
    assert.equal(count(html, /data-app-header/g), 1, `${path}: one shared header`);
    assert.equal(count(html, /aria-label="Back"/g), 1, `${path}: one back control`);
    assert.equal(count(html, /<h1[\s>]/g), 1, `${path}: one title`);
    assert.ok(!html.includes("data-home-bar"), `${path}: the logo bar belongs to the wallet home`);
  }
  const home = visibleMarkup(await (await get("/app", signedIn)).text());
  assert.equal(count(home, /data-app-header/g), 0, "the wallet home keeps its own bar");
  assert.ok(home.includes("data-home-bar"));
  // The home bar greets the customer and offers notifications and support; no logo.
  const bar = home.slice(home.indexOf("data-home-bar"), home.indexOf("</header>", home.indexOf("data-home-bar")));
  assert.match(bar, /Hi, <!-- -->\w+|Hi, \w+/);
  assert.match(bar, /aria-label="Support"/);
  assert.match(bar, /aria-label="Notifications/);
  assert.ok(!/deypay-(logo|mark)/.test(bar), "no logo on the wallet home bar");
});

test("back returns to the previous screen, and to the parent after a direct visit", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 } });
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    // A direct visit (or a reload) has no DeyPay history: back goes to the parent screen.
    await page.goto(origin + "/app/security");
    await page.getByRole("link", { name: "Back" }).click();
    await page.waitForURL(url => new URL(url).pathname === "/app/profile");
    // Inside the app, back retraces the customer's steps.
    await page.goto(origin + "/app");
    await page.locator('nav[aria-label="Account"]').last().getByRole("link", { name: "Payments" }).click();
    await page.waitForURL(url => new URL(url).pathname === "/app/payments");
    await page.getByRole("link", { name: "Bank accounts" }).click();
    await page.waitForURL(url => new URL(url).pathname === "/app/beneficiaries");
    await page.getByRole("link", { name: "Back" }).click();
    await page.waitForURL(url => new URL(url).pathname === "/app/payments");
    await page.getByRole("link", { name: "Back" }).click();
    await page.waitForURL(url => new URL(url).pathname === "/app");
    // The tab bar belongs to the four destinations; steps inside them use the back control.
    assert.ok(await page.locator('nav[aria-label="Account"]').last().isVisible());
    await page.goto(origin + "/app/beneficiaries");
    assert.equal(await page.locator('nav[aria-label="Account"]:visible').count(), 0);
  } finally {
    await browser.close();
  }
});

test("Deposit offers an external wallet, a DeyPay username and naira, each opening its flow", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 } });
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    const page = await context.newPage();
    await page.goto(origin + "/app");
    await page.getByRole("navigation", { name: "Quick actions" }).getByRole("button", { name: "Deposit" }).click();
    const sheet = page.getByRole("dialog", { name: "Deposit" });
    const options = await sheet.getByRole("link").evaluateAll(links => links.map(link => [link.textContent.trim(), link.getAttribute("href")]));
    assert.deepEqual(options.map(([, href]) => href), ["/app/deposits", "/app/receive", "/app/add-money"]);
    assert.ok(options[0][0].startsWith("External Wallet") && options[1][0].startsWith("From a DeyPay User") && options[2][0].startsWith("From Naira"));
    await sheet.getByRole("link", { name: /^From Naira/ }).click();
    await page.waitForURL(url => new URL(url).pathname === "/app/add-money");
    // Five round quick actions sit below the card, in this order (DEC-061).
    await page.goto(origin + "/app");
    const quick = await page.getByRole("navigation", { name: "Quick actions" }).innerText();
    assert.deepEqual(quick.split("\n").map(line => line.trim()).filter(Boolean), ["Deposit", "Send", "Cash Out", "Convert", "Pay"]);
    const actions = page.getByRole("navigation", { name: "Quick actions" });
    assert.equal(await actions.getByRole("link", { name: "Cash Out" }).getAttribute("href"), "/app/cash-out");
    assert.equal(await actions.getByRole("link", { name: "Pay" }).getAttribute("href"), "/app/pay-anyone");
    // Send reaches DeyPay users and external wallets only; banks are Pay and Cash Out.
    await actions.getByRole("button", { name: "Send" }).click();
    const send = page.getByRole("dialog", { name: "Send money" });
    assert.deepEqual(
      await send.getByRole("link").evaluateAll(links => links.map(link => link.getAttribute("href"))),
      ["/app/payments/send", "/app/withdraw"],
    );
    await page.keyboard.press("Escape");
    const card = page.getByRole("region", { name: "Available balance" });
    assert.equal(await card.getByRole("navigation").count(), 0, "no quick actions inside the card");
    assert.equal(await card.getByRole("link", { name: "Transactions" }).getAttribute("href"), "/app/activity");
    // Deposit is offered once, in the quick actions, not again on the card.
    assert.equal(await card.getByRole("button", { name: "Deposit" }).count(), 0);
    // The username can be copied to receive from another DeyPay user.
    await page.goto(origin + "/app/receive");
    assert.equal(await page.getByRole("button", { name: "Copy username" }).count(), 1);
  } finally {
    await browser.close();
  }
});

test("account screens fit every phone width without horizontal overflow", async () => {
  const browser = await chromium.launch();
  try {
    const paths = [
      "/app", "/app/payments", "/app/profile", "/app/security", "/app/beneficiaries", "/app/deposits", "/app/activity",
      "/app/receive", "/app/withdraw", "/app/trade", "/app/global", "/app/cash-out", "/app/pay-anyone", "/app/add-money",
      "/app/convert", `/app/orders/bank_payment/${bankOrder.id}`, `/app/orders/onramp/${onrampOrder.id}`, `/app/payments/${sent.id}`,
    ];
    for (const width of [320, 360, 375, 390, 414, 430]) {
      const context = await browser.newContext({ viewport: { width, height: 800 } });
      await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
      const page = await context.newPage();
      for (const path of paths) {
        await page.goto(origin + path);
        const result = await page.evaluate(() => ({
          overflow: document.documentElement.scrollWidth - window.innerWidth,
          offenders: [...document.querySelectorAll("main *")]
            .filter(element => element.getBoundingClientRect().right > window.innerWidth + 0.5)
            .slice(0, 3)
            .map(element => `${element.tagName.toLowerCase()}.${String(element.className).slice(0, 60)}`),
        }));
        assert.ok(result.overflow <= 0, `${path} at ${width}px overflows by ${result.overflow}px: ${result.offenders.join(" | ")}`);
        // The phone bar's active destination shows its whole label (DEC-057).
        const cut = await page.evaluate(() =>
          [...document.querySelectorAll('nav[aria-label="Account"] a[aria-current="page"] span')]
            .filter(label => label.offsetParent !== null && label.scrollWidth > label.clientWidth + 0.5)
            .map(label => label.textContent),
        );
        assert.deepEqual(cut, [], `${path} at ${width}px cuts the active navigation label`);
      }
      await context.close();
    }
  } finally {
    await browser.close();
  }
});

const AUTH_WIDTHS = [320, 360, 375, 390, 414, 430, 768, 1024, 1440];
const introSeen = { name: "deypay_intro", value: "seen", domain: "127.0.0.1", path: "/" };
const overlay = page => page.locator('[data-loading-overlay="visible"]');

test("sign-in and registration are composed for every width without overflow", async () => {
  const browser = await chromium.launch();
  try {
    for (const width of AUTH_WIDTHS) {
      const context = await browser.newContext({ viewport: { width, height: width < 768 ? 740 : 900 } });
      await context.addCookies([introSeen]);
      const page = await context.newPage();
      for (const path of ["/login", "/register"]) {
        await page.goto(origin + path);
        await page.locator("main h1").first().waitFor();
        const layout = await page.evaluate(() => {
          const main = document.querySelector("main").getBoundingClientRect();
          const panel = document.querySelector("aside");
          return {
            overflow: document.documentElement.scrollWidth - window.innerWidth,
            outside: [...document.querySelectorAll("main input, main button, main a")]
              .filter(element => element.offsetParent !== null)
              .filter(element => {
                const box = element.getBoundingClientRect();
                return box.left < -0.5 || box.right > window.innerWidth + 0.5;
              }).length,
            mainWidth: main.width,
            panel: panel ? getComputedStyle(panel).display !== "none" : false,
            spinners: document.querySelectorAll(".animate-spin").length,
          };
        });
        assert.ok(layout.overflow <= 0, `${path} at ${width}px overflows by ${layout.overflow}px`);
        assert.equal(layout.outside, 0, `${path} at ${width}px places a control outside the screen`);
        assert.ok(layout.mainWidth <= 400.5, `${path} at ${width}px stretches the form to ${layout.mainWidth}px`);
        assert.equal(layout.panel, width >= 1024, `${path} at ${width}px: the brand panel belongs to desktop only`);
        assert.equal(layout.spinners, 0, "no generic spinner");
      }
      // Sign-in offers everything on one screen: recovery, visibility and sign-up.
      await page.goto(origin + "/login");
      await page.getByLabel("Email address").waitFor();
      assert.equal(await page.getByLabel("Email address").getAttribute("autocomplete"), "username");
      assert.equal(await page.getByLabel("Password", { exact: true }).getAttribute("autocomplete"), "current-password");
      await page.getByRole("button", { name: "Show password" }).waitFor();
      await page.getByRole("link", { name: "Forgot password?" }).waitFor();
      await page.getByRole("link", { name: "Create an account" }).waitFor();
      await context.close();
    }
  } finally {
    await browser.close();
  }
});

test("signing in shows only the pulsing logo on a frosted page, keeps the email on failure, then opens the wallet", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 } });
    await context.addCookies([introSeen]);
    const page = await context.newPage();
    let attempts = 0;
    let outcome = 401;
    await page.route("**/api/v1/auth/login", async route => {
      attempts += 1;
      await delay(700);
      if (outcome === 401) return route.fulfill({ status: 401, json: { error: { code: "INVALID_CREDENTIALS" } } });
      return route.fulfill({ status: 200, json: { data: {} } });
    });
    await page.goto(origin + "/login");
    await page.getByLabel("Email address").fill("ada@example.com");
    await page.getByLabel("Password", { exact: true }).fill("not-the-password");
    const submit = page.getByRole("button", { name: "Sign in" });
    await submit.click();
    await submit.click({ force: true, timeout: 1_000 }).catch(() => {});
    await overlay(page).waitFor();
    const shown = await overlay(page).evaluate(element => ({
      text: element.innerText.trim(),
      marks: element.querySelectorAll("img[data-brand-pulse]").length,
      src: element.querySelector("img")?.getAttribute("src"),
      fixed: getComputedStyle(element).position,
      blur: getComputedStyle(element).backdropFilter,
      spinners: document.querySelectorAll(".animate-spin").length,
    }));
    assert.deepEqual(
      { text: shown.text, marks: shown.marks, src: shown.src, fixed: shown.fixed, spinners: shown.spinners },
      { text: "", marks: 1, src: "/brand/deypay-mark.png", fixed: "fixed", spinners: 0 },
      "only the logo, no words or spinner",
    );
    assert.match(shown.blur, /blur/);
    assert.equal(await page.getByRole("status").filter({ hasText: "Please wait" }).count(), 1, "announced to assistive technology");
    await page.locator('[data-loading-overlay="hidden"]').waitFor({ state: "attached" });
    await page.getByText("don't match an account").waitFor();
    assert.equal(attempts, 1, "a second press never sends a second sign-in");
    assert.equal(await page.getByLabel("Email address").inputValue(), "ada@example.com");
    assert.equal(await page.getByLabel("Password", { exact: true }).inputValue(), "");

    outcome = 200;
    await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
    await page.getByLabel("Password", { exact: true }).fill("correct-password");
    await submit.click();
    await overlay(page).waitFor();
    await page.waitForURL("**/app");
    await page.locator("main").first().waitFor();
  } finally {
    await browser.close();
  }
});

test("a slow request adds one quiet line after eight seconds; reduced motion keeps the logo still", async () => {
  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ viewport: { width: 1024, height: 768 }, reducedMotion: "reduce" });
    await context.addCookies([introSeen]);
    const page = await context.newPage();
    let release;
    const held = new Promise(resolve => { release = resolve; });
    await page.route("**/api/v1/auth/login", async route => {
      await held;
      return route.fulfill({ status: 401, json: { error: { code: "INVALID_CREDENTIALS" } } });
    });
    await page.clock.install();
    await page.goto(origin + "/login");
    await page.getByLabel("Email address").fill("ada@example.com");
    await page.getByLabel("Password", { exact: true }).fill("password");
    await page.getByRole("button", { name: "Sign in" }).click();
    await page.clock.runFor(1_000);
    await overlay(page).waitFor();
    assert.equal(await overlay(page).innerText(), "", "no words before the threshold");
    const motion = await overlay(page).locator("img").evaluate(image => getComputedStyle(image).animationIterationCount);
    assert.equal(motion, "1", "reduced motion: the logo does not keep pulsing");
    await page.clock.runFor(7_500);
    await overlay(page).getByText("Taking longer than expected…").waitFor();
    release();
    await page.getByText("don't match an account").waitFor();
    assert.equal(await overlay(page).count(), 0, "dismissed when the request ends");
  } finally {
    await browser.close();
  }
});

test("the pulse is a smooth grow and shrink of the official mark", async () => {
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
    await page.goto(origin + "/login");
    const pulse = await page.evaluate(() => {
      const image = document.createElement("img");
      image.className = "animate-mark-pulse";
      document.body.append(image);
      const style = getComputedStyle(image);
      const frames = [...document.styleSheets]
        .flatMap(sheet => { try { return [...sheet.cssRules]; } catch { return []; } })
        .flatMap(rule => (rule.cssRules ? [rule, ...rule.cssRules] : [rule]))
        .find(rule => rule.type === CSSRule.KEYFRAMES_RULE && rule.name === "mark-pulse");
      return {
        name: style.animationName, direction: style.animationDirection, count: style.animationIterationCount,
        frames: frames ? [...frames.cssRules].map(frame => frame.style.transform) : [],
      };
    });
    assert.deepEqual(pulse, { name: "mark-pulse", direction: "alternate", count: "infinite", frames: ["scale(0.9)", "scale(1.1)"] });
  } finally {
    await browser.close();
  }
});

// ---------------------------------------------------------------------------
// Visual acceptance (DEC-057): screenshots for human review, captured and
// uploaded by CI for this revision and for the deployed baseline. Fixtures
// only: no real customer, credential or provider data. DOM assertions above
// remain the pass/fail evidence; these images are what a reviewer looks at.
// ---------------------------------------------------------------------------
const SCREENS = process.env.DEYPAY_SCREENSHOTS;
// The baseline predates some screens: there a missing step is recorded, not fatal.
const BASELINE = process.env.DEYPAY_SCREENSHOTS_BASELINE === "1";

test("visual acceptance screenshots", { skip: !SCREENS && "set DEYPAY_SCREENSHOTS to capture" }, async () => {
  mkdirSync(SCREENS, { recursive: true });
  const manifest = [];
  const today = new Date().toISOString();
  const historyRows = () => [
    { ...activityItems[2], status: "completed", occurred_at: today },
    { ...activityItems[2], id: received.id, direction: "in", counterparty: "tolu", amount: "25.000000", status: "completed", occurred_at: today },
    {
      id: bankOrder.id, type: "pay_anyone", direction: "out", reference: bankOrder.reference, status: "processing", asset: "USDC",
      network: "base-fixture", amount: "10.250000", fee: "0.050000", counterparty: "Guaranty Trust Bank ******6789",
      transaction_hash: null, occurred_at: today, bank_code: "000013",
      counterparty_name: "CHINEDU EZE", counterparty_relationship: "third_party", fiat_amount: "45000.00", fiat_currency: "NGN",
    },
    {
      id: "2b9d1c7e-0f3a-4c8e-8f61-5a7e9d3b4c21", type: "offramp", direction: "out", reference: "DP-FIXTURE-CASHOUT",
      status: "completed", asset: "USDT", network: "base-fixture", amount: "20.000000", fee: "0.100000",
      counterparty: "Moniepoint ******1111", transaction_hash: null, occurred_at: today, bank_code: "50515",
      counterparty_name: "ADA OKAFOR", counterparty_relationship: "self", fiat_amount: "30000.00", fiat_currency: "NGN",
    },
    {
      id: onrampOrder.id, type: "onramp", direction: "in", reference: onrampOrder.reference, status: "completed", asset: "USDC",
      network: "base-fixture", amount: "9.950000", fee: "0.050000", counterparty: "NGN bank transfer", transaction_hash: null,
      occurred_at: today, fiat_amount: "15000.00", fiat_currency: "NGN",
    },
    { ...activityItems[0], occurred_at: "2026-12-01T10:00:00Z" },
    { ...activityItems[1], occurred_at: "2026-11-28T10:00:00Z" },
  ];
  const quote = (kind, seconds, extra = {}) => ({
    ...bankQuote, operation_type: kind, challenge_id: kind === "onramp" ? null : bankQuote.challenge_id,
    verification_method: kind === "onramp" ? "none" : "confirmation",
    server_time: new Date().toISOString(), expires_at: new Date(Date.now() + seconds * 1000).toISOString(),
    terms: kind === "onramp"
      ? { ...bankQuote.terms, source: onrampOrder.source, destination: onrampOrder.destination, beneficiary: null,
          execution_cost: "0.000000", total_debit: "0.000000" }
      : { ...bankQuote.terms, source: { ...bankOrder.source, amount: "125.000000" }, destination: { ...bankOrder.destination, amount: "187500.00" },
          beneficiary: { ...bankQuote.terms.beneficiary, account_name: "ADA OKAFOR", account_number_masked: "******1234" } },
    ...extra,
  });
  const note = n => ({
    id: `0000000${n}-1f2d-4d6b-a830-8cf41a1e9ad4`, type: "PAYMENT_RECEIVED", category: "payment_activity", tone: "positive",
    title: "Money don land!", body: `You received 25.00 USDC from @tolu. It's in your wallet now and ready to send, convert or cash out (${n}).`,
    link: null, reference: null, required: false, email_status: null, created_at: `2026-12-15T10:00:0${n}Z`, read_at: null,
  });
  const kycStatus = {
    kyc_case_id: null, status: "not_started", financial_access_enabled: false, session_url: null, session_expires_at: null,
    manual: { eligible: true, document_types: ["NATIONAL_ID_CARD", "INTERNATIONAL_PASSPORT"], reason: null }, can_start: false, updated_at: null,
  };

  const browser = await chromium.launch();
  try {
    for (const [width, height] of [[320, 720], [390, 844], [768, 1024], [1024, 768], [1440, 900]]) {
      const context = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: width < 768 ? 2 : 1 });
      await context.addCookies([{ name: SESSION, value: TOKEN, domain: "127.0.0.1", path: "/", secure: true, httpOnly: true }]);
      // Browser-side API calls: answered here when a shot needs them, otherwise passed on.
      let answer = null;
      await context.route("**/api/v1/**", route => {
        const path = new URL(route.request().url()).pathname;
        return answer?.(route, path) ?? route.continue();
      });
      const shot = async (name, run, { full = true } = {}) => {
        const page = await context.newPage();
        page.setDefaultTimeout(15_000);
        const file = `${String(width).padStart(4, "0")}-${name}.png`;
        try {
          reset();
          answer = null;
          await run(page);
          await revealed(page);
          await page.evaluate(() => document.fonts.ready);
          await page.screenshot({ path: join(SCREENS, file), fullPage: full, animations: "disabled" });
          manifest.push({ width, name, file, ok: true });
        } catch (error) {
          manifest.push({ width, name, ok: false, error: String(error?.message ?? error).slice(0, 400) });
          if (!BASELINE) throw new Error(`${name} at ${width}px: ${error?.message ?? error}`);
        } finally {
          await page.close();
        }
      };
      const open = path => async page => {
        await page.goto(origin + path);
        await page.locator("main h1, main h2").first().waitFor();
      };

      await shot("wallet-home", open("/app"));
      await shot("phone-navigation", open("/app"), { full: false });
      await shot("payments", open("/app/payments"));
      await shot("global-payments", open("/app/global"));
      await shot("naira-deposit", open("/app/add-money"));
      const onramp = seconds => (route, path) => {
        if (path === "/api/v1/onramp/quotes") return route.fulfill({ status: 201, json: { data: quote("onramp", seconds) } });
        if (path === "/api/v1/onramp/orders") return route.fulfill({ status: 201, json: { data: onrampOrder } });
        return null;
      };
      await shot("live-quote-naira", async page => {
        answer = onramp(240);
        await open("/app/add-money")(page);
        await page.getByLabel("You pay", { exact: true }).fill("15000");
        await page.getByTestId("quote-countdown").waitFor({ timeout: 10_000 });
      });
      await shot("quote-expired", async page => {
        answer = onramp(30);
        await page.clock.install();
        await open("/app/add-money")(page);
        await page.getByLabel("You pay", { exact: true }).fill("15000");
        await page.clock.runFor(2_000);
        await page.getByTestId("quote-countdown").waitFor({ timeout: 10_000 });
        // Past the quote and past the customer's activity window: no refresh.
        await page.clock.fastForward(150_000);
        await page.getByText("This rate has expired.").waitFor({ timeout: 10_000 });
      });
      await shot("funding-instructions", async page => {
        answer = onramp(240);
        await open("/app/add-money")(page);
        await page.getByLabel("You pay", { exact: true }).fill("15000");
        await page.getByTestId("quote-countdown").waitFor({ timeout: 10_000 });
        await page.getByRole("button", { name: "Continue" }).click();
        await page.getByRole("button", { name: "Get payment details" }).click();
        await page.waitForURL(`**/app/orders/onramp/${onrampOrder.id}`);
        await page.getByTestId("pay-account").waitFor();
      });
      await shot("cash-out", open("/app/cash-out"));
      await shot("cash-out-live-quote", async page => {
        answer = (route, path) =>
          path === "/api/v1/offramp/quotes" ? route.fulfill({ status: 201, json: { data: quote("offramp", 240) } }) : null;
        await open("/app/cash-out")(page);
        await page.getByLabel("You send", { exact: true }).fill("125");
        await page.getByTestId("quote-countdown").waitFor({ timeout: 10_000 });
      });
      await shot("history", async page => {
        state.activityRows = historyRows();
        await open("/app/activity")(page);
      });
      await shot("history-empty", async page => {
        state.activityRows = [];
        await open("/app/activity")(page);
      });
      await shot("transaction-details-withdrawal", open(`/app/withdrawals/${processingWithdrawal.id}`));
      await shot("transaction-details-transfer", open(`/app/payments/${sent.id}`));
      await shot("notification-banner", async page => {
        let unread = 1;
        let summaries = 0;
        answer = (route, path) => {
          if (path === "/api/v1/notifications/summary") {
            summaries += 1;
            return route.fulfill({ json: { data: { unread } } });
          }
          if (path === "/api/v1/notifications") return route.fulfill({ json: { data: [2, 1].map(note) } });
          return null;
        };
        await page.clock.install();
        await open("/app")(page);
        await page.clock.runFor(16_000);
        // The first reading is history; only a later rise pops up.
        for (let i = 0; i < 100 && summaries === 0; i++) await delay(50);
        await delay(200);
        unread = 2;
        await page.clock.runFor(16_000);
        await page.getByRole("region", { name: "New notifications" }).getByRole("status").first().waitFor({ timeout: 10_000 });
      }, { full: false });
      await shot("notifications", open("/app/notifications"));
      await shot("manual-kyc", async page => {
        answer = (route, path) => (path === "/api/v1/kyc/status" ? route.fulfill({ json: { data: kycStatus } }) : null);
        await page.goto(origin + "/app/verification");
        await page.getByLabel("Legal name").waitFor({ timeout: 10_000 });
      });
      await shot("qr-scanner", async page => {
        await page.goto(origin + "/app/scan");
        await page.locator("main").first().waitFor();
        await page.waitForTimeout(1_000);
      });
      await shot("profile", open("/app/profile"));
      await shot("transaction-pin", async page => {
        answer = (route, path) =>
          path === "/api/v1/auth/transaction-pin" ? route.fulfill({ json: { data: { configured: true } } }) : null;
        await open("/app/profile/transaction-pin")(page);
        await page.getByText("Change PIN", { exact: false }).first().waitFor();
      });
      await shot("security-sessions", async page => {
        const at = { created_at: "2026-12-15T22:40:00Z", last_active_at: "2026-12-15T22:49:00Z", expires_at: "2026-12-15T23:04:00Z" };
        answer = (route, path) => {
          if (path === "/api/v1/auth/sessions") {
            return route.fulfill({ json: { data: [
              { session_id: "a", is_current: true, remembered: false, device: "Chrome on Android", ...at },
              { session_id: "b", is_current: false, remembered: false, device: "Safari on iPhone 15 Pro Max", ...at },
            ] } });
          }
          if (path === "/api/v1/auth/activity") {
            return route.fulfill({ json: { data: [
              { occurred_at: "2026-12-15T22:40:00Z", activity: "sign_in", detail: null, device: "Chrome on Android", is_current: true },
            ] } });
          }
          return null;
        };
        await open("/app/security")(page);
        await page.getByText("Safari on iPhone 15 Pro Max").first().waitFor();
      });
      await shot("password-change", open("/app/security/password"));
      await shot("trade", open("/app/trade"));
      await shot("submission-loading", async page => {
        answer = (route, path) => {
          if (path === "/api/v1/onramp/quotes") return route.fulfill({ status: 201, json: { data: quote("onramp", 240) } });
          if (path === "/api/v1/onramp/orders") return new Promise(() => {}); // held: the submission is in flight
          return null;
        };
        await open("/app/add-money")(page);
        await page.getByLabel("You pay", { exact: true }).fill("15000");
        await page.getByTestId("quote-countdown").waitFor({ timeout: 10_000 });
        await page.getByRole("button", { name: "Continue" }).click();
        await page.getByRole("button", { name: "Get payment details" }).click();
        await page.locator('[data-loading-overlay="visible"]').waitFor();
      }, { full: false });
      await context.close();
    }
    // Sign-in, sign-up and the blocking overlay, at every reviewed width.
    for (const width of AUTH_WIDTHS) {
      const height = width < 768 ? 760 : width < 1024 ? 1024 : 860;
      const context = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: width < 768 ? 2 : 1 });
      await context.addCookies([introSeen]);
      const shot = async (name, run) => {
        const page = await context.newPage();
        page.setDefaultTimeout(15_000);
        const file = `${String(width).padStart(4, "0")}-${name}.png`;
        try {
          reset();
          await run(page);
          await page.evaluate(() => document.fonts.ready);
          await page.screenshot({ path: join(SCREENS, file), animations: "disabled" });
          manifest.push({ width, name, file, ok: true });
        } catch (error) {
          manifest.push({ width, name, ok: false, error: String(error?.message ?? error).slice(0, 400) });
          if (!BASELINE) throw new Error(`${name} at ${width}px: ${error?.message ?? error}`);
        } finally {
          await page.close();
        }
      };
      await shot("auth-login", async page => {
        await page.goto(origin + "/login");
        await page.getByLabel("Email address").waitFor();
      });
      await shot("auth-register", async page => {
        await page.goto(origin + "/register");
        await page.locator("main h1").first().waitFor();
      });
      const signIn = async (page, slow) => {
        await page.route("**/api/v1/auth/login", () => new Promise(() => {}));
        if (slow) await page.clock.install();
        await page.goto(origin + "/login");
        await page.getByLabel("Email address").fill("ada@example.com");
        await page.getByLabel("Password", { exact: true }).fill("fixture-password");
        await page.getByRole("button", { name: "Sign in" }).click();
        if (slow) await page.clock.runFor(8_500);
        await page.locator('[data-loading-overlay="visible"]').waitFor();
        if (slow) await page.locator('[data-loading-overlay="visible"]').getByText("Taking longer than expected…").waitFor();
      };
      await shot("auth-login-loading", page => signIn(page, false));
      await shot("auth-login-loading-slow", page => signIn(page, true));
      await context.close();
    }
  } finally {
    await browser.close();
    writeFileSync(join(SCREENS, "manifest.json"), JSON.stringify({ baseline: BASELINE, shots: manifest }, null, 2));
  }
  if (!BASELINE) assert.ok(manifest.every(entry => entry.ok), JSON.stringify(manifest.filter(entry => !entry.ok)));
});
