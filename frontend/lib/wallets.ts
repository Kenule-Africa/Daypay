// Display rules for wallet data. Amounts arrive as exact decimal strings from
// the DeyPay ledger; display only groups digits and drops trailing zeros
// beyond two decimals, so nothing is ever rounded.
import type { Wallet, AddressStatus, WalletRestriction, WalletStatus } from "./contracts";

const WALLET_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function isWalletId(value: string): boolean {
  return WALLET_ID.test(value);
}

/** "1234567.500000" → "1,234,567.50". Returns null for anything that is not an exact amount. */
export function displayAmount(value: string): string | null {
  const match = /^(0|[1-9]\d*)(?:\.(\d+))?$/.exec(value);
  if (!match) return null;
  const whole = match[1].replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  const fraction = (match[2] ?? "").replace(/0+$/, "").padEnd(2, "0");
  return `${whole}.${fraction}`;
}

/**
 * The wallet home's amounts (DEC-061): at most three decimals, cut rather than rounded so a
 * balance never looks larger than it is, and a non-zero amount below 0.001 reads "<0.001", never
 * zero. Accepts an exact amount or displayAmount's grouped text. Presentation only: the asset page
 * and receipts show the exact amount.
 */
export function briefAmount(value: string): string | null {
  const match = /^(0|[1-9]\d*)(?:\.(\d+))?$/.exec(value.replace(/,(?=\d{3}(\D|$))/g, ""));
  if (!match) return null;
  const digits = match[2] ?? "";
  const kept = digits.slice(0, 3);
  if (match[1] === "0" && !/[1-9]/.test(kept) && /[1-9]/.test(digits)) return "<0.001";
  const whole = match[1].replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${whole}.${kept.replace(/0+$/, "").padEnd(2, "0")}`;
}

export type Tone = "positive" | "caution" | "danger" | "neutral";

export const walletStatus: Record<WalletStatus, { label: string; tone: Tone }> = {
  provisioning: { label: "Being set up", tone: "neutral" },
  active: { label: "Active", tone: "positive" },
  restricted: { label: "Restricted", tone: "caution" },
  suspended: { label: "Suspended", tone: "danger" },
  closed: { label: "Closed", tone: "neutral" },
};

/** Customer-facing explanations. They never reveal compliance details. */
export const restrictionText: Record<WalletRestriction, string> = {
  wallet_provisioning: "This wallet is still being set up.",
  wallet_restricted: "Payments out of this wallet are restricted.",
  wallet_suspended: "This wallet is suspended. Contact support for help.",
  wallet_closed: "This wallet is closed. Its history stays available.",
  account_restricted: "Your account has a restriction, so some features are unavailable.",
  kyc_required: "Identity verification is needed to send, convert or withdraw funds.",
  asset_unavailable: "This asset is temporarily unavailable.",
  asset_on_hold: "This asset is on hold while DeyPay completes a review.",
  financial_activity_not_enabled: "Deposits, transfers and withdrawals aren't open yet.",
};

export const addressStatus: Record<AddressStatus, string> = {
  active: "Ready",
  pending: "Being prepared",
  not_requested: "Not requested",
  unavailable: "Not available",
};

// Add exact microdollars first, then round the estimate once to the nearest kobo.
export function nairaEstimate(wallets: Wallet[], field: "total" | "available" = "total"): string {
  const unavailable = "Naira estimate unavailable";
  const rate = wallets[0]?.ngn_rate;
  if (!rate || !/^\d{1,30}(\.\d{1,30})?$/.test(rate)) return unavailable;
  const [whole, fraction = ""] = rate.split(".");
  const numerator = BigInt(whole + fraction);
  if (!numerator) return unavailable;
  let micros = BigInt(0);
  for (const wallet of wallets) {
    const amount = wallet.balance?.[field];
    if (wallet.ngn_rate !== rate || !amount || !/^\d+(\.\d{1,6})?$/.test(amount)) return unavailable;
    const [units, digits = ""] = amount.split(".");
    micros += BigInt(units + digits.padEnd(6, "0"));
  }
  const divisor = BigInt("1" + "0".repeat(fraction.length + 4));
  const kobo = ((micros * numerator + divisor / BigInt(2)) / divisor).toString().padStart(3, "0");
  return "≈ ₦" + displayAmount(kobo.slice(0, -2) + "." + kobo.slice(-2));
}

export function combinedEstimate(wallets: Wallet[], field: "total" | "available" = "total"): string {
  return wallets.length === 2 && ["USDC", "USDT"].every(asset => wallets.some(w => w.asset === asset))
    ? nairaEstimate(wallets, field) : "Naira estimate unavailable";
}

/**
 * The combined dollar value of USDC and USDT, added exactly in microdollars from the ledger's
 * decimal strings. Each stablecoin is counted at one US dollar for display only; it is not a
 * conversion quote. Null when any balance is missing or malformed.
 */
export function stablecoinTotal(wallets: Wallet[], field: "total" | "available" = "available"): string | null {
  if (wallets.length === 0) return null;
  let micros = BigInt(0);
  for (const wallet of wallets) {
    const amount = wallet.balance?.[field];
    if (!amount || !/^\d+(\.\d{1,6})?$/.test(amount)) return null;
    const [units, digits = ""] = amount.split(".");
    micros += BigInt(units + digits.padEnd(6, "0"));
  }
  const text = micros.toString().padStart(7, "0");
  return displayAmount(`${text.slice(0, -6)}.${text.slice(-6)}`);
}

/**
 * Each wallet's share of the combined available balance, in whole percent, for the balance card's
 * composition bar. Shares are computed from exact micro-units and are display-only. Empty when
 * the total is zero or any balance is missing or malformed, so no invented split is ever shown.
 */
export function assetShares(wallets: Wallet[]): { asset: string; percent: number }[] {
  const parts: { asset: string; micros: bigint }[] = [];
  for (const wallet of wallets) {
    const amount = wallet.balance?.available;
    if (!amount || !/^\d+(\.\d{1,6})?$/.test(amount)) return [];
    const [units, digits = ""] = amount.split(".");
    parts.push({ asset: wallet.asset, micros: BigInt(units + digits.padEnd(6, "0")) });
  }
  const total = parts.reduce((sum, part) => sum + part.micros, BigInt(0));
  if (total === BigInt(0)) return [];
  return parts
    .filter(part => part.micros > BigInt(0))
    .map(part => ({ asset: part.asset, percent: Math.max(1, Number((part.micros * BigInt(100) + total / BigInt(2)) / total)) }));
}
