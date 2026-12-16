import assert from "node:assert/strict";
import { test } from "node:test";
import {
  bandText,
  beneficiaryLabel,
  creditedText,
  eligibleBeneficiaries,
  feeRate,
  fromMinor,
  isPaymentInProgress,
  isRefundInProgress,
  orderApiPath,
  orderHref,
  otherStablecoin,
  paymentEndpoints,
  paymentFailure,
  paymentStage,
  providerStatusText,
  readInstructions,
  refundStage,
  refundState,
  stopReason,
  submissionUncertain,
  validAccountNumber,
  validNaira,
} from "../lib/payments.ts";
import { activityHref, activityInProgress, activityStatusText, activityTitle } from "../lib/withdrawals.ts";

const ID = "3f7cf7a9-1f2d-4d6b-a830-8cf41a1e9ad4";

test("naira amounts take at most two decimals and must be positive", () => {
  for (const ok of ["1", "15000", "15000.5", "15000.50", " 2.01 "]) assert.ok(validNaira(ok), ok);
  for (const bad of ["", "0", "0.00", "-1", "1.234", "1e3", "01", "1,000", "abc"]) assert.ok(!validNaira(bad), bad);
});

test("account numbers are exactly ten digits", () => {
  assert.ok(validAccountNumber("0123456789"));
  for (const bad of ["", "123456789", "01234567890", "01234-6789", "012345678a"]) assert.ok(!validAccountNumber(bad), bad);
});

test("minor units convert exactly, without floating point", () => {
  assert.equal(fromMinor("1500000", 2), "15000.00");
  assert.equal(fromMinor("5", 2), "0.05");
  assert.equal(fromMinor("123456789012345678901", 6), "123456789012345.678901");
  assert.equal(fromMinor("7", 0), "7");
  for (const bad of ["", "-1", "1.5", "01", "abc"]) assert.equal(fromMinor(bad, 2), null, bad);
});

test("the fee rate shows 50 basis points as 0.5%", () => {
  assert.equal(feeRate(50), "0.5%");
  assert.equal(feeRate(0), "0%");
  assert.equal(feeRate(125), "1.25%");
  assert.equal(feeRate(100), "1%");
  assert.equal(feeRate(-1), "—");
});

test("on-ramp instructions are shown only when complete and in NGN", () => {
  const good = {
    account_number: "0123456789", account_name: "Collections", bank_name: "Fixture Bank", bank_code: "058",
    amount_minor: "1500000", currency: "NGN", precision: 2,
  };
  assert.equal(readInstructions(good)?.amount, "15000.00");
  assert.equal(readInstructions(null), null);
  assert.equal(readInstructions({ ...good, currency: "USD" }), null);
  assert.equal(readInstructions({ ...good, account_number: "12" }), null);
  assert.equal(readInstructions({ ...good, amount_minor: "1.5" }), null);
  assert.equal(readInstructions({ ...good, bank_name: "" }), null);
});

test("each kind reads only its own detail route; ids are checked first", () => {
  assert.equal(orderApiPath("conversion", ID), `/api/v1/fx/conversions/${ID}`);
  assert.equal(orderApiPath("onramp", ID.toUpperCase()), `/api/v1/onramp/orders/${ID}`);
  assert.equal(orderApiPath("offramp", ID), `/api/v1/offramp/withdrawals/${ID}`);
  assert.equal(orderApiPath("bank_payment", ID), `/api/v1/payments/bank/${ID}`);
  assert.equal(orderApiPath("withdrawal", ID), null);
  assert.equal(orderApiPath("__proto__", ID), null);
  assert.equal(orderApiPath("onramp", "../me"), null);
  assert.equal(orderHref("onramp", ID.toUpperCase()), `/app/orders/onramp/${ID}`);
  assert.deepEqual(paymentEndpoints.onramp, { quote: "/api/v1/onramp/quotes", submit: "/api/v1/onramp/orders" });
});

test("conversions are between the two supported stablecoins", () => {
  assert.equal(otherStablecoin("USDC"), "USDT");
  assert.equal(otherStablecoin("USDT"), "USDC");
});

test("cash out offers only verified accounts in the customer's own name", () => {
  const base = { bank_name: "Fixture Bank", account_number_masked: "******6789", display_label: null, verification_current: true };
  const own = { ...base, id: "a", relationship: "self" };
  const other = { ...base, id: "b", relationship: "third_party" };
  const stale = { ...base, id: "c", relationship: "self", verification_current: false };
  assert.deepEqual(eligibleBeneficiaries([own, other, stale], "offramp").map(x => x.id), ["a"]);
  assert.deepEqual(eligibleBeneficiaries([own, other, stale], "bank_payment").map(x => x.id), ["a", "b"]);
  assert.equal(beneficiaryLabel(own), "Fixture Bank ******6789");
  assert.equal(beneficiaryLabel({ ...own, display_label: "  Rent " }), "Rent");
});

test("only an answer-less submission is retried, and only with the same key", () => {
  assert.ok(submissionUncertain(0, "NETWORK_ERROR"));
  assert.ok(submissionUncertain(502, "UNKNOWN"));
  assert.ok(submissionUncertain(503, "SERVICE_UNAVAILABLE"));
  assert.ok(!submissionUncertain(503, "SERVICE_NOT_CONFIGURED"));
  assert.ok(!submissionUncertain(422, "INSUFFICIENT_FUNDS"));
  assert.ok(!submissionUncertain(409, "QUOTE_EXPIRED"));
});

test("refusals use customer wording that reveals nothing more than the API", () => {
  for (const code of [
    "SERVICE_NOT_ENABLED", "SERVICE_NOT_CONFIGURED", "SERVICE_UNAVAILABLE", "BENEFICIARY_INVALID", "ACCOUNT_NOT_VERIFIED",
    "QUOTE_UNAVAILABLE", "PROVIDER_TIMEOUT", "BALANCE_UNDER_REVIEW", "KYC_REQUIRED", "INSUFFICIENT_FUNDS",
  ]) {
    const text = paymentFailure(code, 422);
    assert.ok(text.length > 10, code);
    assert.ok(!/revenue|developer|onswitch|recipient wallet/i.test(text), code);
  }
  assert.match(paymentFailure("UNKNOWN", 500), /temporarily unavailable/);
});

test("every stage has wording, and only moving stages refresh", () => {
  for (const [stage, text] of Object.entries(paymentStage)) {
    assert.ok(text.label && text.detail, stage);
  }
  assert.ok(isPaymentInProgress("awaiting_payment"));
  assert.ok(isPaymentInProgress("under_review"));
  assert.ok(isPaymentInProgress("finalizing"));
  assert.ok(!isPaymentInProgress("completed"));
  assert.ok(!isPaymentInProgress("expired"));
});

test("a partner's completion is not DEYPAY's: an add-money or conversion finalizes until credited", () => {
  // The stage never says successful before the wallet is credited.
  assert.equal(paymentStage.finalizing.label, "Finalizing");
  assert.doesNotMatch(paymentStage.finalizing.label + paymentStage.finalizing.detail, /successful|complete\b/i);
  assert.match(paymentStage.finalizing.detail, /credited to your wallet/);
  assert.equal(creditedText({ credited: false, status: "finalizing", settlement_status: "awaiting_credit" }),
    "Awaiting network confirmation");
  assert.match(creditedText({ credited: false, status: "finalizing", settlement_status: "delayed" }), /^Delayed/);
  assert.equal(creditedText({ credited: true, status: "completed", settlement_status: "credited" }), "Yes");
  assert.equal(creditedText({ credited: false, status: "processing", settlement_status: null }), "Not yet");
  // The partner's own status is shown apart, and never as DEYPAY's outcome.
  assert.equal(providerStatusText("completed"), "Reported complete");
  assert.equal(providerStatusText(null), null);
  assert.equal(providerStatusText("something_new"), "Other");
});

test("a failed payment says whether its funds have come back", () => {
  // A failure no longer claims funds were returned: the refund says so.
  assert.doesNotMatch(paymentStage.failed.detail, /returned/);
  for (const [status, text] of Object.entries(refundStage)) {
    assert.ok(text.label && text.detail, status);
  }
  const refund = (status) => ({ refund: { status, expected_amount: "10.000000", credited_amount: "0.000000" } });
  assert.equal(refundState(refund("expected")).label, "Refund expected");
  assert.equal(refundState(refund("credited")).label, "Refunded");
  assert.equal(refundState(refund("credited")).tone, "positive");
  assert.equal(refundState(refund("partial")).label, "Partly refunded");
  assert.equal(refundState(refund("not_required")).label, "Nothing to return");
  assert.equal(refundState({ refund: null }), null);
  // Only a refund the deposit pipeline credited is ever shown as refunded.
  for (const status of ["expected", "detected", "verifying", "partial", "under_investigation", "resolved"]) {
    assert.notEqual(refundState(refund(status)).label, "Refunded", status);
  }
  assert.ok(isRefundInProgress(refund("expected")) && isRefundInProgress(refund("verifying")));
  assert.ok(!isRefundInProgress(refund("credited")) && !isRefundInProgress(refund("under_investigation")));
  assert.ok(!isRefundInProgress({ refund: null }));
});

test("payments appear in activity with their own receipts", () => {
  assert.equal(activityHref({ type: "onramp", id: ID }), `/app/orders/onramp/${ID}`);
  assert.equal(activityHref({ type: "offramp", id: ID }), `/app/orders/offramp/${ID}`);
  assert.equal(activityHref({ type: "pay_anyone", id: ID }), `/app/orders/bank_payment/${ID}`);
  assert.equal(activityHref({ type: "conversion", id: ID }), `/app/orders/conversion/${ID}`);
  assert.equal(activityTitle({ type: "conversion", direction: "swap", counterparty: "USDT" }), "Converted to USDT");
  assert.equal(activityTitle({ type: "pay_anyone", direction: "out", counterparty: "Fixture Bank ******6789" }), "Bank payment");
  assert.equal(activityTitle({ type: "onramp", direction: "in", counterparty: "NGN bank transfer" }), "Added from NGN");
  assert.equal(activityStatusText("awaiting_payment").label, "Awaiting your transfer");
  assert.ok(activityInProgress({ status: "awaiting_payment" }));
  assert.equal(activityStatusText("finalizing").label, "Finalizing");
  assert.equal(activityStatusText("refund_pending").label, "Refund pending");
  assert.equal(activityStatusText("refunded").label, "Refunded");
  assert.ok(activityInProgress({ status: "finalizing" }) && activityInProgress({ status: "refund_pending" }));
  assert.ok(!activityInProgress({ status: "refunded" }));
});

test("a payment stopped for unmatched final terms says so; other reasons stay unexplained", () => {
  for (const code of [
    "PROVIDER_FEE_UNDISCLOSED",
    "PROVIDER_FEE_NOT_APPLIED",
    "PROVIDER_FEE_EXCEEDS_AUTHORIZED",
    "PROVIDER_FEE_ASSET_MISMATCH",
    "PROVIDER_FEE_RECIPIENT_MISMATCH",
  ]) {
    assert.match(stopReason(code) ?? "", /fee didn't match what you approved/, code);
  }
  assert.match(stopReason("PROVIDER_TERMS_CHANGED") ?? "", /less than the quote/);
  assert.equal(stopReason("SOMETHING_ELSE"), null);
  assert.equal(stopReason(null), null);
});

test("the partner's per-payment band reads as plain dollars, and only when known", () => {
  assert.equal(bandText({ min_usd: "1", max_usd: "100000" }), "$1 to $100,000 per payment");
  assert.equal(bandText({ min_usd: "0.2", max_usd: null }), "At least $0.20 per payment");
  assert.equal(bandText({ min_usd: null, max_usd: "5" }), "Up to $5 per payment");
  assert.equal(bandText({ min_usd: "1e3", max_usd: "-1" }), null);
  assert.equal(bandText(null), null);
  assert.equal(bandText(undefined), null);
});
