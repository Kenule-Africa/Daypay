import type { Metadata } from "next";
import { ConvertFlow } from "@/components/account/payment-flows";
import { assetParam, PaymentPage } from "@/components/account/payment-page";
import { loadWalletDetails, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Convert" };

export default async function ConvertPage({ searchParams }: { searchParams: Promise<{ asset?: string | string[] }> }) {
  await requireCustomer("/app/convert");
  const [wallets, { asset }] = await Promise.all([loadWalletDetails(), searchParams]);
  return (
    <PaymentPage
      history="/app/activity?type=conversion"
      title="Convert"
      description="USDC ⇄ USDT on the same network. No DeyPay fee."
      back="/app"
      wallets={wallets}
    >
      {list => <ConvertFlow wallets={list} initialAsset={assetParam(asset)} />}
    </PaymentPage>
  );
}
