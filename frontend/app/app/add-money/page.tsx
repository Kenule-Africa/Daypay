import type { Metadata } from "next";
import { AddMoneyFlow } from "@/components/account/payment-flows";
import { assetParam, PaymentPage } from "@/components/account/payment-page";
import { loadServiceNotices, loadWalletDetails, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Add money" };

export default async function AddMoneyPage({ searchParams }: { searchParams: Promise<{ asset?: string | string[] }> }) {
  await requireCustomer("/app/add-money");
  const [wallets, notices, { asset }] = await Promise.all([loadWalletDetails(), loadServiceNotices(), searchParams]);
  return (
    <PaymentPage
      history="/app/activity?type=onramp"
      title="Add Money"
      description="Pay naira by bank transfer, receive USDC or USDT."
      back="/app"
      wallets={wallets} capability="add_money" scope="onramp" notices={notices}
    >
      {list => <AddMoneyFlow wallets={list} initialAsset={assetParam(asset)} />}
    </PaymentPage>
  );
}
