import { ArrowLeft } from "lucide-react";
import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import { notFound } from "next/navigation";
import { ActivityUnavailable } from "@/components/account/activity";
import { PaymentRequestActions } from "@/components/account/payment-requests";
import { QrCode } from "@/components/account/qr-code";
import { StatusPill } from "@/components/account/status-pill";
import { paymentLinkUrl, paymentRequestStatus, when } from "@/lib/experience";
import { loadPaymentRequest, requireCustomer } from "@/lib/server/session";
import { displayAmount } from "@/lib/wallets";

export const metadata: Metadata = { title: "Payment request" };

/** This site's origin as the browser addressed it, for the shareable link. */
async function siteOrigin(): Promise<string | null> {
  const list = await headers();
  const host = list.get("host") ?? "";
  if (!/^[A-Za-z0-9.-]+(?::\d{1,5})?$/.test(host)) return null;
  const forwarded = list.get("x-forwarded-proto")?.split(",")[0]?.trim();
  const local = /^(localhost|127\.0\.0\.1)(:\d+)?$/.test(host);
  const scheme = forwarded === "https" || forwarded === "http" ? forwarded : local ? "http" : "https";
  return `${scheme}://${host}`;
}

export default async function RequestPage({ params }: { params: Promise<{ requestId: string }> }) {
  const { requestId } = await params;
  await requireCustomer(`/app/requests/${requestId}`);
  const result = await loadPaymentRequest(requestId);
  if (result.state === "not_found") notFound();
  const back = (
    <Link
      href="/app/requests"
      className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
    >
      <ArrowLeft aria-hidden className="size-4" /> All requests
    </Link>
  );
  if (result.state !== "ok") {
    return (
      <>
        {back}
        <ActivityUnavailable title="We can't load this request right now" text="Please try again in a moment." />
      </>
    );
  }
  const item = result.item;
  const status = paymentRequestStatus[item.status] ?? paymentRequestStatus.open;
  const origin = await siteOrigin();
  const link = origin ? paymentLinkUrl(origin, item.path) : null;
  const rows: [string, string][] = [
    ["Requested by", item.requester.username ? `@${item.requester.username}` : "You"],
    ["Asset", item.asset],
    ["Note", item.description ?? "—"],
    ["Created", when(item.created_at)],
    ["Expires", when(item.expires_at)],
  ];
  return (
    <>
      {back}
      <section className="grid gap-6 rounded-feature bg-surface p-6 shadow-soft sm:p-8 lg:grid-cols-[minmax(0,1fr)_auto] lg:gap-10">
        <div className="min-w-0">
          <div className="flex flex-wrap items-start justify-between gap-3">
            <div className="min-w-0">
              <h1 className="text-sm font-normal text-ink-500">Payment request</h1>
              <p className="mt-0.5 font-display text-3xl font-semibold tabular-nums text-ink-950">
                {item.amount ? `${displayAmount(item.amount) ?? item.amount} ${item.asset}` : `Any amount of ${item.asset}`}
              </p>
            </div>
            <StatusPill label={status.label} tone={status.tone} />
          </div>
          <p className="mt-3 max-w-xl text-[0.9375rem] leading-relaxed text-ink-600">{status.detail}</p>
          <dl className="mt-6 grid gap-3 rounded-panel bg-paper p-4 text-sm sm:grid-cols-2">
            {rows.map(([label, value]) => (
              <div key={label} className="min-w-0">
                <dt className="text-ink-500">{label}</dt>
                <dd className="mt-0.5 break-words font-medium text-ink-900">{value}</dd>
              </div>
            ))}
          </dl>
          <div className="mt-6">
            <PaymentRequestActions paymentRequest={item} />
          </div>
        </div>
        {item.status === "open" && link && (
          <QrCode
            value={link}
            label="QR code of this DeyPay payment request link"
            caption="A DeyPay payment link, not a wallet address. Scan it in the DeyPay app or a phone camera."
            className="justify-self-center lg:self-start"
          />
        )}
      </section>
    </>
  );
}
