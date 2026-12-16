import type { Metadata } from "next";
import { ActivityUnavailable } from "@/components/account/activity";
import { PageHeader } from "@/components/account/page-header";
import { noticesFor, ServiceNotices } from "@/components/account/service-notices";
import { WithdrawFlow } from "@/components/account/withdraw";
import { Notice } from "@/components/ui/notice";
import { loadServiceNotices, loadWalletDetails, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Withdraw" };

export default async function WithdrawPage({ searchParams }: { searchParams: Promise<{ asset?: string | string[] }> }) {
  await requireCustomer("/app/withdraw");
  const [wallets, notices, { asset }] = await Promise.all([loadWalletDetails(), loadServiceNotices(), searchParams]);
  // DEC-059: a suspended or unactivated service is closed before anything is entered.
  const funded = wallets.state === "ok" ? wallets.wallets.filter(wallet => wallet.balance && wallet.capabilities?.withdraw) : [];
  const open = funded.some(wallet => wallet.networks.some(network => network.withdrawal.available));
  return (
    <>
      <PageHeader title="To Crypto Wallet" description="Double-check the network and address." back={{ href: "/app/payments", label: "Payments" }} history="/app/activity?type=withdrawal" />
      <ServiceNotices notices={noticesFor(notices, "external_withdrawal")} />
      {wallets.state !== "ok" ? (
        <ActivityUnavailable
          title="We can't load your wallets right now"
          text="Withdrawals start from your DeyPay wallets, and they aren't responding. Nothing is sent and no balance changes. Please try again in a moment."
        />
      ) : wallets.wallets.length === 0 ? (
        <Notice tone="info" title="Your wallets aren't ready yet" live={false}>
          USDC and USDT wallets are created once your account is verified.
        </Notice>
      ) : funded.length === 0 ? (
        <Notice tone="info" title="Withdrawals aren't available right now" live={false}>
          Withdrawals to an external wallet aren&apos;t available for your account at the moment. Your balance stays safe,
          and you can still deposit and view your activity.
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
