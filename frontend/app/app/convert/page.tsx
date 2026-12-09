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
      eyebrow="Convert"
      title="Convert between USDC and USDT"
      description="Swap one stablecoin for the other on the same network. DEYPAY charges no conversion fee."
      wallets={wallets}
    >
      {list => <ConvertFlow wallets={list} initialAsset={assetParam(asset)} />}
    </PaymentPage>
  );
}
