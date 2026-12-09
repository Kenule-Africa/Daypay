// Bank logos are presentation only. The provider's institution directory
// (GET /api/v1/banks) stays the source of truth for which institutions exist,
// their names and codes, and payments are routed by code alone; a logo never
// affects routing and never stands for verification.
//
// A logo is shown only when both the exact institution code and the
// institution name recorded with the logo match what the provider returned
// (case and spacing aside; no fuzzy matching). A code the provider reuses or
// reassigns therefore shows the default icon rather than another
// institution's logo, as does anything without an approved local asset.
//
// Add a logo by placing the sanitised file at public/banks/<country>/<code>.<ext>
// and recording it here with its source and usage terms; tests check that
// every entry's file exists and contains nothing executable or external.
// See docs/engineering/WALLET-OPERATIONS.md ("Bank logos").

export type BankLogoAsset = {
  /** File extension of public/banks/<country>/<code>.<ext>. */
  ext: "svg" | "png";
  /** The institution's name exactly as the provider's directory issues it for this code. */
  institution: string;
  /** Where the file was obtained (an official brand page or a licensed repository). */
  source: string;
  /** The terms under which DeyPay may display it. */
  terms: string;
};

/** Terms for an institution's own site icon, used only to identify that institution. */
const OFFICIAL = (owner: string) =>
  `Official ${owner} website icon, unmodified; trademark of ${owner}, displayed only to identify the institution the customer chose. No endorsement implied.`;

/**
 * Approved logo assets by lower-case ISO country and provider institution code.
 * Codes are strings: leading zeros matter ("058") and digital or microfinance
 * institutions use longer codes ("090267").
 */
export const BANK_LOGOS: Readonly<Record<string, Readonly<Record<string, BankLogoAsset>>>> = {
  // OnSwitch NG institution codes and names, as issued by the production
  // directory (GET /institution?country=NG&currency=NGN&channel=BANK, 2026-12-09).
  ng: {
    "000001": { ext: "png", institution: "Sterling Bank", source: "https://sterling.ng/wp-content/uploads/2019/02/cropped-cropped-cropped-Sterling_favicon-192x192.png", terms: OFFICIAL("Sterling Bank") },
    "000002": { ext: "png", institution: "Keystone Bank", source: "https://www.keystonebankng.com/wp-content/uploads/2020/11/cropped-favicon-192x192.png", terms: OFFICIAL("Keystone Bank") },
    "000007": { ext: "svg", institution: "Fidelity Bank", source: "https://www.fidelitybank.ng/wp-content/uploads/2020/08/Fidelity-Bank-Icon-FAV-1-1.svg", terms: OFFICIAL("Fidelity Bank") },
    "000016": { ext: "png", institution: "First Bank", source: "https://firstbankgroup.com/ng/wp-content/uploads/2021/04/First-Bank-Nigeria-favicon.png", terms: OFFICIAL("First Bank of Nigeria") },
    "000017": { ext: "svg", institution: "Wema Bank", source: "https://www.wemabank.com/wema.svg", terms: OFFICIAL("Wema Bank") },
    "000022": { ext: "png", institution: "Suntrust Bank Nigeria Limited", source: "https://suntrustng.com/wp-content/uploads/2021/06/cropped-cropped-logo-192x192.png", terms: OFFICIAL("SunTrust Bank Nigeria") },
    "000023": { ext: "png", institution: "Providus Bank", source: "https://www.providusbank.com/apple-touch-icon.png", terms: OFFICIAL("Providus Bank") },
    "000030": { ext: "png", institution: "Parallex", source: "https://www.parallexbank.com/favicon_io/apple-touch-icon.png", terms: OFFICIAL("Parallex Bank") },
    "000034": { ext: "png", institution: "Signature Bank", source: "https://www.signaturebankng.com/apple-touch-icon.png", terms: OFFICIAL("Signature Bank") },
    "090267": { ext: "png", institution: "Kuda Microfinance Bank", source: "https://www.kuda.com/wp-content/uploads/2026/07/cropped-Favicon-1-192x192.png", terms: OFFICIAL("Kuda Microfinance Bank") },
    "090405": { ext: "svg", institution: "Moniepoint Microfinance Bank", source: "https://moniepoint.com/icon.svg", terms: OFFICIAL("Moniepoint Microfinance Bank") },
  },
};

export const DEFAULT_BANK_LOGO = "/banks/default.svg";

const COUNTRY = /^[a-z]{2}$/;
const CODE = /^[0-9A-Za-z]{1,20}$/;

/** A provider institution code exactly as received, or null when it can't name a file safely. */
export function institutionCode(value: unknown): string | null {
  if (typeof value !== "string") return null;
  return CODE.test(value) ? value : null;
}

/** A name compared for identity: Unicode-normalised, trimmed, spacing collapsed, case ignored. Nothing else. */
export function institutionIdentity(name: unknown): string | null {
  if (typeof name !== "string") return null;
  const identity = name.normalize("NFKC").trim().replace(/\s+/g, " ").toLowerCase();
  return identity ? identity : null;
}

/**
 * The local logo path for an institution, or the default icon unless an
 * approved logo is recorded for exactly this code and this institution name.
 */
export function bankLogoSrc(country: string, code: unknown, name: unknown): string {
  const place = country.toLowerCase();
  const id = institutionCode(code);
  const identity = institutionIdentity(name);
  if (!COUNTRY.test(place) || !id || !identity) return DEFAULT_BANK_LOGO;
  const asset = Object.prototype.hasOwnProperty.call(BANK_LOGOS, place) && Object.prototype.hasOwnProperty.call(BANK_LOGOS[place], id) ? BANK_LOGOS[place][id] : null;
  if (!asset || institutionIdentity(asset.institution) !== identity) return DEFAULT_BANK_LOGO;
  return `/banks/${place}/${id}.${asset.ext}`;
}

/** Which institutions of a directory show an approved logo (for coverage reports). */
export function logoCoverage(country: string, institutions: { code: string; name: string }[]): { covered: number; missing: { code: string; name: string }[] } {
  const missing = institutions.filter(item => bankLogoSrc(country, item.code, item.name) === DEFAULT_BANK_LOGO);
  return { covered: institutions.length - missing.length, missing };
}
