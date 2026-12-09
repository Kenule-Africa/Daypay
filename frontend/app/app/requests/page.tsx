import { ArrowRight, HandCoins } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { ActivityUnavailable } from "@/components/account/activity";
import { PageHeader } from "@/components/account/page-header";
import { StatusPill } from "@/components/account/status-pill";
import { paymentRequestStatus, when } from "@/lib/experience";
import { loadPaymentRequests, requireCustomer } from "@/lib/server/session";
import { displayAmount } from "@/lib/wallets";

export const metadata: Metadata = { title: "Payment requests" };

type Search = Record<string, string | string[] | undefined>;

function one(value: string | string[] | undefined): string | undefined {
  return typeof value === "string" ? value : undefined;
}

export default async function RequestsPage({ searchParams }: { searchParams: Promise<Search> }) {
  await requireCustomer("/app/requests");
  const search = await searchParams;
  const list = await loadPaymentRequests(one(search.before), one(search.before_id));
  return (
    <>
      <PageHeader
        eyebrow="Payments"
        title="Payment requests"
        description="Ask a DeyPay customer to pay you with a link or QR code. Each request is paid once, by an ordinary confirmed transfer."
      />
      <div className="mb-6">
        <Link
          href="/app/requests/new"
          className="inline-flex h-11 items-center gap-2 rounded-control bg-brand-500 px-5 text-[0.9375rem] font-medium text-white shadow-glow hover:bg-brand-600"
        >
          <HandCoins aria-hidden className="size-[1.125rem]" /> New request
        </Link>
      </div>
      {list.state !== "ok" ? (
        <ActivityUnavailable
          title="We can't load your requests right now"
          text="Your requests are safe. Please try again in a moment."
        />
      ) : (
        <section aria-label="Your payment requests" className="rounded-feature bg-surface p-2 shadow-soft sm:p-3">
          {list.items.length === 0 ? (
            <p className="p-4 text-[0.9375rem] leading-relaxed text-ink-600">
              No requests yet. Create one and share the link or QR code with the person paying you.
            </p>
          ) : (
            <ul className="grid">
              {list.items.map(item => {
                const status = paymentRequestStatus[item.status] ?? paymentRequestStatus.open;
                return (
                  <li key={item.id}>
                    <Link
                      href={`/app/requests/${item.id}`}
                      className="flex items-center gap-3 rounded-panel p-3 transition-colors hover:bg-paper sm:p-4"
                    >
                      <span className="inline-flex size-10 shrink-0 items-center justify-center rounded-full bg-brand-50 text-brand-600">
                        <HandCoins aria-hidden className="size-5" />
                      </span>
                      <span className="min-w-0 flex-1">
                        <span className="block truncate font-medium text-ink-900">
                          {item.amount ? `${displayAmount(item.amount) ?? item.amount} ${item.asset}` : `Any amount of ${item.asset}`}
                        </span>
                        <span className="block truncate text-sm text-ink-500">
                          {[item.description, `Created ${when(item.created_at)}`].filter(Boolean).join(" · ")}
                        </span>
                      </span>
                      <StatusPill label={status.label} tone={status.tone} />
                    </Link>
                  </li>
                );
              })}
            </ul>
          )}
          {list.next && (
            <div className="flex justify-center p-3">
              <Link
                href={`/app/requests?${new URLSearchParams({ before: list.next.before, before_id: list.next.before_id }).toString()}`}
                className="inline-flex items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline"
              >
                Older requests <ArrowRight aria-hidden className="size-4" />
              </Link>
            </div>
          )}
        </section>
      )}
    </>
  );
}
