import { ArrowLeft } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { SendTransfer } from "@/components/account/send-transfer";
import { WalletsUnavailable } from "@/components/account/wallets";
import { Notice } from "@/components/ui/notice";
import { loadCustodyStatus, loadWallets, requireCustomer } from "@/lib/server/session";
import { normalizeHandle } from "@/lib/transfers";

export const metadata: Metadata = { title: "Send" };

export default async function SendPage({ searchParams }: { searchParams: Promise<{ asset?: string | string[]; to?: string | string[] }> }) {
  await requireCustomer("/app/payments/send");
  const [wallets, custody] = await Promise.all([loadWallets(), loadCustodyStatus()]);
  const review = custody.state === "ok" ? custody.items.filter(item => item.under_review).map(item => item.asset) : [];
  const syncing = custody.state === "ok" && custody.items.some(item => !item.synchronized);
  const { asset, to } = await searchParams;
  const initialUsername = typeof to === "string" ? (normalizeHandle(to) ?? undefined) : undefined;
  const sendable = wallets.state === "ok" ? wallets.wallets.filter(wallet => wallet.capabilities.send && wallet.balance) : [];
  const canStart = asset === undefined ? sendable.length > 0 : sendable.some(wallet => wallet.asset === asset);
  return (
    <>
      <Link
        href="/app/payments"
        className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> All payments
      </Link>
      <PageHeader
        eyebrow="Payments"
        title="Send to a DEYPAY user"
        description="Enter their exact DEYPAY username. You'll see who they are, the network and the fees before you confirm."
      />
      {review.length > 0 && (
        <Notice tone="warning" title="Sending is paused for review" className="mb-6">
          {`DEYPAY is reviewing your ${[...new Set(review)].join(" and ")} balance against the network.`} Your funds
          stay in your wallet and you can still receive; sending resumes once the review is resolved.
        </Notice>
      )}
      {review.length === 0 && syncing && (
        <Notice tone="info" title="Balances are synchronising" className="mb-6">
          DEYPAY is confirming your balances with the network. If a quote is refused, try again in a minute.
        </Notice>
      )}
      {wallets.state !== "ok" ? (
        <WalletsUnavailable />
      ) : canStart ? (
        <SendTransfer
          wallets={sendable}
          initialAsset={typeof asset === "string" ? asset : undefined}
          initialUsername={initialUsername}
        />
      ) : (
        <Notice tone="info" title="Sending isn't open yet">
          Sending money on DEYPAY opens once your account and wallet are eligible and DEYPAY has completed its
          approvals. Your balance stays safe in the meantime.
        </Notice>
      )}
    </>
  );
}
