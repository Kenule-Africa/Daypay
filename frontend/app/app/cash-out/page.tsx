import type { Metadata } from "next";
import { ActivityUnavailable } from "@/components/account/activity";
import { BankPayoutFlow } from "@/components/account/payment-flows";
import { assetParam, PaymentPage } from "@/components/account/payment-page";
import { eligibleBeneficiaries } from "@/lib/payments";
import { loadBeneficiaries, loadServiceNotices, loadWalletDetails, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Cash out" };

export default async function CashOutPage({ searchParams }: { searchParams: Promise<{ asset?: string | string[] }> }) {
  await requireCustomer("/app/cash-out");
  const [wallets, notices, beneficiaries, { asset }] = await Promise.all([
    loadWalletDetails(),
    loadServiceNotices(),
    loadBeneficiaries("/app/cash-out"),
    searchParams,
  ]);
  return (
    <PaymentPage history="/app/activity?type=offramp" title="Cash Out" description="Naira to a bank account in your name." back="/app" wallets={wallets} capability="cash_out" scope="offramp" notices={notices}>
      {list =>
        beneficiaries.state === "ok" ? (
          <BankPayoutFlow kind="offramp" wallets={list} beneficiaries={eligibleBeneficiaries(beneficiaries.items, "offramp")} initialAsset={assetParam(asset)} />
        ) : (
          <ActivityUnavailable
            title="We can't load your bank accounts right now"
            text="Saved bank accounts come from DeyPay's records, and they aren't responding. Nothing is sent. Please try again in a moment."
          />
        )
      }
    </PaymentPage>
  );
}
