// Settings and safety rules shared by the real-backend QA scripts. See .env.qa.example.

/** Screens a signed-in customer can open by reading only. Nothing here submits anything. */
export const QA_SCREENS = [
  "/app", "/app/payments", "/app/activity", "/app/deposits", "/app/receive", "/app/add-money", "/app/convert",
  "/app/cash-out", "/app/pay-anyone", "/app/withdraw", "/app/payments/send", "/app/beneficiaries", "/app/profile",
  "/app/profile/details", "/app/security", "/app/preferences", "/app/notifications", "/app/verification",
  "/app/support", "/app/requests", "/app/trade", "/app/trade/predictions", "/app/trade/gift-cards",
];

export const QA_WIDTHS = [320, 360, 375, 390, 430, 768, 1024, 1440];

/** Validates the QA settings; throws with a plain message when something is missing or unsafe. */
export function qaConfig(env = process.env) {
  const base = env.DEYPAY_QA_BASE_URL ?? "";
  let url;
  try {
    url = new URL(base);
  } catch {
    throw new Error("Set DEYPAY_QA_BASE_URL to the deployed site, for example https://deypay.app");
  }
  if (url.protocol !== "https:" || url.href !== `${url.origin}/`) {
    throw new Error("DEYPAY_QA_BASE_URL must be an HTTPS origin with no path");
  }
  const email = (env.DEYPAY_QA_EMAIL ?? "").trim().toLowerCase();
  if (!/^[^\s@]+@[^\s@]+$/.test(email)) throw new Error("Set DEYPAY_QA_EMAIL to the dedicated QA customer's email");
  const state = env.DEYPAY_QA_STORAGE_STATE || ".qa/deypay-qa-state.json";
  if (!state.startsWith(".qa/")) throw new Error("Keep DEYPAY_QA_STORAGE_STATE inside the gitignored .qa/ folder");
  return { origin: url.origin, email, state, chrome: env.DEYPAY_QA_CHROME || undefined };
}

/**
 * Only reading is allowed: any request to the site other than GET or HEAD is blocked, API calls
 * and page posts (server actions) alike. Requests to other origins (fonts, images) are untouched.
 */
export function allowedDuringQa(method, url, origin) {
  if (new URL(url).origin !== origin) return true;
  return method === "GET" || method === "HEAD";
}
