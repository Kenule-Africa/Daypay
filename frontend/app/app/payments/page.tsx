import { ArrowLeftRight, Banknote, HandCoins, Landmark, PlusCircle, QrCode, ScanLine, Send, UserRoundCheck } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { PaymentsUnavailable, TransactionList } from "@/components/account/payments";
import { loadTransactions, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Payments" };

const actions = [
  { href: "/app/payments/send", label: "Send to a DEYPAY user", icon: Send },
  { href: "/app/requests/new", label: "Request money", icon: HandCoins },
  { href: "/app/receive", label: "Receive with QR", icon: QrCode },
  { href: "/app/scan", label: "Scan a QR code", icon: ScanLine },
  { href: "/app/add-money", label: "Add money", icon: PlusCircle },
  { href: "/app/convert", label: "Convert", icon: ArrowLeftRight },
  { href: "/app/cash-out", label: "Cash out", icon: Banknote },
  { href: "/app/pay-anyone", label: "Pay Anyone", icon: Landmark },
  { href: "/app/beneficiaries", label: "Bank accounts", icon: UserRoundCheck },
];

export default async function PaymentsPage({ searchParams }: { searchParams: Promise<{ cursor?: string | string[] }> }) {
  await requireCustomer("/app/payments");
  const { cursor } = await searchParams;
  const history = await loadTransactions(typeof cursor === "string" ? cursor : undefined);
  return (
    <>
      <PageHeader
        eyebrow="Payments"
        title="Send, receive and convert"
        description="Pay DEYPAY users instantly, add money from your bank, convert between stablecoins and pay naira to any Nigerian bank account."
      />
      <nav aria-label="Payment options" className="mb-6">
        <ul className="grid grid-cols-2 gap-2 sm:grid-cols-3 lg:grid-cols-4 xl:grid-cols-5">
          {actions.map(({ href, label, icon: Icon }) => (
            <li key={href}>
              <Link
                href={href}
                className="flex h-full min-h-20 flex-col justify-between gap-2 rounded-panel bg-surface p-3.5 text-[0.9375rem] font-medium text-ink-900 shadow-soft transition-colors hover:bg-paper"
              >
                <Icon aria-hidden className="size-5 text-brand-600" />
                {label}
              </Link>
            </li>
          ))}
        </ul>
      </nav>
      {history.state === "ok" ? (
        <TransactionList transactions={history.transactions} next={history.next} />
      ) : (
        <PaymentsUnavailable />
      )}
    </>
  );
}
