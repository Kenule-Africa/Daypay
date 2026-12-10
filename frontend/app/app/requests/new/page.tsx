import { ArrowLeft } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { NewPaymentRequest } from "@/components/account/payment-requests";
import { Notice } from "@/components/ui/notice";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Request money" };

export default async function NewRequestPage() {
  const profile = await requireCustomer("/app/requests/new");
  return (
    <>
      <Link
        href="/app/requests"
        className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> All requests
      </Link>
      <PageHeader
        eyebrow="Payments"
        title="Request money"
        description="Create a link and QR code that a DeyPay customer can pay once. You can cancel it until it's paid."
      />
      {profile.username ? (
        <NewPaymentRequest assets={["USDC", "USDT"]} />
      ) : (
        <Notice tone="info" title="Choose a username first">
          Payers see your DeyPay username on the request. Add one in your{" "}
          <Link href="/app/profile" className="font-medium underline">
            profile
          </Link>
          .
        </Notice>
      )}
    </>
  );
}
