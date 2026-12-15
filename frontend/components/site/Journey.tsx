"use client";

import { useRef, type CSSProperties, type KeyboardEvent } from "react";
import { ChevronLeft, ChevronRight, Pause, Play, RotateCcw, Wallet } from "lucide-react";
import { journey } from "@/components/site/data/deypay";
import { Eyebrow } from "./ui";
import Phone from "./phone/Phone";
import { useInView, useStepPlayer } from "./useStepPlayer";
import s from "./deypay.module.css";

const STEP_MS = 3800;

export default function Journey() {
  const player = useStepPlayer(journey.length, STEP_MS);
  const stage = journey[player.index];
  const section = useRef<HTMLElement>(null);
  const tabs = useRef<Record<"rail" | "list", (HTMLButtonElement | null)[]>>({ rail: [], list: [] });
  const progress = journey.length > 1 ? player.index / (journey.length - 1) : 1;

  useInView(section, player.restart, player.pause);

  const select = (index: number, focus = false) => {
    player.pause();
    player.go(index);
    if (focus) {
      tabs.current.list[index]?.focus();
      tabs.current.rail[index]?.focus();
    }
  };

  const onKey = (event: KeyboardEvent<HTMLButtonElement>) => {
    const last = journey.length - 1;
    const keys: Record<string, number> = {
      ArrowDown: Math.min(player.index + 1, last),
      ArrowRight: Math.min(player.index + 1, last),
      ArrowUp: Math.max(player.index - 1, 0),
      ArrowLeft: Math.max(player.index - 1, 0),
      Home: 0,
      End: last,
    };
    if (!(event.key in keys)) return;
    event.preventDefault();
    select(keys[event.key], true);
  };

  const stageTabs = (layout: "rail" | "list") =>
    journey.map((item, index) => {
      const current = index === player.index;
      const done = index < player.index;
      const newChapter = index === 0 || journey[index - 1].chapter !== item.chapter;
      return (
        <li key={item.id} role="presentation" className={layout === "list" && newChapter && index > 0 ? "mt-5" : ""}>
          {layout === "list" && newChapter && (
            <p aria-hidden="true" className={`${s.mono} mb-1 pl-11 text-[10.5px] tracking-[0.16em] text-white/40 uppercase`}>{item.chapter}</p>
          )}
          <button
            ref={(node) => {
              tabs.current[layout][index] = node;
            }}
            type="button"
            role="tab"
            id={`journey-tab-${layout}-${item.id}`}
            aria-selected={current}
            aria-controls="journey-panel"
            tabIndex={current ? 0 : -1}
            onClick={() => select(index)}
            onKeyDown={onKey}
            className={
              layout === "list"
                ? "group relative flex w-full items-center gap-4 rounded-full py-2 pr-3 text-left"
                : `shrink-0 rounded-full px-3.5 py-2 text-[13px] font-semibold whitespace-nowrap transition-colors ${
                    current ? "bg-white text-(--dp-plum-950)" : done ? "bg-white/[0.12] text-white" : "bg-white/[0.06] text-white/60"
                  }`
            }
          >
            {layout === "list" ? (
              <>
                <span
                  className={`${s.mono} relative z-10 flex size-7 shrink-0 items-center justify-center rounded-full text-[11px] transition-[background-color,color,box-shadow] duration-500 ${
                    current
                      ? "bg-white text-(--dp-plum-950) shadow-[0_0_0_6px_rgba(195,160,220,0.18)]"
                      : done
                        ? "bg-(--dp-plum-300) text-(--dp-plum-950)"
                        : "bg-(--dp-plum-950) text-white/50 ring-1 ring-white/20"
                  }`}
                >
                  {index + 1}
                </span>
                <span
                  className={`text-[15px] font-medium transition-colors duration-300 ${
                    current ? "text-white" : done ? "text-white/75" : "text-white/45 group-hover:text-white/80"
                  }`}
                >
                  {item.label}
                </span>
              </>
            ) : (
              <>
                <span className={`${s.mono} mr-1.5 text-[11px] opacity-60`}>{index + 1}</span>
                {item.label}
              </>
            )}
          </button>
        </li>
      );
    });

  return (
    <section
      ref={section}
      id="journey"
      aria-labelledby="journey-title"
      className={`${s.dark} relative scroll-mt-16 overflow-hidden bg-(--dp-plum-950) text-white`}
    >
      <div
        aria-hidden="true"
        className="pointer-events-none absolute inset-x-0 top-0 h-[520px]"
        style={{ background: "radial-gradient(60% 100% at 50% 0%, rgba(122,53,163,0.35), rgba(26,10,36,0))" }}
      />
      <div className="relative mx-auto max-w-[76rem] px-5 py-20 sm:px-8 lg:py-28">
        <div className="mx-auto max-w-[46rem] text-center" data-dp-reveal>
          <Eyebrow dark>The customer journey</Eyebrow>
          <h2
            id="journey-title"
            className="mt-5 text-[2.3rem] leading-[1.04] font-semibold tracking-[-0.04em] text-white sm:text-[3.2rem]"
          >
            From sign-up to your <span className={`${s.serif} text-(--dp-plum-300)`}>first payment.</span>
          </h2>
          <p className="mt-5 text-[1.05rem] leading-relaxed text-white/65">
            Seven steps. One account.
          </p>
        </div>

        {/* Mobile and tablet: a swipeable rail of stages with a progress line. */}
        <div className="mt-12 lg:hidden">
          <ol role="tablist" aria-label="Journey stages" className={`${s.rail} -mx-5 flex gap-2 overflow-x-auto px-5 sm:mx-0 sm:px-0`}>
            {stageTabs("rail")}
          </ol>
          <div aria-hidden="true" className="mt-4 h-[2px] overflow-hidden rounded-full bg-white/10">
            <div className={`${s.railFillX} h-full bg-(--dp-plum-300)`} style={{ "--dp-progress": progress } as CSSProperties} />
          </div>
        </div>

        <div className="mt-12 grid items-center gap-12 lg:mt-20 lg:grid-cols-[minmax(0,0.85fr)_auto_minmax(0,1fr)] lg:gap-14">
          {/* Desktop stage list with its rail. */}
          <div className="relative hidden lg:block" data-dp-reveal>
            <span aria-hidden="true" className="absolute top-4 bottom-4 left-[13.5px] w-px bg-white/15" />
            <span
              aria-hidden="true"
              className={`${s.railFill} absolute top-4 bottom-4 left-[13.5px] w-px bg-(--dp-plum-300)`}
              style={{ "--dp-progress": progress } as CSSProperties}
            />
            <ol role="tablist" aria-orientation="vertical" aria-label="Journey stages" className="relative">
              {stageTabs("list")}
            </ol>
          </div>

          <figure className="mx-auto flex flex-col items-center" data-dp-reveal>
            <div className="relative">
              <div
                aria-hidden="true"
                className="pointer-events-none absolute inset-x-[-30%] top-[18%] bottom-[10%] rounded-full"
                style={{ background: "radial-gradient(closest-side, rgba(122,53,163,0.45), rgba(26,10,36,0))" }}
              />
              <Phone
                screen={stage.screen}
                screenKey={stage.id}
                direction={player.direction}
                label={`DeyPay app, stage ${player.index + 1} of ${journey.length}: ${stage.caption}`}
                className="relative"
              />
            </div>
          </figure>

          <div id="journey-panel" role="tabpanel" aria-labelledby={`journey-tab-list-${stage.id}`}>
            <div key={stage.id} className={s.detailIn} aria-live={player.playing ? "off" : "polite"}>
              <p className={`${s.mono} text-[11px] tracking-[0.16em] text-(--dp-plum-300) uppercase`}>
                Stage {player.index + 1} of {journey.length} · {stage.chapter}
              </p>
              <h3 className="mt-4 text-[1.9rem] leading-[1.1] font-semibold tracking-[-0.03em] text-white sm:text-[2.2rem]">
                {stage.title}
              </h3>
              <p className="mt-4 max-w-[28rem] text-[1.05rem] leading-relaxed text-white/65">{stage.detail}</p>
            </div>

            {/* The wallet balance evolves with the story. */}
            <div className="mt-9 flex items-center gap-4 border-t border-white/10 pt-6">
              <span className="flex size-10 items-center justify-center rounded-full bg-white/[0.08] text-(--dp-plum-300)">
                <Wallet aria-hidden="true" className="size-[18px]" strokeWidth={1.9} />
              </span>
              <div>
                <p className="text-[12px] text-white/50">USDT wallet balance</p>
                <p key={stage.balance ?? "none"} className={`${s.detailIn} ${s.tabular} text-[1.35rem] font-semibold tracking-[-0.02em]`}>
                  {stage.balance ?? <span className="text-[1rem] font-medium text-white/50">Wallets appear after verification</span>}
                </p>
              </div>
            </div>

            <div className="mt-9 flex items-center gap-2">
              <button
                type="button"
                onClick={() => select(player.index - 1)}
                disabled={player.index === 0}
                aria-label="Previous stage"
                className="flex size-11 items-center justify-center rounded-full border border-white/20 text-white transition-colors hover:bg-white/10 disabled:opacity-30"
              >
                <ChevronLeft className="size-4" />
              </button>
              <button
                type="button"
                onClick={() => (player.playing ? player.pause() : player.play())}
                className="inline-flex h-11 items-center gap-2 rounded-full bg-white px-5 text-[13.5px] font-semibold whitespace-nowrap text-(--dp-plum-950) transition-colors hover:bg-(--dp-plum-100)"
              >
                {player.playing ? (
                  <>
                    <Pause className="size-4" /> Pause
                  </>
                ) : player.last ? (
                  <>
                    <RotateCcw className="size-4" /> Replay journey
                  </>
                ) : (
                  <>
                    <Play className="size-4" /> Play journey
                  </>
                )}
              </button>
              <button
                type="button"
                onClick={() => select(player.index + 1)}
                disabled={player.last}
                aria-label="Next stage"
                className="flex size-11 items-center justify-center rounded-full border border-white/20 text-white transition-colors hover:bg-white/10 disabled:opacity-30"
              >
                <ChevronRight className="size-4" />
              </button>
            </div>
            {player.playing && (
              <div aria-hidden="true" className="mt-5 h-px max-w-[16rem] overflow-hidden bg-white/10">
                <div
                  key={stage.id}
                  className={`${s.timer} h-full bg-(--dp-plum-300)`}
                  style={{ "--dp-duration": `${STEP_MS}ms` } as CSSProperties}
                />
              </div>
            )}
          </div>
        </div>
      </div>
    </section>
  );
}
