import type { Metadata } from "next";
import { notFound, redirect } from "next/navigation";
import { PageHeader } from "@/components/account/page-header";
import { WalletsUnavailable } from "@/components/account/wallets";
import { loadWallet, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Wallet" };

/**
 * The per-asset balance screen only repeated the wallet home. Assets now open their actions from
 * the home screen; old links land on the asset's deposit networks and history, which is what this
 * screen added. Unknown and malformed wallets are still not found.
 */
export default async function WalletPage({ params }: { params: Promise<{ walletId: string }> }) {
  const { walletId } = await params;
  await requireCustomer("/app");
  const result = await loadWallet(walletId);
  if (result.state === "not_found") notFound();
  if (result.state === "ok") redirect(`/app/deposits?asset=${encodeURIComponent(result.wallet.asset)}`);
  return (
    <>
      <PageHeader title="Wallet" back={{ href: "/app" }} />
      <WalletsUnavailable />
    </>
  );
}
