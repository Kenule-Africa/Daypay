"use client";

import { useState } from "react";
import { Building2, CalendarClock, Cpu, Music, Scale, Search, TrendingUp, Trophy, CircleDot, type LucideIcon } from "lucide-react";
import { filterMarkets, marketFilters, markets, type Market, type MarketCategory, type MarketFilter } from "@/components/site/data/deypay-markets";
import { ProbabilityChart } from "./ProbabilityChart";
import { ExampleNote, Flag, SectionHead } from "./ui";
import s from "./deypay.module.css";

const categoryIcons: Record<MarketCategory, LucideIcon> = {
  Economy: TrendingUp,
  Tech: Cpu,
  Sports: Trophy,
  Culture: Music,
  Infrastructure: Building2,
};

const ranges = [
  { id: "1W", points: 8 },
  { id: "1M", points: 18 },
  { id: "All", points: 32 },
] as const;

type Pick = "yes" | "no" | null;

function Outcome({ market, pick, onPick }: { market: Market; pick: Pick; onPick: (p: Pick) => void }) {
  const no = 100 - market.yes;
  const options = [
    { id: "yes" as const, label: "YES", price: market.yes, on: "bg-(--dp-positive) text-white", off: "bg-(--dp-positive-soft) text-(--dp-positive)" },
    { id: "no" as const, label: "NO", price: no, on: "bg-[#b1213a] text-white", off: "bg-[#fbe5e9] text-[#b1213a]" },
  ];
  const chosen = options.find((o) => o.id === pick);
  return (
    <div>
      <div className="grid grid-cols-2 gap-2.5" role="group" aria-label="Outcome">
        {options.map((o) => (
          <button
            key={o.id}
            type="button"
            aria-pressed={pick === o.id}
            onClick={() => onPick(pick === o.id ? null : o.id)}
            className={`${s.btn} flex h-14 items-center justify-between rounded-[16px] px-5 text-[15px] font-semibold ${pick === o.id ? o.on : o.off}`}
          >
            {o.label}
            <span className={`${s.tabular} text-[17px]`}>{o.price}%</span>
          </button>
        ))}
      </div>
      <p key={pick ?? "none"} className={`${s.detailIn} mt-3 min-h-[2.75rem] text-[14px] leading-snug text-(--dp-ink-600)`} aria-live="polite">
        {chosen ? (
          <>
            A {chosen.label} share costs <strong className="font-semibold text-(--dp-ink)">{chosen.price}¢</strong> and pays{" "}
            <strong className="font-semibold text-(--dp-ink)">$1.00</strong> if the answer is {chosen.label}. Nothing if it isn&apos;t.
          </>
        ) : (
          <>Pick YES or NO to see what a share would pay.</>
        )}
      </p>
    </div>
  );
}

export default function Predictions() {
  const [filter, setFilter] = useState<MarketFilter>("All");
  const [selectedId, setSelectedId] = useState(markets[0].id);
  const [range, setRange] = useState<(typeof ranges)[number]["id"]>("All");
  const [pick, setPick] = useState<Pick>(null);
  const [showAll, setShowAll] = useState(false);

  const list = filterMarkets(filter);
  const market = list.find((m) => m.id === selectedId) ?? list[0];
  const points = ranges.find((r) => r.id === range)!.points;
  const data = market.history.slice(-points);
  const change = data[data.length - 1] - data[0];
  const Icon = categoryIcons[market.category];

  const selectMarket = (id: string) => {
    setSelectedId(id);
    setPick(null);
  };

  return (
    <section id="markets" aria-labelledby="markets-title" className="scroll-mt-20">
      <div className="mx-auto max-w-[76rem] px-5 py-20 sm:px-8 lg:py-28">
        <SectionHead
          id="markets-title"
          eyebrow="African prediction markets"
          soon
          title="What happens next"
          accent="in Africa?"
          lead="Markets on real African events. Each price is the crowd's read on the odds."
        />

        <div className="mt-12 overflow-hidden rounded-[28px] border border-(--dp-line) bg-white shadow-[0_40px_80px_-50px_rgba(33,12,45,0.4)] lg:mt-16" data-dp-reveal>
          {/* Toolbar */}
          <div className="flex items-center gap-3 border-b border-(--dp-line) px-4 py-3 sm:px-6">
            <div role="tablist" aria-label="Market categories" className={`${s.rail} flex flex-1 gap-1.5 overflow-x-auto`}>
              {marketFilters.map((f) => (
                <button
                  key={f}
                  type="button"
                  role="tab"
                  aria-selected={f === filter}
                  onClick={() => {
                    setFilter(f);
                    const first = filterMarkets(f)[0];
                    if (first) selectMarket(first.id);
                  }}
                  className={`flex h-9 shrink-0 items-center gap-1.5 rounded-full px-3.5 text-[13px] font-semibold whitespace-nowrap transition-colors ${
                    f === filter ? "bg-(--dp-ink) text-white" : "text-(--dp-ink-600) hover:bg-(--dp-paper) hover:text-(--dp-ink)"
                  }`}
                >
                  {f === "Nigeria" && <Flag iso="ng" size={16} />}
                  {f}
                </button>
              ))}
            </div>
            <span className="hidden h-9 items-center gap-2 rounded-full bg-(--dp-paper) px-3.5 text-[13px] text-(--dp-ink-500) md:flex">
              <Search aria-hidden="true" className="size-3.5" /> Search markets
            </span>
          </div>

          <div className="grid lg:grid-cols-[minmax(0,1.45fr)_minmax(0,1fr)]">
            {/* Featured market */}
            <article key={market.id} className={`${s.detailIn} border-b border-(--dp-line) p-5 sm:p-7 lg:border-r lg:border-b-0`} aria-label="Selected market">
              {/* Event imagery: country, category and a quiet texture, consistent for every market. */}
              <div className="relative flex h-28 items-end overflow-hidden rounded-[18px] bg-(--dp-plum-900) p-4 sm:h-32">
                <svg aria-hidden="true" viewBox="0 0 400 130" preserveAspectRatio="xMidYMid slice" className="absolute inset-0 size-full">
                  {[30, 60, 90, 120, 150, 180].map((r) => (
                    <circle key={r} cx="340" cy="120" r={r} fill="none" stroke="rgba(195,160,220,0.14)" />
                  ))}
                </svg>
                <Icon aria-hidden="true" className="absolute top-1/2 right-6 size-16 -translate-y-1/2 text-(--dp-plum-300)/40 sm:size-20" strokeWidth={1.2} />
                <span className="relative flex items-center gap-2 text-[13px] font-medium text-white">
                  <Flag iso={market.iso} size={22} />
                  {market.category}
                </span>
              </div>

              <div className="mt-5 flex flex-wrap items-center gap-x-3 gap-y-1.5 text-[12.5px]">
                <span className="flex items-center gap-1.5 rounded-full bg-(--dp-positive-soft) px-2.5 py-1 font-semibold text-(--dp-positive)">
                  <CircleDot aria-hidden="true" className="size-3" /> {market.status}
                </span>
                <span className="flex items-center gap-1.5 text-(--dp-ink-500)">
                  <CalendarClock aria-hidden="true" className="size-3.5" /> Closes {market.closes}
                </span>
              </div>
              <h3 className="mt-3 text-[1.35rem] leading-snug font-semibold tracking-[-0.02em] text-(--dp-ink) sm:text-[1.6rem]">{market.question}</h3>

              <div className="mt-6 flex flex-wrap items-end justify-between gap-4">
                <div>
                  <p className="flex items-baseline gap-2 whitespace-nowrap">
                    <span className={`${s.tabular} text-[2.6rem] leading-none font-semibold tracking-[-0.04em] text-(--dp-ink)`}>{market.yes}%</span>
                    <span className="text-[14px] font-medium text-(--dp-ink-500)">chance of YES</span>
                  </p>
                  <p className={`mt-1.5 text-[13px] font-medium ${change >= 0 ? "text-(--dp-positive)" : "text-[#b1213a]"}`}>
                    {change >= 0 ? "+" : ""}
                    {change} pts over {range === "All" ? "all time" : range === "1M" ? "the month" : "the week"}
                  </p>
                </div>
                <div role="tablist" aria-label="Chart range" className="flex rounded-full bg-(--dp-paper) p-1">
                  {ranges.map((r) => (
                    <button
                      key={r.id}
                      type="button"
                      role="tab"
                      aria-selected={r.id === range}
                      onClick={() => setRange(r.id)}
                      className={`h-8 rounded-full px-3 text-[12px] font-semibold transition-colors ${
                        r.id === range ? "bg-white text-(--dp-ink) shadow-[0_1px_2px_rgba(20,15,25,0.1)]" : "text-(--dp-ink-500) hover:text-(--dp-ink)"
                      }`}
                    >
                      {r.id}
                    </button>
                  ))}
                </div>
              </div>

              <div className="mt-4 h-[150px] sm:h-[190px]">
                <ProbabilityChart key={`${market.id}-${range}`} data={data} width={600} height={190} className="h-full" />
              </div>

              <div className="mt-6">
                <Outcome market={market} pick={pick} onPick={setPick} />
              </div>

              <p className="mt-4 flex gap-2.5 border-t border-(--dp-line) pt-4 text-[13px] leading-relaxed text-(--dp-ink-500)">
                <Scale aria-hidden="true" className="mt-0.5 size-4 shrink-0 text-(--dp-plum)" />
                {market.resolves}
              </p>
            </article>

            {/* Market list */}
            <div className="p-3 sm:p-4">
              <p className={`${s.mono} px-3 pt-2 pb-3 text-[11px] tracking-[0.14em] text-(--dp-ink-500) uppercase`}>
                {list.length} {list.length === 1 ? "market" : "markets"}
              </p>
              <ul className="grid gap-1 lg:max-h-[640px] lg:overflow-y-auto">
                {list.map((m, index) => {
                  const hiddenOnMobile = !showAll && index >= 4;
                  const active = m.id === market.id;
                  const CatIcon = categoryIcons[m.category];
                  return (
                    <li key={m.id} className={hiddenOnMobile ? "max-lg:hidden" : undefined}>
                      <button
                        type="button"
                        aria-pressed={active}
                        onClick={() => selectMarket(m.id)}
                        className={`group w-full rounded-[16px] p-3 text-left transition-colors duration-300 ${active ? "bg-(--dp-plum-50)" : "hover:bg-(--dp-paper) focus-visible:bg-(--dp-paper)"}`}
                      >
                        <span className="flex items-start gap-3">
                          <Flag iso={m.iso} size={22} className="mt-0.5" />
                          <span className="min-w-0 flex-1">
                            <span className="block text-[14px] leading-snug font-semibold text-(--dp-ink)">{m.short}</span>
                            <span className="mt-1 flex items-center gap-1.5 text-[12px] text-(--dp-ink-500)">
                              <CatIcon aria-hidden="true" className="size-3" /> {m.category} · {m.closes}
                            </span>
                          </span>
                          <span className={`${s.tabular} text-[16px] font-semibold ${active ? "text-(--dp-plum)" : "text-(--dp-ink)"}`}>{m.yes}%</span>
                        </span>
                        <span className="mt-2.5 flex h-1 overflow-hidden rounded-full bg-(--dp-line)">
                          <span className={`${s.bar} h-full rounded-full bg-(--dp-plum) transition-[width] duration-500`} style={{ width: `${m.yes}%` }} />
                        </span>
                      </button>
                    </li>
                  );
                })}
              </ul>
              {list.length > 4 && (
                <button
                  type="button"
                  aria-expanded={showAll}
                  onClick={() => setShowAll((v) => !v)}
                  className="mt-2 h-11 w-full rounded-[14px] text-[14px] font-semibold text-(--dp-plum) transition-colors hover:bg-(--dp-plum-50) lg:hidden"
                >
                  {showAll ? "Show fewer" : `Show all ${list.length} markets`}
                </button>
              )}
            </div>
          </div>
        </div>
        <ExampleNote className="mt-3 px-1">Example markets and odds, not live data.</ExampleNote>

        {/* How it works, in three beats */}
        <ol className="mt-10 grid gap-6 sm:grid-cols-3">
          {[
            ["Pick a question", "Real African events, written to settle cleanly."],
            ["Choose YES or NO", "Prices run from 0 to 100, like a probability."],
            ["Settled by the record", "A public source decides the outcome."],
          ].map(([title, text], index) => (
            <li key={title} className="flex gap-4" data-dp-reveal>
              <span className={`${s.mono} text-[13px] text-(--dp-plum)`}>0{index + 1}</span>
              <span>
                <span className="block text-[15px] font-semibold text-(--dp-ink)">{title}</span>
                <span className="mt-1 block text-[14px] text-(--dp-ink-500)">{text}</span>
              </span>
            </li>
          ))}
        </ol>
      </div>
    </section>
  );
}
