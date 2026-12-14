import assert from "node:assert/strict";
import { test } from "node:test";
import {
  SETUP_STEPS,
  addressProgress,
  isSetupInProgress,
  isSetupSettled,
  pollDelay,
  setupMessage,
  setupSteps,
} from "../lib/wallet-setup.ts";

const at = (stage, ready = 0, required = 4, visible = false) => ({
  stage,
  required_routes: required,
  ready_routes: ready,
  addresses_visible: visible,
  retry_at: null,
});
const states = setup => setupSteps(setup).map(step => step.state);

test("steps advance only with the stage the backend reports", () => {
  assert.deepEqual(SETUP_STEPS.map(step => step.label), [
    "Creating your account",
    "Setting up your secure wallet",
    "Preparing your wallet addresses",
    "Your wallet is ready",
  ]);
  assert.deepEqual(states(at("account")), ["done", "current", "pending", "pending"]);
  assert.deepEqual(states(at("wallet")), ["done", "current", "pending", "pending"]);
  assert.deepEqual(states(at("addresses", 2)), ["done", "done", "current", "pending"]);
  assert.deepEqual(states(at("ready", 4)), ["done", "done", "done", "done"]);
});

test("a wallet is never shown ready before every address is verified", () => {
  for (const stage of ["account", "wallet", "addresses", "retrying", "attention"]) {
    assert.notEqual(states(at(stage, 3))[3], "done", stage);
  }
  assert.equal(addressProgress(at("addresses", 3)), "3 of 4 addresses ready");
  assert.equal(addressProgress(at("wallet", 0, 1)), "0 of 1 address ready");
  assert.equal(addressProgress(at("unavailable", 0, 0)), null);
});

test("retries and failures are marked on the step that is stuck", () => {
  assert.deepEqual(states(at("retrying", 0)), ["done", "retrying", "pending", "pending"]);
  assert.deepEqual(states(at("retrying", 1)), ["done", "done", "retrying", "pending"]);
  assert.deepEqual(states(at("attention", 1)), ["done", "done", "error", "pending"]);
});

test("only moving stages keep the setup screen checking", () => {
  for (const stage of ["account", "wallet", "addresses", "retrying"]) {
    assert.ok(isSetupInProgress(stage) && !isSetupSettled(stage), stage);
  }
  for (const stage of ["ready", "attention", "unavailable"]) {
    assert.ok(!isSetupInProgress(stage) && isSetupSettled(stage), stage);
  }
  assert.ok(pollDelay(0) >= 2000 && pollDelay(100) >= pollDelay(0));
});

test("messages say what is true: hidden addresses wait for verification", () => {
  assert.match(setupMessage(at("ready", 4, 4, false)).detail, /once your identity is verified/);
  assert.match(setupMessage(at("ready", 4, 4, true)).detail, /available to use/);
  assert.match(setupMessage(at("retrying")).detail, /automatically/);
  assert.doesNotMatch(setupMessage(at("attention")).detail, /notified/);
});
