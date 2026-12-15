import { ArrowLeftRight, Banknote, HandCoins, PlusCircle, QrCode, ReceiptText, ScanLine, UserRoundCheck } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { PaymentsUnavailable, TransactionList } from "@/components/account/payments";
import { SendOptions } from "@/components/account/send-chooser";
import { loadTransactions, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Payments" };

const groups = [
  {
    title: "Get paid",
    items: [
      { href: "/app/add-money", label: "Add Money", icon: PlusCircle },
      { href: "/app/receive", label: "Receive", icon: QrCode },
      { href: "/app/requests/new", label: "Request money", icon: HandCoins },
      { href: "/app/scan", label: "Scan to pay", icon: ScanLine },
    ],
  },
  {
    title: "Manage",
    items: [
      { href: "/app/convert", label: "Convert", icon: ArrowLeftRight },
      { href: "/app/cash-out", label: "Cash Out", icon: Banknote },
      { href: "/app/beneficiaries", label: "Bank accounts", icon: UserRoundCheck },
      { href: "/app/requests", label: "Payment requests", icon: ReceiptText },
    ],
  },
];

export default async function PaymentsPage({ searchParams }: { searchParams: Promise<{ cursor?: string | string[] }> }) {
  await requireCustomer("/app/payments");
  const { cursor } = await searchParams;
  const history = await loadTransactions(typeof cursor === "string" ? cursor : undefined);
  return (
    <>
      <PageHeader title="Payments" />
      <div className="mb-6 grid grid-cols-1 gap-6 lg:mb-8 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] lg:gap-8">
        <section aria-labelledby="send-title" className="min-w-0 rounded-feature bg-surface p-2 shadow-soft sm:p-3">
          <h2 id="send-title" className="px-3 pb-1 pt-3 font-display text-lg font-semibold text-ink-900">
            Send Money
          </h2>
          <SendOptions />
        </section>
        <div className="grid gap-6">
          {groups.map(group => (
            <nav key={group.title} aria-label={group.title}>
              <h2 className="mb-2.5 px-1 text-xs font-semibold uppercase tracking-[0.12em] text-ink-400">{group.title}</h2>
              <ul className="grid grid-cols-4 gap-2">
                {group.items.map(({ href, label, icon: Icon }) => (
                  <li key={href}>
                    <Link
                      href={href}
                      className="group flex h-full flex-col items-center gap-2 rounded-panel px-1 py-3 text-center text-xs font-medium text-ink-700 transition-colors hover:bg-surface sm:text-[0.8125rem]"
                    >
                      <span className="inline-flex size-12 items-center justify-center rounded-full bg-surface text-ink-800 shadow-soft transition-colors group-hover:bg-brand-500 group-hover:text-white">
                        <Icon aria-hidden className="size-5" strokeWidth={1.9} />
                      </span>
                      {label}
                    </Link>
                  </li>
                ))}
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
