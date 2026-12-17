// Rules and wording for activity filters, notifications, payment requests,
// QR codes and support cases. The API validates everything again; these
// helpers only shape requests the server would accept and describe answers.
import type {
  ActivityType,
  AppNotification,
  NotificationTone,
  PaymentRequestStatus,
  SupportCategory,
  SupportStatus,
} from "./contracts";
import type { Tone } from "./wallets";

// ---------------------------------------------------------------------------
// Activity filters (GET /api/v1/activity)
// ---------------------------------------------------------------------------

export const activityTypeOptions: { value: string; label: string; kinds: ActivityType[] }[] = [
  { value: "deposit", label: "Deposits", kinds: ["deposit"] },
  { value: "withdrawal", label: "Withdrawals", kinds: ["withdrawal"] },
  { value: "sent", label: "Sent to DeyPay users", kinds: ["internal_transfer", "ledger_transfer"] },
  { value: "received", label: "Received from DeyPay users", kinds: ["internal_receipt", "incoming_transfer", "ledger_transfer"] },
  { value: "onramp", label: "Add money (NGN)", kinds: ["onramp"] },
  { value: "offramp", label: "Cash out", kinds: ["offramp"] },
  { value: "pay_anyone", label: "Bank payments", kinds: ["pay_anyone"] },
  { value: "conversion", label: "Conversions", kinds: ["conversion"] },
];

/** Customer-facing status groups, each one or more API statuses. */
export const activityStatusOptions: { value: string; label: string; statuses: string[] }[] = [
  { value: "successful", label: "Successful", statuses: ["completed", "credited"] },
  {
    value: "in_progress",
    label: "In progress",
    statuses: ["pending", "processing", "detected", "confirming", "checking", "finalizing", "awaiting_payment"],
  },
  { value: "under_review", label: "Under review", statuses: ["under_review", "pending_reconciliation"] },
  { value: "failed", label: "Failed", statuses: ["failed", "reversed"] },
  { value: "expired", label: "Expired or cancelled", statuses: ["expired", "cancelled"] },
  {
    value: "refunds",
    label: "Refunds",
    statuses: ["refund_expected", "refund_processing", "refund_partial", "refund_overdue", "refunded"],
  },
];

export type ActivityFilters = { type?: string; status?: string; from?: string; to?: string; q?: string; asset?: string };

const DATE = /^\d{4}-\d{2}-\d{2}$/;

function validDate(value: string | undefined): string | undefined {
  if (!value || !DATE.test(value)) return undefined;
  const parsed = new Date(`${value}T00:00:00Z`);
  return Number.isNaN(parsed.getTime()) || parsed.toISOString().slice(0, 10) !== value ? undefined : value;
}

/** The filters a page URL asks for; anything malformed is dropped, not guessed. */
export function activityFilters(search: Record<string, string | undefined>): ActivityFilters {
  const filters: ActivityFilters = {};
  if (activityTypeOptions.some(option => option.value === search.type)) filters.type = search.type;
  if (activityStatusOptions.some(option => option.value === search.status)) filters.status = search.status;
  const from = validDate(search.from);
  const to = validDate(search.to);
  if (from) filters.from = from;
  if (to && (!from || to >= from)) filters.to = to;
  const q = search.q?.trim();
  if (q && q.length <= 64 && !/[\u0000-\u001f\u007f]/.test(q)) filters.q = q;
  const asset = search.asset?.toUpperCase();
  if (asset && /^[A-Z0-9]{2,12}$/.test(asset)) filters.asset = asset;
  return filters;
}

/** The API query for filters (without the page cursor). */
export function activityFilterQuery(filters: ActivityFilters): string {
  const params = new URLSearchParams();
  const kinds = activityTypeOptions.find(option => option.value === filters.type);
  if (kinds) params.set("type", kinds.kinds.join(","));
  const group = activityStatusOptions.find(option => option.value === filters.status);
  if (group) params.set("status", group.statuses.join(","));
  if (filters.from) params.set("from", filters.from);
  if (filters.to) params.set("to", filters.to);
  if (filters.q) params.set("q", filters.q);
  if (filters.asset) params.set("asset", filters.asset);
  return params.toString();
}

/** The page URL's query for filters, as the filter form writes it. */
export function activityPageQuery(filters: ActivityFilters): string {
  const params = new URLSearchParams();
  for (const key of ["type", "status", "from", "to", "q", "asset"] as const) {
    const value = filters[key];
    if (value) params.set(key, value);
  }
  return params.toString();
}

export function hasFilters(filters: ActivityFilters): boolean {
  return Object.values(filters).some(Boolean);
}

// ---------------------------------------------------------------------------
// Notifications
// ---------------------------------------------------------------------------

/** Notification links are in-app paths only; anything else is dropped. */
export function notificationHref(link: string | null | undefined): string | null {
  return link && /^\/app\/[a-z0-9_/-]{1,200}$/.test(link) && !link.includes("//") ? link : null;
}

export function notificationTone(tone: NotificationTone): Tone {
  return tone;
}

/**
 * DeyPay's own headline for a notification. Only outcomes the backend has already confirmed get
 * the celebratory voice: money received or credited, a completed outgoing payment, an approved
 * identity check. Pending, failed, refunded, security and support notifications keep the
 * backend's own title, so nothing is celebrated early and serious messages stay plain.
 */
export function notificationHeadline(item: Pick<AppNotification, "type" | "tone" | "title" | "category">): string {
  const type = item.type.toUpperCase();
  if (item.tone === "positive") {
    if (type === "PAYMENT_RECEIVED" || type === "DEPOSIT_CREDITED") return "Money don land!";
    if (type === "KYC_APPROVED") return "You’re good to go!";
    const security = type.startsWith("PASSWORD") || type.startsWith("SIGN_IN") || type.startsWith("SESSION") || type.startsWith("RESET");
    if (!security && item.category !== "support" && item.category !== "refund" && (type === "PAYMENT_SENT" || type.endsWith("_COMPLETED"))) {
      return "Confam!";
    }
  }
  return item.title;
}

/** "3", "99+" or null for the unread badge. */
export function unreadBadge(count: number): string | null {
  if (!Number.isFinite(count) || count <= 0) return null;
  return count > 99 ? "99+" : String(Math.floor(count));
}

export const notificationPreferenceFields = [
  {
    key: "payment_activity",
    label: "Transactions",
    detail: "Email me when money arrives, a payment completes or a deposit is credited.",
  },
  {
    key: "receipts",
    label: "Receipt details",
    detail: "Include amounts, fees and counterparties in transaction emails. Off sends a short notice with a link instead.",
  },
  {
    key: "status_updates",
    label: "Payment status updates",
    detail: "Email me when a payment fails, expires or is cancelled.",
  },
] as const;

export const marketingPreferenceFields = [
  { key: "market_updates", label: "Market updates", detail: "Occasional notes on stablecoin and NGN markets." },
  { key: "product_news", label: "Newsletters and product news", detail: "New features and DeyPay announcements." },
] as const;

// ---------------------------------------------------------------------------
// Payment requests
// ---------------------------------------------------------------------------

export const paymentRequestStatus: Record<PaymentRequestStatus, { label: string; tone: Tone; detail: string }> = {
  open: { label: "Open", tone: "neutral", detail: "Waiting for payment. Anyone with the link can pay it once." },
  processing: {
    label: "Payment in progress",
    tone: "caution",
    detail: "Someone is paying this request. It shows as paid once the transfer completes.",
  },
  paid: { label: "Paid", tone: "positive", detail: "Paid in full by a completed DeyPay transfer." },
  cancelled: { label: "Cancelled", tone: "neutral", detail: "You cancelled this request. It can't be paid." },
  expired: { label: "Expired", tone: "neutral", detail: "This request expired before it was paid." },
};

const TOKEN = /^[A-Za-z0-9_-]{43}$/;

export function isPaymentToken(value: string): boolean {
  return TOKEN.test(value);
}

/** The shareable link for a request's path on this site's origin. */
export function paymentLinkUrl(origin: string, path: string): string | null {
  const token = /^\/pay\/([A-Za-z0-9_-]{43})$/.exec(path)?.[1];
  if (!token) return null;
  try {
    const base = new URL(origin);
    if (base.protocol !== "https:" && !(base.protocol === "http:" && ["localhost", "127.0.0.1"].includes(base.hostname))) {
      return null;
    }
    return `${base.origin}/pay/${token}`;
  } catch {
    return null;
  }
}

/** Customer wording for payment request refusals. */
export function paymentRequestFailure(code: string, status = 0): string {
  switch (code) {
    case "USERNAME_REQUIRED":
      return "Choose a username in your profile before requesting payments. Payers see it.";
    case "PAYMENT_REQUEST_UNAVAILABLE":
      return "This request can no longer be paid. It may have been paid, cancelled or expired.";
    case "PAYMENT_REQUEST_IN_PROGRESS":
      return "Someone is already paying this request. Try again in a few minutes.";
    case "RATE_LIMITED":
      return "You have too many open requests. Cancel some or wait before creating more.";
    case "SELF_TRANSFER_NOT_PERMITTED":
      return "This is your own request. Share the link with the person who is paying you.";
    case "INVALID_AMOUNT":
      return "Enter an amount greater than zero with up to 6 decimal places.";
    case "ACCOUNT_RESTRICTED":
      return "Your account can't request or send payments right now. Contact support for help.";
    case "NETWORK_ERROR":
      return "We couldn't reach DeyPay. Check your connection and try again.";
    default:
      return status >= 500
        ? "Payment requests are temporarily unavailable. Please try again shortly."
        : "We couldn't complete that request. Please try again.";
  }
}

// ---------------------------------------------------------------------------
// QR codes
// ---------------------------------------------------------------------------

/** The internal "pay me" QR payload for a DeyPay username. */
const HANDLE = /^(?!\.)(?!.*\.\.)[A-Za-z0-9_.]{3,30}(?<!\.)$/;

export function usernameQrPayload(origin: string, username: string): string | null {
  if (!HANDLE.test(username)) return null;
  try {
    return `${new URL(origin).origin}/app/payments/send?to=${encodeURIComponent(username)}`;
  } catch {
    return null;
  }
}

export type ScannedCode =
  | { kind: "payment_request"; token: string }
  | { kind: "username"; username: string }
  | { kind: "external_address"; family: "evm" | "solana"; address: string }
  | { kind: "unknown" };

const EVM = /^0x[0-9a-fA-F]{40}$/;
const SOLANA = /^[1-9A-HJ-NP-Za-km-z]{32,44}$/;

/**
 * Classifies scanned text without acting on it. Only DeyPay links on this
 * site's own origin count as internal; a blockchain address is always
 * external and still goes through the full withdrawal review. Nothing is
 * paid, sent or opened automatically.
 */
export function classifyScan(raw: string, origin: string): ScannedCode {
  const text = raw.trim();
  if (!text || text.length > 512) return { kind: "unknown" };
  let own: URL | null = null;
  try {
    own = new URL(origin);
  } catch {
    own = null;
  }
  if (own && /^https?:\/\//i.test(text)) {
    try {
      const url = new URL(text);
      if (url.origin !== own.origin || url.username || url.password) return { kind: "unknown" };
      const token = /^\/pay\/([A-Za-z0-9_-]{43})\/?$/.exec(url.pathname)?.[1];
      if (token) return { kind: "payment_request", token };
      const to = url.searchParams.get("to");
      if (url.pathname === "/app/payments/send" && to && HANDLE.test(to)) {
        return { kind: "username", username: to };
      }
    } catch {
      return { kind: "unknown" };
    }
    return { kind: "unknown" };
  }
  const address = text.replace(/^(ethereum|polygon|solana):/i, "").split(/[?@]/)[0];
  if (EVM.test(address)) return { kind: "external_address", family: "evm", address };
  if (SOLANA.test(address)) return { kind: "external_address", family: "solana", address };
  return { kind: "unknown" };
}

// ---------------------------------------------------------------------------
// Support cases
// ---------------------------------------------------------------------------

export const supportCategories: { value: SupportCategory; label: string }[] = [
  { value: "deposit_not_received", label: "Deposit not received" },
  { value: "withdrawal_problem", label: "Withdrawal problem" },
  { value: "bank_payment_problem", label: "Bank payment problem" },
  { value: "conversion_problem", label: "Conversion problem" },
  { value: "pending_transaction", label: "Pending transaction" },
  { value: "failed_transaction", label: "Failed transaction" },
  { value: "refund_not_received", label: "Refund not received" },
  { value: "incorrect_payment_details", label: "Incorrect payment details" },
  { value: "account_security", label: "Account or security concern" },
  { value: "general", label: "General question" },
];

export function supportCategoryLabel(category: string): string {
  return supportCategories.find(option => option.value === category)?.label ?? "Support";
}

export const supportStatus: Record<SupportStatus, { label: string; tone: Tone }> = {
  open: { label: "Open", tone: "caution" },
  in_progress: { label: "In progress", tone: "caution" },
  awaiting_customer: { label: "Waiting for you", tone: "danger" },
  resolved: { label: "Resolved", tone: "positive" },
  closed: { label: "Closed", tone: "neutral" },
};

/** The support form's checks; the API repeats them. */
export function supportDraftProblems(draft: { category: string; subject: string; description: string }): string[] {
  const problems: string[] = [];
  if (!supportCategories.some(option => option.value === draft.category)) problems.push("category");
  const subject = draft.subject.trim();
  if (subject.length < 3 || subject.length > 120) problems.push("subject");
  const description = draft.description.trim();
  if (description.length < 10 || description.length > 4000) problems.push("description");
  return problems;
}

export function supportFailure(code: string, status = 0): string {
  switch (code) {
    case "RATE_LIMITED":
      return "You've opened several cases recently. Reply on an existing case or try again tomorrow.";
    case "SUPPORT_CASE_CLOSED":
      return "This case is closed. Open a new case if you still need help.";
    case "NOT_FOUND":
      return "We couldn't find that transaction reference on your account. Check it, or leave it blank.";
    case "VALIDATION_ERROR":
      return "Check the details and try again.";
    case "NETWORK_ERROR":
      return "We couldn't reach DeyPay. Check your connection and try again.";
    default:
      return status >= 500
        ? "Support is temporarily unavailable. Please try again shortly."
        : "We couldn't send that. Please try again.";
  }
}

/** "Today, 14:05"-style local time in Lagos for lists. */
export function when(value: string): string {
  const date = new Date(value);
  return Number.isNaN(date.getTime())
    ? value
    : date.toLocaleString("en-NG", { dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Lagos" });
}
