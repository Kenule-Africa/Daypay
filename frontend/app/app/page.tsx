import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { Overview } from "@/components/account/overview";
import { loadWalletSetup, requireCustomer } from "@/lib/server/session";
import { isSetupInProgress } from "@/lib/wallet-setup";

export const metadata: Metadata = { title: "Overview" };

export default async function AccountOverviewPage({
  searchParams,
}: {
  searchParams: Promise<{ setup?: string | string[] }>;
}) {
  await requireCustomer("/app");
  const { setup: deferred } = await searchParams;
  // After sign-in, a wallet still being set up shows the setup screen first,
  // unless the customer chose to continue meanwhile.
  if (deferred !== "later") {
    const setup = await loadWalletSetup("/app");
    if (setup.state === "ok" && isSetupInProgress(setup.setup.stage)) redirect("/app/setup");
  }
  return <Overview />;
}
