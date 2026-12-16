import { orderReceipt } from "@/lib/receipts";
import { ReceiptFrame } from "@/components/account/receipt-frame";
import { ExternalLink, Landmark } from "lucide-react";
import type { ReactNode } from "react";
import { DepositRefresh } from "@/components/account/deposit-refresh";
import { FundingDeadline } from "@/components/account/funding-deadline";
import { CopyValue } from "@/components/ui/copy-value";
import { CopyText } from "@/components/ui/copy-value";
import { BankLogo } from "@/components/ui/bank-logo";
import { NetworkIcon, TokenIcon } from "@/components/ui/token-icon";
import type { PaymentLeg, PaymentOrder } from "@/lib/contracts";
import {
  creditedText,
  feeRate,
  isPaymentInProgress,
  isRefundInProgress,
  paymentKindName,
  paymentStage,
  providerStatusText,
  readInstructions,
  refundState,
  stopReason,
} from "@/lib/payments";
import { cn } from "@/lib/utils";
import { displayAmount, type Tone } from "@/lib/wallets";
import { explorerUrl } from "@/lib/withdrawals";

const toneClass: Record<Tone, string> = {
  positive: "bg-positive-soft text-positive",
  caution: "bg-caution-soft text-caution",
  danger: "bg-danger-soft text-danger",
  neutral: "bg-paper-2 text-ink-600",
};

function when(value: string | null): string {
  if (!value) return "—";
  const date = new Date(value);
  return Number.isNaN(date.getTime())
    ? value
    : date.toLocaleString("en-NG", { dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Lagos" });
}

function money(value: string | null, currency: string | null): ReactNode {
  if (!value) return "—";
  return (
    <span className="tabular-nums">
      {displayAmount(value) ?? value} <span className="text-[0.85em] text-ink-500">{currency}</span>
    </span>
  );
}

const leg = (value: PaymentLeg) => money(value.amount, value.currency);

/**
 * What the customer pays to fund an on-ramp: shown only while the order
 * awaits it. Every value is the payment partner's own instruction.
 */
function Instructions({ order }: { order: PaymentOrder }) {
  const instructions = order.status === "awaiting_payment" ? readInstructions(order.payment_instructions) : null;
  if (!instructions) return null;
  const row = "flex min-w-0 items-center justify-between gap-3 py-3";
  return (
    <section aria-labelledby="pay-title" className="mt-6 rounded-panel bg-brand-50 p-4 sm:p-5" data-testid="funding">
      <h2 id="pay-title" className="flex items-center gap-2 font-semibold text-brand-800">
        <Landmark aria-hidden className="size-5" /> Transfer exactly this amount
      </h2>
      <dl className="mt-2 grid grid-cols-1 text-sm">
        <div className={row}>
          <div className="min-w-0">
            <dt className="text-ink-500">Amount</dt>
            <dd className="mt-0.5 font-display text-xl font-semibold text-ink-950" data-testid="pay-amount">
              {money(instructions.amount, "NGN")}
            </dd>
          </div>
          <CopyValue value={instructions.amount} label="amount" />
        </div>
        <div className={row}>
          <div className="min-w-0">
            <dt className="text-ink-500">Bank</dt>
            <dd className="mt-0.5 flex min-w-0 items-center gap-2 font-medium text-ink-900">
              <BankLogo code={instructions.bank_code} name={instructions.bank_name} className="size-6 shrink-0" />
              <span className="truncate">{instructions.bank_name}</span>
            </dd>
          </div>
        </div>
        <div className={row}>
          <div className="min-w-0">
            <dt className="text-ink-500">Account number</dt>
            <dd className="mt-0.5 font-mono text-lg font-semibold tracking-wide text-ink-950" data-testid="pay-account">
              {instructions.account_number}
            </dd>
          </div>
          <CopyValue value={instructions.account_number} label="account number" />
        </div>
        <div className={row}>
          <div className="min-w-0">
            <dt className="text-ink-500">Account name</dt>
            <dd className="mt-0.5 break-words font-medium text-ink-900">{instructions.account_name}</dd>
          </div>
        </div>
        <div className={row}>
          <div className="min-w-0">
            <dt className="text-ink-500">Reference</dt>
            <dd className="mt-0.5 break-all font-mono font-medium text-ink-900" data-testid="pay-reference">
              {order.reference}
            </dd>
          </div>
          <CopyValue value={order.reference} label="reference" />
        </div>
        <div className={row}>
          <div className="min-w-0">
            <dt className="text-ink-500">You receive</dt>
            <dd className="mt-0.5 font-medium text-ink-900">{leg(order.destination)}</dd>
          </div>
        </div>
        <div className={row}>
          <div className="min-w-0">
            <dt className="text-ink-500">Pay before</dt>
            <dd className="mt-0.5">
              <FundingDeadline expiresAt={order.instructions_expire_at} />
            </dd>
          </div>
        </div>
      </dl>
      <p className="mt-2 text-xs leading-relaxed text-ink-600">
        Send the exact amount in one transfer from an account in your name. Your stablecoin arrives once the partner
        confirms the transfer and it&apos;s verified. If you paid after the deadline, contact support with the reference.
      </p>
    </section>
  );
}

/** Whether a failed payment's funds have come back to the wallet. */
function RefundPanel({ order, asset }: { order: PaymentOrder; asset: string }) {
  const refund = refundState(order);
  if (!refund || !order.refund) return null;
  const { expected_amount: expected, credited_amount: credited } = order.refund;
  return (
    <section aria-labelledby="refund-title" className="mt-6 rounded-panel bg-paper p-4 sm:p-5" data-testid="refund">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h2 id="refund-title" className="font-semibold text-ink-950">
          Refund
        </h2>
        <span className={cn("inline-flex w-fit items-center whitespace-nowrap rounded-full px-2.5 py-1 text-xs font-semibold", toneClass[refund.tone])}>
          {refund.label}
        </span>
      </div>
      <p className="mt-2 text-sm leading-relaxed text-ink-600">{refund.detail}</p>
      {expected && (
        <dl className="mt-3 grid gap-3 text-sm sm:grid-cols-2">
          <div>
            <dt className="text-ink-500">Due back</dt>
            <dd className="mt-0.5 font-medium text-ink-900">{money(expected, asset)}</dd>
          </div>
          <div>
            <dt className="text-ink-500">Returned to your balance</dt>
            <dd className="mt-0.5 font-medium text-ink-900">{money(credited ?? "0", asset)}</dd>
          </div>
        </dl>
      )}
    </section>
  );
}

export function PaymentReceipt({ order }: { order: PaymentOrder }) {
  const stage = paymentStage[order.status] ?? { label: "Unknown", tone: "neutral" as Tone, detail: "" };
  const kind = order.type;
  const network = kind === "onramp" ? order.destination.network : order.source.network;
  const asset = kind === "onramp" ? order.destination.currency : order.source.currency;
  const explorer = network ? explorerUrl(network, order.transaction_hash) : null;
  const fee =
    order.fee.rate_bps > 0 && order.fee.amount ? (
      <>
        {money(order.fee.amount, order.fee.currency)} ({feeRate(order.fee.rate_bps)})
      </>
    ) : (
      "None"
    );
  const rows: [string, ReactNode][] = [
    ["Reference", <CopyText key="reference" value={order.reference} label="reference" />],
    [kind === "onramp" ? "You pay" : "You send", leg(order.source)],
    [kind === "conversion" || kind === "onramp" ? "You receive" : "Recipient gets", leg(order.destination)],
  ];
  if (order.delivered_amount && order.delivered_amount !== order.destination.amount) {
    rows.push(["Delivered", money(order.delivered_amount, order.destination.currency)]);
  }
  if (order.beneficiary) {
    rows.push([
      "To bank account",
      <span key="bank" className="mt-1 flex items-center gap-3">
        <BankLogo code={order.beneficiary.bank_code} name={order.beneficiary.bank_name} className="size-9" />
        <span className="min-w-0">
          <span className="block">{order.beneficiary.account_name}</span>
          <span className="block text-ink-500">
            {order.beneficiary.bank_name} {order.beneficiary.account_number_masked}
          </span>
        </span>
      </span>,
    ]);
  }
  if (network) {
    rows.push([
      "Network",
      <span key="network" className="inline-flex items-center gap-1.5">
        <NetworkIcon network={network} className="size-4" />
        {network}
      </span>,
    ]);
  }
  if (order.rate) rows.push(["Rate", <span key="rate" className="tabular-nums">{order.rate}</span>]);
  rows.push(["DeyPay fee", fee]);
  if (kind !== "onramp") {
    rows.push(
      order.actual_execution_cost !== null
        ? ["Network cost charged", money(order.actual_execution_cost, asset)]
        : ["Network cost (at most)", money(order.execution_cost, asset)],
    );
    const spent = order.status === "completed" || (order.refund !== null && order.refund.status !== "not_required");
    const released = order.refund?.status === "not_required" || order.status === "cancelled" || order.status === "expired";
    rows.push([
      spent ? "Taken from your balance" : released ? "Reserved, then released" : "Reserved from your balance",
      money(order.total_debit, asset),
    ]);
  }
  if (kind === "onramp" || kind === "conversion") {
    rows.push(["Credited to your wallet", creditedText(order)]);
  }
  const partner = providerStatusText(order.provider_status);
  if (partner) rows.push(["Payment partner status", partner]);
  const stopped = order.status === "cancelled" || order.status === "failed" ? stopReason(order.failure_code) : null;
  if (stopped) rows.push(["Why it stopped", stopped]);
  rows.push(["Started", when(order.created_at)], ["Completed", when(order.completed_at)]);
  if (order.transaction_hash) {
    rows.push([
      "Transaction",
      <span key="hash" className="grid grid-cols-1 gap-1">
        <CopyText value={order.transaction_hash} label="transaction hash" className="text-[0.8125rem]" />
        {explorer && (
          <a href={explorer} target="_blank" rel="noopener noreferrer" className="inline-flex w-fit items-center gap-1 text-brand-600 hover:underline">
            View on explorer <ExternalLink aria-hidden className="size-3.5" />
          </a>
        )}
      </span>,
    ]);
  }

  return (
    <ReceiptFrame
      title={`${paymentKindName[kind]} receipt`}
      state={orderReceipt(order)}
      reference={order.reference}
      celebrate={
        kind === "onramp"
          ? { direction: "in", line: `Your ${order.destination.currency} has been added.` }
          : {
              direction: "out",
              line: kind === "conversion" ? "Your money has been converted." : "Your bank transfer is complete.",
            }
      }
    >
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="flex min-w-0 items-center gap-3.5">
          <TokenIcon asset={asset} className="size-11" />
          <div className="min-w-0">
            <h2 className="text-sm font-normal text-ink-500">{paymentKindName[kind]}</h2>
            <p className="mt-0.5 font-display text-2xl font-semibold tabular-nums text-ink-950">
              {kind === "onramp" ? "+" : "−"}
              {displayAmount(kind === "onramp" ? order.destination.amount : order.source.amount) ?? "—"}{" "}
              <span className="text-[0.6em] font-medium text-ink-500">{asset}</span>
            </p>
          </div>
        </div>
        <span className={cn("inline-flex w-fit items-center whitespace-nowrap rounded-full px-2.5 py-1 text-xs font-semibold", toneClass[stage.tone])}>
          {stage.label}
        </span>
      </div>
      <p className="mt-5 max-w-2xl text-sm leading-relaxed text-ink-600">{stage.detail}</p>
      {(isPaymentInProgress(order.status) || isRefundInProgress(order)) && (
        <div className="mt-2">
          <DepositRefresh active />
        </div>
      )}
      <Instructions order={order} />
      <RefundPanel order={order} asset={asset} />
      <dl className="mt-6 grid gap-3 rounded-panel bg-paper p-4 text-sm sm:grid-cols-2">
        {rows.map(([label, value]) => (
          <div key={label} className="min-w-0">
            <dt className="text-ink-500">{label}</dt>
            <dd className="mt-0.5 break-words font-medium text-ink-900">{value}</dd>
          </div>
        ))}
      </dl>
      <p className="mt-4 text-sm text-ink-500">
        Keep the reference for support. DeyPay never asks for your password or a confirmation code to fix a payment.
      </p>
    </ReceiptFrame>
  );
}
