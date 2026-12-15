import assert from "node:assert/strict";
import { test } from "node:test";
import { digitRun } from "../lib/clipboard.ts";

test("a copied account number or code is found inside surrounding text", () => {
  assert.equal(digitRun("0123456789", 10), "0123456789");
  assert.equal(digitRun("Acct: 0123 456 789, GTBank", 10), "0123456789");
  assert.equal(digitRun("Account number 012-345-6789", 10), "0123456789");
  assert.equal(digitRun("Your DeyPay code is 482913. It expires in 10 minutes.", 6), "482913");
});

test("runs of the wrong length are never used", () => {
  assert.equal(digitRun("01234567890", 10), null);
  assert.equal(digitRun("012345678", 10), null);
  assert.equal(digitRun("Call 0800 1234 or 4829", 6), null);
  assert.equal(digitRun("", 6), null);
  assert.equal(digitRun("12345 and 123456", 6), "123456");
});
