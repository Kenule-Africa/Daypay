import type { Metadata } from "next";
import { WalletHome } from "@/components/account/wallet-home";
import { loadWallets, loadWalletSetup, requireCustomer } from "@/lib/server/session";
import { addressProgress, setupMessage } from "@/lib/wallet-setup";

export const metadata: Metadata = { title: "Wallet" };

/**
 * The customer's home: the balance, its quick actions and the assets. Every
 * transaction is one tap away in History ("Transactions" on the card), so the
 * home screen loads no transaction list (DEC-057).
 */
export default async function WalletPage() {
  await requireCustomer("/app");
  const [setup, wallets] = await Promise.all([loadWalletSetup("/app"), loadWallets()]);
  const preparing = setup.state === "ok" && setup.setup.stage !== "ready" && setup.setup.stage !== "unavailable";
  return (
    <WalletHome
      wallets={wallets.state === "ok" ? wallets.wallets : null}
      setupNotice={preparing ? `${setupMessage(setup.setup).title}. ${addressProgress(setup.setup)}` : null}
    />
  );
}
