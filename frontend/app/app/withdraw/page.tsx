import { ArrowLeft } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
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
      <Link
        href="/app/wallets"
        className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> Wallets
      </Link>
      <PageHeader
        eyebrow="Withdraw"
        title="Send to an external wallet"
        description="Choose the stablecoin and network, then enter the address. You'll see the exact fees and total before you confirm."
      />
      {wallets.state !== "ok" ? (
        <ActivityUnavailable
          title="We can't load your wallets right now"
          text="Withdrawals start from your DEYPAY wallets, and they aren't responding. Nothing is sent and no balance changes. Please try again in a moment."
        />
      ) : funded.length === 0 ? (
        <Notice tone="info" title="Your wallets aren't ready yet" live={false}>
          USDC and USDT wallets are created once your account is verified.
        </Notice>
      ) : open ? (
        <WithdrawFlow wallets={funded} initialAsset={typeof asset === "string" ? asset.toUpperCase() : undefined} />
      ) : (
        <Notice tone="info" title="Withdrawals aren't open yet" live={false}>
          Withdrawals open per stablecoin and network once DEYPAY has completed its approvals. Your balance stays safe
          in the meantime, and you can still deposit and view your activity.
        </Notice>
      )}
    </>
  );
}
