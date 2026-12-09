import { ArrowLeft } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { notFound } from "next/navigation";
import { ActivityUnavailable } from "@/components/account/activity";
import { PaymentReceipt } from "@/components/account/payment-receipt";
import { loadPaymentOrder, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Payment" };

export default async function OrderPage({ params }: { params: Promise<{ kind: string; orderId: string }> }) {
  const { kind, orderId } = await params;
  await requireCustomer("/app/activity");
  const result = await loadPaymentOrder(kind, orderId);
  if (result.state === "not_found") notFound();
  return (
    <>
      <Link
        href="/app/activity"
        className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> All activity
      </Link>
      {result.state === "ok" ? (
        <PaymentReceipt order={result.order} />
      ) : (
        <ActivityUnavailable
          title="We can't load this payment right now"
          text="Payment details come from DEYPAY's records, and they aren't responding. Nothing is shown rather than an outdated status. Please try again in a moment."
        />
      )}
    </>
  );
}
