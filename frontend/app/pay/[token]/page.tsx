import { HandCoins, LogIn } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { PayRequest } from "@/components/account/pay-request";
import { PayVerify } from "@/components/account/pay-verify";
import { StatusPill } from "@/components/account/status-pill";
import { BrandLogo } from "@/components/brand/logo";
import { Notice } from "@/components/ui/notice";
import { paymentRequestStatus, when } from "@/lib/experience";
import { loadCustomer, loadPublicPaymentRequest } from "@/lib/server/session";
import { displayAmount } from "@/lib/wallets";

// The link is shared by a customer; never indexed and never shows their account.
export const metadata: Metadata = { title: "Payment request", robots: { index: false, follow: false } };

function Frame({ children }: { children: React.ReactNode }) {
  return (
    <div className="flex min-h-dvh flex-col px-4 pb-10 pt-[max(1rem,env(safe-area-inset-top))] sm:px-6">
      <header className="mx-auto flex w-full max-w-xl items-center justify-between py-2">
        <Link href="/" aria-label="DeyPay home" className="rounded-lg">
          <BrandLogo className="h-6" label="" />
        </Link>
      </header>
      <main id="main" className="mx-auto mt-6 grid w-full max-w-xl gap-5 sm:mt-10">
        {children}
      </main>
    </div>
  );
}

export default async function PayPage({ params }: { params: Promise<{ token: string }> }) {
  const { token } = await params;
  const [result, customer] = await Promise.all([loadPublicPaymentRequest(token), loadCustomer()]);
  if (result.state !== "ok") {
    return (
      <Frame>
        <Notice
          tone={result.state === "not_found" ? "info" : "warning"}
          title={result.state === "not_found" ? "This payment link isn't valid" : "We can't load this request right now"}
        >
          {result.state === "not_found"
            ? "Check that you have the whole link, or ask the person who sent it for a new one."
            : "Please try again in a moment."}
        </Notice>
      </Frame>
    );
  }
  const item = result.item;
  const status = paymentRequestStatus[item.status] ?? paymentRequestStatus.open;
  const payable = item.status === "open";
  const signedIn = customer.state === "ok";
  const own = signedIn && customer.profile.username === item.requester.username;
  return (
    <Frame>
      <section className="rounded-feature bg-surface p-6 shadow-soft sm:p-8">
        <div className="flex items-start justify-between gap-3">
          <span className="inline-flex size-12 items-center justify-center rounded-feature bg-brand-50 text-brand-600">
            <HandCoins aria-hidden className="size-6" />
          </span>
          <StatusPill label={status.label} tone={status.tone} />
        </div>
        <h1 className="mt-5 text-sm font-normal text-ink-500">
          {item.requester.username ? `@${item.requester.username} requests` : "A DeyPay customer requests"}
        </h1>
        <p className="mt-1 font-display text-3xl font-semibold tabular-nums text-ink-950">
          {item.amount ? `${displayAmount(item.amount) ?? item.amount} ${item.asset}` : `Any amount of ${item.asset}`}
        </p>
        {item.description && <p className="mt-3 break-words text-[0.9375rem] text-ink-700">{item.description}</p>}
        <p className="mt-4 text-sm text-ink-500">
          {payable ? `Payable once, until ${when(item.expires_at)}.` : status.detail}
        </p>
        <p className="mt-2 text-xs leading-relaxed text-ink-400">
          DeyPay shows only what the requester chose to share. Check that you know who you are paying.
        </p>
      </section>
      {!payable ? null : own ? (
        <Notice tone="info" title="This is your request">
          Share this link with the person paying you. You can track or cancel it in{" "}
          <Link href="/app/requests" className="font-medium underline">
            Payment requests
          </Link>
          .
        </Notice>
      ) : signedIn && customer.profile.account_status !== "kyc_approved" ? (
        <PayVerify token={token} status={customer.profile.account_status} />
      ) : signedIn ? (
        <PayRequest token={token} paymentRequest={item} />
      ) : (
        <section className="rounded-feature bg-surface p-6 shadow-soft sm:p-8">
          <h2 className="font-display text-lg font-semibold text-ink-950">Pay with DeyPay</h2>
          <p className="mt-2 text-[0.9375rem] leading-relaxed text-ink-600">
            Sign in to pay from your DeyPay balance. You&apos;ll review the fees and confirm before anything is sent.
          </p>
          <div className="mt-5 flex flex-wrap gap-3">
            <Link
              href={`/login?next=${encodeURIComponent(`/pay/${token}`)}`}
              className="inline-flex h-11 items-center gap-2 rounded-control bg-brand-500 px-5 text-[0.9375rem] font-medium text-white shadow-glow hover:bg-brand-600"
            >
              <LogIn aria-hidden className="size-[1.125rem]" /> Sign in to pay
            </Link>
            <Link
              href="/register"
              className="inline-flex h-11 items-center rounded-control bg-paper-2 px-5 text-[0.9375rem] font-medium text-ink-800 hover:bg-paper-3"
            >
              Create an account
            </Link>
          </div>
        </section>
      )}
    </Frame>
  );
}
