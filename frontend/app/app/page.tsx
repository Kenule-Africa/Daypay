import type { Metadata } from "next";
import { ActivityList, ActivityUnavailable } from "@/components/account/activity";
import { WalletHome } from "@/components/account/wallet-home";
import { loadActivity, loadWallets, loadWalletSetup, requireCustomer } from "@/lib/server/session";
import { addressProgress, setupMessage } from "@/lib/wallet-setup";

export const metadata: Metadata = { title: "Wallet" };

/** The customer's home: balance, quick actions, assets and recent transactions. */
export default async function WalletPage() {
  await requireCustomer("/app");
  const [setup, wallets, activity] = await Promise.all([loadWalletSetup("/app"), loadWallets(), loadActivity(undefined, undefined, 5)]);
  const preparing = setup.state === "ok" && setup.setup.stage !== "ready" && setup.setup.stage !== "unavailable";
  return (
    <WalletHome
      wallets={wallets.state === "ok" ? wallets.wallets : null}
      setupNotice={preparing ? `${setupMessage(setup.setup).title}. ${addressProgress(setup.setup)}` : null}
    >
      {activity.state === "ok" ? (
        <ActivityList
          compact
          items={activity.items.slice(0, 5)}
          next={null}
          title="Transactions"
          moreHref={{ href: "/app/activity", label: "View all" }}
        />
      ) : (
        <ActivityUnavailable title="Transactions aren't loading" text="Nothing is lost. Please try again in a moment." />
      )}
    </WalletHome>
  );
}
