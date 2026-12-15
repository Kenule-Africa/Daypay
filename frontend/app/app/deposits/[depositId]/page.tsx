import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { PageHeader } from "@/components/account/page-header";
import { DepositDetailView, DepositsUnavailable } from "@/components/account/deposits";
import { loadDeposit, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Deposit" };

export default async function DepositPage({ params }: { params: Promise<{ depositId: string }> }) {
  const { depositId } = await params;
  await requireCustomer("/app/deposits");
  const result = await loadDeposit(depositId);
  if (result.state === "not_found") notFound();
  return (
    <>
      <PageHeader title="Deposit" back={{ href: "/app/deposits" }} />
      {result.state === "ok" ? (
        <DepositDetailView deposit={result.deposit} />
      ) : (
        <DepositsUnavailable
          title="We can't load this deposit right now"
          text="Deposit details come from DeyPay's records, and they aren't responding. Please try again in a moment."
        />
      )}
    </>
  );
}
