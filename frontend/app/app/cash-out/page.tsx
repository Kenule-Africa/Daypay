import type { Metadata } from "next";
import { ActivityUnavailable } from "@/components/account/activity";
import { BankPayoutFlow } from "@/components/account/payment-flows";
import { assetParam, PaymentPage } from "@/components/account/payment-page";
import { eligibleBeneficiaries } from "@/lib/payments";
import { loadBeneficiaries, loadWalletDetails, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Cash out" };

export default async function CashOutPage({ searchParams }: { searchParams: Promise<{ asset?: string | string[] }> }) {
  await requireCustomer("/app/cash-out");
  const [wallets, beneficiaries, { asset }] = await Promise.all([
    loadWalletDetails(),
    loadBeneficiaries("/app/cash-out"),
    searchParams,
  ]);
  return (
    <PaymentPage eyebrow="Cash out" title="Cash out to your bank account" description="Send USDC or USDT to a Nigerian bank account in your own name as naira. You see the exact rate, fees and total before you confirm." wallets={wallets}>
      {list =>
        beneficiaries.state === "ok" ? (
          <BankPayoutFlow kind="offramp" wallets={list} beneficiaries={eligibleBeneficiaries(beneficiaries.items, "offramp")} initialAsset={assetParam(asset)} />
        ) : (
          <ActivityUnavailable
            title="We can't load your bank accounts right now"
            text="Saved bank accounts come from DEYPAY's records, and they aren't responding. Nothing is sent. Please try again in a moment."
          />
        )
      }
    </PaymentPage>
  );
}
