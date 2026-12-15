import { withdrawalReceipt } from "@/lib/receipts";
import { ReceiptFrame } from "@/components/account/receipt-frame";
import { ArrowDownLeft, ArrowLeftRight, ArrowRight, ArrowUpRight, ExternalLink, ServerCrash } from "lucide-react";
import Link from "next/link";
import type { ReactNode } from "react";
import { DepositRefresh } from "@/components/account/deposit-refresh";
import { CancelWithdrawal } from "@/components/account/withdraw";
import { BankLogo } from "@/components/ui/bank-logo";
import { NetworkIcon, TokenIcon, TokenOnNetwork } from "@/components/ui/token-icon";
import type { ActivityCursor, ActivityItem, Withdrawal } from "@/lib/contracts";
import { shortValue } from "@/lib/deposits";
import { cn } from "@/lib/utils";
import { displayAmount, type Tone } from "@/lib/wallets";
import {
  activityHref,
  activityInProgress,
  activityStatusText,
  activityTitle,
  explorerUrl,
  isWithdrawalInProgress,
  withdrawalProgress,
  withdrawalStage,
} from "@/lib/withdrawals";

const toneClass: Record<Tone, string> = {
  positive: "bg-positive-soft text-positive",
  caution: "bg-caution-soft text-caution",
  danger: "bg-danger-soft text-danger",
  neutral: "bg-paper-2 text-ink-600",
};

function when(value: string): string {
  const date = new Date(value);
  return Number.isNaN(date.getTime())
    ? value
    : date.toLocaleString("en-NG", { dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Lagos" });
}

function Pill({ label, tone }: { label: string; tone: Tone }) {
  return (
    <span
      className={cn(
        "inline-flex w-fit items-center whitespace-nowrap rounded-full px-2.5 py-1 text-xs font-semibold",
        toneClass[tone],
      )}
    >
      {label}
    </span>
  );
}

export function ActivityUnavailable({ title, text }: { title: string; text: string }) {
  return (
    <section className="rounded-feature bg-surface p-6 shadow-soft sm:p-8">
      <span className="inline-flex size-12 items-center justify-center rounded-feature bg-caution-soft text-caution">
        <ServerCrash aria-hidden className="size-6" />
      </span>
      <h2 className="mt-5 font-display text-xl font-semibold text-ink-950">{title}</h2>
      <p className="mt-2 max-w-xl text-[0.9375rem] leading-relaxed text-ink-600">{text}</p>
    </section>
  );
}

// ---------------------------------------------------------------------------
// Unified activity: deposits, withdrawals and internal transfers
// ---------------------------------------------------------------------------

/** An entry's amount: incoming in green once final, outgoing with a minus sign. */
function ActivityAmount({ item, className }: { item: ActivityItem; className?: string }) {
  const shown = displayAmount(item.amount) ?? "—";
  const final = item.status === "credited" || item.status === "completed";
  return (
    <span
      className={cn(
        "whitespace-nowrap tabular-nums",
        item.direction === "in" && final ? "text-positive" : "text-ink-950",
        className,
      )}
    >
      {item.direction === "in" ? "+" : "−"}
      {shown} <span className="text-[0.75em] font-medium text-ink-500">{item.asset}</span>
    </span>
  );
}

/** The bank's name from "<bank name> <masked account>", as the API writes it. */
function bankName(counterparty: string | null): string | null {
  if (!counterparty) return null;
  const name = counterparty.replace(/\s+\S*\d\S*$/, "").trim();
  return name || null;
}

function Direction({ item }: { item: ActivityItem }) {
  if ((item.type === "pay_anyone" || item.type === "offramp") && item.bank_code) {
    return (
      <span className="relative inline-flex shrink-0">
        <BankLogo code={item.bank_code} name={bankName(item.counterparty)} className="size-10" />
        <span
          aria-hidden
          className="absolute -bottom-1 -right-1 inline-flex size-5 items-center justify-center rounded-full bg-ink-900 text-white ring-2 ring-surface"
        >
          <ArrowUpRight className="size-3" />
        </span>
      </span>
    );
  }
  const Icon = item.direction === "in" ? ArrowDownLeft : item.direction === "swap" ? ArrowLeftRight : ArrowUpRight;
  return (
    <span className="relative inline-flex shrink-0">
      <TokenIcon asset={item.asset} className="size-10" />
      <span
        aria-hidden
        className={cn(
          "absolute -bottom-1 -right-1 inline-flex size-5 items-center justify-center rounded-full ring-2 ring-surface",
          item.direction === "in" ? "bg-positive text-white" : "bg-ink-900 text-white",
        )}
      >
        <Icon className="size-3" />
      </span>
    </span>
  );
}

function subtitle(item: ActivityItem): string {
  const parts = [when(item.occurred_at)];
  if (item.type === "withdrawal" && item.counterparty) parts.push(`to ${shortValue(item.counterparty)}`);
  if (item.type === "incoming_transfer") parts.push("arriving on the network");
  if ((item.type === "offramp" || item.type === "pay_anyone") && item.counterparty) parts.push(`to ${item.counterparty}`);
  if (item.type === "onramp") parts.push("by NGN bank transfer");
  return parts.join(" · ");
}

export function ActivityList({
  items,
  next,
  title = "Activity",
  moreHref,
  empty,
  query = "",
  compact = false,
}: {
  items: ActivityItem[];
  next: ActivityCursor | null;
  title?: string;
  /** Overrides the next-page link, e.g. "See all" on the overview. */
  moreHref?: { href: string; label: string };
  empty?: ReactNode;
  /** The page's filter query, kept on the next-page link. */
  query?: string;
  /** The short list on the wallet home: the phone layout at every width, title link in the header. */
  compact?: boolean;
}) {
  const refreshing = items.some(activityInProgress);
  const nextHref = next
    ? `/app/activity?${new URLSearchParams({ before: next.before, before_id: next.before_id }).toString()}${query ? `&${query}` : ""}`
    : null;
  return (
    <section aria-labelledby="activity-title" className="min-w-0 rounded-feature bg-surface p-2 shadow-soft sm:p-3">
      <div className="flex flex-wrap items-center justify-between gap-2 px-3 pb-1 pt-3 sm:px-4">
        <h2 id="activity-title" className="font-display text-lg font-semibold text-ink-900">
          {title}
        </h2>
        <span className="flex items-center gap-2">
          <DepositRefresh active={refreshing} quiet={compact} />
          {compact && moreHref && items.length > 0 && (
            <Link href={moreHref.href} className="inline-flex h-9 items-center gap-1 rounded-full px-3 text-sm font-medium text-brand-600 hover:bg-brand-50">
              {moreHref.label} <ArrowRight aria-hidden className="size-4" />
            </Link>
          )}
        </span>
      </div>
      {items.length === 0 ? (
        <div className="px-3 pb-5 pt-2 text-[0.9375rem] leading-relaxed text-ink-500 sm:px-4">
          {empty ?? "Your money moves will show here."}
        </div>
      ) : (
        <>
          {/* Phones and tablets: a compact list. */}
          <ul className={cn("grid grid-cols-1", !compact && "lg:hidden")}>
            {items.map(item => {
              const status = activityStatusText(item.status);
              const href = activityHref(item);
              const content = (
                <>
                  <Direction item={item} />
                  <span className="min-w-0 flex-1">
                    <span className="block truncate font-medium text-ink-900">{activityTitle(item)}</span>
                    <span className="block truncate text-sm text-ink-500">{subtitle(item)}</span>
                  </span>
                  <span className="flex shrink-0 flex-col items-end gap-1">
                    <ActivityAmount item={item} className="text-sm font-medium" />
                    <Pill {...status} />
                  </span>
                </>
              );
              return (
                <li key={`${item.type}:${item.id}`}>
                  {href ? (
                    <Link
                      href={href}
                      className="flex items-center gap-3.5 rounded-panel p-3 transition-colors duration-200 hover:bg-paper sm:p-4"
                    >
                      {content}
                    </Link>
                  ) : (
                    <div className="flex items-center gap-3.5 rounded-panel p-3 sm:p-4">{content}</div>
                  )}
                </li>
              );
            })}
          </ul>
          {/* Desktop: a structured table. */}
          <table className={cn("hidden w-full text-left text-sm", !compact && "lg:table")}>
            <thead className="text-xs uppercase tracking-[0.08em] text-ink-500">
              <tr>
                <th scope="col" className="px-4 py-3 font-semibold">Activity</th>
                <th scope="col" className="px-4 py-3 font-semibold">Date</th>
                <th scope="col" className="px-4 py-3 text-right font-semibold">Amount</th>
                <th scope="col" className="px-4 py-3 font-semibold">Status</th>
                <th scope="col" className="px-4 py-3 font-semibold">Reference</th>
                <th scope="col" className="px-4 py-3">
                  <span className="sr-only">Details</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {items.map(item => {
                const status = activityStatusText(item.status);
                return (
                  <tr key={`${item.type}:${item.id}`} className="transition-colors odd:bg-paper/60 hover:bg-paper">
                    <td className="px-4 py-3">
                      <span className="flex items-center gap-3">
                        <Direction item={item} />
                        <span className="min-w-0">
                          <span className="block font-medium text-ink-900">{activityTitle(item)}</span>
                          <span className="flex items-center gap-1.5 text-xs text-ink-500">
                            {item.network && <NetworkIcon network={item.network} className="size-3.5" />}
                            {item.type === "withdrawal" && item.counterparty
                              ? `To ${shortValue(item.counterparty)}`
                              : item.network
                                ? item.network.charAt(0).toUpperCase() + item.network.slice(1)
                                : "DeyPay transfer"}
                          </span>
                        </span>
                      </span>
                    </td>
                    <td className="whitespace-nowrap px-4 py-3 text-ink-700">{when(item.occurred_at)}</td>
                    <td className="px-4 py-3 text-right font-medium">
                      <ActivityAmount item={item} />
                    </td>
                    <td className="px-4 py-3">
                      <Pill {...status} />
                    </td>
                    <td className="px-4 py-3 font-mono text-xs text-ink-600">{item.reference}</td>
                    <td className="px-4 py-3 text-right">
                      {activityHref(item) && (
                        <Link
                          href={activityHref(item)!}
                          className="inline-flex items-center gap-1 font-medium text-brand-600 hover:underline"
                        >
                          Details <ArrowRight aria-hidden className="size-4" />
                        </Link>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </>
      )}
      {!compact && (moreHref || nextHref) && items.length > 0 && (
        <div className="flex justify-center p-3">
          <Link
            href={moreHref?.href ?? nextHref!}
            className="inline-flex items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline"
          >
            {moreHref?.label ?? "Older activity"} <ArrowRight aria-hidden className="size-4" />
          </Link>
        </div>
      )}
    </section>
  );
}

// ---------------------------------------------------------------------------
// One withdrawal: status, terms and receipt
// ---------------------------------------------------------------------------

function Progress({ withdrawal }: { withdrawal: Withdrawal }) {
  const reached = withdrawalProgress.indexOf(withdrawal.stage);
  if (reached < 0) return null;
  return (
    <ol className="mt-6 grid grid-cols-3 gap-2" aria-label="Withdrawal progress">
      {withdrawalProgress.map((stage, index) => {
        const done = index <= reached;
        return (
          <li key={stage} aria-current={index === reached ? "step" : undefined} className="min-w-0">
            <span className={cn("block h-1.5 rounded-full", done ? "bg-brand-500" : "bg-paper-3")} />
            <span className={cn("mt-2 block truncate text-xs", done ? "font-medium text-ink-800" : "text-ink-400")}>
              {withdrawalStage[stage].label}
            </span>
          </li>
        );
      })}
    </ol>
  );
}

function money(value: string, asset: string): string {
  return `${displayAmount(value) ?? value} ${asset}`;
}

export function WithdrawalDetailView({ withdrawal }: { withdrawal: Withdrawal }) {
  const stage = withdrawalStage[withdrawal.stage] ?? { label: "Unknown", tone: "neutral" as Tone, detail: "" };
  const explorer = explorerUrl(withdrawal.network, withdrawal.transaction_hash);
  const rows: [string, ReactNode][] = [
    ["Reference", <span key="reference" className="font-mono">{withdrawal.reference}</span>],
    [
      "Network",
      <span key="network" className="inline-flex items-center gap-1.5">
        <NetworkIcon network={withdrawal.network} className="size-4" />
        {withdrawal.network_name}
      </span>,
    ],
    withdrawal.type === "internal_transfer"
      ? ["To", `@${withdrawal.recipient_username ?? "a DeyPay user"}`]
      : ["To address", <span key="to" className="break-all font-mono text-[0.8125rem]">{withdrawal.destination_address}</span>],
    ["Amount sent", money(withdrawal.amount, withdrawal.asset)],
    ["Network fee", money(withdrawal.network_fee, withdrawal.asset)],
    ["DeyPay fee", money(withdrawal.service_fee, withdrawal.asset)],
    ["Total from your balance", money(withdrawal.total, withdrawal.asset)],
    ["Requested", when(withdrawal.created_at)],
    ["Sent", withdrawal.submitted_at ? when(withdrawal.submitted_at) : "—"],
    ["Completed", withdrawal.completed_at ? when(withdrawal.completed_at) : "—"],
  ];
  if (withdrawal.transaction_hash) {
    rows.push([
      "Transaction",
      <span key="hash" className="grid gap-1">
        <span className="break-all font-mono text-[0.8125rem]">{withdrawal.transaction_hash}</span>
        {explorer && (
          <a
            href={explorer}
            target="_blank"
            rel="noopener noreferrer"
            className="inline-flex w-fit items-center gap-1 text-brand-600 hover:underline"
          >
            View on explorer <ExternalLink aria-hidden className="size-3.5" />
          </a>
        )}
      </span>,
    ]);
  }
  return (
    <ReceiptFrame
      title={withdrawal.type === "internal_transfer" ? "Transfer receipt" : "Withdrawal receipt"}
      state={withdrawalReceipt(withdrawal.stage)}
      reference={withdrawal.reference}
      celebrate={{ direction: "out", line: `Your ${withdrawal.asset} has been sent.` }}
    >
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="flex min-w-0 items-center gap-3.5">
          <TokenOnNetwork asset={withdrawal.asset} network={withdrawal.network} className="size-12" />
          <div className="min-w-0">
            <h2 className="text-sm font-normal text-ink-500">{`${withdrawal.asset} ${withdrawal.type === "internal_transfer" ? "transfer" : "withdrawal"} on ${withdrawal.network_name}`}</h2>
            <p className="mt-0.5 font-display text-3xl font-semibold tabular-nums text-ink-950">
              −{displayAmount(withdrawal.amount) ?? withdrawal.amount}{" "}
              <span className="text-[0.6em] font-medium text-ink-500">{withdrawal.asset}</span>
            </p>
          </div>
        </div>
        <Pill label={stage.label} tone={stage.tone} />
      </div>
      <Progress withdrawal={withdrawal} />
      <p className="mt-5 max-w-2xl text-[0.9375rem] leading-relaxed text-ink-600">{stage.detail}</p>
      {isWithdrawalInProgress(withdrawal.stage) && (
        <div className="mt-2">
          <DepositRefresh active />
        </div>
      )}
      {withdrawal.cancellable && (
        <div className="mt-5">
          <CancelWithdrawal id={withdrawal.id} />
        </div>
      )}
      <dl className="mt-6 grid gap-3 rounded-panel bg-paper p-4 text-sm sm:grid-cols-2">
        {rows.map(([label, value]) => (
          <div key={label} className="min-w-0">
            <dt className="text-ink-500">{label}</dt>
            <dd className="mt-0.5 break-words font-medium text-ink-900">{value}</dd>
          </div>
        ))}
      </dl>
      <p className="mt-4 text-sm text-ink-500">
        Keep the reference for support. DeyPay never asks for your password or a confirmation code to fix a withdrawal.
      </p>
    </ReceiptFrame>
  );
}
