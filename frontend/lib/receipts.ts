// Whether a receipt may stand as proof of payment. Only a final, successful
// record is proof: a deposit the pipeline credited, a withdrawal or transfer
// the network finalised, a payment order that completed. Everything else is
// a record of an attempt and is labelled so on screen, in print and in the
// downloaded copy.
import type { DepositStage, PaymentOrder, TransactionStatus, WithdrawalStage } from "./contracts";

export type ReceiptState = "proof" | "pending" | "unsuccessful" | "refunded";

export function depositReceipt(stage: DepositStage): ReceiptState {
  if (stage === "credited") return "proof";
  return stage === "failed" || stage === "reversed" ? "unsuccessful" : "pending";
}

export function withdrawalReceipt(stage: WithdrawalStage): ReceiptState {
  if (stage === "completed") return "proof";
  return stage === "failed" || stage === "cancelled" ? "unsuccessful" : "pending";
}

export function transactionReceipt(status: TransactionStatus): ReceiptState {
  if (status === "completed") return "proof";
  if (status === "refunded") return "refunded";
  return status === "failed" || status === "cancelled" || status === "reversed" ? "unsuccessful" : "pending";
}

export function orderReceipt(order: Pick<PaymentOrder, "status" | "refund">): ReceiptState {
  const refund = order.refund?.status;
  if (refund && refund !== "not_required") return "refunded";
  if (order.status === "completed") return "proof";
  return order.status === "failed" || order.status === "cancelled" || order.status === "expired"
    ? "unsuccessful"
    : "pending";
}

export const receiptNotice: Record<Exclude<ReceiptState, "proof">, { title: string; text: string }> = {
  pending: {
    title: "Not proof of payment",
    text: "This transaction hasn't completed yet. This record becomes a receipt only once it shows as successful.",
  },
  unsuccessful: {
    title: "Not proof of payment",
    text: "This transaction didn't complete. Keep this record for your history or for support, not as evidence of payment.",
  },
  refunded: {
    title: "Not proof of payment",
    text: "This payment didn't go through and is being or has been refunded. This record shows the attempt and the refund, not a payment.",
  },
};

/**
 * A plain-text copy of a receipt for download: the visible lines, the
 * proof notice when there is one, and where it came from. No private data
 * beyond what the customer sees on the page.
 */
export function receiptText(lines: string[], state: ReceiptState, generatedAt: Date): string {
  const body = lines.map(line => line.replace(/\s+/g, " ").trim()).filter(Boolean);
  const notice = state === "proof" ? [] : [`${receiptNotice[state].title.toUpperCase()}: ${receiptNotice[state].text}`, ""];
  return [
    "DeyPay receipt",
    "",
    ...notice,
    ...body,
    "",
    `Generated ${generatedAt.toISOString()} from your DeyPay account.`,
    "",
  ].join("\n");
}

/** A safe download name from a reference: letters, digits and dashes only. */
export function receiptFileName(reference: string | null | undefined): string {
  const safe = (reference ?? "").replace(/[^A-Za-z0-9-]/g, "").slice(0, 40);
  return `deypay-receipt${safe ? `-${safe}` : ""}.txt`;
}
