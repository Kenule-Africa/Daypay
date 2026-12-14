"use client";

import { useMemo, useRef, useState, type CSSProperties } from "react";
import { ArrowDown, ArrowDownToLine, ArrowUpFromLine, Check, Landmark, Smartphone } from "lucide-react";
import { corridors, currencyCount, formatLocal, regions, walletAssets, type Region } from "@/components/site/data/deypay-currencies";
import { ExampleNote, Flag, SectionHead, TokenIcon } from "./ui";
import s from "./deypay.module.css";

const amounts = [50, 100, 500];
const FEE_RATE = 0.008; // example fee used in the composer only


export default function Global() {
  const [iso, setIso] = useState("ke");
  const [amount, setAmount] = useState(100);
  const [region, setRegion] = useState<Region | "All">("All");
  const composer = useRef<HTMLDivElement>(null);

  const corridor = corridors.find((c) => c.iso === iso)!;
  const receive = amount * corridor.exampleRate;
  const fee = amount * FEE_RATE;
  const shown = useMemo(() => (region === "All" ? corridors : corridors.filter((c) => c.region === region)), [region]);
  const runKey = `${iso}-${amount}`;

  const choose = (next: string) => {
    setIso(next);
    // On narrow screens the composer sits above the directory: bring it back into view.
    if (window.matchMedia("(max-width: 1023px)").matches) {
      composer.current?.scrollIntoView({ behavior: "smooth", block: "center" });
    }
  };

  return (
    <section id="global" aria-labelledby="global-title" className="scroll-mt-20 bg-(--dp-paper)">
      <div className="mx-auto max-w-[76rem] px-5 py-20 sm:px-8 lg:py-28">
        <SectionHead
          id="global-title"
          eyebrow="Across Africa"
          soon
          title="Hold dollars."
          accent="Pay out anywhere here."
          lead={`${corridors.length} countries. ${currencyCount} local currencies. Bank or mobile money.`}
        />

        {/* Composer */}
        <div ref={composer} className="mt-12 rounded-[28px] bg-white p-4 shadow-[0_1px_2px_rgba(20,15,25,0.04),0_30px_60px_-40px_rgba(33,12,45,0.35)] sm:p-6 lg:mt-16 lg:p-8" data-dp-reveal>
          <div className="grid items-center gap-4 lg:grid-cols-[minmax(0,1fr)_200px_minmax(0,1fr)] lg:gap-4">
            {/* You send */}
            <div className="rounded-[20px] bg-(--dp-paper) p-5">
              <p className="text-[13px] text-(--dp-ink-500)">You send</p>
              <div className="mt-2 flex items-center justify-between gap-3">
                <span className={`${s.tabular} text-[2rem] leading-none font-semibold tracking-[-0.03em] text-(--dp-ink) sm:text-[2.4rem]`}>
                  {amount.toFixed(2)}
                </span>
                <span className="flex items-center gap-2 rounded-full bg-white py-1.5 pr-3 pl-1.5 text-[14px] font-semibold text-(--dp-ink)">
                  <TokenIcon asset="USDT" size={24} /> USDT
                </span>
              </div>
              <div className="mt-4 flex gap-2" role="group" aria-label="Amount">
                {amounts.map((value) => (
                  <button
                    key={value}
                    type="button"
                    aria-pressed={value === amount}
                    onClick={() => setAmount(value)}
                    className={`h-9 flex-1 rounded-full text-[13px] font-semibold transition-colors ${
                      value === amount ? "bg-(--dp-ink) text-white" : "bg-white text-(--dp-ink-600) hover:text-(--dp-ink)"
                    }`}
                  >
                    {value}
                  </button>
                ))}
              </div>
            </div>

            {/* Route */}
            <div aria-hidden="true" className="-my-1 flex justify-center lg:hidden">
              <span key={runKey} className={`${s.detailIn} flex size-9 items-center justify-center rounded-full bg-(--dp-plum) text-white`}>
                <ArrowDown className="size-4" strokeWidth={2.2} />
              </span>
            </div>
            <div aria-hidden="true" className="relative mx-auto hidden h-[60px] w-[200px] lg:block">
              <svg viewBox="0 0 200 60" width="200" height="60" className="overflow-visible">
                <path d="M4 30 C 60 -6, 140 66, 196 30" fill="none" stroke="var(--dp-line-strong)" strokeWidth="1.5" className={s.route} />
              </svg>
              <span
                key={runKey}
                className={`${s.routeDot} absolute top-0 left-0 size-3 rounded-full bg-(--dp-plum) shadow-[0_0_0_5px_rgba(91,26,123,0.15)]`}
                style={{ offsetPath: "path('M4 30 C 60 -6, 140 66, 196 30')" } as CSSProperties}
              />
            </div>

            {/* They receive */}
            <div className="rounded-[20px] bg-(--dp-plum-900) p-5 text-white" aria-live="polite">
              <p className="flex items-center justify-between text-[13px] text-white/60">
                They receive
                <span className="flex items-center gap-1.5 text-white/80">
                  {corridor.channels[0] === "Bank" ? <Landmark className="size-3.5" /> : <Smartphone className="size-3.5" />}
                  {corridor.channels.join(" or ")}
                </span>
              </p>
              <p key={runKey} className={`${s.detailIn} ${s.tabular} mt-2 text-[2rem] leading-none font-semibold tracking-[-0.03em] sm:text-[2.4rem]`}>
                {formatLocal(receive, corridor.currency)}
              </p>
              <p className="mt-4 flex items-center gap-2 text-[14px] text-white/80">
                <Flag iso={corridor.iso} size={22} />
                {corridor.country} · {corridor.currencyName}
              </p>
            </div>
          </div>

          {/* Quote and tracking */}
          <div className="mt-5 grid gap-4 border-t border-(--dp-line) pt-5 lg:grid-cols-[minmax(0,0.9fr)_minmax(0,1.1fr)] lg:items-center">
            <dl className="grid grid-cols-3 gap-3 text-[13px]">
              <div>
                <dt className="text-(--dp-ink-500)">Rate</dt>
                <dd className={`${s.tabular} mt-0.5 font-semibold text-(--dp-ink)`}>
                  1 USDT = {corridor.exampleRate.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 })} {corridor.currency}
                </dd>
              </div>
              <div>
                <dt className="text-(--dp-ink-500)">Fee</dt>
                <dd className={`${s.tabular} mt-0.5 font-semibold text-(--dp-ink)`}>{fee.toFixed(2)} USDT</dd>
              </div>
              <div>
                <dt className="text-(--dp-ink-500)">Quote</dt>
                <dd className="mt-0.5 font-semibold text-(--dp-ink)">Locked 0:45</dd>
              </div>
            </dl>
            <ol key={runKey} className="flex items-center gap-1.5 sm:gap-2" aria-label="Transfer status">
              {["Quoted", "Sent", "Converted", "Delivered"].map((label, index) => (
                <li key={label} className="flex flex-1 items-center gap-1.5 sm:gap-2">
                  <span
                    className={`${s.detailIn} flex size-6 shrink-0 items-center justify-center rounded-full bg-(--dp-positive) text-white`}
                    style={{ animationDelay: `${300 + index * 280}ms` }}
                  >
                    <Check aria-hidden="true" className="size-3.5" strokeWidth={3} />
                  </span>
                  <span className="truncate text-[12px] font-medium text-(--dp-ink-600) sm:text-[13px]">{label}</span>
                  {index < 3 && <span aria-hidden="true" className="hidden h-px flex-1 bg-(--dp-line-strong) sm:block" />}
                </li>
              ))}
            </ol>
          </div>
        </div>
        <ExampleNote className="mt-3 px-1" />

        {/* Directory */}
        <div className="mt-14 lg:mt-20">
          <div className="flex flex-col gap-5 lg:flex-row lg:items-end lg:justify-between" data-dp-reveal>
            <div>
              <h3 className="text-[1.4rem] font-semibold tracking-[-0.02em] text-(--dp-ink)">Where your money can go</h3>
              <div className="mt-3 flex flex-wrap items-center gap-x-5 gap-y-2 text-[13px] text-(--dp-ink-500)">
                <span className="flex items-center gap-1.5">
                  <ArrowUpFromLine aria-hidden="true" className="size-3.5 text-(--dp-plum)" /> Send to
                </span>
                <span className="flex items-center gap-1.5">
                  <ArrowDownToLine aria-hidden="true" className="size-3.5 text-(--dp-positive)" /> Add money from
                </span>
                <span className="flex items-center gap-1.5">
                  Held as
                  {walletAssets.map((a) => (
                    <span key={a.code} className="flex items-center gap-1 font-medium text-(--dp-ink)">
                      <TokenIcon asset={a.code} size={16} /> {a.code}
                    </span>
                  ))}
                </span>
              </div>
            </div>
            <div role="tablist" aria-label="Region" className={`${s.rail} -mx-5 flex gap-2 overflow-x-auto px-5 sm:mx-0 sm:px-0`}>
              {(["All", ...regions] as const).map((r) => (
                <button
                  key={r}
                  type="button"
                  role="tab"
                  aria-selected={r === region}
                  onClick={() => setRegion(r)}
                  className={`h-9 shrink-0 rounded-full px-4 text-[13px] font-semibold whitespace-nowrap transition-colors ${
                    r === region ? "bg-(--dp-ink) text-white" : "bg-white text-(--dp-ink-600) hover:text-(--dp-ink)"
                  }`}
                >
                  {r}
                </button>
              ))}
            </div>
          </div>

          <ul key={region} className="mt-8 grid grid-cols-2 gap-2 sm:gap-2.5 md:grid-cols-3 lg:grid-cols-4">
            {shown.map((c, index) => {
              const selected = c.iso === iso;
              return (
                <li key={c.iso} className={s.detailIn} style={{ animationDelay: `${Math.min(index, 12) * 25}ms` }}>
                  <button
                    type="button"
                    aria-pressed={selected}
                    onClick={() => choose(c.iso)}
                    className={`${s.lift} flex w-full items-center gap-2.5 rounded-[16px] border bg-white p-3 text-left sm:gap-3 sm:p-3.5 ${
                      selected ? "border-(--dp-plum)" : "border-transparent"
                    } ${c.iso === "ng" ? "ring-1 ring-(--dp-plum-200)" : ""}`}
                  >
                    <Flag iso={c.iso} size={26} />
                    <span className="min-w-0 flex-1">
                      <span className="flex items-baseline justify-between gap-2">
                        <span className="truncate text-[13px] font-semibold text-(--dp-ink) sm:text-[14px]">{c.country}</span>
                        <span className={`${s.mono} text-[12px] font-medium text-(--dp-ink-600)`}>{c.currency}</span>
                      </span>
                      <span className="mt-1 flex items-center gap-2 text-[11.5px] text-(--dp-ink-500)">
                        <span className="hidden truncate sm:inline">{c.channels.join(" · ")}</span>
                        <span className="flex shrink-0 items-center gap-1 sm:ml-auto">
                          <ArrowUpFromLine aria-label="Send to" className="size-3 text-(--dp-plum)" />
                          {c.funding && <ArrowDownToLine aria-label="Add money from" className="size-3 text-(--dp-positive)" />}
                        </span>
                      </span>
                    </span>
                  </button>
                </li>
              );
            })}
          </ul>
        </div>
      </div>
    </section>
  );
}
