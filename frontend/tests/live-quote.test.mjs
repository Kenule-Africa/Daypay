import assert from "node:assert/strict";
import { test } from "node:test";
import {
  AUTO_REFRESH_LIMIT,
  CONFIRM_MARGIN_SECONDS,
  MIN_QUOTE_GAP_MS,
  QUOTE_DEBOUNCE_MS,
  RETRY_LIMIT,
  clock,
  compareDecimal,
  groupDigits,
  longClock,
  otherSide,
  quotableAmount,
  quoteDeadline,
  quoteProblem,
  requestKey,
  retryDelay,
  secondsUntil,
  termsChanged,
  trimAmount,
  typedAmount,
} from "../lib/live-quote.ts";
import { paymentFailure } from "../lib/payments.ts";

test("typing keeps only an amount with the allowed decimal places", () => {
  assert.equal(typedAmount("1,234.567", 2), "1234.56");
  assert.equal(typedAmount("  12 500 ", 2), "12500");
  assert.equal(typedAmount("007", 2), "7");
  assert.equal(typedAmount("1.", 2), "1.");
  assert.equal(typedAmount(".", 2), "0.");
  assert.equal(typedAmount("1.2.3", 6), "1.23");
  assert.equal(typedAmount("1.5", 0), "1");
  assert.equal(typedAmount("abc-5e3", 2), "53");
  assert.equal(typedAmount("", 2), "");
});

test("only a complete, non-zero amount is quoted, without trailing zeros", () => {
  assert.equal(quotableAmount("2.50", 2), "2.5");
  assert.equal(quotableAmount("1.230", 2), "1.23");
  assert.equal(quotableAmount("15000", 2), "15000");
  assert.equal(quotableAmount("1.", 2), null);
  assert.equal(quotableAmount("0", 2), null);
  assert.equal(quotableAmount("0.00", 2), null);
  assert.equal(quotableAmount("1.234", 2), null);
  assert.equal(quotableAmount("01", 2), null);
  assert.equal(quotableAmount("", 2), null);
  // Exact decimals: never routed through floating point.
  assert.equal(quotableAmount("123456789012345678.123456", 6), "123456789012345678.123456");
});

test("display helpers never change the value", () => {
  assert.equal(groupDigits("1234567.5"), "1,234,567.5");
  assert.equal(groupDigits("999"), "999");
  assert.equal(trimAmount("9.950000"), "9.95");
  assert.equal(trimAmount("10.000"), "10");
  assert.equal(trimAmount("1500"), "1500");
  assert.equal(otherSide("source"), "destination");
  assert.equal(otherSide("destination"), "source");
});

test("the countdown follows the server's clock, not the device's", () => {
  const quote = { expires_at: "2026-12-16T10:05:00Z", server_time: "2026-12-16T10:04:30Z" };
  // The device clock is an hour off; the quote still has 30 seconds.
  const deviceNow = Date.parse("2026-12-16T11:00:00Z");
  const deadline = quoteDeadline(quote, deviceNow);
  assert.equal(secondsUntil(deadline, deviceNow), 30);
  assert.equal(secondsUntil(deadline, deviceNow + 6_000), 24);
  // A backgrounded tab that wakes after the deadline sees zero, never negative.
  assert.equal(secondsUntil(deadline, deviceNow + 120_000), 0);
  // Without server time the absolute expiry is used.
  assert.equal(quoteDeadline({ expires_at: "2026-12-16T10:05:00Z" }, deviceNow), Date.parse("2026-12-16T10:05:00Z"));
  assert.equal(quoteDeadline({ expires_at: "not a date" }, deviceNow), null);
  assert.equal(secondsUntil(null, deviceNow), null);
});

test("the countdown reads as minutes and seconds", () => {
  assert.equal(clock(24), "00:24");
  assert.equal(clock(245), "04:05");
  assert.equal(clock(-3), "00:00");
  assert.equal(clock(9.9), "00:09");
});

test("a far funding deadline reads in hours or days, never thousands of minutes", () => {
  assert.equal(longClock(1799), "29:59");
  assert.equal(longClock(3600), "1h 00m");
  assert.equal(longClock(2 * 3600 + 5 * 60 + 30), "2h 05m");
  assert.equal(longClock(3 * 86400 + 4 * 3600), "3d 4h");
  assert.equal(longClock(-1), "00:00");
});

test("equal requests share a key whatever the field order", () => {
  const a = requestKey("onramp", { asset: "USDC", network: "base", source_amount: "15000" });
  const b = requestKey("onramp", { source_amount: "15000", network: "base", asset: "USDC" });
  assert.equal(a, b);
  assert.notEqual(a, requestKey("onramp", { asset: "USDC", network: "base", destination_amount: "15000" }));
  assert.notEqual(a, requestKey("offramp", { asset: "USDC", network: "base", source_amount: "15000" }));
});

const terms = (over = {}) => ({
  terms: {
    source: { amount: "15000", currency: "NGN" },
    destination: { amount: "9.95", currency: "USDC" },
    rate: "1500",
    fee: { amount: "0.05" },
    total_debit: "15000",
    ...over,
  },
});

test("a refreshed quote needs re-acceptance only when its terms changed", () => {
  assert.equal(termsChanged(terms(), terms()), false);
  assert.equal(termsChanged(terms(), terms({ rate: "1501" })), true);
  assert.equal(termsChanged(terms(), terms({ destination: { amount: "9.94", currency: "USDC" } })), true);
  assert.equal(termsChanged(terms(), terms({ fee: { amount: null } })), true);
  assert.equal(termsChanged(terms({ fee: { amount: null } }), terms({ fee: { amount: null } })), false);
  assert.equal(termsChanged(terms(), terms({ total_debit: "15001" })), true);
});

test("retries are bounded and honour Retry-After", () => {
  assert.equal(retryDelay("RATE_LIMITED", 0), 10_000);
  assert.equal(retryDelay("RATE_LIMITED", 0, 30), 30_000);
  assert.equal(retryDelay("RATE_LIMITED", 0, 2), 10_000, "never sooner than 10s after a rate limit");
  assert.equal(retryDelay("RATE_LIMITED", 0, 9999), 120_000, "a huge Retry-After is capped");
  assert.equal(retryDelay("TRY_AGAIN", 0), 3_000);
  assert.equal(retryDelay("TRY_AGAIN", 1, 5), 5_000);
  assert.equal(retryDelay("QUOTE_QUEUE_DELAYED", 0), 3_000, "DEYPAY's own queue is retried promptly");
  assert.equal(retryDelay("PROVIDER_TIMEOUT", 0), 2_000);
  assert.equal(retryDelay("PROVIDER_TIMEOUT", 1), null);
  // DEC-058: a provider rate outage retries once, after its Retry-After (at most a minute).
  assert.equal(retryDelay("RATE_UNAVAILABLE", 0, 60), 60_000);
  assert.equal(retryDelay("RATE_UNAVAILABLE", 0, 5), 5_000);
  assert.equal(retryDelay("RATE_UNAVAILABLE", 1, 60), null);
  assert.equal(retryDelay("NETWORK_ERROR", 0), 2_000);
  assert.equal(retryDelay("RATE_LIMITED", RETRY_LIMIT), null);
  for (const code of ["PROVIDER_NOT_PERMITTED", "PROVIDER_UNAVAILABLE", "QUOTE_REJECTED", "INVALID_AMOUNT", "LIMIT_EXCEEDED"]) {
    assert.equal(retryDelay(code, 0), null, code);
  }
});

test("each failure keeps its own cause instead of one generic message", () => {
  assert.equal(quoteProblem("RATE_LIMITED"), "rate_limited");
  assert.equal(quoteProblem("RATE_UNAVAILABLE"), "no_rate");
  assert.equal(quoteProblem("TRY_AGAIN"), "rate_limited");
  assert.equal(quoteProblem("QUOTE_QUEUE_DELAYED"), "rate_limited");
  assert.equal(quoteProblem("PROVIDER_TIMEOUT"), "timeout");
  assert.equal(quoteProblem("NETWORK_ERROR"), "network");
  assert.equal(quoteProblem("PROVIDER_UNAVAILABLE"), "unavailable");
  assert.equal(quoteProblem("PROVIDER_NOT_PERMITTED"), "not_permitted");
  assert.equal(quoteProblem("QUOTE_REJECTED"), "declined");
  assert.equal(quoteProblem("INVALID_AMOUNT"), "amount");
  assert.equal(quoteProblem("SERVICE_NOT_ENABLED"), "closed");
  assert.equal(quoteProblem("LIMIT_EXCEEDED"), "limit");
  assert.equal(quoteProblem("INSUFFICIENT_FUNDS"), "funds");
  // DEC-058: outside the provider's payout band; the customer must change the amount.
  assert.equal(quoteProblem("BELOW_PROVIDER_MINIMUM"), "band");
  assert.equal(quoteProblem("ABOVE_PROVIDER_MAXIMUM"), "band");
  assert.equal(retryDelay("BELOW_PROVIDER_MINIMUM", 0), null);
  assert.notEqual(paymentFailure("BELOW_PROVIDER_MINIMUM", 422), paymentFailure("ABOVE_PROVIDER_MAXIMUM", 422));
  assert.equal(quoteProblem("SOMETHING_NEW"), "other");

  const codes = ["PROVIDER_TIMEOUT", "PROVIDER_UNAVAILABLE", "PROVIDER_NOT_PERMITTED", "QUOTE_REJECTED", "TRY_AGAIN", "RATE_LIMITED", "QUOTE_QUEUE_DELAYED"];
  const texts = codes.map(code => paymentFailure(code, 503));
  assert.equal(new Set(texts).size, codes.length, "every provider failure reads differently");
  for (const text of texts) {
    assert.ok(!/taking longer than usual/i.test(text), text);
    assert.ok(!/onswitch|revenue|developer/i.test(text), text);
  }
});

test("decimal comparison is exact", () => {
  assert.equal(compareDecimal("10", "9.99"), 1);
  assert.equal(compareDecimal("9.99", "10"), -1);
  assert.equal(compareDecimal("1.50", "1.5"), 0);
  assert.equal(compareDecimal("007.1", "7.10"), 0);
  assert.equal(compareDecimal("0.1", "0.10000001"), -1);
  assert.equal(compareDecimal("123456789012345678.000001", "123456789012345678"), 1);
});

test("request pacing keeps a debounce, a gap and bounded refreshes", () => {
  assert.ok(QUOTE_DEBOUNCE_MS >= 300 && QUOTE_DEBOUNCE_MS <= 1000);
  assert.ok(MIN_QUOTE_GAP_MS >= QUOTE_DEBOUNCE_MS);
  assert.ok(AUTO_REFRESH_LIMIT > 0 && AUTO_REFRESH_LIMIT <= 5);
  assert.ok(CONFIRM_MARGIN_SECONDS > 0);
});
