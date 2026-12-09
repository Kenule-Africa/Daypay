import type { Metadata } from "next";
import { ActivityUnavailable } from "@/components/account/activity";
import { BankPayoutFlow } from "@/components/account/payment-flows";
import { assetParam, PaymentPage } from "@/components/account/payment-page";
import { eligibleBeneficiaries } from "@/lib/payments";
import { loadBeneficiaries, loadWalletDetails, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Pay Anyone" };

export default async function PayAnyonePage({ searchParams }: { searchParams: Promise<{ asset?: string | string[] }> }) {
  await requireCustomer("/app/pay-anyone");
  const [wallets, beneficiaries, { asset }] = await Promise.all([
    loadWalletDetails(),
    loadBeneficiaries("/app/pay-anyone"),
    searchParams,
  ]);
  return (
    <PaymentPage eyebrow="Pay Anyone" title="Pay any Nigerian bank account" description="Pay naira to a verified bank account from your USDC or USDT balance. You see the exact rate, fees and total before you confirm." wallets={wallets}>
      {list =>
        beneficiaries.state === "ok" ? (
          <BankPayoutFlow kind="bank_payment" wallets={list} beneficiaries={eligibleBeneficiaries(beneficiaries.items, "bank_payment")} initialAsset={assetParam(asset)} />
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
