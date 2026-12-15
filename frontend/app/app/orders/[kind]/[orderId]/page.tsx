import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { PageHeader } from "@/components/account/page-header";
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
      <PageHeader title="Receipt" back={{ href: "/app/activity" }} />
      {result.state === "ok" ? (
        <PaymentReceipt order={result.order} />
      ) : (
        <ActivityUnavailable
          title="We can't load this payment right now"
          text="Payment details come from DeyPay's records, and they aren't responding. Nothing is shown rather than an outdated status. Please try again in a moment."
        />
      )}
    </>
  );
}
