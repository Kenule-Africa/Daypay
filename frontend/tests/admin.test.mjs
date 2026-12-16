import assert from "node:assert/strict";
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { adminPath, isUuid } from "../lib/admin-api.ts";
import { observedHolding, formatMinor, humanize, isAsset, shortId } from "../lib/admin-format.ts";

const NGN = { symbol: "NGN", precision: 2, type: "FIAT" };
const USDT = { symbol: "USDT", precision: 6, type: "STABLECOIN" };

test("minor units are formatted with string arithmetic and always carry their own asset", () => {
  assert.equal(formatMinor("123456", NGN), "1,234.56 NGN");
  assert.equal(formatMinor("100", NGN), "1.00 NGN");
  assert.equal(formatMinor("5", NGN), "0.05 NGN");
  assert.equal(formatMinor("-250000", NGN), "-2,500.00 NGN");
  assert.equal(formatMinor("1000000", USDT), "1.00 USDT");
  assert.equal(formatMinor("1234567", USDT), "1.234567 USDT");
  // Beyond Number.MAX_SAFE_INTEGER: no floating point rounding.
  assert.equal(formatMinor("90071992547409931", NGN), "900,719,925,474,099.31 NGN");
  assert.equal(formatMinor(null, NGN), "—");
  assert.equal(formatMinor("1.5", NGN), "1.5");
});

test("an asset reference needs a symbol and a precision", () => {
  assert.equal(isAsset(NGN), true);
  assert.equal(isAsset({ symbol: "NGN" }), false);
  assert.equal(isAsset(["NGN"]), false);
  assert.equal(isAsset(null), false);
});

test("keys and statuses read as sentences", () => {
  assert.equal(humanize("withdrawal_resolutions"), "Withdrawal resolutions");
  assert.equal(humanize("amount_minor"), "Amount");
  assert.equal(humanize("kyc_queue"), "KYC queue");
  assert.equal(shortId("0b6f3c1e-1234-4b2a-9c1d-acde12345678"), "0b6f3c1e…");
});

test("admin paths encode filters and drop empty ones", () => {
  assert.equal(adminPath("/customers"), "/api/v1/admin/customers");
  assert.equal(adminPath("/customers", { q: "a&b", status: "", limit: 50, before: null }), "/api/v1/admin/customers?q=a%26b&limit=50");
  assert.equal(isUuid("0b6f3c1e-1234-4b2a-9c1d-acde12345678"), true);
  for (const bad of ["", "../x", "0b6f3c1e-1234-4b2a-9c1d-acde1234567", null, undefined]) assert.equal(isUuid(bad), false, String(bad));
});

const root = fileURLToPath(new URL("..", import.meta.url));
const read = path => readFileSync(join(root, path), "utf8");
function sources(dir) {
  return readdirSync(join(root, dir)).flatMap(name => {
    const path = join(dir, name);
    return statSync(join(root, path)).isDirectory() ? sources(path) : /\.tsx?$/.test(name) ? [path] : [];
  });
}
const console_ = [...sources("components/admin"), ...sources("app/admin"), "lib/admin-api.ts"];

test("the console offers no balance editing, forced outcomes or generic overrides", () => {
  const forbidden = [
    /force[ -_]?(complete|fail|release|approve)/i,
    /mark (kyc|identity|verification) approved/i,
    /set[ _-]?balance|edit[ _-]?balance|balance_override/i,
    /webhooks?\/[^"'`]*replay|replay[ _-]?webhook/i,
    /remember[ -_]?me/i,
  ];
  for (const file of console_) {
    const text = read(file);
    for (const pattern of forbidden) assert.doesNotMatch(text, pattern, `${file} matches ${pattern}`);
  }
});

test("operator identity never comes from the browser", () => {
  for (const file of console_) assert.doesNotMatch(read(file), /operator_id|actor_id\s*:/, file);
});

test("credentials and secrets are never stored in browser storage", () => {
  for (const file of console_) assert.doesNotMatch(read(file), /localStorage|sessionStorage|document\.cookie/, file);
});

test("webhook evidence opens only through its audited endpoint and is never replayed", () => {
  const screen = read("components/admin/screens-platform.tsx");
  // Opening is a POST to its own endpoint (step-up and audit happen server-side).
  assert.match(screen, /\/api\/v1\/admin\/webhooks\/\$\{id\}\/evidence\/open`, \{ method: "POST"/);
  // State, holds and deletion are separate, reasoned actions; there is no replay.
  for (const action of ["hold", "release", "delete"]) {
    assert.match(screen, new RegExp(`/evidence/${action}\``));
  }
  assert.doesNotMatch(screen, /evidence\/replay|reprocess/i);
  // Recovery is the existing deposit inspection, not a second execution path.
  assert.match(screen, /\/api\/v1\/admin\/deposits\/recoveries/);
});

test("the console is gated, uncached and not indexed", () => {
  const middleware = read("middleware.ts");
  assert.match(middleware, /__Host-deypay_admin/);
  assert.match(middleware, /"\/admin\/sign-in", "\/admin\/invitation"/);
  assert.match(middleware, /X-Robots-Tag", "noindex, nofollow"/);
  assert.match(read("app/admin/layout.tsx"), /index:\s*false/);
});

test("every console navigation entry has a page", () => {
  const shell = read("components/admin/console-shell.tsx");
  const hrefs = [...shell.matchAll(/href: "(\/admin[^"]*)"/g)].map(m => m[1]);
  assert.ok(hrefs.length >= 15);
  for (const href of hrefs) {
    const page = join("app/admin/(console)", href.replace(/^\/admin\/?/, ""), "page.tsx");
    assert.ok(statSync(join(root, page)).isFile(), page);
  }
});

test("invitation tokens travel only in the URL fragment", () => {
  const forms = read("components/admin/auth-forms.tsx");
  assert.match(forms, /location\.hash/);
  assert.match(forms, /history\.replaceState/);
  assert.doesNotMatch(forms, /searchParams\.get\("token"\)/);
});

test("corporate holdings preserve zero, stale, unavailable and asset boundaries", () => {
  const row = { asset: "USDC", precision: 6, reported_balance_minor: "0", freshness: "CURRENT" };
  assert.equal(observedHolding([row]), "0.00 USDC");
  assert.equal(observedHolding([row, { ...row, reported_balance_minor: null }]), "Unavailable");
  assert.equal(observedHolding([row, { ...row, asset: "USDT" }]), "Unavailable");
  assert.equal(observedHolding([{ ...row, freshness: "STALE", reported_balance_minor: "300001" }]), "Stale · 0.300001 USDC");
  assert.equal(observedHolding([]), "Unavailable");
});

test("base units read exactly as token units and chain values link to the right explorer", async () => {
  const { tokenUnits, middleTruncate, explorerUrl, isChainValue } = await import("../lib/admin-format.ts");
  assert.equal(tokenUnits("1010247", 6), "1.010247");
  assert.equal(tokenUnits("100000000", 6), "100");
  assert.equal(tokenUnits("1", 6), "0.000001");
  assert.equal(tokenUnits("1234567000000", 6), "1,234,567");
  assert.equal(tokenUnits("0", 6), "0");
  for (const [base, decimals] of [["1.5", 6], ["-1", 6], ["1", 37], ["1", 1.5]]) assert.equal(tokenUnits(base, decimals), null);
  const sig = "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW";
  const evm = "0x" + "ab".repeat(32);
  assert.ok(isChainValue(sig) && isChainValue(evm) && !isChainValue("DP-1234"));
  assert.equal(middleTruncate(evm), "0xababab…ababab");
  assert.equal(explorerUrl("solana", sig, "tx"), `https://solscan.io/tx/${sig}`);
  assert.equal(explorerUrl("SOLANA", "9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin", "address"), "https://solscan.io/account/9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin");
  assert.equal(explorerUrl("polygon", evm, "tx"), `https://polygonscan.com/tx/${evm}`);
  assert.equal(explorerUrl("polygon", sig, "tx"), null, "a Solana value never links to PolygonScan");
  assert.equal(explorerUrl("base", evm, "tx"), null);
  assert.equal(explorerUrl(null, evm, "tx"), null);
});
