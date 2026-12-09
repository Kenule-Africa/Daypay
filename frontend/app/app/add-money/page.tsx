import type { Metadata } from "next";
import { AddMoneyFlow } from "@/components/account/payment-flows";
import { assetParam, PaymentPage } from "@/components/account/payment-page";
import { loadWalletDetails, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Add money" };

export default async function AddMoneyPage({ searchParams }: { searchParams: Promise<{ asset?: string | string[] }> }) {
  await requireCustomer("/app/add-money");
  const [wallets, { asset }] = await Promise.all([loadWalletDetails(), searchParams]);
  return (
    <PaymentPage
      eyebrow="Add money"
      title="Add money from your bank"
      description="Pay in naira by bank transfer and receive USDC or USDT in your DEYPAY wallet. You see the exact rate and fees before you continue."
      wallets={wallets}
    >
      {list => <AddMoneyFlow wallets={list} initialAsset={assetParam(asset)} />}
    </PaymentPage>
  );
}
