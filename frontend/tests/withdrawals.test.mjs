import assert from "node:assert/strict";
import { test } from "node:test";
import { networkMark, tokenMark } from "../lib/assets.ts";
import {
  activityCursorQuery,
  activityHref,
  activityInProgress,
  activityStatusText,
  activityTitle,
  addressLooksValid,
  countdown,
  explorerUrl,
  isWithdrawalId,
  isWithdrawalInProgress,
  secondsLeft,
  withdrawalFailure,
  withdrawalProgress,
  withdrawalProgressStep,
  withdrawalStage,
} from "../lib/withdrawals.ts";

test("addresses are checked for the network's format before any request", () => {
  for (const ok of ["0x2C7536E3605D9C16a7a3D7b1898e529396a65c23", " 0x2c7536e3605d9c16a7a3d7b1898e529396a65c23 "]) {
    assert.ok(addressLooksValid("evm", ok), ok);
  }
  for (const bad of ["", "0x123", "2C7536E3605D9C16a7a3D7b1898e529396a65c23", "0x2C7536E3605D9C16a7a3D7b1898e529396a65c2Z"]) {
    assert.ok(!addressLooksValid("evm", bad), bad);
  }
  assert.ok(addressLooksValid("solana", "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"));
  for (const bad of ["", "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt10", "0x2C7536E3605D9C16a7a3D7b1898e529396a65c23", "short"]) {
    assert.ok(!addressLooksValid("solana", bad), bad);
  }
});

test("only withdrawal UUIDs are requested from the API", () => {
  assert.ok(isWithdrawalId("2d1c0e2a-1b2c-4d3e-8f90-0123456789ab"));
  for (const bad of ["", "2d1c0e2a", "../me", "2d1c0e2a-1b2c-4d3e-8f90-0123456789ab/cancel"]) assert.ok(!isWithdrawalId(bad), bad);
});

test("the quote countdown never goes negative and reads as minutes and seconds", () => {
  const now = Date.parse("2026-12-04T10:00:00Z");
  assert.equal(secondsLeft("2026-12-04T10:05:00.000000Z", now), 300);
  assert.equal(secondsLeft("2026-12-04T09:59:00Z", now), 0);
  assert.equal(secondsLeft("not a time", now), null);
  assert.equal(countdown(300), "5:00");
  assert.equal(countdown(65), "1:05");
  assert.equal(countdown(0), "0:00");
});

test("every withdrawal stage has customer wording, and only moving stages refresh", () => {
  for (const stage of [
    "pending",
    "processing",
    "confirming",
    "recovering",
    "delayed",
    "under_review",
    "completed",
    "failed",
    "cancelled",
  ]) {
    assert.ok(withdrawalStage[stage].label && withdrawalStage[stage].detail, stage);
  }
  assert.deepEqual(withdrawalProgress, ["pending", "processing", "completed"]);
  assert.ok(isWithdrawalInProgress("processing") && isWithdrawalInProgress("under_review"));
  // DEC-062: automatic recovery is still in progress, sits on the processing
  // step, never claims success and promises no second send.
  for (const stage of ["confirming", "recovering", "delayed"]) {
    assert.ok(isWithdrawalInProgress(stage), stage);
    assert.equal(withdrawalProgressStep(stage), "processing");
  }
  assert.match(withdrawalStage.recovering.detail, /never be sent twice/);
  assert.match(withdrawalStage.delayed.detail, /never be sent twice/);
  assert.match(withdrawalStage.confirming.detail, /finalised/);
  assert.ok(!isWithdrawalInProgress("completed") && !isWithdrawalInProgress("failed") && !isWithdrawalInProgress("cancelled"));
  assert.equal(withdrawalStage.completed.label, "Successful");
  for (const status of ["failed", "cancelled"]) {
    assert.match(withdrawalStage[status].detail, /including fees.*back in your available balance/);
  }
  assert.match(withdrawalStage.under_review.detail, /remains unavailable/);
  // Completion is never claimed before the network has finalised the transfer.
  assert.match(withdrawalStage.processing.detail, /finalised/);
});

test("refusals are explained without revealing more than the API", () => {
  for (const code of [
    "INVALID_ADDRESS", "INTERNAL_ADDRESS", "WITHDRAWALS_NOT_ENABLED", "WITHDRAWALS_NOT_CONFIGURED", "NETWORK_FEE_UNAVAILABLE",
    "KYC_REQUIRED", "ACCOUNT_RESTRICTED", "LIMIT_EXCEEDED", "BELOW_MINIMUM", "INSUFFICIENT_FUNDS", "QUOTE_EXPIRED",
    "AUTHORIZATION_INVALID", "IDEMPOTENCY_CONFLICT", "WALLET_NOT_READY", "NOT_CANCELLABLE",
  ]) {
    const text = withdrawalFailure(code, 422);
    assert.ok(text && !text.includes(code) && !/screen|sanction|aml/i.test(text), code);
  }
  assert.match(withdrawalFailure("SOMETHING_NEW", 500), /temporarily unavailable/);
  assert.match(withdrawalFailure("SOMETHING_NEW", 409), /couldn't complete/);
});

test("activity entries are titled, linked and labelled from the API's own fields", () => {
  assert.equal(activityTitle({ type: "withdrawal", direction: "out", counterparty: "0xabc" }), "Withdrawal");
  assert.equal(activityTitle({ type: "deposit", direction: "in", counterparty: null }), "Deposit");
  assert.equal(activityTitle({ type: "internal_transfer", direction: "out", counterparty: "bob" }), "Sent to @bob");
  assert.equal(activityTitle({ type: "internal_transfer", direction: "in", counterparty: "ada" }), "Received from @ada");
  assert.equal(activityTitle({ type: "internal_transfer", direction: "in", counterparty: null }), "Received from a DeyPay user");
  const id = "2d1c0e2a-1b2c-4d3e-8f90-0123456789ab";
  assert.equal(activityHref({ type: "deposit", id }), `/app/deposits/${id}`);
  assert.equal(activityHref({ type: "withdrawal", id }), `/app/withdrawals/${id}`);
  assert.equal(activityHref({ type: "internal_transfer", id }), `/app/withdrawals/${id}`);
  assert.equal(activityHref({ type: "internal_receipt", id }), `/app/deposits/${id}`);
  assert.equal(activityHref({ type: "ledger_transfer", id }), `/app/payments/${id}`);
  // The sender's record is not the recipient's to open.
  assert.equal(activityHref({ type: "incoming_transfer", id }), null);
  assert.equal(activityTitle({ type: "incoming_transfer", direction: "in", counterparty: "ada" }), "Incoming from @ada");
  assert.equal(activityTitle({ type: "internal_receipt", direction: "in", counterparty: "ada" }), "Received from @ada");
  assert.equal(activityTitle({ type: "ledger_transfer", direction: "out", counterparty: "bob" }), "Sent to @bob");
  for (const status of ["detected", "confirming", "checking", "credited", "pending", "processing", "under_review", "completed", "failed", "cancelled", "reversed"]) {
    assert.notEqual(activityStatusText(status).label, "Unknown", status);
  }
  assert.equal(activityStatusText("rejected").label, "Unknown", "internal statuses are never given meaning");
  for (const status of ["processing", "under_review", "pending_reconciliation"]) assert.ok(activityInProgress({ status }));
  assert.equal(activityInProgress({ status: "refunded" }), false);
});

test("activity cursors are passed on only when well formed", () => {
  const id = "2d1c0e2a-1b2c-4d3e-8f90-0123456789AB";
  assert.equal(
    activityCursorQuery("2026-12-03T10:00:00.000000Z", id),
    `before=2026-12-03T10%3A00%3A00.000000Z&before_id=${id.toLowerCase()}`,
  );
  for (const [before, beforeId] of [
    [undefined, id], ["2026-12-03T10:00:00Z", undefined], ["yesterday", id], ["2026-12-03T10:00:00Z", "../me"],
    ["2026-12-03T10:00:00Z&limit=100", id],
  ]) {
    assert.equal(activityCursorQuery(before, beforeId), null, `${before} ${beforeId}`);
  }
});

test("explorer links are built only from a well-formed hash on a known network", () => {
  const evm = "0x" + "12".repeat(32);
  assert.equal(explorerUrl("polygon", evm), `https://polygonscan.com/tx/${evm}`);
  const signature = "5".repeat(87);
  assert.equal(explorerUrl("solana", signature), `https://solscan.io/tx/${signature}`);
  for (const [network, hash] of [["polygon", null], ["polygon", "0x12"], ["polygon", "javascript:alert(1)"], ["base", evm], ["solana", evm]]) {
    assert.equal(explorerUrl(network, hash), null, `${network} ${hash}`);
  }
});

test("asset and network marks are neutral text rather than third-party artwork", () => {
  assert.equal(tokenMark("usdc"), "USDC");
  assert.equal(tokenMark("USDT"), "USDT");
  assert.equal(networkMark("solana"), "SOL");
  assert.equal(networkMark("polygon"), "POL");
  assert.equal(networkMark("base"), "BAS");
});
