import assert from "node:assert/strict";
import { test } from "node:test";
import { acceptablePin, pinFailure } from "../lib/pin.ts";

test("a PIN is four digits that are not a repeat or a sequence", () => {
  for (const pin of ["4829", "0192", "1357", "2468", "0010", "1123"]) assert.ok(acceptablePin(pin), pin);
  for (const pin of ["0000", "1111", "1234", "4321", "6789", "9876", "123", "12345", "12a4", ""]) {
    assert.equal(acceptablePin(pin), false, pin);
  }
});

test("PIN failures are short and say what to do next", () => {
  const base = { ok: false, status: 422 };
  assert.equal(pinFailure({ ...base, code: "TRANSACTION_PIN_INCORRECT", attemptsRemaining: 1 }), "Incorrect PIN. 1 try left.");
  assert.equal(pinFailure({ ...base, code: "TRANSACTION_PIN_INCORRECT", attemptsRemaining: 3 }), "Incorrect PIN. 3 tries left.");
  assert.match(pinFailure({ ...base, status: 423, code: "TRANSACTION_PIN_LOCKED", lockedUntil: "2030-01-01T10:30:00Z" }), /^Too many tries\. PIN paused until /);
  assert.equal(pinFailure({ ...base, code: "VALIDATION_ERROR", reason: "pin_too_simple" }), "Avoid repeats and sequences like 1111 or 1234.");
  assert.equal(pinFailure({ ...base, code: "SOMETHING_ELSE" }), null);
});
