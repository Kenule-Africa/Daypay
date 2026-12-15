import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { WalletSetupProgress } from "@/components/account/wallet-setup";
import { PageHeader } from "@/components/account/page-header";
import { loadWalletSetup, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Setting up your wallet" };

export default async function WalletSetupPage() {
  await requireCustomer("/app/setup");
  const setup = await loadWalletSetup("/app/setup");
  // Nothing to set up for this account now: the account area is not held.
  if (setup.state === "ok" && setup.setup.stage === "unavailable") redirect("/app");
  return (
    <>
      <PageHeader title="Wallet setup" back={{ href: "/app" }} />
      <div className="flex min-h-[60dvh] items-center py-2 sm:py-8">
        <WalletSetupProgress initial={setup.state === "ok" ? setup.setup : null} />
      </div>
    </>
  );
}
