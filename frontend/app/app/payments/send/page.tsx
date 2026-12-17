import type { Metadata } from "next";
import { PageHeader } from "@/components/account/page-header";
import { noticesFor, ServiceNotices } from "@/components/account/service-notices";
import { SendTransfer } from "@/components/account/send-transfer";
import { WalletsUnavailable } from "@/components/account/wallets";
import { Notice } from "@/components/ui/notice";
import { loadCustodyStatus, loadServiceNotices, loadWallets, requireCustomer } from "@/lib/server/session";
import { normalizeHandle } from "@/lib/transfers";

export const metadata: Metadata = { title: "Send" };

export default async function SendPage({ searchParams }: { searchParams: Promise<{ asset?: string | string[]; to?: string | string[] }> }) {
  await requireCustomer("/app/payments/send");
  const [wallets, custody, notices] = await Promise.all([loadWallets(), loadCustodyStatus(), loadServiceNotices()]);
  const review = custody.state === "ok" ? custody.items.filter(item => item.under_review).map(item => item.asset) : [];
  const syncing = custody.state === "ok" && custody.items.some(item => !item.synchronized);
  const { asset, to } = await searchParams;
  const initialUsername = typeof to === "string" ? (normalizeHandle(to) ?? undefined) : undefined;
  const sendable = wallets.state === "ok" ? wallets.wallets.filter(wallet => wallet.capabilities.send && wallet.balance) : [];
  const canStart = asset === undefined ? sendable.length > 0 : sendable.some(wallet => wallet.asset === asset);
  return (
    <>
      <PageHeader title="To DeyPay" description="Send by username." back={{ href: "/app/payments", label: "Payments" }} history="/app/activity?type=sent" />
      <ServiceNotices notices={noticesFor(notices, "internal_transfer")} />
      {review.length > 0 && (
        <Notice tone="warning" title="Sending is paused for review" className="mb-6">
          {`DeyPay is reviewing your ${[...new Set(review)].join(" and ")} balance against the network.`} Your funds
          stay in your wallet and you can still receive; sending resumes once the review is resolved.
        </Notice>
      )}
      {review.length === 0 && syncing && (
        <Notice tone="info" title="Balances are synchronising" className="mb-6">
          DeyPay is confirming your balances with the network. If a quote is refused, try again in a minute.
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
        <Notice tone="info" title="Sending to DeyPay users isn't available right now">
          {wallets.wallets.some(wallet => wallet.restrictions.includes("kyc_required"))
            ? "Verify your identity to send money to other DeyPay users. Your balance stays safe in the meantime."
            : "This service is paused or not available for your wallet at the moment. Your balance stays safe, and you can still receive."}
        </Notice>
      )}
    </>
  );
}
