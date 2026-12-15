import { ArrowLeft, ArrowUpRight, ChartLine, Check, Clock, Gift } from "lucide-react";
import Link from "next/link";
import { GiftCardArt } from "@/components/site/GiftCardArt";
import { Badge } from "@/components/ui/badge";
import { cn } from "@/lib/utils";

// Trade previews. Both products are coming soon: these screens show what they are, never live
// markets, odds, prices or rates, and nothing here can be traded.

export function ComingSoon({ className }: { className?: string }) {
  return (
    <Badge tone="brand" className={className}>
      <Clock aria-hidden /> Coming soon
    </Badge>
  );
}

/** A market card as the product will show it: a question and two choices, without odds. */
export function MarketPreview({ size = "md" }: { size?: "md" | "lg" }) {
  const questions = [
    { topic: "Economy", question: "Will inflation ease next quarter?" },
    { topic: "Sport", question: "Who takes the league this season?" },
  ];
  return (
    <div aria-hidden className={cn("relative w-full", size === "lg" ? "max-w-sm" : "max-w-[17rem]")}>
      <div className="absolute inset-x-6 -bottom-3 top-6 rotate-[4deg] rounded-[1.3rem] bg-white/10" />
      <div className="relative rounded-[1.3rem] bg-surface p-4 text-ink-900 shadow-pop">
        <span className="flex items-center gap-1.5 text-[0.6875rem] font-medium text-ink-500">
          <ChartLine className="size-3.5 text-brand-500" /> {questions[0].topic}
        </span>
        <span className="mt-2 block text-[0.9375rem] font-semibold leading-snug">{questions[0].question}</span>
        <span className="mt-3.5 grid grid-cols-2 gap-2">
          <span className="rounded-[0.7rem] bg-brand-50 py-2 text-center text-sm font-semibold text-brand-700">Yes</span>
          <span className="rounded-[0.7rem] bg-paper-2 py-2 text-center text-sm font-semibold text-ink-700">No</span>
        </span>
      </div>
      {size === "lg" && (
        <div className="relative mt-3 rounded-[1.3rem] bg-surface/90 p-4 text-ink-900 shadow-soft">
          <span className="flex items-center gap-1.5 text-[0.6875rem] font-medium text-ink-500">
            <ChartLine className="size-3.5 text-brand-500" /> {questions[1].topic}
          </span>
          <span className="mt-2 block text-[0.9375rem] font-semibold leading-snug">{questions[1].question}</span>
        </div>
      )}
    </div>
  );
}

/** Gift card categories, fanned. Categories only: no third-party brands are shown. */
export function GiftCardPreview({ size = "md" }: { size?: "md" | "lg" }) {
  const width = size === "lg" ? 210 : 150;
  return (
    <div aria-hidden className={cn("relative", size === "lg" ? "h-[13rem] w-[20rem]" : "h-[9.5rem] w-[14.5rem]")}>
      <span className="absolute left-0 top-6 -rotate-[10deg]">
        <GiftCardArt kind="gaming" width={width} />
      </span>
      <span className="absolute right-0 top-4 rotate-[8deg]">
        <GiftCardArt kind="streaming" width={width} />
      </span>
      <span className="absolute left-1/2 top-0 -translate-x-1/2">
        <GiftCardArt kind="shopping" width={width} />
      </span>
    </div>
  );
}

export function TradeCard({
  href,
  title,
  tagline,
  tone,
  children,
}: {
  href: string;
  title: string;
  tagline: string;
  tone: "dark" | "light";
  children: React.ReactNode;
}) {
  return (
    <Link
      href={href}
      className={cn(
        "group relative isolate flex min-h-[22rem] flex-col overflow-hidden rounded-hero p-6 transition-[transform,box-shadow] duration-500 ease-out-expo hover:-translate-y-1 sm:p-8",
        tone === "dark" ? "bg-ink-950 text-white shadow-pop" : "bg-brand-50 text-ink-950 shadow-soft hover:shadow-lift",
      )}
    >
      {tone === "dark" && (
        <div aria-hidden className="absolute -right-24 -top-24 -z-10 size-72 rounded-full bg-brand-500/40 blur-[90px]" />
      )}
      <div className="flex items-start justify-between gap-3">
        <ComingSoon className={tone === "dark" ? "bg-white/10 text-white" : "bg-surface"} />
        <span
          className={cn(
            "inline-flex size-10 items-center justify-center rounded-full transition-colors",
            tone === "dark" ? "bg-white/10 group-hover:bg-white group-hover:text-ink-950" : "bg-surface group-hover:bg-ink-950 group-hover:text-white",
          )}
        >
          <ArrowUpRight aria-hidden className="size-4" />
        </span>
      </div>
      <div className="flex flex-1 items-center justify-center py-8">{children}</div>
      <div>
        <h2 className="font-display text-2xl font-semibold tracking-tight">{title}</h2>
        <p className={cn("mt-1.5 text-[0.9375rem]", tone === "dark" ? "text-ink-300" : "text-ink-600")}>{tagline}</p>
      </div>
    </Link>
  );
}

/** A product preview page: back link, the story in one line, the art and three short points. */
export function TradePreview({
  icon: Icon,
  title,
  headline,
  line,
  points,
  art,
}: {
  icon: typeof Gift;
  title: string;
  headline: string;
  line: string;
  points: string[];
  art: React.ReactNode;
}) {
  return (
    <>
      <Link
        href="/app/trade"
        className="mb-6 inline-flex h-10 items-center gap-1.5 rounded-full pr-3 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> Trade
      </Link>
      <section className="relative isolate overflow-hidden rounded-hero bg-ink-950 px-6 pb-8 pt-7 text-white shadow-pop sm:px-10 sm:pb-12 sm:pt-10 lg:grid lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] lg:items-center lg:gap-10">
        <div aria-hidden className="absolute -left-24 -top-28 -z-10 size-80 rounded-full bg-brand-600/40 blur-[100px]" />
        <div aria-hidden className="absolute -bottom-32 right-0 -z-10 size-80 rounded-full bg-brand-800/50 blur-[100px]" />
        <div>
          <span className="flex items-center gap-2 text-sm text-ink-300">
            <Icon aria-hidden className="size-4 text-brand-300" /> {title}
          </span>
          <h1 className="mt-4 font-display text-[2.4rem] font-semibold leading-[1.05] tracking-tight sm:text-5xl">{headline}</h1>
          <p className="mt-4 max-w-md text-[1.0625rem] leading-relaxed text-ink-300">{line}</p>
          <ComingSoon className="mt-6 bg-white/10 text-white" />
        </div>
        <div className="mt-10 flex justify-center lg:mt-0">{art}</div>
      </section>
      <ul className="mt-6 grid gap-3 sm:grid-cols-3">
        {points.map(point => (
          <li key={point} className="flex items-start gap-3 rounded-panel bg-surface p-4 text-[0.9375rem] text-ink-800 shadow-soft">
            <span className="mt-0.5 inline-flex size-6 shrink-0 items-center justify-center rounded-full bg-brand-50 text-brand-600">
              <Check aria-hidden className="size-3.5" />
            </span>
            {point}
          </li>
        ))}
      </ul>
    </>
  );
}
