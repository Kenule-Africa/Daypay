import { transactionReceipt } from "@/lib/receipts";
import { ReceiptFrame } from "@/components/account/receipt-frame";
import { ArrowDownLeft, ArrowRight, ArrowUpRight, ServerCrash } from "lucide-react";
import Link from "next/link";
import type { ReactNode } from "react";
import { CopyText } from "@/components/ui/copy-value";
import type { Transaction } from "@/lib/contracts";
import { counterpartyName, transactionStatus } from "@/lib/transfers";
import { cn } from "@/lib/utils";
import { displayAmount, type Tone } from "@/lib/wallets";

const toneClass: Record<Tone, string> = {
  positive: "bg-positive-soft text-positive",
  caution: "bg-caution-soft text-caution",
  danger: "bg-danger-soft text-danger",
  neutral: "bg-paper-2 text-ink-600",
};

function StatusPill({ transaction }: { transaction: Transaction }) {
  const status = transactionStatus[transaction.status] ?? { label: "Unknown", tone: "neutral" as Tone };
  return (
    <span className={cn("inline-flex w-fit items-center rounded-full px-2.5 py-1 text-xs font-semibold", toneClass[status.tone])}>
      {status.label}
    </span>
  );
}

/** An exact ledger amount with its direction; an unreadable one is never replaced. */
function SignedAmount({ transaction, className }: { transaction: Transaction; className?: string }) {
  const shown = displayAmount(transaction.source_amount);
  const sign = transaction.direction === "debit" ? "−" : "+";
  return (
    <span
      className={cn("tabular-nums", transaction.direction === "credit" ? "text-positive" : "text-ink-950", className)}
    >
      {shown ? `${sign}${shown}` : "—"} <span className="text-[0.7em] font-medium text-ink-500">{transaction.source_asset}</span>
    </span>
  );
}

function when(value: string): string {
  const date = new Date(value);
  return Number.isNaN(date.getTime())
    ? value
    : date.toLocaleString("en-NG", { dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Lagos" });
}

function headline(transaction: Transaction): string {
  const who = counterpartyName(transaction.counterparty);
  return transaction.direction === "debit" ? `Sent to ${who}` : `Received from ${who}`;
}

export function PaymentsUnavailable() {
  return (
    <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
      <span className="inline-flex size-12 items-center justify-center rounded-feature bg-caution-soft text-caution">
        <ServerCrash aria-hidden className="size-6" />
      </span>
      <h2 className="mt-5 font-display text-lg font-semibold text-ink-950">Payments aren&apos;t loading</h2>
      <p className="mt-2 max-w-xl text-sm leading-relaxed text-ink-600">
        Nothing is lost. Please try again in a moment.
      </p>
    </section>
  );
}

export function TransactionList({ transactions, next }: { transactions: Transaction[]; next: string | null }) {
  if (transactions.length === 0) {
    return (
      <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        <h2 className="font-display text-base font-semibold text-ink-900">DeyPay transfers</h2>
        <p className="mt-1.5 text-sm text-ink-500">Your money moves will show here.</p>
      </section>
    );
  }
  return (
    <section aria-labelledby="transfers-title" className="rounded-feature bg-surface p-2 shadow-soft sm:p-3">
      <h2 id="transfers-title" className="px-3 pb-1 pt-3 font-display text-base font-semibold text-ink-900 sm:px-4">
        DeyPay transfers
      </h2>
      <ul className="grid grid-cols-1">
        {transactions.map(transaction => (
          <li key={transaction.id}>
            <Link
              href={`/app/payments/${transaction.id}`}
              className="group flex items-center gap-4 rounded-panel p-3 transition-colors duration-200 hover:bg-paper sm:p-4"
            >
              <span
                aria-hidden
                className={cn(
                  "inline-flex size-10 shrink-0 items-center justify-center rounded-full",
                  transaction.direction === "credit" ? "bg-positive-soft text-positive" : "bg-paper-2 text-ink-700",
                )}
              >
                {transaction.direction === "credit" ? (
                  <ArrowDownLeft className="size-5" />
                ) : (
                  <ArrowUpRight className="size-5" />
                )}
              </span>
              <span className="min-w-0 flex-1">
                <span className="block truncate font-medium text-ink-900">{headline(transaction)}</span>
                <span className="block truncate text-sm text-ink-500">
                  {when(transaction.created_at)} · {transaction.reference}
                </span>
              </span>
              <span className="flex shrink-0 flex-col items-end gap-1">
                <SignedAmount transaction={transaction} className="font-medium" />
                <StatusPill transaction={transaction} />
              </span>
            </Link>
          </li>
        ))}
      </ul>
      {next && (
        <div className="flex justify-center p-3">
          <Link
            href={`/app/payments?cursor=${next}`}
            className="inline-flex items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline"
          >
            Older payments <ArrowRight aria-hidden className="size-4" />
          </Link>
        </div>
      )}
    </section>
  );
}

export function TransactionDetailView({ transaction }: { transaction: Transaction }) {
  const rows: [string, ReactNode][] = [
    [transaction.direction === "debit" ? "To" : "From", counterpartyName(transaction.counterparty)],
    ["Reference", <CopyText key="reference" value={transaction.reference} label="reference" />],
    ["Asset", transaction.source_asset],
    ["Fee", `${displayAmount(transaction.fee) ?? "—"} ${transaction.source_asset}`],
    ["Note", transaction.description ?? "—"],
    ["Created", when(transaction.created_at)],
    ["Completed", transaction.completed_at ? when(transaction.completed_at) : "—"],
  ];
  return (
    <ReceiptFrame
      title="Payment receipt"
      state={transactionReceipt(transaction.status)}
      reference={transaction.reference}
      celebrate={
        transaction.direction === "debit"
          ? { direction: "out", line: "Money sent successfully." }
          : {
              direction: "in",
              line: `You received ${displayAmount(transaction.destination_amount) ?? transaction.destination_amount} ${transaction.destination_asset}.`,
            }
      }
    >
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <p className="text-sm text-ink-500">{headline(transaction)}</p>
          <SignedAmount transaction={transaction} className="mt-1 block font-display text-2xl font-semibold" />
        </div>
        <StatusPill transaction={transaction} />
      </div>
      <dl className="mt-6 grid gap-3 rounded-panel bg-paper p-4 text-sm sm:grid-cols-2">
        {rows.map(([label, value]) => (
          <div key={label} className="min-w-0">
            <dt className="text-ink-500">{label}</dt>
            <dd className="mt-0.5 break-words font-medium text-ink-900">{value}</dd>
          </div>
        ))}
      </dl>
      <p className="mt-4 text-sm text-ink-500">
        Both you and the other customer see this payment under the same reference.
      </p>
    </ReceiptFrame>
  );
}
