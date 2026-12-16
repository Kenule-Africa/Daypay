import type { ReactNode } from "react";
import { ActivityUnavailable } from "@/components/account/activity";
import { PageHeader } from "@/components/account/page-header";
import { Notice } from "@/components/ui/notice";
import type { WalletDetail } from "@/lib/contracts";

/** The frame every payment flow shares: the shared header and safe unavailable states. */
export function PaymentPage({
  title,
  description,
  back = "/app/payments",
  history,
  wallets,
  children,
}: {
  /** The filtered transaction history for this flow. */
  history?: string;
  eyebrow?: string;
  title: string;
  description?: string;
  /** The parent screen, used after a reload or a direct visit. */
  back?: string;
  wallets: { state: "ok"; wallets: WalletDetail[] } | { state: "unavailable" };
  children: (wallets: WalletDetail[]) => ReactNode;
}) {
  return (
    <>
      <PageHeader title={title} description={description} back={{ href: back }} history={history} />
      {wallets.state !== "ok" ? (
        <ActivityUnavailable
          title="We can't load your wallets right now"
          text="Payments use your DeyPay wallets, and they aren't responding. Nothing is sent and no balance changes. Please try again in a moment."
        />
      ) : wallets.wallets.length === 0 ? (
        <Notice tone="info" title="Your wallets aren't ready yet" live={false}>
          USDC and USDT wallets are created once your account is verified.
        </Notice>
      ) : (
        children(wallets.wallets)
      )}
    </>
  );
}

export function assetParam(value: string | string[] | undefined): string | undefined {
  return typeof value === "string" ? value.toUpperCase() : undefined;
}
