// Representative administrative browser pass against the disposable release
// stack. The certificate is the installation test CA, so TLS errors are ignored
// only for these two hostnames.
import { readFileSync } from "node:fs";
import { createHmac as hmac } from "node:crypto";
import { createRequire } from "node:module";

// ES module resolution ignores NODE_PATH, so load the browser driver from the
// frontend install that the workflow prepared.
const { chromium } = createRequire(new URL("../frontend/package.json", import.meta.url))("playwright-core");

const state = JSON.parse(readFileSync(process.argv[2], "utf8"));
const base = "https://admin.deypay.app";
const pages = [
  ["/admin", "Overview"],
  ["/admin/approvals", "Approvals"],
  ["/admin/customers", "Customers"],
  ["/admin/kyc", "Identity review"],
  ["/admin/transactions", "Transactions"],
  ["/admin/operations", "Deposits & payouts"],
  ["/admin/ledger", "Ledger"],
  ["/admin/reconciliation", "Reconciliation"],
  ["/admin/treasury", "Treasury & revenue"],
  ["/admin/providers", "Providers & jobs"],
  ["/admin/notifications", "Email delivery"],
  ["/admin/support", "Support"],
  ["/admin/risk-cases", "Risk cases"],
  ["/admin/administrators", "Administrators"],
  ["/admin/access-reviews", "Access reviews"],
  ["/admin/audit", "Audit log"],
  ["/admin/emergency", "Emergency controls"],
];

function totp(secret, step) {
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
  let bits = 0, value = 0;
  const raw = [];
  for (const c of secret.replace(/=+$/, "")) {
    value = (value << 5) | alphabet.indexOf(c);
    bits += 5;
    if (bits >= 8) { raw.push((value >>> (bits - 8)) & 255); bits -= 8; }
  }
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(step));
  const mac = hmac("sha1", Buffer.from(raw)).update(counter).digest();
  const offset = mac[19] & 15;
  return String((mac.readUInt32BE(offset) & 0x7fffffff) % 1_000_000).padStart(6, "0");
}

// The server refuses a code from any step at or before the last one accepted,
// so every sign-in waits for a step after the journey's last code.
let lastStep = state.step ?? 0;
async function freshStep() {
  while (Math.floor(Date.now() / 1000 / 30) <= lastStep) await new Promise(r => setTimeout(r, 1000));
  lastStep = Math.floor(Date.now() / 1000 / 30);
  return lastStep;
}

const browser = await chromium.launch({ headless: true });
const widths = [{ width: 390, height: 844 }, { width: 1280, height: 800 }];
try {
  for (const viewport of widths) {
    const page = await browser.newPage({ viewport, ignoreHTTPSErrors: true });
    await page.goto(`${base}/admin/invitation`, { waitUntil: "domcontentloaded" });
    await page.getByRole("heading", { name: "This invitation can't be used", exact: true }).waitFor();
    await page.goto(`${base}/admin/sign-in?reason=expired`, { waitUntil: "domcontentloaded" });
    await page.getByText("Your session ended").waitFor();
    await page.getByRole("heading", { name: "Sign in to administration", exact: true }).waitFor();
    await page.getByLabel("Work email").fill(state.email);
    await page.getByLabel("Password", { exact: true }).fill(state.password);
    await page.getByRole("button", { name: "Continue", exact: true }).click();
    await page.getByRole("heading", { name: "Enter your authenticator code", exact: true }).waitFor();
    await page.getByLabel("Authentication code").fill(totp(state.secret, await freshStep()));
    await page.getByRole("button", { name: "Sign in", exact: true }).click();
    await page.waitForURL("**/admin");
    for (const [path, heading] of pages) {
      await page.goto(base + path, { waitUntil: "domcontentloaded" });
      await page.getByRole("heading", { name: heading, exact: true }).waitFor({ timeout: 20000 });
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth > document.documentElement.clientWidth + 1);
      if (overflow) throw new Error(`${path} overflows at ${viewport.width}px`);
    }
    if (viewport.width < 1024) await page.getByRole("button", { name: "Open menu", exact: true }).click();
    await page.getByRole("button", { name: "Sign out", exact: true }).click();
    await page.getByRole("heading", { name: "Sign in to administration", exact: true }).waitFor();
    await page.goto(`${base}/admin/customers`, { waitUntil: "domcontentloaded" });
    await page.getByRole("heading", { name: "Sign in to administration", exact: true }).waitFor();
    await page.close();
    console.log(`ok - administration at ${viewport.width}px`);
  }
  const customer = await browser.newPage({ ignoreHTTPSErrors: true });
  const missing = await customer.goto("https://deypay.app/admin", { waitUntil: "domcontentloaded" });
  if (missing.status() !== 404) throw new Error("customer host served /admin");
  await customer.close();
  console.log("ok - customer host rejects the console");
} finally {
  await browser.close();
}
