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
