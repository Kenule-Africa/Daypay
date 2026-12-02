import { ArrowLeft } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { notFound } from "next/navigation";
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
      <Link
        href="/app/deposits"
        className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> All deposits
      </Link>
      {result.state === "ok" ? (
        <DepositDetailView deposit={result.deposit} />
      ) : (
        <DepositsUnavailable
          title="We can't load this deposit right now"
          text="Deposit details come from DEYPAY's records, and they aren't responding. Please try again in a moment."
        />
      )}
    </>
  );
}
