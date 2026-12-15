import { Gamepad2, Music, Plane, ShoppingBag, Smartphone } from "lucide-react";
import type { GiftCardKind } from "@/components/site/data/deypay";
import { giftCards } from "@/components/site/data/deypay";

const icons: Record<GiftCardKind, typeof ShoppingBag> = {
  shopping: ShoppingBag,
  gaming: Gamepad2,
  streaming: Music,
  apps: Smartphone,
  travel: Plane,
};

// Restrained palette from the DeyPay tokens: ink, plum family and paper.
const tones = {
  ink: { bg: "linear-gradient(135deg, #2d2734 0%, #140f19 100%)", fg: "#ffffff", line: "rgba(255,255,255,0.10)" },
  plum: { bg: "linear-gradient(135deg, #7a35a3 0%, #451565 100%)", fg: "#ffffff", line: "rgba(255,255,255,0.14)" },
  deep: { bg: "linear-gradient(135deg, #33104a 0%, #1a0a24 100%)", fg: "#ffffff", line: "rgba(195,160,220,0.16)" },
  lilac: { bg: "linear-gradient(135deg, #f0e6f7 0%, #ddc7ec 100%)", fg: "#33104a", line: "rgba(91,26,123,0.12)" },
  paper: { bg: "linear-gradient(135deg, #ffffff 0%, #efebe3 100%)", fg: "#140f19", line: "rgba(20,15,25,0.08)" },
};

/**
 * A gift card face for a category (no third-party brands are shown). Scales with `width`.
 */
export function GiftCardArt({ kind, value, width = 260, className = "" }: { kind: GiftCardKind; value?: string; width?: number; className?: string }) {
  const card = giftCards.find((c) => c.id === kind)!;
  const tone = tones[card.tone];
  const Icon = icons[kind];
  const u = width / 260; // unit scale
  const light = card.tone === "lilac" || card.tone === "paper";
  return (
    <div
      className={`relative shrink-0 overflow-hidden ${className}`}
      style={{
        width,
        height: width / 1.586,
        borderRadius: 16 * u,
        background: tone.bg,
        color: tone.fg,
        boxShadow: `0 ${10 * u}px ${24 * u}px -${12 * u}px rgba(20,15,25,0.45), inset 0 0 0 1px rgba(255,255,255,0.06)`,
      }}
    >
      {/* Concentric arcs: a quiet, consistent texture across every card. */}
      <svg aria-hidden="true" viewBox="0 0 260 164" className="absolute inset-0 size-full">
        {[40, 70, 100, 130, 160].map((r) => (
          <circle key={r} cx="232" cy="150" r={r} fill="none" stroke={tone.line} strokeWidth="1" />
        ))}
      </svg>
      <div className="relative flex h-full flex-col justify-between" style={{ padding: 16 * u }}>
        <div className="flex items-start justify-between">
          <span
            className="flex items-center justify-center rounded-full"
            style={{ width: 34 * u, height: 34 * u, background: light ? "rgba(91,26,123,0.09)" : "rgba(255,255,255,0.14)" }}
          >
            <Icon style={{ width: 17 * u, height: 17 * u }} strokeWidth={1.9} />
          </span>
          <span style={{ fontSize: 10 * u, letterSpacing: "0.14em", opacity: 0.7 }} className="font-medium uppercase">
            Gift card
          </span>
        </div>
        <div className="flex items-end justify-between">
          <span style={{ fontSize: 15 * u }} className="font-semibold tracking-[-0.01em]">
            {card.name}
          </span>
          {value && (
            <span style={{ fontSize: 20 * u }} className="font-semibold tracking-[-0.03em] tabular-nums">
              {value}
            </span>
          )}
        </div>
      </div>
    </div>
  );
}
