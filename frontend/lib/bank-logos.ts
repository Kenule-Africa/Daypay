// Bank logos are presentation only. The provider's institution directory
// (GET /api/v1/banks) stays the source of truth for which institutions exist,
// their names and codes; a logo is looked up by country and the exact
// institution code the provider returned, and anything without an approved
// local asset shows the default icon.
//
// Add a logo by placing the sanitised file at public/banks/<country>/<code>.<ext>
// and recording it here with its source and usage terms; tests check that
// every entry's file exists and contains nothing executable or external.
// See docs/engineering/WALLET-OPERATIONS.md ("Bank logos").

export type BankLogoAsset = {
  /** File extension of public/banks/<country>/<code>.<ext>. */
  ext: "svg" | "png";
  /** Where the file was obtained (an official brand page or a licensed repository). */
  source: string;
  /** The terms under which DeyPay may display it. */
  terms: string;
};

/**
 * Approved logo assets by lower-case ISO country and provider institution code.
 * Codes are strings: leading zeros matter ("058") and digital or microfinance
 * institutions use longer codes ("090267").
 */
export const BANK_LOGOS: Readonly<Record<string, Readonly<Record<string, BankLogoAsset>>>> = {
  ng: {},
};

export const DEFAULT_BANK_LOGO = "/banks/default.svg";

const COUNTRY = /^[a-z]{2}$/;
const CODE = /^[0-9A-Za-z]{1,20}$/;

/** A provider institution code exactly as received, or null when it can't name a file safely. */
export function institutionCode(value: unknown): string | null {
  if (typeof value !== "string") return null;
  return CODE.test(value) ? value : null;
}

/** The local logo path for an institution, or the default icon when none is approved. */
export function bankLogoSrc(country: string, code: unknown): string {
  const place = country.toLowerCase();
  const id = institutionCode(code);
  if (!COUNTRY.test(place) || !id) return DEFAULT_BANK_LOGO;
  const asset = Object.prototype.hasOwnProperty.call(BANK_LOGOS, place) && Object.prototype.hasOwnProperty.call(BANK_LOGOS[place], id) ? BANK_LOGOS[place][id] : null;
  return asset ? `/banks/${place}/${id}.${asset.ext}` : DEFAULT_BANK_LOGO;
}

/** How many of the given institution codes have an approved logo (for coverage reports). */
export function logoCoverage(country: string, codes: string[]): { covered: number; missing: string[] } {
  const missing = codes.filter(code => bankLogoSrc(country, code) === DEFAULT_BANK_LOGO);
  return { covered: codes.length - missing.length, missing };
}
