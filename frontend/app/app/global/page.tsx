import { ChevronRight, Globe } from "lucide-react";
import type { Metadata } from "next";
import Image from "next/image";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Global Payments" };

// Only corridors DeyPay actually runs are offered (DEC-057). Nigeria's bank
// payments are live through Pay Anyone; no other country, currency or rail
// is activated, so none is listed as available and no rate is shown.
const corridors = [
  {
    country: "Nigeria",
    flag: "/site/flags/ng.svg",
    currency: "NGN",
    method: "Bank transfer",
    href: "/app/pay-anyone",
  },
];

export default async function GlobalPaymentsPage() {
  await requireCustomer("/app/global");
  return (
    <>
      <PageHeader title="Global Payments" back={{ href: "/app" }} history="/app/activity?type=pay_anyone" />
      <section className="overflow-hidden rounded-feature bg-ink-950 p-5 text-white sm:p-6">
        <span className="inline-flex size-11 items-center justify-center rounded-full bg-white/10">
          <Globe aria-hidden className="size-5" />
        </span>
        <h2 className="mt-4 font-display text-xl font-semibold tracking-tight">Pay people in local currency</h2>
        <p className="mt-1.5 max-w-md text-sm leading-relaxed text-white/70">
          Send from your USDC or USDT balance. They receive local money in their bank account.
        </p>
      </section>

      <h2 className="mb-2 mt-6 px-1 text-sm font-semibold text-ink-700">Available now</h2>
      <ul className="grid grid-cols-1 gap-1.5">
        {corridors.map(item => (
          <li key={item.country}>
            <Link
              href={item.href}
              className="flex min-w-0 items-center gap-3 rounded-panel bg-surface px-4 py-3.5 shadow-soft transition-colors hover:bg-paper"
            >
              <Image src={item.flag} alt="" width={36} height={36} unoptimized className="size-9 shrink-0 rounded-full object-cover" />
              <span className="min-w-0 flex-1">
                <span className="block truncate font-semibold text-ink-950">{item.country}</span>
                <span className="block truncate text-sm text-ink-500">
                  {item.currency} · {item.method}
                </span>
              </span>
              <ChevronRight aria-hidden className="size-4 shrink-0 text-ink-400" />
            </Link>
          </li>
        ))}
      </ul>

      <p className="mt-6 rounded-panel bg-paper-2 px-4 py-3.5 text-sm leading-relaxed text-ink-600">
        Other countries aren&apos;t available yet. We&apos;ll tell you in the app when a new country opens.
      </p>
    </>
  );
}
