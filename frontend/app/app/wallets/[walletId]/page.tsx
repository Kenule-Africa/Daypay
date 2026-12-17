import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { Suspense } from "react";
import { ActivityList, ActivityUnavailable, HistorySkeleton } from "@/components/account/activity";
import { AssetDetails } from "@/components/account/asset-details";
import { PageHeader } from "@/components/account/page-header";
import { WalletsUnavailable } from "@/components/account/wallets";
import { loadActivity, loadWallet, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Asset" };

/**
 * One asset's page (DEC-061): its exact balance, networks and actions with
 * the asset already chosen, and its own history. Unknown and malformed
 * wallets are not found.
 */
export default async function WalletPage({ params }: { params: Promise<{ walletId: string }> }) {
  const { walletId } = await params;
  await requireCustomer("/app");
  const result = await loadWallet(walletId);
  if (result.state === "not_found") notFound();
  if (result.state !== "ok") {
    return (
      <>
        <PageHeader title="Asset" back={{ href: "/app" }} />
        <WalletsUnavailable />
      </>
    );
  }
  const wallet = result.wallet;
  return (
    <>
      <PageHeader title={wallet.asset} back={{ href: "/app", label: "Wallet" }} />
      <AssetDetails
        wallet={wallet}
        history={
          <Suspense fallback={<HistorySkeleton rows={4} />}>
            <AssetHistory asset={wallet.asset} />
          </Suspense>
        }
      />
    </>
  );
}

async function AssetHistory({ asset }: { asset: string }) {
  const query = new URLSearchParams({ asset }).toString();
  const activity = await loadActivity(undefined, undefined, 10, query);
  if (activity.state !== "ok") {
    return (
      <ActivityUnavailable
        title={`${asset} transactions aren't loading`}
        text="Nothing is lost. We show nothing rather than an incomplete history. Please try again in a moment."
      />
    );
  }
  return (
    <ActivityList
      items={activity.items}
      next={null}
      title={`${asset} transactions`}
      moreHref={activity.next ? { href: `/app/activity?${query}`, label: "See all" } : undefined}
      query={query}
      empty={`No ${asset} transactions yet.`}
    />
  );
}
