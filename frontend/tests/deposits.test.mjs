import assert from "node:assert/strict";
import { test } from "node:test";
import {
  confirmationText,
  depositProgress,
  depositStage,
  isDepositId,
  isInProgress,
  networkWarning,
  qrModules,
  qrPath,
} from "../lib/deposits.ts";
import { decode, modulesFromPath } from "./qr.mjs";

test("the QR code encodes exactly the deposit address and nothing else", () => {
  for (const address of [
    "0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f",
    "9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM",
  ]) {
    const modules = qrModules(address);
    assert.equal(modules.length, modules[0].length);
    // The four-module quiet zone is light on every side.
    for (const index of [0, 1, 2, 3, modules.length - 1]) {
      assert.ok(modules[index].every(dark => !dark));
      assert.ok(modules.every(row => !row[index]));
    }
    const path = qrPath(modules);
    assert.deepEqual(modulesFromPath(path, modules.length), modules, "the path draws every dark module and only those");
    assert.equal(decode(modules), address);
  }
  assert.equal(qrPath(qrModules("same")), qrPath(qrModules("same")), "deterministic");
});

test("deposit stages have customer wording that never reveals review reasons", () => {
  for (const stage of ["detected", "confirming", "checking", "credited", "under_review", "failed", "reversed"]) {
    const { label, detail } = depositStage[stage];
    assert.ok(label && detail.endsWith("."), stage);
    assert.doesNotMatch(detail, /sanction|screen|fraud|aml|compliance|reject/i, stage);
  }
  assert.deepEqual(depositProgress, ["detected", "confirming", "checking", "credited"]);
  assert.ok(isInProgress("confirming") && isInProgress("checking"));
  assert.ok(!isInProgress("credited") && !isInProgress("under_review") && !isInProgress("failed"));
});

test("confirmations are reported only as exactly as the API states them", () => {
  assert.equal(confirmationText({ confirmations: null, required_confirmations: 12 }), null);
  assert.equal(confirmationText({ confirmations: 3, required_confirmations: 12 }), "3 of 12 confirmations");
  assert.equal(confirmationText({ confirmations: 40, required_confirmations: 12 }), "12 of 12 confirmations");
  assert.equal(confirmationText({ confirmations: 1, required_confirmations: null }), "1 confirmation");
});

test("the network warning names the asset and network and promises no recovery", () => {
  const warning = networkWarning("USDT", "Polygon");
  assert.ok(warning.includes("Send only USDT on Polygon"));
  assert.match(warning, /may not be recoverable/);
  assert.doesNotMatch(warning, /we will recover|guarantee/i);
});

test("only deposit UUIDs are requested from the API", () => {
  assert.ok(isDepositId("42e0fca0-5942-4ef0-974e-ef84594a35ef"));
  for (const value of ["", "42e0fca0", "../me", "42e0fca0-5942-4ef0-974e-ef84594a35ef/x"]) {
    assert.ok(!isDepositId(value), value);
  }
});
