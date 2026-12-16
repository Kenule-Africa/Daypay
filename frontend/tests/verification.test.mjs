import assert from "node:assert/strict";
import { test } from "node:test";
import {
  canDeclarePayment,
  canReportIssue,
  issueBody,
  issueDraftProblems,
  verificationFailure,
  verificationPollMs,
  verificationView,
} from "../lib/payments.ts";
import { cleanRows, pdfFromJpeg, receiptFileBase, wrapText } from "../lib/receipt-file.ts";

const instructions = {
  account_number: "0123456789", account_name: "Fixture", bank_name: "Bank", bank_code: "000023",
  amount_minor: "200000", currency: "NGN", precision: 2,
};
const verification = (over = {}) => ({
  declared_at: null, confirmation_status: null, confirmation_provider_status: null, confirmation_answered_at: null,
  reason: null, last_checked_at: null, delayed: false, under_investigation: false, watch_until: null, issue: null, ...over,
});
const order = (over = {}) => ({
  type: "onramp", status: "awaiting_payment", payment_instructions: instructions, verification: verification(), ...over,
});

test("'I've made the payment' is offered once, only while an on-ramp awaits its transfer", () => {
  assert.ok(canDeclarePayment(order()));
  assert.ok(!canDeclarePayment(order({ verification: verification({ declared_at: "2026-12-16T10:00:00Z" }) })));
  assert.ok(!canDeclarePayment(order({ status: "processing" })));
  assert.ok(!canDeclarePayment(order({ type: "offramp" })));
  assert.ok(!canDeclarePayment(order({ payment_instructions: null })));
});

test("a payment issue can be reported after declaring or once the order stopped waiting, never twice or after success", () => {
  assert.ok(!canReportIssue(order()), "not before the customer says they paid");
  assert.ok(canReportIssue(order({ verification: verification({ declared_at: "2026-12-16T10:00:00Z" }) })));
  for (const status of ["expired", "under_review", "failed", "cancelled", "processing"]) assert.ok(canReportIssue(order({ status })), status);
  for (const status of ["finalizing", "completed"]) assert.ok(!canReportIssue(order({ status })), status);
  const open = verification({ declared_at: "2026-12-16T10:00:00Z", issue: { case_reference: "SC-1", status: "open", reported_at: null } });
  assert.ok(!canReportIssue(order({ verification: open })));
});

test("verification wording never claims the money arrived and tells the customer not to pay again", () => {
  assert.equal(verificationView(order()), null);
  const checking = verificationView(order({ verification: verification({ declared_at: "2026-12-16T10:00:00Z" }) }));
  assert.equal(checking.title, "Checking your payment");
  assert.equal(checking.text, "We're verifying your bank transfer. You don't need to send the money again.");
  const delayed = verificationView(order({ verification: verification({ declared_at: "x", delayed: true }) }));
  assert.equal(delayed.title, "This is taking longer than usual");
  const review = verificationView(order({ status: "under_review" }));
  assert.equal(review.title, "We're looking into this payment");
  const issue = verificationView(order({ verification: verification({ issue: { case_reference: "SC-7", status: "open", reported_at: null } }) }));
  assert.match(issue.text, /SC-7/);
  for (const view of [checking, delayed, review, issue]) assert.doesNotMatch(`${view.title} ${view.text}`, /received|credited to your|successful/i);
  assert.equal(verificationView(order({ status: "completed", verification: verification({ declared_at: "x" }) })), null);
});

test("polling slows down after a declaration and stops when the order is final", () => {
  const now = Date.parse("2026-12-16T10:00:00Z");
  const at = ms => verification({ declared_at: new Date(now - ms).toISOString() });
  assert.equal(verificationPollMs(order(), now), 20_000);
  assert.equal(verificationPollMs(order({ verification: at(30_000) }), now), 5_000);
  assert.equal(verificationPollMs(order({ verification: at(5 * 60_000) }), now), 15_000);
  assert.equal(verificationPollMs(order({ verification: at(60 * 60_000) }), now), 60_000);
  for (const status of ["completed", "failed", "expired", "cancelled"]) assert.equal(verificationPollMs(order({ status }), now), null, status);
});

test("issue drafts are checked like the server and send only the accepted fields", () => {
  const now = Date.parse("2026-12-16T12:00:00Z");
  const draft = { transferred_at: "2026-12-16T10:30", originating_bank: "GTBank", amount: "2000", bank_reference: "", nip_session_id: "", note: "" };
  assert.deepEqual(issueDraftProblems(draft, now), {});
  const bad = issueDraftProblems(
    { transferred_at: "2027-01-01T00:00", originating_bank: "G", amount: "0", bank_reference: "bad ref!", nip_session_id: "12", note: "x".repeat(1001) },
    now,
  );
  assert.deepEqual(Object.keys(bad).sort(), ["amount", "bank_reference", "nip_session_id", "note", "originating_bank", "transferred_at"]);
  assert.ok(issueDraftProblems({ ...draft, amount: "1234567890123" }, now).amount, "at most 12 naira digits");
  const body = issueBody({ ...draft, nip_session_id: " 100004231216103000123456789012 " });
  assert.deepEqual(Object.keys(body).sort(), ["amount", "nip_session_id", "originating_bank", "transferred_at"]);
  assert.match(body.transferred_at, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/);
  assert.equal(body.nip_session_id, "100004231216103000123456789012");
  assert.match(verificationFailure("PAYMENT_ISSUE_OPEN"), /already looking/);
  assert.match(verificationFailure("SOMETHING", 503), /try again/);
});

test("receipt files: safe names, tidy rows, wrapped values and a well-formed one-page PDF", () => {
  assert.equal(receiptFileBase("DP-1/../x"), "deypay-receipt-DP-1x");
  assert.equal(receiptFileBase(null), "deypay-receipt");
  assert.deepEqual(cleanRows([{ label: " Amount ", value: " 10  USDC " }, { label: "Amount", value: "10 USDC" }, { label: "Empty", value: " " }]), [
    { label: "Amount", value: "10 USDC" },
  ]);
  const width = text => text.length * 10;
  assert.deepEqual(wrapText("one two three", 70, width), ["one two", "three"]);
  assert.deepEqual(wrapText("0xabcdefabcdef", 50, width), ["0xabc", "defab", "cdef"]);
  assert.throws(() => pdfFromJpeg(new Uint8Array([1, 2, 3, 4]), 10, 10));
  const jpeg = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 0xff, 0xd9]);
  const pdf = pdfFromJpeg(jpeg, 1080, 1600);
  const text = new TextDecoder("latin1").decode(pdf);
  assert.ok(text.startsWith("%PDF-1.4"));
  assert.ok(text.trimEnd().endsWith("%%EOF"));
  assert.match(text, /\/MediaBox \[0 0 595 881\]/);
  assert.match(text, /\/Width 1080 \/Height 1600/);
  // Every xref offset points at its object.
  const xref = Number(/startxref\n(\d+)/.exec(text)[1]);
  assert.equal(text.slice(xref, xref + 4), "xref");
  const offsets = [...text.slice(xref).matchAll(/^(\d{10}) 00000 n $/gm)].map(match => Number(match[1]));
  assert.equal(offsets.length, 5);
  offsets.forEach((offset, index) => assert.equal(text.slice(offset, offset + `${index + 1} 0 obj`.length), `${index + 1} 0 obj`));
});
