import { Gift } from "lucide-react";
import type { Metadata } from "next";
import { GiftCardPreview, TradePreview } from "@/components/account/trade";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Gift Card Trading" };

export default async function GiftCardsPage() {
  await requireCustomer("/app/trade/gift-cards");
  return (
    <TradePreview
      icon={Gift}
      title="Gift Card Trading"
      headline="Turn your gift cards into money."
      line="Trade supported gift cards on DeyPay and get paid into your wallet."
      points={["Supported card categories", "See what you get before you trade", "Paid into your wallet"]}
      art={<GiftCardPreview size="lg" />}
    />
  );
}
