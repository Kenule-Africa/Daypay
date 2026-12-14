import { ArrowDownLeft, ArrowUpRight, AtSign, BadgeCheck, ChartLine, Globe, Landmark } from "lucide-react";
import Image from "next/image";
import { assetArtwork } from "@/lib/assets";
import { cn } from "@/lib/utils";

// The DeyPay story told on the sign-in and sign-up screens: the desktop slideshow and the
// mobile introduction share these slides. The art carries the message; the copy stays short.
// Visuals show no balances, so nothing can be read as a real account.

export type SlideId = "dollars" | "naira" | "borders" | "opinions";

export const slides: { id: SlideId; title: string; line: string; soon?: boolean }[] = [
  { id: "dollars", title: "Your dollars. Your way.", line: "Hold USDC and USDT without making money complicated." },
  { id: "naira", title: "DeyPay in Naira.", line: "Spend your stablecoins through supported local bank payments." },
  { id: "borders", title: "Money without borders.", line: "Send stablecoins locally and globally." },
  { id: "opinions", title: "Your opinions matter.", line: "Explore prediction markets on DeyPay.", soon: true },
];

function Token({ asset, className }: { asset: "USDC" | "USDT"; className?: string }) {
  const art = assetArtwork(asset)!;
  return (
    <Image
      src={art.src}
      alt=""
      width={40}
      height={40}
      unoptimized
      className={cn("size-8 shrink-0 rounded-full bg-white object-contain", className)}
    />
  );
}

const glass = "bg-white/[0.07] ring-1 ring-white/10 backdrop-blur-md";

/** One slide's composition. Sizes follow the parent's font size (set with text-[..] on a wrapper). */
export function SlideArt({ id }: { id: SlideId }) {
  switch (id) {
    case "dollars":
      return (
        <div className="relative h-[14em] w-[22em]">
          {(["USDT", "USDC"] as const).map((asset, index) => (
            <div
              key={asset}
              className={cn(
                "absolute left-1/2 top-1/2 flex h-[8.6em] w-[15em] flex-col justify-between rounded-[1.4em] p-[1.2em] text-white shadow-pop",
                index === 0
                  ? "animate-float-slow bg-[linear-gradient(140deg,#2b2536,#121019)] [translate:-30%_-82%]"
                  : "animate-float bg-[linear-gradient(140deg,var(--color-brand-500),var(--color-brand-800))] [translate:-66%_-28%]",
              )}
              style={{ rotate: index === 0 ? "6deg" : "-4deg" }}
            >
              <span className="flex items-center justify-between">
                <span className="flex items-center gap-[0.5em] text-[0.95em] font-semibold">
                  <Token asset={asset} className="size-[1.7em] ring-2 ring-white/20" />
                  {asset}
                </span>
                <span className="text-[0.7em] text-white/60">{asset === "USDC" ? "USD Coin" : "Tether USD"}</span>
              </span>
              <span className="flex items-end justify-between">
                <span className="grid gap-[0.4em]">
                  <span className="block h-[0.55em] w-[6em] rounded-full bg-white/35" />
                  <span className="block h-[0.4em] w-[3.6em] rounded-full bg-white/20" />
                </span>
                <span className="flex items-center gap-[0.3em] rounded-full bg-white/15 px-[0.6em] py-[0.3em] text-[0.68em] font-medium">
                  <ArrowDownLeft className="size-[1.1em]" /> Receive
                </span>
              </span>
            </div>
          ))}
        </div>
      );
    case "naira":
      return (
        <div className="relative flex h-[14em] w-[22em] flex-col items-center justify-center gap-[0.9em]">
          <div className={cn("flex w-[17em] items-center gap-[0.8em] rounded-[1.2em] p-[0.9em] text-white", glass)}>
            <Token asset="USDT" className="size-[2.2em]" />
            <span className="min-w-0 flex-1">
              <span className="block text-[0.85em] font-semibold">From USDT</span>
              <span className="block text-[0.7em] text-white/55">Your wallet</span>
            </span>
            <ArrowUpRight className="size-[1.1em] text-white/60" />
          </div>
          <div className="h-[1.4em] w-px bg-gradient-to-b from-white/40 to-brand-300" />
          <div className="flex w-[17em] animate-float items-center gap-[0.8em] rounded-[1.2em] bg-white p-[0.9em] text-ink-900 shadow-pop">
            <span className="inline-flex size-[2.2em] items-center justify-center rounded-full bg-paper-2 text-ink-700">
              <Landmark className="size-[1.1em]" />
            </span>
            <span className="min-w-0 flex-1">
              <span className="block text-[0.85em] font-semibold">Paid in naira</span>
              <span className="block text-[0.7em] text-ink-500">To a Nigerian bank account</span>
            </span>
            <span className="inline-flex items-center gap-[0.25em] text-[0.68em] font-semibold text-positive">
              <BadgeCheck className="size-[1.2em]" /> Name verified
            </span>
          </div>
        </div>
      );
    case "borders":
      return (
        <div className="relative flex h-[14em] w-[22em] items-center justify-center">
          <Globe aria-hidden className="absolute size-[12em] text-white/[0.06]" strokeWidth={0.6} />
          <svg aria-hidden viewBox="0 0 220 140" className="absolute h-[9em] w-[14em]">
            <path d="M30 100 C 70 20, 150 20, 190 90" fill="none" stroke="rgb(184 161 255 / 0.55)" strokeWidth="1.5" strokeDasharray="4 6" className="animate-flow" />
          </svg>
          <div className={cn("absolute left-[1em] top-[7.4em] flex items-center gap-[0.55em] rounded-full py-[0.45em] pl-[0.45em] pr-[0.9em] text-white", glass)}>
            <span className="inline-flex size-[1.9em] items-center justify-center rounded-full bg-brand-500 text-[0.72em] font-semibold">TO</span>
            <span className="text-[0.78em] font-medium">You</span>
          </div>
          <div className="absolute right-[0.6em] top-[1.4em] flex animate-float items-center gap-[0.55em] rounded-full bg-white py-[0.45em] pl-[0.45em] pr-[0.9em] text-ink-900 shadow-pop">
            <span className="inline-flex size-[1.9em] items-center justify-center rounded-full bg-brand-100 text-[0.72em] font-semibold text-brand-700">AO</span>
            <span className="flex items-center text-[0.78em] font-medium">
              <AtSign className="size-[1em]" />
              amaka
            </span>
          </div>
          <div className={cn("absolute bottom-[1.2em] right-[2.2em] flex items-center gap-[0.5em] rounded-full px-[0.8em] py-[0.45em] text-white", glass)}>
            <Token asset="USDC" className="size-[1.4em]" />
            <span className="text-[0.72em] font-medium">To a crypto wallet</span>
          </div>
        </div>
      );
    case "opinions":
      return (
        <div className="relative flex h-[14em] w-[22em] items-center justify-center">
          <div className="w-[17em] animate-float rounded-[1.3em] bg-white p-[1.1em] text-ink-900 shadow-pop">
            <span className="flex items-center gap-[0.45em] text-[0.7em] font-medium text-ink-500">
              <ChartLine className="size-[1.2em] text-brand-500" /> Prediction market
            </span>
            <span className="mt-[0.6em] block text-[0.88em] font-semibold leading-snug">What&apos;s your take?</span>
            <span className="mt-[0.9em] grid grid-cols-2 gap-[0.5em]">
              <span className="rounded-[0.7em] bg-brand-50 py-[0.55em] text-center text-[0.75em] font-semibold text-brand-700">Yes</span>
              <span className="rounded-[0.7em] bg-paper-2 py-[0.55em] text-center text-[0.75em] font-semibold text-ink-700">No</span>
            </span>
          </div>
        </div>
      );
  }
}
