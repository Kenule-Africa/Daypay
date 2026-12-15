import assert from "node:assert/strict";
import { test } from "node:test";
import {
  activityFilterQuery,
  activityFilters,
  activityPageQuery,
  classifyScan,
  hasFilters,
  isPaymentToken,
  notificationHeadline,
  notificationHref,
  paymentLinkUrl,
  paymentRequestFailure,
  supportDraftProblems,
  unreadBadge,
  usernameQrPayload,
} from "../lib/experience.ts";
import {
  depositReceipt,
  orderReceipt,
  receiptFileName,
  receiptText,
  transactionReceipt,
  withdrawalReceipt,
} from "../lib/receipts.ts";
import { activityInProgress, activityStatusText } from "../lib/withdrawals.ts";
import { safeNextPath } from "../lib/validation.ts";

const ORIGIN = "https://deypay.app";
const TOKEN = "Tok3n_payment-request_0123456789abcdefghijk";

test("activity filters keep only well-formed values and map groups to API codes", () => {
  const filters = activityFilters({
    type: "received",
    status: "refunds",
    from: "2026-12-01",
    to: "2026-12-09",
    q: "  DP-12  ",
  });
  assert.deepEqual(filters, { type: "received", status: "refunds", from: "2026-12-01", to: "2026-12-09", q: "DP-12" });
  const api = new URLSearchParams(activityFilterQuery(filters));
  assert.equal(api.get("type"), "internal_receipt,incoming_transfer,ledger_transfer");
  assert.equal(api.get("status"), "refund_expected,refund_processing,refund_partial,refund_overdue,refunded");
  assert.equal(api.get("from"), "2026-12-01");
  assert.equal(api.get("q"), "DP-12");
  assert.equal(activityPageQuery(filters), "type=received&status=refunds&from=2026-12-01&to=2026-12-09&q=DP-12");

  // Unknown types, impossible dates, reversed ranges and control characters are dropped.
  assert.deepEqual(
    activityFilters({ type: "everything", status: "x", from: "2026-02-30", to: "2026-13-01", q: "a\u0000b" }),
    {},
  );
  assert.deepEqual(activityFilters({ from: "2026-12-09", to: "2026-12-01" }), { from: "2026-12-09" });
  assert.deepEqual(activityFilters({ q: "x".repeat(65) }), {});
  assert.equal(hasFilters({}), false);
  assert.equal(activityFilterQuery({}), "");
});

test("refund and lifecycle statuses read distinctly and refresh while moving", () => {
  for (const [status, label] of [
    ["refund_expected", "Refund expected"],
    ["refund_processing", "Refund processing"],
    ["refund_partial", "Partly refunded"],
    ["refund_overdue", "Refund overdue"],
    ["refunded", "Refunded"],
    ["finalizing", "Finalizing"],
    ["awaiting_payment", "Awaiting your transfer"],
    ["expired", "Expired"],
  ]) {
    assert.equal(activityStatusText(status).label, label, status);
  }
  assert.equal(activityStatusText("refund_overdue").tone, "danger");
  assert.ok(activityInProgress({ status: "refund_expected" }));
  assert.ok(activityInProgress({ status: "refund_processing" }));
  assert.ok(!activityInProgress({ status: "refunded" }));
  assert.ok(!activityInProgress({ status: "refund_overdue" }));
});

test("only final successful records are proof of payment", () => {
  assert.equal(depositReceipt("credited"), "proof");
  for (const stage of ["detected", "confirming", "checking", "under_review"]) assert.equal(depositReceipt(stage), "pending");
  assert.equal(depositReceipt("reversed"), "unsuccessful");
  assert.equal(withdrawalReceipt("completed"), "proof");
  assert.equal(withdrawalReceipt("processing"), "pending");
  assert.equal(withdrawalReceipt("cancelled"), "unsuccessful");
  assert.equal(transactionReceipt("completed"), "proof");
  assert.equal(transactionReceipt("refunded"), "refunded");
  assert.equal(orderReceipt({ status: "completed", refund: null }), "proof");
  assert.equal(orderReceipt({ status: "finalizing", refund: null }), "pending");
  assert.equal(orderReceipt({ status: "expired", refund: null }), "unsuccessful");
  assert.equal(orderReceipt({ status: "failed", refund: { status: "expected" } }), "refunded");
  assert.equal(orderReceipt({ status: "failed", refund: { status: "not_required" } }), "unsuccessful");

  const text = receiptText(["Amount: 10 USDC", "  Reference:   DP-1 "], "pending", new Date("2026-12-09T10:00:00Z"));
  assert.match(text, /^DeyPay receipt\n\nNOT PROOF OF PAYMENT:/);
  assert.match(text, /Reference: DP-1/);
  assert.doesNotMatch(receiptText(["x"], "proof", new Date()), /NOT PROOF/);
  assert.equal(receiptFileName("DP-1/../x"), "deypay-receipt-DP-1x.txt");
  assert.equal(receiptFileName(null), "deypay-receipt.txt");
});

test("notification links stay inside the app and badges are bounded", () => {
  assert.equal(notificationHref("/app/withdrawals/42e0fca0-5942-4ef0-974e-ef84594a35ef"), "/app/withdrawals/42e0fca0-5942-4ef0-974e-ef84594a35ef");
  for (const bad of ["https://evil.example/app/x", "//evil.example", "/app//x", "/login", "javascript:alert(1)", null]) {
    assert.equal(notificationHref(bad), null, String(bad));
  }
  assert.equal(unreadBadge(0), null);
  assert.equal(unreadBadge(7), "7");
  assert.equal(unreadBadge(250), "99+");
});

test("payment links are opaque tokens on this origin only", () => {
  assert.ok(isPaymentToken(TOKEN));
  assert.ok(!isPaymentToken(`${TOKEN}x`));
  assert.ok(!isPaymentToken("a/b"));
  assert.equal(paymentLinkUrl(ORIGIN, `/pay/${TOKEN}`), `${ORIGIN}/pay/${TOKEN}`);
  assert.equal(paymentLinkUrl("http://localhost:3000", `/pay/${TOKEN}`), `http://localhost:3000/pay/${TOKEN}`);
  assert.equal(paymentLinkUrl("http://deypay.app", `/pay/${TOKEN}`), null);
  assert.equal(paymentLinkUrl(ORIGIN, "/pay/short"), null);
  assert.match(paymentRequestFailure("PAYMENT_REQUEST_IN_PROGRESS"), /already paying/);
  assert.equal(safeNextPath(`/pay/${TOKEN}`), `/pay/${TOKEN}`);
  assert.equal(safeNextPath("/pay/../app"), "/app");
  assert.equal(safeNextPath("https://evil.example/pay/x"), "/app");
});

test("scanned codes are classified, never trusted: internal only on this origin", () => {
  assert.deepEqual(classifyScan(`${ORIGIN}/pay/${TOKEN}`, ORIGIN), { kind: "payment_request", token: TOKEN });
  assert.deepEqual(classifyScan(`https://deypay.app.evil.example/pay/${TOKEN}`, ORIGIN), { kind: "unknown" });
  assert.deepEqual(classifyScan(`https://user@deypay.app/pay/${TOKEN}`, ORIGIN), { kind: "unknown" });
  assert.deepEqual(classifyScan("https://example.com/anything", ORIGIN), { kind: "unknown" });
  const own = usernameQrPayload(ORIGIN, "ada.obi");
  assert.equal(own, `${ORIGIN}/app/payments/send?to=ada.obi`);
  assert.deepEqual(classifyScan(own, ORIGIN), { kind: "username", username: "ada.obi" });
  assert.equal(usernameQrPayload(ORIGIN, ".bad"), null);
  assert.deepEqual(classifyScan("0x2C7536E3605D9C16a7a3D7b1898e529396a65c23", ORIGIN), {
    kind: "external_address",
    family: "evm",
    address: "0x2C7536E3605D9C16a7a3D7b1898e529396a65c23",
  });
  assert.equal(classifyScan("solana:7EcDhSYGxXyscszYEp35KHN8vvw3svAuLKTzXwCFLtV?amount=1", ORIGIN).kind, "external_address");
  assert.deepEqual(classifyScan("", ORIGIN), { kind: "unknown" });
  assert.deepEqual(classifyScan("x".repeat(600), ORIGIN), { kind: "unknown" });
});

test("support drafts follow the API's limits", () => {
  assert.deepEqual(supportDraftProblems({ category: "general", subject: "Help", description: "Something happened here." }), []);
  assert.deepEqual(supportDraftProblems({ category: "billing", subject: "Hi", description: "short" }), [
    "category",
    "subject",
    "description",
  ]);
});

test("branded headlines appear only for completed positive events", () => {
  const note = (type, tone = "positive", category = "payments") => ({ type, tone, category, title: "Backend title" });
  assert.equal(notificationHeadline(note("PAYMENT_RECEIVED")), "Money don land!");
  assert.equal(notificationHeadline(note("DEPOSIT_CREDITED")), "Money don land!");
  assert.equal(notificationHeadline(note("KYC_APPROVED")), "You’re good to go!");
  assert.equal(notificationHeadline(note("PAYMENT_SENT")), "Confam!");
  assert.equal(notificationHeadline(note("OFFRAMP_COMPLETED")), "Confam!");
  // Failures, pending states, refunds, support and security keep the backend's plain title.
  for (const item of [
    note("PAYMENT_RECEIVED", "neutral"),
    note("OFFRAMP_COMPLETED", "danger"),
    note("KYC_IN_REVIEW", "neutral"),
    note("REFUND_COMPLETED", "positive", "refund"),
    note("SUPPORT_COMPLETED", "positive", "support"),
    note("PASSWORD_RESET_COMPLETED"),
    note("SIGN_IN"),
  ]) {
    assert.equal(notificationHeadline(item), "Backend title", item.type);
  }
});
