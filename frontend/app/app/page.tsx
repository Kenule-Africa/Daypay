import type { Metadata } from "next";
import Link from "next/link";
import { Overview } from "@/components/account/overview";
import { loadWallets, loadWalletSetup, requireCustomer } from "@/lib/server/session";
import { addressProgress, setupMessage } from "@/lib/wallet-setup";

export const metadata: Metadata = { title: "Overview" };

export default async function AccountOverviewPage() {
  await requireCustomer("/app");
  const [result, wallets] = await Promise.all([loadWalletSetup("/app"), loadWallets()]);
  const setup = result.state === "ok" ? result.setup : null;
  return (
    <>
      {setup && setup.stage !== "ready" && setup.stage !== "unavailable" && (
        <aside aria-label="Wallet setup" className="mb-4 rounded-control bg-paper-2 p-4 text-sm text-ink-800">
          <p className="font-medium">{setupMessage(setup).title}</p>
          <p>{addressProgress(setup)}</p>
          <Link href="/app/setup" className="inline-flex min-h-11 items-center underline">View wallet setup</Link>
        </aside>
      )}
      <Overview wallets={wallets.state === "ok" ? wallets.wallets : []} />
    </>
  );
}
