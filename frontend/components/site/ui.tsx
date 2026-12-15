import type { ReactNode } from "react";
import s from "./deypay.module.css";

/* Small shared pieces used across the DeyPay page and the phone screens. Plain <img> is used
   for these tiny local assets (flags, token icons, the mark) so they work inside the phone at
   any size without the image optimizer. */

export function Eyebrow({ children, dark = false }: { children: ReactNode; dark?: boolean }) {
  return (
    <p className={`${s.mono} text-[11.5px] font-medium tracking-[0.16em] uppercase ${dark ? "text-(--dp-plum-300)" : "text-(--dp-plum)"}`}>
      {children}
    </p>
  );
}

/** Section opener: eyebrow, headline with an optional serif accent, one short line. */
export function SectionHead({
  eyebrow,
  title,
  accent,
  lead,
  id,
  dark = false,
  center = false,
  soon = false,
}: {
  eyebrow: string;
  title: string;
  accent?: string;
  lead?: string;
  id: string;
  dark?: boolean;
  center?: boolean;
  /** Marks a capability that is not open yet. */
  soon?: boolean;
}) {
  return (
    <div className={center ? "mx-auto max-w-[44rem] text-center" : "max-w-[44rem]"} data-dp-reveal>
      <div className={`flex flex-wrap items-center gap-3 ${center ? "justify-center" : ""}`}>
        <Eyebrow dark={dark}>{eyebrow}</Eyebrow>
        {soon && <SoonTag dark={dark} />}
      </div>
      <h2
        id={id}
        className={`mt-4 text-[2.15rem] leading-[1.04] font-semibold tracking-[-0.04em] sm:text-[3rem] ${dark ? "text-white" : "text-(--dp-ink)"}`}
      >
        {title}
        {accent && (
          <>
            {" "}
            <span className={`${s.serif} ${dark ? "text-(--dp-plum-300)" : "text-(--dp-plum)"}`}>{accent}</span>
          </>
        )}
      </h2>
      {lead && <p className={`mt-4 text-[1.05rem] leading-relaxed ${dark ? "text-white/65" : "text-(--dp-ink-500)"}`}>{lead}</p>}
    </div>
  );
}

/** A small "Coming soon" tag for capabilities that are not open yet. */
export function SoonTag({ dark = false, className = "" }: { dark?: boolean; className?: string }) {
  return (
    <span
      className={`inline-flex items-center rounded-full px-2.5 py-1 text-[11px] font-semibold whitespace-nowrap ${
        dark ? "bg-white/10 text-white/80" : "bg-(--dp-plum-50) text-(--dp-plum)"
      } ${className}`}
    >
      Coming soon
    </span>
  );
}

/** Marks example figures in a showcase so they are never read as live rates. */
export function ExampleNote({ children = "Example figures, not live rates.", className = "" }: { children?: ReactNode; className?: string }) {
  return <p className={`text-[12px] text-(--dp-ink-400) ${className}`}>{children}</p>;
}

export function Flag({ iso, size = 20, className = "" }: { iso: string; size?: number; className?: string }) {
  return (
    // eslint-disable-next-line @next/next/no-img-element
    <img
      src={`/site/flags/${iso}.svg`}
      alt=""
      width={size}
      height={Math.round(size * 0.75)}
      className={`shrink-0 rounded-[3px] object-cover ring-1 ring-black/10 ${className}`}
      style={{ width: size, height: Math.round(size * 0.75) }}
    />
  );
}

/** USDC and USDT artwork from CoinGecko, served locally (attribution in the footer). */
export function TokenIcon({ asset, size = 24, className = "" }: { asset: "USDC" | "USDT"; size?: number; className?: string }) {
  return (
    // eslint-disable-next-line @next/next/no-img-element
    <img
      src={`/tokens/${asset.toLowerCase()}.png`}
      alt=""
      width={size}
      height={size}
      className={`shrink-0 rounded-full ${className}`}
      style={{ width: size, height: size }}
    />
  );
}

/** The DeyPay mark (the chevron from the official logo) as an app icon tile. */
export function AppMark({ size = 32, tone = "light", className = "" }: { size?: number; tone?: "light" | "tint"; className?: string }) {
  return (
    <span
      className={`flex shrink-0 items-center justify-center ${tone === "tint" ? "bg-(--dp-plum-50)" : "bg-white"} ${className}`}
      style={{ width: size, height: size, borderRadius: size * 0.28 }}
    >
      {/* eslint-disable-next-line @next/next/no-img-element */}
      <img src="/brand/deypay-mark.png" alt="" style={{ width: size * 0.62, height: "auto" }} />
    </span>
  );
}
