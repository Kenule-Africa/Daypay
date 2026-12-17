// Rules and wording for NGN payments and conversion: Add Money (on-ramp),
// Convert, Cash Out (off-ramp to the customer's own bank account) and Pay
// Anyone (to any verified bank account). The server prices, validates and
// authorizes everything; these checks only stop requests that would certainly
// be refused. Amounts stay exact decimal strings and are never rounded.
import type {
  Beneficiary,
  PaymentInstructions,
  PaymentKind,
  PaymentOrder,
  PaymentStage,
  RefundStatus,
} from "./contracts";
import type { Tone } from "./wallets";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function isOrderId(value: string): boolean {
  return UUID.test(value);
}

export const STABLECOINS = ["USDC", "USDT"] as const;

/** The other stablecoin of a USDC↔USDT conversion. */
export function otherStablecoin(asset: string): string {
  return asset === "USDC" ? "USDT" : "USDC";
}

/** A positive NGN amount with at most 2 decimals. */
export function validNaira(value: string): boolean {
  const match = /^(0|[1-9]\d{0,15})(?:\.(\d{1,2}))?$/.exec(value.trim());
  return !!match && /[1-9]/.test(match[1] + (match[2] ?? ""));
}

/** Nigerian NUBAN account numbers have exactly 10 digits. */
export function validAccountNumber(value: string): boolean {
  return /^\d{10}$/.test(value.trim());
}

/**
 * The identity of one account lookup, or null until a bank is chosen and the
 * number has exactly ten digits. A change to either gives a new key, so an
 * answer for an earlier key is never shown.
 */
export function accountLookupKey(bankCode: string, accountNumber: string): string | null {
  if (!/^[0-9A-Za-z]{1,20}$/.test(bankCode) || !validAccountNumber(accountNumber)) return null;
  return `${bankCode}:${accountNumber.trim()}`;
}

/** "1234567" at precision 2 → "12345.67"; null for anything that isn't whole minor units. */
export function fromMinor(minor: string, precision: number): string | null {
  if (!/^(0|[1-9]\d*)$/.test(minor) || !Number.isInteger(precision) || precision < 0 || precision > 18) return null;
  if (precision === 0) return minor;
  const padded = minor.padStart(precision + 1, "0");
  return `${padded.slice(0, -precision)}.${padded.slice(-precision)}`;
}

/** The NGN amount and bank details a customer transfers to fund an on-ramp, or null if malformed. */
export function readInstructions(value: PaymentInstructions | null): (PaymentInstructions & { amount: string }) | null {
  if (!value || value.currency !== "NGN") return null;
  if (!/^\d{6,20}$/.test(value.account_number ?? "") || !value.bank_name || !value.account_name) return null;
  const amount = fromMinor(value.amount_minor, value.precision);
  return amount ? { ...value, amount } : null;
}

/** "0.5%" from 50 basis points. */
export function feeRate(bps: number): string {
  if (!Number.isInteger(bps) || bps < 0) return "—";
  const whole = Math.floor(bps / 100);
  const rest = String(bps % 100).padStart(2, "0").replace(/0+$/, "");
  return rest ? `${whole}.${rest}%` : `${whole}%`;
}

/** Where a payment's receipt lives in the app. */
export function orderHref(kind: PaymentKind, id: string): string {
  return `/app/orders/${kind}/${id.toLowerCase()}`;
}

const DETAIL_PATH: Record<PaymentKind, string> = {
  conversion: "/api/v1/fx/conversions/",
  onramp: "/api/v1/onramp/orders/",
  offramp: "/api/v1/offramp/withdrawals/",
  bank_payment: "/api/v1/payments/bank/",
};

/** The API detail path for a payment of `kind`, or null for an unknown kind or malformed id. */
export function orderApiPath(kind: string, id: string): string | null {
  if (!isPaymentKind(kind) || !isOrderId(id)) return null;
  return DETAIL_PATH[kind as PaymentKind] + id.toLowerCase();
}

export function isPaymentKind(value: string): value is PaymentKind {
  return Object.prototype.hasOwnProperty.call(DETAIL_PATH, value);
}

export const paymentKindName: Record<PaymentKind, string> = {
  conversion: "Conversion",
  onramp: "Add money",
  offramp: "Cash out",
  bank_payment: "Bank payment",
};

/** The quote and submission endpoints of each flow. */
export const paymentEndpoints: Record<PaymentKind, { quote: string; submit: string }> = {
  conversion: { quote: "/api/v1/fx/quotes", submit: "/api/v1/fx/conversions" },
  onramp: { quote: "/api/v1/onramp/quotes", submit: "/api/v1/onramp/orders" },
  offramp: { quote: "/api/v1/offramp/quotes", submit: "/api/v1/offramp/withdrawals" },
  bank_payment: { quote: "/api/v1/payments/bank/quotes", submit: "/api/v1/payments/bank" },
};

export const paymentStage: Record<PaymentStage, { label: string; tone: Tone; detail: string }> = {
  pending: {
    label: "Pending",
    tone: "caution",
    detail: "DeyPay has accepted this payment and is starting it with its payment partner.",
  },
  awaiting_payment: {
    label: "Awaiting your transfer",
    tone: "caution",
    detail: "Transfer the exact amount to the account shown before it expires. Your stablecoin arrives once the transfer is received.",
  },
  processing: {
    label: "Processing",
    tone: "caution",
    detail: "The payment is moving. It completes once DeyPay's payment partner confirms it.",
  },
  finalizing: {
    label: "Finalizing",
    tone: "caution",
    detail:
      "DeyPay's payment partner reports this payment sent. It completes once the stablecoin is confirmed on the network and credited to your wallet.",
  },
  under_review: {
    label: "Being confirmed",
    tone: "caution",
    detail:
      "DeyPay is confirming this payment's outcome with its payment partner. It is never sent twice. Contact support with the reference if you have questions.",
  },
  completed: { label: "Successful", tone: "positive", detail: "This payment is complete." },
  failed: {
    label: "Failed",
    tone: "danger",
    detail: "This payment didn't go through.",
  },
  cancelled: {
    label: "Cancelled",
    tone: "neutral",
    detail: "This payment was cancelled before any money moved. Anything reserved from your balance has been returned.",
  },
  expired: {
    label: "Expired",
    tone: "neutral",
    detail: "The time to complete this payment ran out before any money moved.",
  },
};

/** Still moving without the customer's action, so worth refreshing. */
export function isPaymentInProgress(stage: PaymentStage): boolean {
  return (
    stage === "pending" ||
    stage === "processing" ||
    stage === "finalizing" ||
    stage === "under_review" ||
    stage === "awaiting_payment"
  );
}

export const refundStage: Record<RefundStatus, { label: string; tone: Tone; detail: string }> = {
  not_required: {
    label: "Nothing to return",
    tone: "neutral",
    detail: "No money left your balance for this payment. Anything reserved for it has been released.",
  },
  expected: {
    label: "Refund expected",
    tone: "caution",
    detail:
      "The stablecoin sent for this payment is due back to your wallet from DeyPay's payment partner. It appears in your balance once it's confirmed on the network.",
  },
  detected: {
    label: "Refund on its way",
    tone: "caution",
    detail: "The returned stablecoin has been seen on the network and is being confirmed.",
  },
  verifying: {
    label: "Refund confirming",
    tone: "caution",
    detail: "The returned stablecoin is being confirmed and checked before it's added to your balance.",
  },
  credited: { label: "Refunded", tone: "positive", detail: "The returned stablecoin is in your balance." },
  partial: {
    label: "Partly refunded",
    tone: "caution",
    detail: "Part of the amount has been returned to your balance. DeyPay is following up on the rest.",
  },
  under_investigation: {
    label: "Refund being checked",
    tone: "caution",
    detail:
      "DeyPay is investigating this refund with its payment partner. Contact support with the reference if you have questions.",
  },
  resolved: {
    label: "Refund closed",
    tone: "neutral",
    detail: "DeyPay has closed this refund case. Contact support with the reference for its details.",
  },
};

/**
 * Whether a failed payment's funds are back: null while the payment hasn't
 * failed, or for an add-money payment (its NGN transfer is returned by the
 * payment partner, outside DeyPay's records).
 */
export function refundState(order: Pick<PaymentOrder, "refund">) {
  if (!order.refund) return null;
  return refundStage[order.refund.status] ?? null;
}

/** Whether an add-money or conversion delivery is in the customer's balance. */
export function creditedText(order: Pick<PaymentOrder, "credited" | "status" | "settlement_status">): string {
  if (order.credited) return "Yes";
  if (order.settlement_status === "delayed") return "Delayed: DeyPay is checking the network";
  if (order.status === "finalizing") return "Awaiting network confirmation";
  return "Not yet";
}

const PROVIDER_STATUS: Record<string, string> = {
  awaiting_deposit: "Awaiting funds",
  processing: "Processing",
  scheduled: "Scheduled",
  completed: "Reported complete",
  failed: "Reported failed",
  reversed: "Reported reversed",
  blocked: "Held by the partner",
};

/**
 * The payment partner's own status, shown apart from DeyPay's. A partner's
 * "complete" is not DeyPay's: an add-money payment or conversion completes
 * only once the stablecoin is credited to the wallet.
 */
export function providerStatusText(status: string | null): string | null {
  if (!status) return null;
  return PROVIDER_STATUS[status] ?? "Other";
}

/** Whether a refund is still moving, so worth refreshing. */
export function isRefundInProgress(order: Pick<PaymentOrder, "refund">): boolean {
  const status = order.refund?.status;
  return status === "expected" || status === "detected" || status === "verifying";
}

/** Saved accounts a flow may pay: Cash Out only to the customer's own accounts. */
export function eligibleBeneficiaries(items: Beneficiary[], kind: "offramp" | "bank_payment"): Beneficiary[] {
  return items.filter(item => item.verification_current && (kind === "bank_payment" || item.relationship === "self"));
}

/** Whether a saved account matches what the customer typed: label, holder name, bank or last digits. */
export function matchesBeneficiary(item: Beneficiary, query: string): boolean {
  const words = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
  if (words.length === 0) return true;
  const text = [item.display_label ?? "", item.account_name, item.bank_name, item.account_number_masked.replace(/\D/g, "")]
    .join(" ")
    .toLowerCase();
  return words.every(word => text.includes(word));
}

/** "GTBank ••••1234" or the customer's own label. */
export function beneficiaryLabel(item: Pick<Beneficiary, "display_label" | "bank_name" | "account_number_masked">): string {
  return item.display_label?.trim() || `${item.bank_name} ${item.account_number_masked}`;
}

/** "$1,000.50" from "1000.5": a USD bound as the partner states it, grouped. */
function usd(value: string): string {
  const [whole, fraction] = value.split(".");
  return `$${whole.replace(/\B(?=(\d{3})+(?!\d))/g, ",")}${fraction ? `.${fraction.padEnd(2, "0")}` : ""}`;
}

/**
 * The payment partner's per-payment band (DEC-058) in words, or null when
 * none is known. Bounds are USD; stablecoins count at one dollar each.
 */
export function bandText(limits: { min_usd: string | null; max_usd: string | null } | null | undefined): string | null {
  const valid = (value: string | null | undefined): value is string => !!value && /^\d{1,18}(\.\d{1,6})?$/.test(value);
  const minimum = limits?.min_usd;
  const maximum = limits?.max_usd;
  const min = valid(minimum) ? minimum : null;
  const max = valid(maximum) ? maximum : null;
  if (min && max) return `${usd(min)} to ${usd(max)} per payment`;
  if (min) return `At least ${usd(min)} per payment`;
  if (max) return `Up to ${usd(max)} per payment`;
  return null;
}

/**
 * Why a payment stopped before anything moved (DEC-058), for the reasons
 * DeyPay records when the partner's final terms don't match what the
 * customer approved. Null for any other reason: nothing is guessed.
 */
export function stopReason(code: string | null): string | null {
  switch (code) {
    case "PROVIDER_FEE_UNDISCLOSED":
    case "PROVIDER_FEE_NOT_APPLIED":
    case "PROVIDER_FEE_EXCEEDS_AUTHORIZED":
    case "PROVIDER_FEE_ASSET_MISMATCH":
    case "PROVIDER_FEE_RECIPIENT_MISMATCH":
      return "Our payment partner's final fee didn't match what you approved, so we stopped before any money moved.";
    case "PROVIDER_TERMS_CHANGED":
      return "The final amount was less than the quote you approved, so we stopped before any money moved.";
    default:
      return null;
  }
}

/** Customer wording for payment refusals. Never more specific than the API's. */
export function paymentFailure(code: string, status = 0): string {
  switch (code) {
    case "VALIDATION_ERROR":
      return "Check the details and try again.";
    case "INVALID_AMOUNT":
      return "Enter an amount greater than zero with no more decimal places than allowed.";
    case "UNSUPPORTED_ASSET":
      return "This stablecoin isn't available on that network for this service.";
    case "BENEFICIARY_INVALID":
      return "Choose a saved bank account that's still verified. Cash out goes only to an account in your own name.";
    case "ACCOUNT_NOT_VERIFIED":
      return "We couldn't verify that bank account. Check the bank and account number.";
    case "SERVICE_NOT_ENABLED":
    case "SERVICE_NOT_CONFIGURED":
      return "This service isn't open for this stablecoin and network yet. Your balance is safe.";
    case "SERVICE_UNAVAILABLE":
      return "This service is temporarily unavailable. Your balance is safe; please try again later.";
    case "QUOTE_UNAVAILABLE":
      return "This amount can't be quoted right now. Try a different amount.";
    case "PROVIDER_TIMEOUT":
      return "Our payment partner didn't answer in time. Please try again in a moment.";
    case "PROVIDER_UNAVAILABLE":
      return "Our payment partner is unavailable right now. Your balance is safe; please try again shortly.";
    case "PROVIDER_NOT_PERMITTED":
      return "This service is paused while we resolve an issue with our payment partner. Your balance is safe.";
    case "QUOTE_REJECTED":
      return "We couldn't use the rate we received. Please try again.";
    case "TRY_AGAIN":
      return "Lots of people are requesting rates right now. Please try again in a few seconds.";
    case "RATE_LIMITED":
      return "Too many rate requests right now. Wait a moment, then try again.";
    case "RATE_UNAVAILABLE":
      return "Rates for this payment aren't available right now. Nothing was charged; please try again in a minute.";
    case "QUOTE_QUEUE_DELAYED":
      return "Rates are taking a moment to come through. Please try again in a few seconds.";
    case "KYC_REQUIRED":
      return "Identity verification is needed before you can use this service. Verify your identity from Verification in your account.";
    case "ACCOUNT_RESTRICTED":
      return "Your account can't make payments right now. Contact support for help.";
    case "LIMIT_EXCEEDED":
      return "This amount is above your limit.";
    case "BELOW_PROVIDER_MINIMUM":
      return "This amount is below the minimum for this payment. Try a larger amount.";
    case "ABOVE_PROVIDER_MAXIMUM":
      return "This amount is above the maximum for this payment. Try a smaller amount.";
    case "INSUFFICIENT_FUNDS":
      return "Your available balance doesn't cover the amount and costs.";
    case "QUOTE_EXPIRED":
      return "This rate has expired. Refresh the rate to continue.";
    case "AUTHORIZATION_INVALID":
      return "This confirmation is no longer valid. Refresh the rate and confirm again.";
    case "IDEMPOTENCY_CONFLICT":
      return "This payment clashes with an earlier request. Start again.";
    case "WALLET_NOT_READY":
      return "Your wallet isn't ready yet. Request a deposit address for this stablecoin first.";
    case "BALANCE_UNDER_REVIEW":
      return "Payments are paused while DeyPay reviews this balance. Your funds stay in your wallet; contact support if this persists.";
    case "TRANSACTION_NOT_FOUND":
      return "We couldn't find this payment.";
    case "SESSION_INVALID":
      return "Sign in again to continue.";
    case "NETWORK_ERROR":
      return "We couldn't reach DeyPay. Check your connection and try again.";
    default:
      return status >= 500
        ? "This service is temporarily unavailable. Please try again shortly."
        : "We couldn't complete that request. Please try again.";
  }
}

/** Codes after which a reviewed quote can no longer be used. */
export const RESTART_CODES = new Set(["AUTHORIZATION_INVALID", "QUOTE_EXPIRED", "IDEMPOTENCY_CONFLICT"]);

/** No definite answer came back, so a retry with the same key and token is the only safe step. */
export function submissionUncertain(status: number, code: string): boolean {
  if (status === 0) return true;
  return status >= 500 && code !== "SERVICE_NOT_CONFIGURED";
}

// ---------------------------------------------------------------------------
// On-ramp payment verification (DEC-059). Only the order's own status is
// evidence that a transfer arrived: a declaration, a provider confirmation or
// a support case never is, and nothing here says the money was received.

type VerifiableOrder = Pick<PaymentOrder, "type" | "status" | "payment_instructions" | "verification">;

/** Whether "I've made the payment" is offered: an on-ramp awaiting a transfer the customer hasn't reported. */
export function canDeclarePayment(order: VerifiableOrder): boolean {
  return (
    order.type === "onramp" &&
    order.status === "awaiting_payment" &&
    order.payment_instructions !== null &&
    !order.verification?.declared_at
  );
}

/** Whether "Report a payment issue" is offered: mirrors the server's rule, after the customer says they paid or the order stopped waiting. */
export function canReportIssue(order: VerifiableOrder): boolean {
  if (order.type !== "onramp" || order.payment_instructions === null || order.verification?.issue) return false;
  if (order.status === "finalizing" || order.status === "completed" || order.status === "pending") return false;
  return order.status !== "awaiting_payment" || Boolean(order.verification?.declared_at);
}

export type VerificationView = { title: string; text: string; tone: Tone };

/** What the customer is told while DeyPay verifies a transfer they reported. Null when nothing is being verified. */
export function verificationView(order: VerifiableOrder): VerificationView | null {
  const v = order.verification;
  if (order.type !== "onramp" || !v) return null;
  if (order.status === "finalizing" || order.status === "completed") return null;
  if (v.issue) {
    return {
      title: "We're looking into this payment",
      text: `Support case ${v.issue.case_reference} is open. We'll update you here and by notification. You don't need to send the money again.`,
      tone: "caution",
    };
  }
  if (v.under_investigation || order.status === "under_review") {
    return {
      title: "We're looking into this payment",
      text: "Our payment partner hasn't confirmed your transfer yet, so we're checking it with them. You don't need to send the money again.",
      tone: "caution",
    };
  }
  if (!v.declared_at) return null;
  if (v.delayed) {
    return {
      title: "This is taking longer than usual",
      text: "Bank transfers are sometimes delayed. We're still checking and will credit your wallet as soon as the transfer is confirmed. You don't need to send the money again.",
      tone: "caution",
    };
  }
  return {
    title: "Checking your payment",
    text: "We're verifying your bank transfer. You don't need to send the money again.",
    tone: "neutral",
  };
}

/**
 * How often the receipt re-reads the order from the DeyPay API: briskly
 * just after the customer reports a transfer, then more slowly, and not at
 * all once the order is final. The page never contacts the provider.
 */
export function verificationPollMs(order: VerifiableOrder, now: number): number | null {
  if (!isPaymentInProgress(order.status)) return null;
  const declared = order.verification?.declared_at ? Date.parse(order.verification.declared_at) : Number.NaN;
  if (Number.isNaN(declared)) return 20_000;
  const since = now - declared;
  if (since < 2 * 60_000) return 5_000;
  if (since < 15 * 60_000) return 15_000;
  return 60_000;
}

export type PaymentIssueDraft = {
  transferred_at: string;
  originating_bank: string;
  amount: string;
  bank_reference: string;
  nip_session_id: string;
  note: string;
};

/** Field problems the server would certainly refuse; the server validates again. */
export function issueDraftProblems(draft: PaymentIssueDraft, now: number): Partial<Record<keyof PaymentIssueDraft, string>> {
  const problems: Partial<Record<keyof PaymentIssueDraft, string>> = {};
  const at = Date.parse(draft.transferred_at);
  if (!draft.transferred_at || Number.isNaN(at)) problems.transferred_at = "Enter when you made the transfer.";
  else if (at > now + 5 * 60_000) problems.transferred_at = "This time is in the future.";
  const bank = draft.originating_bank.trim();
  if (bank.length < 2 || bank.length > 80) problems.originating_bank = "Enter the bank you sent from.";
  const amount = draft.amount.trim();
  if (!validNaira(amount) || amount.split(".")[0].length > 12) problems.amount = "Enter the amount you sent, in naira.";
  const reference = draft.bank_reference.trim();
  if (reference && !/^[A-Za-z0-9/_.:-]{4,64}$/.test(reference)) {
    problems.bank_reference = "Use the reference exactly as your bank shows it (letters, digits and / _ . : -).";
  }
  const session = draft.nip_session_id.trim();
  if (session && !/^\d{10,40}$/.test(session)) problems.nip_session_id = "A session ID is 10 to 40 digits.";
  if (draft.note.length > 1000) problems.note = "Keep the note under 1,000 characters.";
  return problems;
}

/** The request body for a payment issue: only the accepted fields, blanks left out. */
export function issueBody(draft: PaymentIssueDraft): Record<string, string> {
  const body: Record<string, string> = {
    transferred_at: new Date(Date.parse(draft.transferred_at)).toISOString(),
    originating_bank: draft.originating_bank.trim(),
    amount: draft.amount.trim(),
  };
  for (const name of ["bank_reference", "nip_session_id", "note"] as const) {
    const value = draft[name].trim();
    if (value) body[name] = value;
  }
  return body;
}

/** Wording for a refused declaration or issue report. */
export function verificationFailure(code: string, status = 0): string {
  switch (code) {
    case "PAYMENT_NOT_REPORTABLE":
      return "This payment can't be reported here any more. Contact support with the reference.";
    case "PAYMENT_ISSUE_OPEN":
      return "We're already looking into this payment.";
    case "RATE_LIMITED":
    case "TOO_MANY_REQUESTS":
      return "You've reported this too many times today. We're still checking it.";
    case "TIMEOUT":
      return "We couldn't confirm that in time. Refresh the page to see if it went through.";
    default:
      return status >= 500 || status === 0
        ? "We couldn't reach DeyPay just now. Please try again in a moment."
        : "We couldn't record that. Check the details and try again.";
  }
}
