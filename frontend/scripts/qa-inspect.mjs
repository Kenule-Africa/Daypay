// Read-only inspection of the deployed customer app with the saved QA session. Every request to
// the site other than GET or HEAD is blocked before it leaves the browser, so nothing is sent, paid,
// verified or changed. Writes screenshots and report.json to .qa/.
// Usage: node --env-file=.env.qa scripts/qa-inspect.mjs
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { chromium } from "playwright-core";
import { QA_SCREENS, QA_WIDTHS, allowedDuringQa, qaConfig } from "./qa-config.mjs";

const config = qaConfig();
if (!existsSync(config.state)) throw new Error(`No saved session at ${config.state}. Run scripts/qa-signin.mjs first.`);
mkdirSync(".qa/shots", { recursive: true });
const browser = await chromium.launch(config.chrome ? { executablePath: config.chrome } : { channel: "chrome" });
const report = [];
let blocked = 0;
try {
  for (const width of QA_WIDTHS) {
    const context = await browser.newContext({ storageState: config.state, viewport: { width, height: width < 768 ? 844 : 900 } });
    await context.route("**/*", route => {
      const request = route.request();
      if (allowedDuringQa(request.method(), request.url(), config.origin)) return route.continue();
      blocked += 1;
      return route.abort();
    });
    const page = await context.newPage();
    // Never inspect anyone but the dedicated QA customer.
    await page.goto(`${config.origin}/app`);
    const me = await page.evaluate(async () => {
      const response = await fetch("/api/v1/me", { headers: { accept: "application/json" } });
      return response.ok ? (await response.json()).data : null;
    });
    if (!me || String(me.email).toLowerCase() !== config.email) {
      throw new Error("The saved session is signed out or is not DEYPAY_QA_EMAIL. Run scripts/qa-signin.mjs again.");
    }
    for (const path of QA_SCREENS) {
      const errors = [];
      page.removeAllListeners("pageerror");
      page.on("pageerror", error => errors.push(error.message));
      const response = await page.goto(config.origin + path, { waitUntil: "networkidle" });
      const facts = await page.evaluate(() => ({
        path: location.pathname,
        overflow: document.documentElement.scrollWidth - window.innerWidth,
        headers: document.querySelectorAll("[data-app-header]").length,
        backs: document.querySelectorAll('[aria-label="Back"]').length,
        titles: document.querySelectorAll("h1").length,
      }));
      const name = `${path.replaceAll("/", "_") || "_"}-${width}`;
      await page.screenshot({ path: `.qa/shots/${name}.png`, fullPage: true });
      report.push({ width, requested: path, status: response?.status() ?? null, ...facts, errors });
      console.log(`${width}px ${path} → ${facts.path} status=${response?.status()} overflow=${facts.overflow} headers=${facts.headers} errors=${errors.length}`);
    }
    await context.close();
  }
} finally {
  await browser.close();
  writeFileSync(".qa/report.json", JSON.stringify({ origin: config.origin, blockedRequests: blocked, screens: report }, null, 2));
}
const problems = report.filter(row => row.overflow > 0 || row.errors.length > 0 || (row.path !== "/app" && row.path.startsWith("/app") && (row.headers !== 1 || row.backs !== 1)));
console.log(`${report.length} screens inspected, ${blocked} non-GET requests blocked, ${problems.length} with problems. See .qa/report.json.`);
process.exitCode = problems.length ? 1 : 0;
