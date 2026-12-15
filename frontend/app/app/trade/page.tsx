import type { Metadata } from "next";
import { GiftCardPreview, MarketPreview, TradeCard } from "@/components/account/trade";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Trade" };

export default async function TradePage() {
  await requireCustomer("/app/trade");
  return (
    <>
      <h1 className="mb-6 font-display text-3xl font-semibold tracking-tight text-ink-950 sm:text-4xl lg:mb-8">Trade</h1>
      <div className="grid gap-4 md:grid-cols-2 lg:gap-6">
        <TradeCard href="/app/trade/predictions" title="Prediction Markets" tagline="What's your take?" tone="dark">
          <MarketPreview />
        </TradeCard>
        <TradeCard href="/app/trade/gift-cards" title="Gift Card Trading" tagline="Turn your gift cards into money." tone="light">
          <GiftCardPreview />
        </TradeCard>
      </div>
    </>
  );
}
