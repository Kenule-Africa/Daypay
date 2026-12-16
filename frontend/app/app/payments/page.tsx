import { ArrowLeftRight, Banknote, HandCoins, ReceiptText, ScanLine, UserRoundCheck } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { PaymentsUnavailable, TransactionList } from "@/components/account/payments";
import { DepositOptions, SendOptions } from "@/components/account/send-chooser";
import { DocumentLink } from "@/components/ui/document-link";
import { loadTransactions, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Payments" };

// Deposit and Send cover every way money moves in and out; these are the remaining tools.
const groups = [
  {
    title: "More",
    items: [
      { href: "/app/convert", label: "Convert", icon: ArrowLeftRight },
      { href: "/app/cash-out", label: "Cash Out", icon: Banknote },
      // The scanner loads as its own document so its camera permission applies.
      { href: "/app/scan", label: "Scan to pay", icon: ScanLine, document: true },
      { href: "/app/requests/new", label: "Request money", icon: HandCoins },
      { href: "/app/requests", label: "Requests", icon: ReceiptText },
      { href: "/app/beneficiaries", label: "Bank accounts", icon: UserRoundCheck },
    ],
  },
];

export default async function PaymentsPage({ searchParams }: { searchParams: Promise<{ cursor?: string | string[] }> }) {
  await requireCustomer("/app/payments");
  const { cursor } = await searchParams;
  const history = await loadTransactions(typeof cursor === "string" ? cursor : undefined);
  return (
    <>
      <PageHeader title="Payments" back={{ href: "/app" }} history="/app/activity" />
      <div className="mb-6 grid grid-cols-1 gap-5 lg:mb-8 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] lg:gap-8">
        <section aria-labelledby="send-title" className="min-w-0 rounded-feature bg-surface p-2 shadow-soft sm:p-3">
          <h2 id="send-title" className="px-3 pb-1 pt-3 font-display text-base font-semibold text-ink-900">
            Send Money
          </h2>
          <SendOptions />
        </section>
        <div className="grid min-w-0 gap-5">
          <section aria-labelledby="deposit-title" className="min-w-0 rounded-feature bg-surface p-2 shadow-soft sm:p-3">
            <h2 id="deposit-title" className="px-3 pb-1 pt-3 font-display text-base font-semibold text-ink-900">
              Deposit
            </h2>
            <DepositOptions />
          </section>
          {groups.map(group => (
            <nav key={group.title} aria-label={group.title}>
              <h2 className="mb-2.5 px-1 text-xs font-semibold uppercase tracking-[0.12em] text-ink-400">{group.title}</h2>
              <ul className="grid grid-cols-3 gap-2 sm:grid-cols-6 lg:grid-cols-3">
                {group.items.map(({ href, label, icon: Icon, ...item }) => {
                  const className =
                    "group flex h-full flex-col items-center gap-2 rounded-panel px-1 py-3 text-center text-xs font-medium text-ink-700 transition-colors hover:bg-surface sm:text-[0.8125rem]";
                  const inner = (
                    <>
                      <span className="inline-flex size-12 items-center justify-center rounded-full bg-surface text-ink-800 shadow-soft transition-colors group-hover:bg-brand-500 group-hover:text-white">
                        <Icon aria-hidden className="size-5" strokeWidth={1.9} />
                      </span>
                      {label}
                    </>
                  );
                  return (
                    <li key={href}>
                      {"document" in item && item.document ? (
                        <DocumentLink href={href} className={className}>
                          {inner}
                        </DocumentLink>
                      ) : (
                        <Link href={href} className={className}>
                          {inner}
                        </Link>
                      )}
                    </li>
                  );
                })}
              </ul>
            </nav>
          ))}
        </div>
      </div>
      {history.state === "ok" ? (
        <TransactionList transactions={history.transactions} next={history.next} />
      ) : (
        <PaymentsUnavailable />
      )}
    </>
  );
}
