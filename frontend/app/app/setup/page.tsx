import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { WalletSetupProgress } from "@/components/account/wallet-setup";
import { loadWalletSetup, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Setting up your wallet" };

export default async function WalletSetupPage() {
  await requireCustomer("/app/setup");
  const setup = await loadWalletSetup("/app/setup");
  // Nothing to set up for this account now: the account area is not held.
  if (setup.state === "ok" && setup.setup.stage === "unavailable") redirect("/app");
  return (
    <div className="flex min-h-[70dvh] items-center py-4 sm:py-10">
      <WalletSetupProgress initial={setup.state === "ok" ? setup.setup : null} />
    </div>
  );
}
