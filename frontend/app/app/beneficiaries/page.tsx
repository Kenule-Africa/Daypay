import type { Metadata } from "next";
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
      <PageHeader title="Bank accounts" back={{ href: back ?? "/app/profile" }} />
      {accounts.state === "ok" ? (
        <BankAccounts initial={accounts.items} next={back} />
      ) : (
        <ActivityUnavailable
          title="We can't load your bank accounts right now"
          text="Saved bank accounts come from DeyPay's records, and they aren't responding. Please try again in a moment."
        />
      )}
    </>
  );
}
