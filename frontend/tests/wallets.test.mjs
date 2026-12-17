import assert from "node:assert/strict";
import { test } from "node:test";
import { briefAmount, combinedEstimate, displayAmount, isWalletId, restrictionText, stablecoinTotal, walletStatus } from "../lib/wallets.ts";

test("ledger amounts are displayed exactly, never rounded", () => {
  for (const [value, shown] of [
    ["0.000000", "0.00"],
    ["12.500000", "12.50"],
    ["5", "5.00"],
    ["100.10", "100.10"],
    ["1234567.123456", "1,234,567.123456"],
    ["0.000001", "0.000001"],
    ["99999999999999999999999999999999.999999", "99,999,999,999,999,999,999,999,999,999,999.999999"],
  ]) {
    assert.equal(displayAmount(value), shown, value);
  }
  for (const value of ["", "-1", "1e3", "01.5", "1.", ".5", "1,000.00", "NaN"]) {
    assert.equal(displayAmount(value), null, value);
  }
});

test("only wallet UUIDs are requested from the API", () => {
  assert.ok(isWalletId("42e0fca0-5942-4ef0-974e-ef84594a35ef"));
  for (const value of ["", "42e0fca0", "../me", "42e0fca0-5942-4ef0-974e-ef84594a35ef/balance"]) {
    assert.ok(!isWalletId(value), value);
  }
});

test("every status and restriction has customer wording", () => {
  for (const status of ["provisioning", "active", "restricted", "suspended", "closed"]) {
    assert.ok(walletStatus[status].label);
  }
  for (const code of [
    "wallet_provisioning", "wallet_restricted", "wallet_suspended", "wallet_closed", "account_restricted",
    "kyc_required", "asset_unavailable", "asset_on_hold", "financial_activity_not_enabled",
  ]) {
    assert.ok(restrictionText[code].endsWith("."), code);
  }
});

test("the verification reminder describes spending without blocking eligible deposits", () => {
  assert.match(restrictionText.kyc_required, /send.*convert.*withdraw/i);
  assert.doesNotMatch(restrictionText.kyc_required, /deposit|receive/i);
});

test("wallet valuation combines both holdings once and never guesses missing data", () => {
  const a = { asset: "USDC", balance: { total: "40.000003" }, ngn_rate: "1582.441" };
  const b = { ...a, asset: "USDT", balance: { total: "60.000003" } };
  assert.equal(combinedEstimate([a,b]), "≈ ₦158,244.11");
  for (const pair of [[a], [a,a], [a,{ ...b, ngn_rate: null }], [a,{ ...b, balance: null }]]) {
    assert.equal(combinedEstimate(pair), "Naira estimate unavailable");
  }
});

test("the wallet total adds available balances exactly and refuses to guess", () => {
  const usdc = { asset: "USDC", balance: { total: "1300.000000", available: "1250.500001" } };
  const usdt = { asset: "USDT", balance: { total: "342.180000", available: "342.18" } };
  assert.equal(stablecoinTotal([usdc, usdt]), "1,592.680001");
  assert.equal(stablecoinTotal([usdc, usdt], "total"), "1,642.18");
  assert.equal(stablecoinTotal([{ ...usdc, balance: { available: "0.000001" } }]), "0.000001");
  for (const list of [[], [{ ...usdc, balance: null }], [{ ...usdc, balance: { available: "-1" } }], [{ ...usdc, balance: { available: "1.1234567" } }]]) {
    assert.equal(stablecoinTotal(list), null);
  }
});

test("asset shares come from exact micro-units and are never invented", async () => {
  const { assetShares } = await import("../lib/wallets.ts");
  const wallet = (asset, available) => ({ asset, balance: { available, reserved: "0", total: available } });
  assert.deepEqual(assetShares([wallet("USDC", "75.000000"), wallet("USDT", "25.000000")]), [
    { asset: "USDC", percent: 75 },
    { asset: "USDT", percent: 25 },
  ]);
  // A tiny holding still shows; an empty one is left out.
  assert.deepEqual(assetShares([wallet("USDC", "1000000.000000"), wallet("USDT", "0.000001"), wallet("EURC", "0")]), [
    { asset: "USDC", percent: 100 },
    { asset: "USDT", percent: 1 },
  ]);
  assert.deepEqual(assetShares([wallet("USDC", "0.000000"), wallet("USDT", "0")]), [], "nothing to split");
  assert.deepEqual(assetShares([wallet("USDC", "10"), { asset: "USDT", balance: null }]), [], "a missing balance shows no split");
  assert.deepEqual(assetShares([wallet("USDC", "1e3")]), [], "a malformed balance shows no split");
});

test("the wallet home shows at most three decimals, never rounding up or hiding a tiny balance", () => {
  for (const [value, shown] of [
    ["1.010247", "1.01"],
    ["1.019999", "1.019"],
    ["1592.680001", "1,592.68"],
    ["1,592.680001", "1,592.68"],
    ["0.999999", "0.999"],
    ["0.0015", "0.001"],
    ["0.0005", "<0.001"],
    ["0.000001", "<0.001"],
    ["0", "0.00"],
    ["0.000000", "0.00"],
    ["1234567", "1,234,567.00"],
  ]) {
    assert.equal(briefAmount(value), shown, value);
  }
  for (const bad of ["", "-1", "1.2.3", "1,2", "abc"]) assert.equal(briefAmount(bad), null, bad);
});
