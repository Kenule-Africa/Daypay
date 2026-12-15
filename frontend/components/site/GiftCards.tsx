"use client";

import { useState, type CSSProperties } from "react";
import { Gamepad2, Music, Plane, ShoppingBag, Smartphone } from "lucide-react";
import { giftCardExampleRate, giftCards, giftCardValues, type GiftCardKind } from "@/components/site/data/deypay";
import { GiftCardArt } from "./GiftCardArt";
import { SectionHead, TokenIcon } from "./ui";
import s from "./deypay.module.css";

const icons: Record<GiftCardKind, typeof ShoppingBag> = {
  shopping: ShoppingBag,
  gaming: Gamepad2,
  streaming: Music,
  apps: Smartphone,
  travel: Plane,
};

/** Where each card sits in the fan, by its distance from the front card. */
function fanPosition(offset: number, count: number): CSSProperties {
  const d = offset > count / 2 ? offset - count : offset; // -2..2
  return {
    transform: `translate3d(calc(-50% + ${d * 46}px), ${Math.abs(d) * 12}px, 0) rotate(${d * 6}deg) scale(${1 - Math.abs(d) * 0.06})`,
    zIndex: 10 - Math.abs(d),
    opacity: Math.abs(d) > 2 ? 0 : 1,
  };
}

export default function GiftCards() {
  const [mode, setMode] = useState<"sell" | "buy">("sell");
  const [kind, setKind] = useState<GiftCardKind>("shopping");
  const [value, setValue] = useState(50);
  const selectedIndex = giftCards.findIndex((c) => c.id === kind);
  const usdt = value * giftCardExampleRate[mode];

  return (
    <section id="gift-cards" aria-labelledby="gift-cards-title" className="scroll-mt-20 border-t border-(--dp-line)">
      <div className="mx-auto max-w-[76rem] px-5 py-20 sm:px-8 lg:py-28">
        <div className="grid items-center gap-12 lg:grid-cols-[minmax(0,1.05fr)_minmax(0,0.95fr)] lg:gap-20">
          <div>
            <SectionHead id="gift-cards-title" eyebrow="Gift cards" soon title="Unused gift card?" accent="Make it dollars." lead="Sell for USDT, or buy one with your balance." />

            {/* The fan */}
            <div className="relative mt-10 h-[230px] sm:h-[270px]" aria-hidden="true">
              {giftCards.map((card, index) => {
                const offset = (index - selectedIndex + giftCards.length) % giftCards.length;
                return (
                  <button
                    key={card.id}
                    type="button"
                    tabIndex={-1}
                    onClick={() => setKind(card.id)}
                    className="absolute top-2 left-1/2 transition-[transform,opacity] duration-700 ease-[cubic-bezier(0.16,1,0.3,1)]"
                    style={fanPosition(offset, giftCards.length)}
                  >
                    <span className="block origin-top max-sm:scale-[0.84]">
                      <GiftCardArt kind={card.id} value={offset === 0 ? `$${value}` : undefined} width={260} />
                    </span>
                  </button>
                );
              })}
            </div>
          </div>

          {/* Controls */}
          <div className="rounded-[28px] bg-(--dp-paper) p-5 sm:p-7" data-dp-reveal>
            <div role="tablist" aria-label="Sell or buy" className="grid grid-cols-2 gap-1 rounded-full bg-white p-1">
              {(["sell", "buy"] as const).map((m) => (
                <button
                  key={m}
                  type="button"
                  role="tab"
                  aria-selected={m === mode}
                  onClick={() => setMode(m)}
                  className={`h-10 rounded-full text-[14px] font-semibold capitalize transition-colors ${m === mode ? "bg-(--dp-ink) text-white" : "text-(--dp-ink-500) hover:text-(--dp-ink)"}`}
                >
                  {m}
                </button>
              ))}
            </div>

            <p className="mt-6 text-[13px] font-medium text-(--dp-ink-500)">Card</p>
            <div className="mt-2 flex flex-wrap gap-2" role="group" aria-label="Card type">
              {giftCards.map((card) => {
                const Icon = icons[card.id];
                return (
                  <button
                    key={card.id}
                    type="button"
                    aria-pressed={card.id === kind}
                    onClick={() => setKind(card.id)}
                    className={`${s.lift} flex h-10 items-center gap-2 rounded-full border px-3.5 text-[13.5px] font-semibold ${
                      card.id === kind ? "border-(--dp-plum) bg-white text-(--dp-plum)" : "border-transparent bg-white text-(--dp-ink-600)"
                    }`}
                  >
                    <Icon aria-hidden="true" className="size-4" strokeWidth={1.9} />
                    {card.name}
                  </button>
                );
              })}
            </div>

            <p className="mt-6 text-[13px] font-medium text-(--dp-ink-500)">Card value</p>
            <div className="mt-2 grid grid-cols-4 gap-2" role="group" aria-label="Card value">
              {giftCardValues.map((v) => (
                <button
                  key={v}
                  type="button"
                  aria-pressed={v === value}
                  onClick={() => setValue(v)}
                  className={`h-11 rounded-[14px] text-[14px] font-semibold transition-colors ${v === value ? "bg-(--dp-ink) text-white" : "bg-white text-(--dp-ink-600) hover:text-(--dp-ink)"}`}
                >
                  ${v}
                </button>
              ))}
            </div>

            <div className="mt-6 flex items-center justify-between rounded-[18px] bg-white p-5" aria-live="polite">
              <span className="text-[14px] text-(--dp-ink-500)">{mode === "sell" ? "You receive" : "You pay"}</span>
              <span key={`${mode}-${value}`} className={`${s.detailIn} ${s.tabular} flex items-center gap-2 text-[1.6rem] font-semibold tracking-[-0.03em] text-(--dp-ink)`}>
                <TokenIcon asset="USDT" size={26} />
                {usdt.toFixed(2)} USDT
              </span>
            </div>
            <p className="mt-4 text-[13px] text-(--dp-ink-500)">
              {mode === "sell" ? "Enter the code, we verify it, USDT lands in your wallet." : "Pay from your balance and get the code in the app."}
              <span className="mt-1 block text-[12px] text-(--dp-ink-400)">Example rate, not a live quote.</span>
            </p>
          </div>
        </div>
      </div>
    </section>
  );
}
