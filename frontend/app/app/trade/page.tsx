import type { Metadata } from "next";
import { PageHeader } from "@/components/account/page-header";
import { GiftCardPreview, MarketPreview, TradeCard } from "@/components/account/trade";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Trade" };

export default async function TradePage() {
  await requireCustomer("/app/trade");
  return (
    <>
      <PageHeader title="Trade" back={{ href: "/app" }} />
      <div className="grid grid-cols-1 gap-4 md:grid-cols-2 lg:gap-6">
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
