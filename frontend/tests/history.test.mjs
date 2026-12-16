import assert from "node:assert/strict";
import { test } from "node:test";
import { bankDetail, bankParts, dayLabel, displayName, historyRow, rowAmount, rowStatus } from "../lib/history.ts";

const now = new Date("2026-12-16T12:00:00Z"); // 13:00 in Lagos
const base = {
  id: "x", reference: "DP-1", status: "completed", asset: "USDC", network: null, amount: "25.000000", fee: "0",
  counterparty: null, transaction_hash: null, occurred_at: "2026-12-16T09:00:00Z",
};

test("days read as Today, Yesterday or a date, in Lagos time", () => {
  assert.equal(dayLabel("2026-12-16T09:00:00Z", now), "Today");
  assert.equal(dayLabel("2026-12-15T23:30:00Z", now), "Today", "23:30 UTC is already the 16th in Lagos");
  assert.equal(dayLabel("2026-12-15T10:00:00Z", now), "Yesterday");
  assert.equal(dayLabel("2026-12-02T10:00:00Z", now), "2 Dec");
  assert.equal(dayLabel("2025-11-20T10:00:00Z", now), "20 Nov 2025");
  assert.equal(dayLabel("not a date", now), "");
});

test("transfers name the other person by direction", () => {
  const out = historyRow({ ...base, type: "ledger_transfer", direction: "out", counterparty: "bob" }, now);
  assert.deepEqual([out.title, out.subtitle, out.sign, out.look, out.final], ["To @bob", "Transfer · Today", "−", "out", true]);
  const incoming = historyRow({ ...base, type: "internal_receipt", direction: "in", counterparty: "tolu" }, now);
  assert.deepEqual([incoming.title, incoming.sign, incoming.look], ["From @tolu", "+", "in"]);
  assert.equal(historyRow({ ...base, type: "internal_transfer", direction: "out" }, now).title, "To a DeyPay user");
  assert.equal(historyRow({ ...base, type: "incoming_transfer", direction: "in", counterparty: "ada", status: "pending" }, now).subtitle, "Arriving · Today");
});

test("a bank payment names its verified recipient, with the bank beneath, and leads with the naira paid out", () => {
  const item = {
    ...base, type: "pay_anyone", direction: "out", counterparty: "Guaranty Trust Bank ******6789",
    counterparty_name: "CHINEDU EZE", counterparty_relationship: "third_party", fiat_amount: "45000.00", fiat_currency: "NGN",
  };
  const paid = historyRow(item, now);
  assert.equal(paid.title, "Paid Chinedu Eze");
  assert.equal(paid.subtitle, "Guaranty Trust Bank · Today");
  assert.deepEqual(rowAmount(item), { value: "45000.00", unit: "NGN", fiat: true });
  // Without a naira leg the stablecoin leads; other kinds never use one.
  assert.deepEqual(rowAmount({ ...item, fiat_amount: null }), { value: "25.000000", unit: "USDC", fiat: false });
  assert.deepEqual(rowAmount({ ...item, type: "onramp" }), { value: "25.000000", unit: "USDC", fiat: false });
  // A cash out is to the customer's own account: never their name as a payee.
  const own = historyRow({ ...item, type: "offramp", counterparty_relationship: "self", counterparty_name: "ADA OBI" }, now);
  assert.equal(own.title, "Cash out to Guaranty Trust Bank ••6789");
  assert.equal(own.subtitle, "Your account · Today");
  // A blank name falls back to the bank and masked account.
  assert.equal(historyRow({ ...item, counterparty_name: "  " }, now).title, "Paid Guaranty Trust Bank ••6789");
});

test("bank-verified names in capitals read as names; mixed case is kept", () => {
  assert.equal(displayName("ADA OBI"), "Ada Obi");
  assert.equal(displayName("  NGOZI   O'NEIL-ADEBAYO "), "Ngozi O'Neil-Adebayo");
  assert.equal(displayName("Ronald McDonald"), "Ronald McDonald");
  assert.equal(displayName("ÉMILE ZOLA"), "Émile Zola");
});

test("bank payments and cash-outs without a recorded name use the bank and the masked account", () => {
  assert.deepEqual(bankParts("Guaranty Trust Bank ******6789"), { bank: "Guaranty Trust Bank", account: "••6789" });
  assert.deepEqual(bankParts("Moniepoint"), { bank: "Moniepoint", account: null });
  assert.deepEqual(bankParts(null), { bank: null, account: null });
  const paid = historyRow({ ...base, type: "pay_anyone", direction: "out", counterparty: "Guaranty Trust Bank ******6789" }, now);
  assert.equal(paid.title, "Paid Guaranty Trust Bank ••6789");
  assert.equal(paid.subtitle, "Bank payment · Today");
  const cash = historyRow({ ...base, type: "offramp", direction: "out", counterparty: null }, now);
  assert.equal(cash.title, "Cash out to a bank account");
});

test("naira, conversions, deposits and withdrawals read in plain terms", () => {
  assert.equal(historyRow({ ...base, type: "onramp", direction: "in" }, now).title, "Added USDC from naira");
  const swap = historyRow({ ...base, type: "conversion", direction: "swap", counterparty: "USDT" }, now);
  assert.deepEqual([swap.title, swap.sign, swap.look], ["USDC to USDT", "", "swap"]);
  assert.equal(historyRow({ ...base, type: "deposit", direction: "in", network: "base-mainnet" }, now).subtitle, "Deposit on Base Mainnet · Today");
  assert.equal(historyRow({ ...base, type: "withdrawal", direction: "out", counterparty: "0x1234567890abcdef1234" }, now).title, "To 0x1234…1234");
});

test("only unfinished, failed or reversed entries carry a status on the row", () => {
  assert.equal(rowStatus("completed"), null);
  assert.equal(rowStatus("credited"), null);
  assert.deepEqual(rowStatus("failed"), { label: "Failed", tone: "danger" });
  assert.deepEqual(rowStatus("awaiting_payment"), { label: "Awaiting payment", tone: "caution" });
  assert.deepEqual(rowStatus("under_review"), { label: "In review", tone: "caution" });
  assert.deepEqual(rowStatus("processing"), { label: "In progress", tone: "caution" });
  assert.equal(historyRow({ ...base, type: "deposit", direction: "in", status: "confirming" }, now).final, false);
});

test("the wide table names the bank under a named payee and never under other rows", () => {
  const base = { type: "pay_anyone", counterparty: "GTBank ******6789", counterparty_name: "ADA OBI", counterparty_relationship: "third_party" };
  assert.equal(bankDetail(base), "GTBank ••6789");
  assert.equal(bankDetail({ ...base, counterparty_name: null }), "Bank payment");
  assert.equal(bankDetail({ ...base, counterparty_relationship: "self" }), "Your account");
  assert.equal(bankDetail({ ...base, type: "offramp" }), "Your account");
  assert.equal(bankDetail({ ...base, type: "deposit" }), null);
});
