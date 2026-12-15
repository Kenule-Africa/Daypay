/**
 * DeyPay's intended currency coverage.
 *
 * Source: the payout coverage documented for DeyPay's settlement infrastructure (the DeyPay
 * repository, docs/providers/Switch-Docs/countries.md and guides/get-currencies.md, coverage
 * response dated 2026-08-04). The provider is an internal reference and is not named publicly.
 *
 * - `payout`: stablecoins can be converted and paid out in this currency (OFFRAMP). True for all.
 * - `funding`: this currency can be used to buy stablecoins (ONRAMP).
 * - `channels`: how the money arrives locally.
 *
 * These are local settlement currencies, not wallet balances: DeyPay balances are held in
 * USDC and USDT. Availability per country is subject to launch approvals. Rates on the page
 * are illustrative examples, never live quotes.
 */

export type Region = "West Africa" | "East Africa" | "Central Africa" | "Southern Africa";
export type Channel = "Bank" | "Mobile money";

export type Corridor = {
  country: string;
  iso: string; // ISO 3166-1 alpha-2, lower case, matches /site/flags/{iso}.svg
  currency: string; // ISO 4217
  currencyName: string;
  region: Region;
  channels: Channel[];
  funding: boolean;
  payout: true;
  /** Illustrative units of local currency per 1 USDT. Example only, not a quote. */
  exampleRate: number;
};

export const corridors: Corridor[] = [
  { country: "Nigeria", iso: "ng", currency: "NGN", currencyName: "Nigerian naira", region: "West Africa", channels: ["Bank"], funding: true, payout: true, exampleRate: 1520 },
  { country: "Ghana", iso: "gh", currency: "GHS", currencyName: "Ghanaian cedi", region: "West Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 12.4 },
  { country: "Kenya", iso: "ke", currency: "KES", currencyName: "Kenyan shilling", region: "East Africa", channels: ["Mobile money", "Bank"], funding: true, payout: true, exampleRate: 129.2 },
  { country: "South Africa", iso: "za", currency: "ZAR", currencyName: "South African rand", region: "Southern Africa", channels: ["Bank"], funding: false, payout: true, exampleRate: 18.1 },
  { country: "Côte d'Ivoire", iso: "ci", currency: "XOF", currencyName: "West African CFA franc", region: "West Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 566 },
  { country: "Senegal", iso: "sn", currency: "XOF", currencyName: "West African CFA franc", region: "West Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 566 },
  { country: "Benin", iso: "bj", currency: "XOF", currencyName: "West African CFA franc", region: "West Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 566 },
  { country: "Mali", iso: "ml", currency: "XOF", currencyName: "West African CFA franc", region: "West Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 566 },
  { country: "Gambia", iso: "gm", currency: "GMD", currencyName: "Gambian dalasi", region: "West Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 71.5 },
  { country: "Guinea", iso: "gn", currency: "GNF", currencyName: "Guinean franc", region: "West Africa", channels: ["Mobile money"], funding: false, payout: true, exampleRate: 8650 },
  { country: "Liberia", iso: "lr", currency: "LRD", currencyName: "Liberian dollar", region: "West Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 182 },
  { country: "Sierra Leone", iso: "sl", currency: "SLE", currencyName: "Sierra Leonean leone", region: "West Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 22.8 },
  { country: "Uganda", iso: "ug", currency: "UGX", currencyName: "Ugandan shilling", region: "East Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 3680 },
  { country: "Tanzania", iso: "tz", currency: "TZS", currencyName: "Tanzanian shilling", region: "East Africa", channels: ["Mobile money", "Bank"], funding: true, payout: true, exampleRate: 2590 },
  { country: "Rwanda", iso: "rw", currency: "RWF", currencyName: "Rwandan franc", region: "East Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 1440 },
  { country: "Ethiopia", iso: "et", currency: "ETB", currencyName: "Ethiopian birr", region: "East Africa", channels: ["Mobile money"], funding: false, payout: true, exampleRate: 138 },
  { country: "Malawi", iso: "mw", currency: "MWK", currencyName: "Malawian kwacha", region: "East Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 1735 },
  { country: "Zambia", iso: "zm", currency: "ZMW", currencyName: "Zambian kwacha", region: "East Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 26.4 },
  { country: "Cameroon", iso: "cm", currency: "XAF", currencyName: "Central African CFA franc", region: "Central Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 566 },
  { country: "Gabon", iso: "ga", currency: "XAF", currencyName: "Central African CFA franc", region: "Central Africa", channels: ["Mobile money"], funding: false, payout: true, exampleRate: 566 },
  { country: "DR Congo", iso: "cd", currency: "CDF", currencyName: "Congolese franc", region: "Central Africa", channels: ["Mobile money"], funding: true, payout: true, exampleRate: 2860 },
];

export const regions: Region[] = ["West Africa", "East Africa", "Central Africa", "Southern Africa"];

/** Distinct currencies, in directory order. */
export const currencyCount = new Set(corridors.map((c) => c.currency)).size;

/** Digital assets DeyPay customers hold. Icons: CoinGecko (see public/tokens). */
export const walletAssets = [
  { code: "USDC", name: "USD Coin", icon: "/tokens/usdc.png" },
  { code: "USDT", name: "Tether USD", icon: "/tokens/usdt.png" },
] as const;

export function formatLocal(amount: number, currency: string) {
  const digits = amount >= 1000 ? 0 : 2;
  return `${amount.toLocaleString("en-US", { minimumFractionDigits: digits, maximumFractionDigits: digits })} ${currency}`;
}
