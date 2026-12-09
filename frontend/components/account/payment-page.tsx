import { ArrowLeft } from "lucide-react";
import Link from "next/link";
import type { ReactNode } from "react";
import { ActivityUnavailable } from "@/components/account/activity";
import { PageHeader } from "@/components/account/page-header";
import { Notice } from "@/components/ui/notice";
import type { WalletDetail } from "@/lib/contracts";

/** The frame every payment flow shares: back link, header, and safe unavailable states. */
export function PaymentPage({
  eyebrow,
  title,
  description,
  wallets,
  children,
}: {
  eyebrow: string;
  title: string;
  description: string;
  wallets: { state: "ok"; wallets: WalletDetail[] } | { state: "unavailable" };
  children: (wallets: WalletDetail[]) => ReactNode;
}) {
  return (
    <>
      <Link
        href="/app/payments"
        className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> Payments
      </Link>
      <PageHeader eyebrow={eyebrow} title={title} description={description} />
      {wallets.state !== "ok" ? (
        <ActivityUnavailable
          title="We can't load your wallets right now"
          text="Payments use your DEYPAY wallets, and they aren't responding. Nothing is sent and no balance changes. Please try again in a moment."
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
