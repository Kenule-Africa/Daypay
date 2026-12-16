// How one transaction reads in History (DEC-057): who or what it was with,
// in the customer's own terms, from the activity API's fields only. Nothing
// here invents a name the API doesn't return: a bank payment names the
// verified account holder when the API has one, and otherwise the bank and
// the masked account.
//
// No value imports: this module is loaded directly by the node test runner.
import type { ActivityItem } from "./contracts";

export type HistoryLook = "in" | "out" | "swap";

export type HistoryRow = {
  title: string;
  /** What kind of movement, then when: "Transfer · Today". */
  subtitle: string;
  /** Incoming money is shown in green once it is final. */
  look: HistoryLook;
  /** "+" for money in, "−" for money out, nothing for a swap between own balances. */
  sign: "+" | "−" | "";
  /** Whether the amount is final (credited or completed). */
  final: boolean;
};

const FINAL = new Set(["credited", "completed"]);

/** "GTBank ******6789" → { bank: "GTBank", account: "••6789" }. */
export function bankParts(counterparty: string | null): { bank: string | null; account: string | null } {
  if (!counterparty) return { bank: null, account: null };
  const match = /^(.*?)\s*(\S*\d\S*)$/.exec(counterparty.trim());
  if (!match) return { bank: counterparty.trim() || null, account: null };
  const account = match[2].replace(/^\*+/, "••");
  return { bank: match[1].trim() || null, account };
}

/** "0x1234567890abcdef" → "0x1234…cdef". */
function short(value: string): string {
  return value.length > 14 ? `${value.slice(0, 6)}…${value.slice(-4)}` : value;
}

const LAGOS = "Africa/Lagos";

function dayKey(date: Date): string {
  return date.toLocaleDateString("en-CA", { timeZone: LAGOS });
}

/** "Today", "Yesterday", "12 Dec" or "12 Dec 2025", in Lagos time. */
export function dayLabel(value: string, now: Date): string {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return "";
  const today = dayKey(now);
  const yesterday = dayKey(new Date(now.getTime() - 86_400_000));
  const key = dayKey(date);
  if (key === today) return "Today";
  if (key === yesterday) return "Yesterday";
  const sameYear = key.slice(0, 4) === today.slice(0, 4);
  return date.toLocaleDateString("en-GB", {
    day: "numeric",
    month: "short",
    ...(sameYear ? {} : { year: "numeric" }),
    timeZone: LAGOS,
  });
}

/** "ADA OBI" → "Ada Obi"; a name already in mixed case is kept as written. */
export function displayName(name: string): string {
  const trimmed = name.trim().replace(/\s+/g, " ");
  if (trimmed !== trimmed.toUpperCase()) return trimmed;
  return trimmed.toLowerCase().replace(/(^|[\s'-])(\p{L})/gu, (_, gap: string, letter: string) => gap + letter.toUpperCase());
}

/** The amount a row leads with: the naira that moved for a bank payment or
 * cash out, otherwise the stablecoin. Exact strings, never recomputed. */
export function rowAmount(item: ActivityItem): { value: string; unit: string; fiat: boolean } {
  if ((item.type === "pay_anyone" || item.type === "offramp") && item.fiat_amount && item.fiat_currency) {
    return { value: item.fiat_amount, unit: item.fiat_currency, fiat: true };
  }
  return { value: item.amount, unit: item.asset, fiat: false };
}

const PERSON = new Set(["internal_transfer", "incoming_transfer", "internal_receipt", "ledger_transfer"]);

export function historyRow(item: ActivityItem, now: Date): HistoryRow {
  const day = dayLabel(item.occurred_at, now);
  const final = FINAL.has(item.status);
  const look: HistoryLook = item.direction;
  const sign = item.direction === "in" ? "+" : item.direction === "out" ? "−" : "";
  const row = (title: string, kind: string): HistoryRow => ({
    title,
    subtitle: day ? `${kind} · ${day}` : kind,
    look,
    sign,
    final,
  });

  if (PERSON.has(item.type)) {
    const who = item.counterparty ? `@${item.counterparty}` : "a DeyPay user";
    if (item.type === "incoming_transfer") return row(`From ${who}`, "Arriving");
    return row(item.direction === "in" ? `From ${who}` : `To ${who}`, "Transfer");
  }
  switch (item.type) {
    case "pay_anyone":
    case "offramp": {
      const { bank, account } = bankParts(item.counterparty);
      const to = [bank, account].filter(Boolean).join(" ") || "a bank account";
      // A cash out goes to the customer's own account: say so, not their name.
      if (item.type === "offramp" || item.counterparty_relationship === "self") {
        return row(`Cash out to ${to}`, "Your account");
      }
      const name = item.counterparty_name?.trim();
      if (name) return row(`Paid ${displayName(name)}`, bank ?? "Bank payment");
      return row(`Paid ${to}`, "Bank payment");
    }
    case "onramp":
      return row(`Added ${item.asset} from naira`, "Bank transfer");
    case "conversion":
      return row(item.counterparty ? `${item.asset} to ${item.counterparty}` : `Converted ${item.asset}`, "Conversion");
    case "deposit":
      return row(`${item.asset} deposit`, item.network ? `Deposit on ${networkName(item.network)}` : "Deposit");
    case "withdrawal":
      return row(item.counterparty ? `To ${short(item.counterparty)}` : `${item.asset} withdrawal`, "Withdrawal");
    default:
      return row("Transaction", "Activity");
  }
}

/**
 * The detail line under a bank payment on the wide History table, which has
 * room for the whole destination: "GTBank ••6789" under a named payee,
 * "Your account" under a cash out. Null for every other kind of row.
 */
export function bankDetail(item: ActivityItem): string | null {
  if (item.type !== "pay_anyone" && item.type !== "offramp") return null;
  if (item.type === "offramp" || item.counterparty_relationship === "self") return "Your account";
  const { bank, account } = bankParts(item.counterparty);
  const to = [bank, account].filter(Boolean).join(" ");
  return item.counterparty_name?.trim() && to ? to : "Bank payment";
}

/** "base-mainnet" → "Base Mainnet": a readable fallback when no name is given. */
function networkName(network: string): string {
  return network
    .split(/[-_]/)
    .filter(Boolean)
    .map(part => part.charAt(0).toUpperCase() + part.slice(1))
    .join(" ");
}

/** Customer-facing status, shown on a row only while it isn't simply done. */
export function rowStatus(status: string): { label: string; tone: "positive" | "caution" | "danger" | "neutral" } | null {
  if (FINAL.has(status)) return null;
  switch (status) {
    case "failed":
    case "rejected":
      return { label: "Failed", tone: "danger" };
    case "cancelled":
      return { label: "Cancelled", tone: "neutral" };
    case "expired":
      return { label: "Expired", tone: "neutral" };
    case "refunded":
      return { label: "Refunded", tone: "neutral" };
    case "awaiting_payment":
      return { label: "Awaiting payment", tone: "caution" };
    case "under_review":
    case "pending_reconciliation":
      return { label: "In review", tone: "caution" };
    default:
      return { label: "In progress", tone: "caution" };
  }
}
