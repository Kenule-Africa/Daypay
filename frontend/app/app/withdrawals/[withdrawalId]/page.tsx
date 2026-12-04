import { ArrowLeft } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { notFound } from "next/navigation";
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
      <Link
        href="/app/activity"
        className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> All activity
      </Link>
      {result.state === "ok" ? (
        <WithdrawalDetailView withdrawal={result.withdrawal} />
      ) : (
        <ActivityUnavailable
          title="We can't load this withdrawal right now"
          text="Withdrawal details come from DEYPAY's records, and they aren't responding. Nothing is shown rather than an outdated status. Please try again in a moment."
        />
      )}
    </>
  );
}
