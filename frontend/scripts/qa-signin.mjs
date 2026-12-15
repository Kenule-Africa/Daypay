// Opens Chrome on the deployed sign-in page so the owner can sign in the dedicated QA customer.
// The password and any code are typed by the person, never read or stored by this script. Once
// the account area loads, the browser session is saved to the gitignored .qa/ folder.
// Usage: node --env-file=.env.qa scripts/qa-signin.mjs
import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { chromium } from "playwright-core";
import { qaConfig } from "./qa-config.mjs";

const config = qaConfig();
mkdirSync(dirname(config.state), { recursive: true });
const browser = await chromium.launch({ headless: false, ...(config.chrome ? { executablePath: config.chrome } : { channel: "chrome" }) });
try {
  const context = await browser.newContext();
  const page = await context.newPage();
  await page.goto(`${config.origin}/login?next=%2Fapp`);
  console.log(`Sign in as ${config.email} in the Chrome window. Waiting up to 10 minutes…`);
  await page.waitForURL(url => new URL(url).pathname.startsWith("/app"), { timeout: 600_000 });
  const me = await page.evaluate(async () => {
    const response = await fetch("/api/v1/me", { headers: { accept: "application/json" } });
    return response.ok ? (await response.json()).data : null;
  });
  if (!me || String(me.email).toLowerCase() !== config.email) {
    throw new Error("The signed-in account is not DEYPAY_QA_EMAIL. Nothing was saved.");
  }
  await context.storageState({ path: config.state });
  console.log(`Saved the QA session to ${config.state}. Delete it when QA is finished.`);
} finally {
  await browser.close();
}
