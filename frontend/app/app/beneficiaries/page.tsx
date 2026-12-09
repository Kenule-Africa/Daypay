import { ArrowLeft } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { ActivityUnavailable } from "@/components/account/activity";
import { BankAccounts } from "@/components/account/bank-accounts";
import { PageHeader } from "@/components/account/page-header";
import { loadBeneficiaries, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Bank accounts" };

const RETURNS = new Set(["/app/cash-out", "/app/pay-anyone"]);

export default async function BeneficiariesPage({ searchParams }: { searchParams: Promise<{ next?: string | string[] }> }) {
  await requireCustomer("/app/beneficiaries");
  const [accounts, { next }] = await Promise.all([loadBeneficiaries(), searchParams]);
  // Only the payment flows are honoured as a return path.
  const back = typeof next === "string" && RETURNS.has(next) ? next : undefined;
  return (
    <>
      <Link
        href={back ?? "/app/payments"}
        className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> {back ? "Back to payment" : "Payments"}
      </Link>
      <PageHeader
        eyebrow="Bank accounts"
        title="Your saved bank accounts"
        description="Cash out goes to accounts in your own name; Pay Anyone can pay any verified account. Account numbers are always shown masked."
      />
      {accounts.state === "ok" ? (
        <BankAccounts initial={accounts.items} next={back} />
      ) : (
        <ActivityUnavailable
          title="We can't load your bank accounts right now"
          text="Saved bank accounts come from DEYPAY's records, and they aren't responding. Please try again in a moment."
        />
      )}
    </>
  );
}
