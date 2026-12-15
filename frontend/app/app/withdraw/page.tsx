import type { Metadata } from "next";
import { ActivityUnavailable } from "@/components/account/activity";
import { PageHeader } from "@/components/account/page-header";
import { WithdrawFlow } from "@/components/account/withdraw";
import { Notice } from "@/components/ui/notice";
import { loadWalletDetails, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Withdraw" };

export default async function WithdrawPage({ searchParams }: { searchParams: Promise<{ asset?: string | string[] }> }) {
  await requireCustomer("/app/withdraw");
  const [wallets, { asset }] = await Promise.all([loadWalletDetails(), searchParams]);
  const funded = wallets.state === "ok" ? wallets.wallets.filter(wallet => wallet.balance) : [];
  const open = funded.some(wallet => wallet.networks.some(network => network.withdrawal.available));
  return (
    <>
      <PageHeader title="To Crypto Wallet" description="Check the network and address. You'll see the fees and total before you confirm." back={{ href: "/app/payments", label: "Payments" }} />
      {wallets.state !== "ok" ? (
        <ActivityUnavailable
          title="We can't load your wallets right now"
          text="Withdrawals start from your DeyPay wallets, and they aren't responding. Nothing is sent and no balance changes. Please try again in a moment."
        />
      ) : funded.length === 0 ? (
        <Notice tone="info" title="Your wallets aren't ready yet" live={false}>
          USDC and USDT wallets are created once your account is verified.
        </Notice>
      ) : open ? (
        <WithdrawFlow wallets={funded} initialAsset={typeof asset === "string" ? asset.toUpperCase() : undefined} />
      ) : (
        <Notice tone="info" title="Withdrawals aren't open yet" live={false}>
          Withdrawals open per stablecoin and network once DeyPay has completed its approvals. Your balance stays safe
          in the meantime, and you can still deposit and view your activity.
        </Notice>
      )}
    </>
  );
}
