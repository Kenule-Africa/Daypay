import { ArrowDownLeft, ArrowRight, HandCoins } from "lucide-react";
import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { QrCode } from "@/components/account/qr-code";
import { Notice } from "@/components/ui/notice";
import { usernameQrPayload } from "@/lib/experience";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Receive" };

async function siteOrigin(): Promise<string | null> {
  const list = await headers();
  const host = list.get("host") ?? "";
  if (!/^[A-Za-z0-9.-]+(?::\d{1,5})?$/.test(host)) return null;
  const forwarded = list.get("x-forwarded-proto")?.split(",")[0]?.trim();
  const local = /^(localhost|127\.0\.0\.1)(:\d+)?$/.test(host);
  const scheme = forwarded === "https" || forwarded === "http" ? forwarded : local ? "http" : "https";
  return `${scheme}://${host}`;
}

export default async function ReceivePage() {
  const profile = await requireCustomer("/app/receive");
  const origin = await siteOrigin();
  const payload = origin && profile.username ? usernameQrPayload(origin, profile.username) : null;
  return (
    <>
      <PageHeader
        eyebrow="Payments"
        title="Receive money"
        description="DeyPay customers can scan your code to send to your username. To receive from an outside wallet, use your deposit address instead."
      />
      <div className="grid gap-5 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] lg:gap-6">
        <section className="flex flex-col items-center gap-5 rounded-feature bg-surface p-6 text-center shadow-soft sm:p-8">
          {payload ? (
            <>
              <QrCode
                value={payload}
                label={`DeyPay QR code for @${profile.username}`}
                caption="For DeyPay customers only. It opens a transfer to you that they review and confirm."
              />
              <p className="font-display text-xl font-semibold text-ink-950">@{profile.username}</p>
            </>
          ) : (
            <Notice tone="info" title="Choose a username first">
              Your DeyPay QR code shows your username. Add one in your{" "}
              <Link href="/app/profile" className="font-medium underline">
                profile
              </Link>
              .
            </Notice>
          )}
        </section>
        <div className="grid content-start gap-3">
          <Link
            href="/app/requests/new"
            className="flex items-center gap-4 rounded-panel bg-surface p-4 shadow-soft transition-colors hover:bg-paper"
          >
            <span className="inline-flex size-10 shrink-0 items-center justify-center rounded-full bg-brand-50 text-brand-600">
              <HandCoins aria-hidden className="size-5" />
            </span>
            <span className="min-w-0 flex-1">
              <span className="block font-medium text-ink-900">Request an exact amount</span>
              <span className="block text-sm text-ink-500">A link and QR code that can be paid once.</span>
            </span>
            <ArrowRight aria-hidden className="size-4 text-ink-400" />
          </Link>
          <Link
            href="/app/deposits"
            className="flex items-center gap-4 rounded-panel bg-surface p-4 shadow-soft transition-colors hover:bg-paper"
          >
            <span className="inline-flex size-10 shrink-0 items-center justify-center rounded-full bg-paper-2 text-ink-600">
              <ArrowDownLeft aria-hidden className="size-5" />
            </span>
            <span className="min-w-0 flex-1">
              <span className="block font-medium text-ink-900">Receive from an outside wallet</span>
              <span className="block text-sm text-ink-500">Your verified deposit address and its QR code.</span>
            </span>
            <ArrowRight aria-hidden className="size-4 text-ink-400" />
          </Link>
        </div>
      </div>
    </>
  );
}
