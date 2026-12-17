import type { Metadata } from "next";
import { ServiceNotices } from "@/components/account/service-notices";
import { WalletHome } from "@/components/account/wallet-home";
import { loadServiceNotices, loadWallets, loadWalletSetup, requireCustomer } from "@/lib/server/session";
import { addressProgress, setupMessage } from "@/lib/wallet-setup";

export const metadata: Metadata = { title: "Wallet" };

/**
 * The customer's home: the balance, its quick actions and the assets. Every
 * transaction is one tap away in History ("Transactions" on the card), so the
 * home screen loads no transaction list (DEC-057).
 */
export default async function WalletPage() {
  await requireCustomer("/app");
  const [setup, wallets, notices] = await Promise.all([loadWalletSetup("/app"), loadWallets(), loadServiceNotices()]);
  const preparing = setup.state === "ok" && setup.setup.stage !== "ready" && setup.setup.stage !== "unavailable";
  return (
    <>
      {/* Operators' notices about paused services (DEC-059), above everything else. */}
      <ServiceNotices notices={notices} className="mb-4 grid gap-3" />
      <WalletHome
        wallets={wallets.state === "ok" ? wallets.wallets : null}
        setupNotice={preparing ? `${setupMessage(setup.setup).title}. ${addressProgress(setup.setup)}` : null}
      />
    </>
  );
}
