import { withdrawalReceipt } from "@/lib/receipts";
import { ReceiptFrame } from "@/components/account/receipt-frame";
import { ArrowDownLeft, ArrowLeftRight, ArrowRight, ArrowUpRight, ExternalLink, Landmark, ReceiptText, ServerCrash } from "lucide-react";
import Link from "next/link";
import type { ReactNode } from "react";
import { DepositRefresh } from "@/components/account/deposit-refresh";
import { CancelWithdrawal } from "@/components/account/withdraw";
import { BankLogo } from "@/components/ui/bank-logo";
import { CopyText } from "@/components/ui/copy-value";
import { NetworkIcon, OverlapIcons, TokenIcon, TokenOnNetwork } from "@/components/ui/token-icon";
import type { ActivityCursor, ActivityItem, Withdrawal } from "@/lib/contracts";
import { shortValue } from "@/lib/deposits";
import { bankDetail, bankParts, historyRow, rowAmount, rowStatus } from "@/lib/history";
import { cn } from "@/lib/utils";
import { displayAmount, type Tone } from "@/lib/wallets";
import {
  activityHref,
  activityInProgress,
  activityStatusText,
  explorerUrl,
  isWithdrawalInProgress,
  withdrawalProgress,
  withdrawalProgressStep,
  withdrawalStage,
} from "@/lib/withdrawals";

const toneClass: Record<Tone, string> = {
  positive: "bg-positive-soft text-positive",
  caution: "bg-caution-soft text-caution",
  danger: "bg-danger-soft text-danger",
  neutral: "bg-paper-2 text-ink-600",
};

const statusText: Record<Tone, string> = {
  positive: "text-positive",
  caution: "text-caution",
  danger: "text-danger",
  neutral: "text-ink-500",
};

/** Nothing recorded yet: said plainly, never confused with a failed load. */
export function HistoryEmpty({ className }: { className?: string }) {
  return (
    <div className={cn("flex flex-col items-center px-6 pb-10 pt-8 text-center", className)} data-testid="history-empty">
      <span className="inline-flex size-14 items-center justify-center rounded-full bg-paper-2 text-ink-500">
        <ReceiptText aria-hidden className="size-6" />
      </span>
      <h3 className="mt-4 font-display text-base font-semibold text-ink-950">No transactions yet</h3>
      <p className="mt-1.5 max-w-xs text-sm leading-relaxed text-ink-500">
        Your transactions will appear here once you start using DeyPay.
      </p>
    </div>
  );
}

/** While a history is loading: the shape of the list, never invented rows. */
export function HistorySkeleton({ rows = 6 }: { rows?: number }) {
  return (
    <section aria-busy="true" aria-label="Loading transactions" className="min-w-0 rounded-feature bg-surface p-2 shadow-soft sm:p-3">
      <span className="sr-only" role="status">
        Loading transactions
      </span>
      <ul aria-hidden className="grid grid-cols-1">
        {Array.from({ length: rows }, (_, index) => (
          <li key={index} className="flex items-center gap-3.5 px-3 py-3 sm:px-4">
            <span className="size-9 shrink-0 animate-pulse rounded-full bg-paper-2" />
            <span className="grid min-w-0 flex-1 gap-2">
              <span className="h-3.5 w-2/5 animate-pulse rounded-full bg-paper-2" />
              <span className="h-3 w-1/4 animate-pulse rounded-full bg-paper-2" />
            </span>
            <span className="h-3.5 w-16 animate-pulse rounded-full bg-paper-2" />
          </li>
        ))}
      </ul>
    </section>
  );
}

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
    <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
      <span className="inline-flex size-12 items-center justify-center rounded-feature bg-caution-soft text-caution">
        <ServerCrash aria-hidden className="size-6" />
      </span>
      <h2 className="mt-5 font-display text-lg font-semibold text-ink-950">{title}</h2>
      <p className="mt-2 max-w-xl text-sm leading-relaxed text-ink-600">{text}</p>
    </section>
  );
}

// ---------------------------------------------------------------------------
// Unified activity: deposits, withdrawals and internal transfers
// ---------------------------------------------------------------------------

/** An entry's amount: incoming in green once final, outgoing with a minus sign. */
function ActivityAmount({ item, className }: { item: ActivityItem; className?: string }) {
  const lead = rowAmount(item);
  const shown = displayAmount(lead.value) ?? "—";
  const symbol = CURRENCY_SYMBOL[lead.unit];
  const final = item.status === "credited" || item.status === "completed";
  return (
    <span
      data-activity-amount
      className={cn(
        "whitespace-nowrap tabular-nums",
        item.direction === "in" && final ? "text-positive" : "text-ink-950",
        className,
      )}
    >
      {item.direction === "in" ? "+" : "−"}
      {symbol ? (
        <>
          {symbol}
          {shown}
        </>
      ) : (
        <>
          {shown} <span className="text-[0.75em] font-medium text-ink-500">{lead.unit}</span>
        </>
      )}
    </span>
  );
}

/** Fiat shown with its sign before the figure; stablecoins keep their code after it. */
const CURRENCY_SYMBOL: Record<string, string> = { NGN: "₦" };

/**
 * The row's mark (DEC-057): two overlapping marks for a movement between two
 * things (a stablecoin and a bank, naira and a stablecoin, two stablecoins),
 * a direction mark with the asset for transfers, the asset on its network
 * for deposits and withdrawals.
 */
function Direction({ item }: { item: ActivityItem }) {
  const { bank } = bankParts(item.counterparty);
  if ((item.type === "pay_anyone" || item.type === "offramp") && item.bank_code) {
    return (
      <OverlapIcons
        className="size-9"
        first={<TokenIcon asset={item.asset} />}
        second={<BankLogo code={item.bank_code} name={bank} />}
      />
    );
  }
  if (item.type === "pay_anyone" || item.type === "offramp") {
    return (
      <OverlapIcons
        className="size-9"
        first={<TokenIcon asset={item.asset} />}
        second={
          <span className="flex items-center justify-center bg-paper-2 text-ink-700">
            <Landmark aria-hidden className="size-3/5" />
          </span>
        }
      />
    );
  }
  if (item.type === "onramp") {
    return <OverlapIcons className="size-9" first={<TokenIcon asset="NGN" />} second={<TokenIcon asset={item.asset} />} />;
  }
  if (item.type === "conversion" && item.counterparty) {
    return <OverlapIcons className="size-9" first={<TokenIcon asset={item.asset} />} second={<TokenIcon asset={item.counterparty} />} />;
  }
  if ((item.type === "deposit" || item.type === "withdrawal") && item.network) {
    return <TokenOnNetwork asset={item.asset} network={item.network} className="size-9" />;
  }
  const Icon = item.direction === "in" ? ArrowDownLeft : item.direction === "swap" ? ArrowLeftRight : ArrowUpRight;
  return (
    <OverlapIcons
      className="size-9"
      first={
        <span
          className={cn(
            "flex items-center justify-center",
            item.direction === "in" ? "bg-positive-soft text-positive" : "bg-paper-2 text-ink-800",
          )}
        >
          <Icon aria-hidden className="size-1/2" />
        </span>
      }
      second={<TokenIcon asset={item.asset} />}
    />
  );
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
  const now = new Date();
  const nextHref = next
    ? `/app/activity?${new URLSearchParams({ before: next.before, before_id: next.before_id }).toString()}${query ? `&${query}` : ""}`
    : null;
  return (
    <section aria-labelledby="activity-title" className="min-w-0 rounded-feature bg-surface p-2 shadow-soft sm:p-3">
      <div className="flex flex-wrap items-center justify-between gap-2 px-3 pb-1 pt-3 sm:px-4">
        <h2 id="activity-title" className="font-display text-base font-semibold text-ink-900">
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
        empty ? (
          <div className="px-3 pb-5 pt-2 text-sm leading-relaxed text-ink-500 sm:px-4">{empty}</div>
        ) : (
          <HistoryEmpty />
        )
      ) : (
        <>
          {/* Phones and tablets: a compact list. */}
          <ul className={cn("grid grid-cols-1", !compact && "lg:hidden")}>
            {items.map(item => {
              const status = activityStatusText(item.status);
              const href = activityHref(item);
              // rendered on the server: "Today" is the server's day in Lagos time
              const row = historyRow(item, now);
              const state = rowStatus(item.status);
              const content = (
                <>
                  <Direction item={item} />
                  <span className="min-w-0 flex-1">
                    {/* one line per row; the full name is on the details screen */}
                    <span className="block truncate text-[0.9375rem] font-medium text-ink-950" title={row.title}>
                      {row.title}
                    </span>
                    <span className="block truncate text-sm text-ink-500">{row.subtitle}</span>
                  </span>
                  <span className="flex max-w-[45%] shrink-0 flex-col items-end gap-0.5">
                    <ActivityAmount item={item} className="max-w-full truncate text-sm font-semibold min-[360px]:text-[0.9375rem]" />
                    {state ? (
                      <span className={cn("text-xs font-medium", statusText[state.tone])}>{state.label}</span>
                    ) : (
                      <span className="sr-only">{status.label}</span>
                    )}
                  </span>
                </>
              );
              return (
                <li key={`${item.type}:${item.id}`}>
                  {href ? (
                    <Link
                      href={href}
                      className="flex min-w-0 items-center gap-3 rounded-panel px-2 py-3 transition-colors duration-200 hover:bg-paper min-[360px]:gap-3.5 min-[360px]:px-3 sm:px-4"
                    >
                      {content}
                    </Link>
                  ) : (
                    <div className="flex min-w-0 items-center gap-3 rounded-panel px-2 py-3 min-[360px]:gap-3.5 min-[360px]:px-3 sm:px-4">{content}</div>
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
                          <span className="block font-medium text-ink-900">{historyRow(item, now).title}</span>
                          {bankDetail(item) ? (
                            <span className="block text-xs text-ink-500">{bankDetail(item)}</span>
                          ) : (
                            <span className="flex items-center gap-1.5 text-xs text-ink-500">
                              {item.network && <NetworkIcon network={item.network} className="size-3.5" />}
                              {item.type === "withdrawal" && item.counterparty
                                ? `To ${shortValue(item.counterparty)}`
                                : item.network
                                  ? item.network.charAt(0).toUpperCase() + item.network.slice(1)
                                  : "DeyPay transfer"}
                            </span>
                          )}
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
  const reached = withdrawalProgress.indexOf(withdrawalProgressStep(withdrawal.stage));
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
    ["Reference", <CopyText key="reference" value={withdrawal.reference} label="reference" />],
    [
      "Network",
      <span key="network" className="inline-flex items-center gap-1.5">
        <NetworkIcon network={withdrawal.network} className="size-4" />
        {withdrawal.network_name}
      </span>,
    ],
    withdrawal.type === "internal_transfer"
      ? ["To", `@${withdrawal.recipient_username ?? "a DeyPay user"}`]
      : ["To address", <CopyText key="to" value={withdrawal.destination_address} label="address" className="text-[0.8125rem]" />],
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
      <span key="hash" className="grid grid-cols-1 gap-1">
        <CopyText value={withdrawal.transaction_hash} label="transaction hash" className="text-[0.8125rem]" />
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
          <TokenOnNetwork asset={withdrawal.asset} network={withdrawal.network} className="size-11" />
          <div className="min-w-0">
            <h2 className="text-sm font-normal text-ink-500">{`${withdrawal.asset} ${withdrawal.type === "internal_transfer" ? "transfer" : "withdrawal"} on ${withdrawal.network_name}`}</h2>
            <p className="mt-0.5 font-display text-2xl font-semibold tabular-nums text-ink-950">
              −{displayAmount(withdrawal.amount) ?? withdrawal.amount}{" "}
              <span className="text-[0.6em] font-medium text-ink-500">{withdrawal.asset}</span>
            </p>
          </div>
        </div>
        <Pill label={stage.label} tone={stage.tone} />
      </div>
      <Progress withdrawal={withdrawal} />
      <p className="mt-5 max-w-2xl text-sm leading-relaxed text-ink-600">{stage.detail}</p>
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
