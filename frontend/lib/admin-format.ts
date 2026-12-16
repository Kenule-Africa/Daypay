// Display helpers for administrative records. Amounts arrive as integer
// minor-unit strings with their asset's precision; they are formatted with
// string arithmetic only, never through floating point, and always with the
// asset symbol so different assets are never read as one figure.

export type AssetRef = { id?: string; symbol?: string; precision?: number; type?: string };

export function formatMinor(minor: string | number | null | undefined, asset?: AssetRef | null): string {
  if (minor === null || minor === undefined || minor === "") return "—";
  const raw = String(minor);
  if (!/^-?\d+$/.test(raw)) return raw;
  const negative = raw.startsWith("-");
  const digits = negative ? raw.slice(1) : raw;
  const precision = asset?.precision ?? 0;
  let whole = digits;
  let fraction = "";
  if (precision > 0) {
    const padded = digits.padStart(precision + 1, "0");
    whole = padded.slice(0, -precision);
    fraction = padded.slice(-precision).replace(/0+$/, "");
    const minimum = asset?.type === "FIAT" ? 2 : Math.min(2, precision);
    fraction = fraction.padEnd(minimum, "0");
  }
  const grouped = whole.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  const number = `${negative ? "-" : ""}${grouped}${fraction ? `.${fraction}` : ""}`;
  return asset?.symbol ? `${number} ${asset.symbol}` : number;
}

const dateTime = new Intl.DateTimeFormat("en-GB", {
  day: "2-digit",
  month: "short",
  year: "numeric",
  hour: "2-digit",
  minute: "2-digit",
  timeZone: "Africa/Lagos",
});

export function formatTime(value: unknown): string {
  if (typeof value !== "string" || !value) return "—";
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? value : `${dateTime.format(date)} WAT`;
}

const ACRONYMS = new Set(["id", "kyc", "ngn", "usd", "api", "mfa", "otp", "aml", "sha256", "url"]);

/** `withdrawal_resolutions` → "Withdrawal resolutions". */
export function humanize(key: string): string {
  const words = key.replace(/_minor$/, "").split(/[_\s]+/).filter(Boolean);
  return words
    .map((word, index) => {
      if (ACRONYMS.has(word.toLowerCase())) return word.toUpperCase();
      return index === 0 ? word.charAt(0).toUpperCase() + word.slice(1).toLowerCase() : word.toLowerCase();
    })
    .join(" ");
}

/** `UNDER_REVIEW` → "Under review". */
export function statusLabel(value: string): string {
  return humanize(value.toLowerCase());
}

/**
 * A base-unit token amount in token units, exactly (DEC-061): "1010247" with 6 decimals is
 * "1.010247". Null when either value is not exact, so nothing is ever guessed.
 */
export function tokenUnits(base: string, decimals: number): string | null {
  if (!/^\d{1,78}$/.test(base) || !Number.isInteger(decimals) || decimals < 0 || decimals > 36) return null;
  const digits = base.replace(/^0+(?=\d)/, "").padStart(decimals + 1, "0");
  const whole = digits.slice(0, digits.length - decimals).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  const fraction = digits.slice(digits.length - decimals).replace(/0+$/, "");
  return fraction ? `${whole}.${fraction}` : whole;
}

/** A chain hash or address: an EVM hex value or a base58 Solana value. */
export function isChainValue(value: string): boolean {
  return /^0x[0-9a-fA-F]{40,64}$/.test(value) || /^[1-9A-HJ-NP-Za-km-z]{32,88}$/.test(value);
}

/** "0x1234…cdef": both ends stay readable; the full value goes in the title and copy. */
export function middleTruncate(value: string, keep = 6): string {
  return value.length > keep * 2 + 3 ? `${value.slice(0, keep + (value.startsWith("0x") ? 2 : 0))}…${value.slice(-keep)}` : value;
}

/**
 * The public explorer page for a transaction or address on DeyPay's networks: Solscan for Solana,
 * PolygonScan for Polygon. Null for any other network or a value that is not a chain value.
 */
export function explorerUrl(network: unknown, value: string, kind: "tx" | "address"): string | null {
  if (typeof network !== "string" || !isChainValue(value)) return null;
  const code = network.toLowerCase();
  if (code.includes("solana") && !value.startsWith("0x")) {
    return `https://solscan.io/${kind === "tx" ? "tx" : "account"}/${value}`;
  }
  if (code.includes("polygon") && value.startsWith("0x")) {
    return `https://polygonscan.com/${kind}/${value}`;
  }
  return null;
}

export function shortId(id: string): string {
  return id.length > 12 ? `${id.slice(0, 8)}…` : id;
}

export function isAsset(value: unknown): value is AssetRef {
  return !!value && typeof value === "object" && !Array.isArray(value) && "symbol" in value && "precision" in value;
}

export type RevenueRoute = {
  asset: string;
  precision: number;
  network_code: string;
  reported_balance_minor: string | null;
  reported_at: string | null;
  freshness: "CURRENT" | "STALE" | "UNAVAILABLE";
  treasury_minor: string;
  pending_settlement_minor: string;
  uncollected_in_custody_minor: string;
};

export function observedHolding(rows: RevenueRoute[]): string {
  const first = rows[0];
  if (!first || rows.some(r => r.asset !== first.asset || r.precision !== first.precision ||
    r.freshness === "UNAVAILABLE" || !/^[0-9]+$/.test(r.reported_balance_minor ?? ""))) return "Unavailable";
  const total = rows.reduce((sum, row) => sum + BigInt(row.reported_balance_minor!), BigInt(0));
  const label = formatMinor(String(total), { symbol: first.asset, precision: first.precision });
  return rows.some(row => row.freshness === "STALE") ? "Stale · " + label : label;
}
