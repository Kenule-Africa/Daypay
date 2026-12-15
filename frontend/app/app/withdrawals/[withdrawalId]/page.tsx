import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { PageHeader } from "@/components/account/page-header";
import { ActivityUnavailable, WithdrawalDetailView } from "@/components/account/activity";
import { loadWithdrawal, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Withdrawal" };

export default async function WithdrawalPage({ params }: { params: Promise<{ withdrawalId: string }> }) {
  const { withdrawalId } = await params;
  await requireCustomer("/app/activity");
  const result = await loadWithdrawal(withdrawalId);
  if (result.state === "not_found") notFound();
  return (
    <>
      <PageHeader title="Withdrawal" back={{ href: "/app/activity" }} />
      {result.state === "ok" ? (
        <WithdrawalDetailView withdrawal={result.withdrawal} />
      ) : (
        <ActivityUnavailable
          title="We can't load this withdrawal right now"
          text="Withdrawal details come from DeyPay's records, and they aren't responding. Nothing is shown rather than an outdated status. Please try again in a moment."
        />
      )}
    </>
  );
}
