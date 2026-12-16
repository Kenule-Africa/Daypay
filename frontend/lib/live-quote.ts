// Live quotes (DEC-057): the rules behind the two-field quote used by Add
// Money, Cash Out, Pay Anyone and Convert. The server prices every quote and
// owns its expiry; nothing here estimates an amount. Amounts stay exact
// decimal strings and are never rounded or passed through floating point.
//
// No value imports: this module is loaded directly by the node test runner.

export type QuoteSide = "source" | "destination";

/** Wait this long after the last keystroke before asking for a quote. */
export const QUOTE_DEBOUNCE_MS = 600;
/** Never ask for two quotes closer together than this. */
export const MIN_QUOTE_GAP_MS = 1500;
/** An expired quote is refreshed automatically only after recent activity. */
export const ACTIVE_WINDOW_MS = 2 * 60 * 1000;
/** Automatic refreshes allowed before the customer must act again. */
export const AUTO_REFRESH_LIMIT = 3;
/** Automatic retries of one failed request. */
export const RETRY_LIMIT = 2;
/** Below this many seconds a quote is too close to expiry to confirm. */
export const CONFIRM_MARGIN_SECONDS = 5;

/**
 * What the customer typed, reduced to an amount being typed: digits, at most
 * one decimal point and `decimals` decimal places. Thousands separators and
 * spaces are dropped. "1." and "." are kept so typing isn't interrupted.
 */
export function typedAmount(raw: string, decimals: number): string {
  const cleaned = raw.replace(/[,\s_]/g, "").replace(/[^0-9.]/g, "");
  const dot = cleaned.indexOf(".");
  if (dot === -1) return stripLeadingZeros(cleaned.slice(0, 18));
  const whole = stripLeadingZeros(cleaned.slice(0, dot).slice(0, 18));
  const fraction = cleaned
    .slice(dot + 1)
    .replace(/\./g, "")
    .slice(0, Math.max(0, decimals));
  if (decimals <= 0) return whole;
  return `${whole || "0"}.${fraction}`;
}

function stripLeadingZeros(digits: string): string {
  return digits.replace(/^0+(?=\d)/, "");
}

/**
 * The amount to quote, or null while it is empty, incomplete ("1.") or zero.
 * Trailing zeros of the fraction are dropped ("2.50" → "2.5").
 */
export function quotableAmount(value: string, decimals: number): string | null {
  const match = /^(0|[1-9]\d{0,17})(?:\.(\d+))?$/.exec(value.trim());
  if (!match) return null;
  const fraction = (match[2] ?? "").replace(/0+$/, "");
  if (fraction.length > decimals) return null;
  if (!/[1-9]/.test(match[1] + fraction)) return null;
  return fraction ? `${match[1]}.${fraction}` : match[1];
}

/** "1234567.5" → "1,234,567.5" for display; the value itself never changes. */
export function groupDigits(value: string): string {
  const [whole, fraction] = value.split(".");
  const grouped = whole.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return fraction !== undefined ? `${grouped}.${fraction}` : grouped;
}

/** A display amount with trailing fractional zeros dropped ("9.950000" → "9.95"). */
export function trimAmount(value: string): string {
  if (!value.includes(".")) return value;
  return value.replace(/0+$/, "").replace(/\.$/, "");
}

/** The other side of a two-field quote. */
export function otherSide(side: QuoteSide): QuoteSide {
  return side === "source" ? "destination" : "source";
}

/**
 * When the quote expires on this device's clock. The server's own time is
 * used when it is given, so a device whose clock is wrong still counts down
 * correctly; the earlier of DEYPAY's and the provider's expiry is already
 * the server's `expires_at`.
 */
export function quoteDeadline(
  quote: { expires_at: string; server_time?: string | null },
  receivedAt: number,
): number | null {
  const expires = Date.parse(quote.expires_at);
  if (Number.isNaN(expires)) return null;
  const server = quote.server_time ? Date.parse(quote.server_time) : Number.NaN;
  if (Number.isNaN(server)) return expires;
  return receivedAt + (expires - server);
}

/** Whole seconds left before `deadline`, never negative. */
export function secondsUntil(deadline: number | null, now: number): number | null {
  if (deadline === null) return null;
  return Math.max(0, Math.ceil((deadline - now) / 1000));
}

/** "00:24", "04:05": a compact countdown. */
export function clock(seconds: number): string {
  const safe = Math.max(0, Math.floor(seconds));
  const minutes = Math.floor(safe / 60);
  return `${String(minutes).padStart(2, "0")}:${String(safe % 60).padStart(2, "0")}`;
}

/**
 * A deadline that may be hours or days away: "04:05" under an hour, then
 * "2h 05m", then "3d 4h". Never an unbounded minute count.
 */
export function longClock(seconds: number): string {
  const safe = Math.max(0, Math.floor(seconds));
  if (safe < 3600) return clock(safe);
  const hours = Math.floor(safe / 3600);
  if (hours < 24) return `${hours}h ${String(Math.floor((safe % 3600) / 60)).padStart(2, "0")}m`;
  return `${Math.floor(hours / 24)}d ${hours % 24}h`;
}

/** A canonical key for a quote request: equal keys ask for the same quote. */
export function requestKey(kind: string, body: Record<string, string>): string {
  return `${kind}|${Object.keys(body)
    .sort()
    .map(key => `${key}=${body[key]}`)
    .join("&")}`;
}

type Leg = { amount: string; currency: string };
type Terms = {
  source: Leg;
  destination: Leg;
  rate: string;
  fee: { amount: string | null };
  total_debit: string;
};

/** Whether a refreshed quote's financial terms differ from the reviewed ones. */
export function termsChanged(before: { terms: Terms }, after: { terms: Terms }): boolean {
  const a = before.terms;
  const b = after.terms;
  return (
    a.rate !== b.rate ||
    a.source.amount !== b.source.amount ||
    a.source.currency !== b.source.currency ||
    a.destination.amount !== b.destination.amount ||
    a.destination.currency !== b.destination.currency ||
    (a.fee.amount ?? "") !== (b.fee.amount ?? "") ||
    a.total_debit !== b.total_debit
  );
}

/**
 * How long to wait before retrying a failed quote automatically, or null
 * when the customer must act (a refusal, a limit, an invalid amount). A
 * provider rate limit honours Retry-After and is never shorter than 10 s.
 */
export function retryDelay(code: string, attempt: number, retryAfterSeconds?: number): number | null {
  if (attempt >= RETRY_LIMIT) return null;
  const after = retryAfterSeconds && retryAfterSeconds > 0 ? Math.min(retryAfterSeconds, 120) : undefined;
  switch (code) {
    case "RATE_LIMITED":
      return Math.max(after ?? 10, 10) * 1000;
    case "TRY_AGAIN":
    case "QUOTE_QUEUE_DELAYED":
      return (after ?? 3) * 1000;
    case "RATE_UNAVAILABLE":
      // The provider has no rate right now: one quiet retry after its Retry-After.
      return attempt === 0 ? Math.min(after ?? 60, 60) * 1000 : null;
    case "PROVIDER_TIMEOUT":
    case "NETWORK_ERROR":
      // The server keeps a waiting request and shares it with a retry.
      return attempt === 0 ? 2000 : null;
    default:
      return null;
  }
}

/** The kinds of failure a customer is shown, kept apart (DEC-057). */
export type QuoteProblem =
  | "rate_limited"
  | "timeout"
  | "network"
  | "unavailable"
  | "no_rate"
  | "not_permitted"
  | "amount"
  | "declined"
  | "closed"
  | "limit"
  | "band"
  | "funds"
  | "other";

export function quoteProblem(code: string): QuoteProblem {
  switch (code) {
    case "RATE_LIMITED":
    case "TRY_AGAIN":
    case "QUOTE_QUEUE_DELAYED":
      return "rate_limited";
    case "PROVIDER_TIMEOUT":
      return "timeout";
    case "NETWORK_ERROR":
      return "network";
    case "PROVIDER_UNAVAILABLE":
    case "SERVICE_UNAVAILABLE":
      return "unavailable";
    case "RATE_UNAVAILABLE":
      return "no_rate";
    case "PROVIDER_NOT_PERMITTED":
      return "not_permitted";
    case "INVALID_AMOUNT":
    case "VALIDATION_ERROR":
      return "amount";
    case "QUOTE_UNAVAILABLE":
    case "QUOTE_REJECTED":
      return "declined";
    case "SERVICE_NOT_ENABLED":
    case "SERVICE_NOT_CONFIGURED":
    case "UNSUPPORTED_ASSET":
      return "closed";
    case "LIMIT_EXCEEDED":
      return "limit";
    case "BELOW_PROVIDER_MINIMUM":
    case "ABOVE_PROVIDER_MAXIMUM":
      return "band";
    case "INSUFFICIENT_FUNDS":
      return "funds";
    default:
      return "other";
  }
}

/** Exact comparison of two non-negative decimal strings: -1, 0 or 1. */
export function compareDecimal(a: string, b: string): number {
  const [aw, af = ""] = a.split(".");
  const [bw, bf = ""] = b.split(".");
  const wa = aw.replace(/^0+(?=\d)/, "");
  const wb = bw.replace(/^0+(?=\d)/, "");
  if (wa.length !== wb.length) return wa.length < wb.length ? -1 : 1;
  if (wa !== wb) return wa < wb ? -1 : 1;
  const width = Math.max(af.length, bf.length);
  const fa = af.padEnd(width, "0");
  const fb = bf.padEnd(width, "0");
  if (fa === fb) return 0;
  return fa < fb ? -1 : 1;
}
