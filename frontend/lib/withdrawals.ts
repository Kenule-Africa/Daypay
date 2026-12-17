// Rules and wording for withdrawals and the unified activity history. The
// server validates everything again (address format and checksum, the route,
// limits, fees and balance); these checks only stop requests that would
// certainly be refused. No wording reveals review or screening reasons.
import type { ActivityItem, ActivityType, WithdrawalStage } from "./contracts";
import type { Tone } from "./wallets";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function isWithdrawalId(value: string): boolean {
  return UUID.test(value);
}

const EVM_ADDRESS = /^0x[0-9a-fA-F]{40}$/;
const SOLANA_ADDRESS = /^[1-9A-HJ-NP-Za-km-z]{32,44}$/;

/** A plausible address for the chain family; the API makes the final check. */
export function addressLooksValid(family: "evm" | "solana", value: string): boolean {
  const address = value.trim();
  return family === "evm" ? EVM_ADDRESS.test(address) : SOLANA_ADDRESS.test(address);
}

export function addressHint(family: "evm" | "solana", networkName: string): string {
  return family === "evm"
    ? `A ${networkName} address starts with 0x and has 42 characters.`
    : `A ${networkName} address has 32 to 44 letters and numbers.`;
}

/** Whole seconds until `expiresAt`, never negative; null when it can't be read. */
export function secondsLeft(expiresAt: string, now = Date.now()): number | null {
  const at = Date.parse(expiresAt);
  if (Number.isNaN(at)) return null;
  return Math.max(0, Math.floor((at - now) / 1000));
}

/** "4:05" for a countdown. */
export function countdown(seconds: number): string {
  const minutes = Math.floor(seconds / 60);
  return `${minutes}:${String(seconds % 60).padStart(2, "0")}`;
}

export const withdrawalStage: Record<WithdrawalStage, { label: string; tone: Tone; detail: string }> = {
  pending: {
    label: "Pending",
    tone: "caution",
    detail: "Your withdrawal is queued. Your available balance already reflects the amount and fees. You can still cancel it.",
  },
  processing: {
    label: "Processing",
    tone: "caution",
    detail: "The withdrawal has been sent to the network. It completes once the network has finalised it.",
  },
  confirming: {
    label: "Awaiting network confirmation",
    tone: "caution",
    detail: "The network has the transfer. It completes once the network has finalised it.",
  },
  recovering: {
    label: "Being confirmed",
    tone: "caution",
    detail:
      "DeyPay is automatically confirming this withdrawal's outcome. It will never be sent twice. The amount remains unavailable until it completes or returns to your balance.",
  },
  delayed: {
    label: "Delayed",
    tone: "caution",
    detail:
      "This withdrawal is taking longer than usual. DeyPay keeps checking automatically and it will never be sent twice. The amount remains unavailable until it completes or returns to your balance. Contact support with the reference if you have questions.",
  },
  under_review: {
    label: "Under review",
    tone: "caution",
    detail:
      "DeyPay is confirming this withdrawal's outcome. The amount remains unavailable while we check. Contact support with the reference if you have questions.",
  },
  completed: {
    label: "Successful",
    tone: "positive",
    detail: "The network has finalised this withdrawal.",
  },
  failed: {
    label: "Failed",
    tone: "danger",
    detail: "This withdrawal wasn't executed. The amount, including fees, is back in your available balance.",
  },
  cancelled: {
    label: "Cancelled",
    tone: "neutral",
    detail: "You cancelled this withdrawal before it was sent. The amount, including fees, is back in your available balance.",
  },
};

/** The normal path; review, failure and cancellation sit outside it. */
export const withdrawalProgress: WithdrawalStage[] = ["pending", "processing", "completed"];

/** The step of the normal path a stage belongs to (sent but not yet final is still processing). */
export function withdrawalProgressStep(stage: WithdrawalStage): WithdrawalStage {
  return stage === "confirming" || stage === "recovering" || stage === "delayed" ? "processing" : stage;
}

/** Still moving without the customer's action, so worth refreshing. */
export function isWithdrawalInProgress(stage: WithdrawalStage): boolean {
  return ["pending", "processing", "confirming", "recovering", "delayed", "under_review"].includes(stage);
}

/** Customer wording for withdrawal refusals. Never more specific than the API's. */
export function withdrawalFailure(code: string, status = 0): string {
  switch (code) {
    case "VALIDATION_ERROR":
      return "Check the details and try again.";
    case "INVALID_AMOUNT":
      return "Enter an amount greater than zero with up to 6 decimal places.";
    case "UNSUPPORTED_NETWORK":
      return "This stablecoin isn't available on that network.";
    case "INVALID_ADDRESS":
      return "That isn't a valid address for the selected network.";
    case "INTERNAL_ADDRESS":
      return "This address belongs to DeyPay. To pay a DeyPay user, send to their username instead.";
    case "WITHDRAWALS_NOT_ENABLED":
    case "WITHDRAWALS_NOT_CONFIGURED":
      return "Withdrawals on this network aren't open yet. Your balance is safe.";
    case "NETWORK_FEE_UNAVAILABLE":
      return "We can't quote the network fee right now. Try again in a moment.";
    case "KYC_REQUIRED":
      return "Identity verification is needed before you can withdraw. Verify your identity from Verification in your account.";
    case "ACCOUNT_RESTRICTED":
      return "Your account can't withdraw funds right now. Contact support for help.";
    case "LIMIT_EXCEEDED":
      return "This amount is above your withdrawal limit.";
    case "BELOW_MINIMUM":
      return "This amount is below the minimum withdrawal.";
    case "INSUFFICIENT_FUNDS":
      return "Your available balance doesn't cover the amount and fees.";
    case "QUOTE_EXPIRED":
      return "This quote has expired. Get a new quote to continue.";
    case "AUTHORIZATION_INVALID":
      return "This confirmation is no longer valid. Get a new quote and confirm again.";
    case "IDEMPOTENCY_CONFLICT":
      return "This withdrawal clashes with an earlier request. Start again.";
    case "BALANCES_SYNCING":
      return "Your balances are being synchronised with the network. Try again in a minute.";
    case "BALANCE_UNDER_REVIEW":
      return "Sending is paused while DeyPay reviews this balance. Your funds stay in your wallet; contact support if this persists.";
    case "RECIPIENT_UNAVAILABLE":
      return "This user can't receive this stablecoin yet.";
    case "SELF_TRANSFER_NOT_PERMITTED":
      return "You can't send money to yourself.";
    case "WALLET_NOT_READY":
      return "Your wallet isn't ready to send yet. Request a deposit address for this stablecoin first.";
    case "NOT_CANCELLABLE":
      return "This withdrawal has already been sent, so it can no longer be cancelled.";
    case "TRANSACTION_NOT_FOUND":
      return "We couldn't find this withdrawal.";
    case "SESSION_INVALID":
      return "Sign in again to continue.";
    case "NETWORK_ERROR":
      return "We couldn't reach DeyPay. Check your connection and try again.";
    default:
      return status >= 500
        ? "Withdrawals are temporarily unavailable. Please try again shortly."
        : "We couldn't complete that request. Please try again.";
  }
}

const activityStatus: Record<string, { label: string; tone: Tone }> = {
  // Deposits
  detected: { label: "Detected", tone: "caution" },
  confirming: { label: "Confirming", tone: "caution" },
  checking: { label: "Final checks", tone: "caution" },
  credited: { label: "Credited", tone: "positive" },
  reversed: { label: "Reversed", tone: "neutral" },
  // Withdrawals and transfers
  created: { label: "Created", tone: "neutral" },
  awaiting_authorization: { label: "Awaiting confirmation", tone: "neutral" },
  pending: { label: "Pending", tone: "caution" },
  processing: { label: "Processing", tone: "caution" },
  under_review: { label: "Under review", tone: "caution" },
  pending_reconciliation: { label: "Being confirmed", tone: "caution" },
  completed: { label: "Successful", tone: "positive" },
  failed: { label: "Failed", tone: "danger" },
  cancelled: { label: "Cancelled", tone: "neutral" },
  refunded: { label: "Refunded", tone: "neutral" },
  // NGN payments and conversions
  awaiting_payment: { label: "Awaiting your transfer", tone: "caution" },
  finalizing: { label: "Finalizing", tone: "caution" },
  refund_pending: { label: "Refund pending", tone: "caution" },
  refund_expected: { label: "Refund expected", tone: "caution" },
  refund_processing: { label: "Refund processing", tone: "caution" },
  refund_partial: { label: "Partly refunded", tone: "caution" },
  refund_overdue: { label: "Refund overdue", tone: "danger" },
  expired: { label: "Expired", tone: "neutral" },
};

export function activityStatusText(status: string): { label: string; tone: Tone } {
  return activityStatus[status] ?? { label: "Unknown", tone: "neutral" };
}

const activityKind: Record<ActivityType, { in: string; out: string; swap?: string }> = {
  deposit: { in: "Deposit", out: "Deposit" },
  withdrawal: { in: "Withdrawal", out: "Withdrawal" },
  internal_transfer: { in: "Received", out: "Sent" },
  incoming_transfer: { in: "Incoming", out: "Incoming" },
  internal_receipt: { in: "Received", out: "Received" },
  ledger_transfer: { in: "Received", out: "Sent" },
  onramp: { in: "Added from NGN", out: "Added from NGN" },
  offramp: { in: "Cash out", out: "Cash out" },
  pay_anyone: { in: "Bank payment", out: "Bank payment" },
  conversion: { in: "Converted", out: "Converted", swap: "Converted" },
};

const PERSON_TO_PERSON: ActivityType[] = ["internal_transfer", "incoming_transfer", "internal_receipt", "ledger_transfer"];

/** "Withdrawal", "Received from @ada", "Sent to @bob". */
export function activityTitle(item: Pick<ActivityItem, "type" | "direction" | "counterparty">): string {
  const kind = activityKind[item.type]?.[item.direction] ?? "Activity";
  if (item.type === "conversion" && item.counterparty) return `${kind} to ${item.counterparty}`;
  if (!PERSON_TO_PERSON.includes(item.type)) return kind;
  if (!item.counterparty) return item.direction === "in" ? `${kind} from a DeyPay user` : "Sent to a DeyPay user";
  return `${kind} ${item.direction === "in" ? "from" : "to"} @${item.counterparty}`;
}

/** Where an entry's full details live; null when this customer has no detail view of it. */
export function activityHref(item: Pick<ActivityItem, "type" | "id">): string | null {
  switch (item.type) {
    case "deposit":
    case "internal_receipt":
      return `/app/deposits/${item.id}`;
    case "withdrawal":
    case "internal_transfer":
      return `/app/withdrawals/${item.id}`;
    case "ledger_transfer":
      return `/app/payments/${item.id}`;
    case "onramp":
    case "offramp":
    case "conversion":
      return `/app/orders/${item.type}/${item.id}`;
    case "pay_anyone":
      return `/app/orders/bank_payment/${item.id}`;
    default:
      // The sender's record; it appears as a deposit once the network delivers it.
      return null;
  }
}

/** Only entries that move without anyone's action are worth refreshing for. */
export function activityInProgress(item: Pick<ActivityItem, "status">): boolean {
  return [
    "detected",
    "confirming",
    "checking",
    "pending",
    "processing",
    "under_review",
    "pending_reconciliation",
    "awaiting_payment",
    "finalizing",
    "refund_pending",
    "refund_expected",
    "refund_processing",
  ].includes(item.status);
}

/** The `before`/`before_id` query of the next page, or null when the cursor is malformed. */
export function activityCursorQuery(before: string | undefined, beforeId: string | undefined): string | null {
  if (!before || !beforeId || !UUID.test(beforeId)) return null;
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$/.test(before)) return null;
  return `before=${encodeURIComponent(before)}&before_id=${beforeId.toLowerCase()}`;
}

const EXPLORERS: Record<string, { pattern: RegExp; base: string }> = {
  polygon: { pattern: /^0x[0-9a-fA-F]{64}$/, base: "https://polygonscan.com/tx/" },
  solana: { pattern: /^[1-9A-HJ-NP-Za-km-z]{64,90}$/, base: "https://solscan.io/tx/" },
};

/**
 * A public block-explorer link built from the network and a well-formed
 * transaction hash. Provider-supplied links are never rendered.
 */
export function explorerUrl(network: string, hash: string | null): string | null {
  const explorer = EXPLORERS[network];
  if (!explorer || !hash || !explorer.pattern.test(hash)) return null;
  return `${explorer.base}${hash}`;
}
