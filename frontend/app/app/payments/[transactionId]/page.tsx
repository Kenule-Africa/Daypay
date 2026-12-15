import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { PageHeader } from "@/components/account/page-header";
import { PaymentsUnavailable, TransactionDetailView } from "@/components/account/payments";
import { loadTransaction, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Payment" };

export default async function PaymentPage({ params }: { params: Promise<{ transactionId: string }> }) {
  const { transactionId } = await params;
  await requireCustomer("/app/payments");
  const result = await loadTransaction(transactionId);
  if (result.state === "not_found") notFound();
  return (
    <>
      <PageHeader title="Transfer" back={{ href: "/app/payments" }} />
      {result.state === "ok" ? <TransactionDetailView transaction={result.transaction} /> : <PaymentsUnavailable />}
    </>
  );
}
