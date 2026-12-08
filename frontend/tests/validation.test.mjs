import assert from "node:assert/strict";
import { test } from "node:test";
import {
  newPasswordReady,
  normalizePhone,
  passwordAccepted,
  passwordLength,
  passwordRules,
  safeNextPath,
  usernameHandle,
  validEmail,
  validName,
  validPhone,
} from "../lib/validation.ts";

test("email rules mirror the backend's valid_email", () => {
  for (const email of ["ada@example.com", "a.b+c@sub.example.ng", "o'neil@example.com"]) assert.ok(validEmail(email), email);
  for (const email of ["", "ada", "@example.com", ".ada@example.com", "ada.@example.com", "a..b@example.com", "ada@-example.com", "ada@example..com", `${"a".repeat(65)}@example.com`])
    assert.ok(!validEmail(email), email);
});

test("phone numbers must be E.164 after removing spacing", () => {
  assert.equal(normalizePhone("+234 801-234 (5678)"), "+2348012345678");
  assert.ok(validPhone("+234 801 234 5678"));
  for (const phone of ["08012345678", "+0123", "+1", "+1234567890123456", "+234abc"]) assert.ok(!validPhone(phone), phone);
});

test("usernames follow the approved handle format", () => {
  assert.equal(usernameHandle("@ada.okafor_1"), "ada.okafor_1");
  for (const handle of ["ab", "a".repeat(31), ".ada", "ada.", "ada..o", "ada-o", "adá"]) assert.equal(usernameHandle(handle), null, handle);
});

test("password rules match the backend enrollment policy", () => {
  for (const password of ["Aa1!xxxx", "Naira€9x", " Aa1!xx ", "Aa1★xxxx", `Aa1!${"雪".repeat(124)}`]) assert.ok(passwordAccepted(password), password);
  for (const password of [
    "Aa1!xxx", // 7 characters
    `Aa1!${"x".repeat(125)}`, // 129 characters
    "aa1!xxxx", // no uppercase
    "AA1!XXXX", // no lowercase
    "Aa!xxxxx", // no number
    "Aa1xxxxx", // no special character
    "Ωa1!xxxx", // a Greek capital is not A–Z, as on the backend
    "Aa１!xxxx", // a fullwidth digit is not 0–9, as on the backend
  ]) assert.ok(!passwordAccepted(password), password);
  // Characters are Unicode scalar values, as the backend counts them.
  assert.equal(passwordLength("😀😀"), 2);
  assert.ok(passwordAccepted(`Aa1!${"😀".repeat(124)}`));
  assert.ok(!passwordAccepted(`Aa1!${"😀".repeat(125)}`));
  assert.deepEqual(passwordRules("").map(rule => [rule.id, rule.met]), [
    ["length", false], ["upper", false], ["lower", false], ["digit", false], ["special", false],
  ]);
  assert.deepEqual(passwordRules("a").map(rule => rule.met), [false, false, true, false, false]);
});

test("a new password is ready only when it meets the policy and matches its confirmation exactly", () => {
  assert.ok(newPasswordReady("Aa1!xxxx", "Aa1!xxxx"));
  assert.ok(!newPasswordReady("Aa1!xxxx", "Aa1!xxx"));
  assert.ok(!newPasswordReady(" Aa1!xxxx", "Aa1!xxxx"), "spaces are significant");
  assert.ok(!newPasswordReady("Aa1!xxx", "Aa1!xxx"));
});

test("names reject control and invisible characters", () => {
  assert.ok(validName("Ada Obi"));
  for (const name of ["", "   ", "Ada​Obi", "Ada\tObi", "A".repeat(101)]) assert.ok(!validName(name), JSON.stringify(name));
});

test("post-sign-in destinations stay inside the account area", () => {
  assert.equal(safeNextPath("/app/security"), "/app/security");
  for (const next of [null, "", "/", "//evil.test", "https://evil.test", "/app/../admin", "/apple", "/app/profile?x=1"]) assert.equal(safeNextPath(next), "/app", String(next));
});
