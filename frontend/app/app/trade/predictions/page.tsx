import { ChartLine } from "lucide-react";
import type { Metadata } from "next";
import { MarketPreview, TradePreview } from "@/components/account/trade";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Prediction Markets" };

export default async function PredictionsPage() {
  await requireCustomer("/app/trade/predictions");
  return (
    <TradePreview
      icon={ChartLine}
      title="Prediction Markets"
      headline="What's your take?"
      line="Explore markets on real-world outcomes and take a position on what you think will happen."
      points={["Real-world questions", "Clear rules for every market", "Settled from public results"]}
      art={<MarketPreview size="lg" />}
    />
  );
}
