import type { ReactNode } from "react";
import { ActivityUnavailable } from "@/components/account/activity";
import { PageHeader } from "@/components/account/page-header";
import { noticesFor, ServiceNotices, type ServiceScope } from "@/components/account/service-notices";
import { Notice } from "@/components/ui/notice";
import type { ServiceNotice, Wallet, WalletDetail } from "@/lib/contracts";

/** The wallet capability each payment flow needs (DEC-059). */
export type PaymentCapability = Exclude<keyof Wallet["capabilities"], "deposit">;

const UNAVAILABLE_TEXT =
  "This service isn't available for your account right now. Payments already in progress keep being checked, and your balance stays safe.";

/**
 * The frame every payment flow shares: the shared header, operators' service
 * notices, and safe unavailable states. With `capability`, only wallets that
 * can start this service are offered, and a closed service says so before
 * anything is entered (DEC-059); the API still checks every request.
 */
export function PaymentPage({
  title,
  description,
  back = "/app/payments",
  history,
  wallets,
  capability,
  scope,
  notices = [],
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
  capability?: PaymentCapability;
  scope?: ServiceScope;
  notices?: ServiceNotice[];
  children: (wallets: WalletDetail[]) => ReactNode;
}) {
  const shown = noticesFor(notices, scope);
  const open = wallets.state === "ok" && capability ? wallets.wallets.filter(wallet => wallet.capabilities?.[capability]) : null;
  return (
    <>
      <PageHeader title={title} description={description} back={{ href: back }} history={history} />
      <ServiceNotices notices={shown} />
      {wallets.state !== "ok" ? (
        <ActivityUnavailable
          title="We can't load your wallets right now"
          text="Payments use your DeyPay wallets, and they aren't responding. Nothing is sent and no balance changes. Please try again in a moment."
        />
      ) : wallets.wallets.length === 0 ? (
        <Notice tone="info" title="Your wallets aren't ready yet" live={false}>
          USDC and USDT wallets are created once your account is verified.
        </Notice>
      ) : open && open.length === 0 ? (
        shown.length > 0 ? null : (
          <Notice tone="info" title={`${title} isn't available right now`} live={false}>
            {UNAVAILABLE_TEXT}
          </Notice>
        )
      ) : (
        children(open ?? wallets.wallets)
      )}
    </>
  );
}

export function assetParam(value: string | string[] | undefined): string | undefined {
  return typeof value === "string" ? value.toUpperCase() : undefined;
}
