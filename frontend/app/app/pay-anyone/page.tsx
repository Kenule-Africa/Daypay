import type { Metadata } from "next";
import { ActivityUnavailable } from "@/components/account/activity";
import { BankPayoutFlow } from "@/components/account/payment-flows";
import { assetParam, PaymentPage } from "@/components/account/payment-page";
import { eligibleBeneficiaries } from "@/lib/payments";
import { loadBeneficiaries, loadServiceNotices, loadWalletDetails, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Pay Anyone" };

export default async function PayAnyonePage({ searchParams }: { searchParams: Promise<{ asset?: string | string[] }> }) {
  await requireCustomer("/app/pay-anyone");
  const [wallets, notices, beneficiaries, { asset }] = await Promise.all([
    loadWalletDetails(),
    loadServiceNotices(),
    loadBeneficiaries("/app/pay-anyone"),
    searchParams,
  ]);
  return (
    <PaymentPage history="/app/activity?type=pay_anyone" title="To Bank Account" description="Pay naira to any Nigerian bank account." wallets={wallets} capability="pay_anyone" scope="pay_anyone" notices={notices}>
      {list =>
        beneficiaries.state === "ok" ? (
          <BankPayoutFlow kind="bank_payment" wallets={list} beneficiaries={eligibleBeneficiaries(beneficiaries.items, "bank_payment")} initialAsset={assetParam(asset)} />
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
