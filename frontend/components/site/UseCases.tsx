"use client";

import { useRef, useState, type CSSProperties, type KeyboardEvent } from "react";
import { ChevronLeft, ChevronRight, Pause, Play, RotateCcw } from "lucide-react";
import { useCases } from "@/components/site/data/deypay";
import { SectionHead, SoonTag } from "./ui";
import Phone from "./phone/Phone";
import { useInView, useStepPlayer } from "./useStepPlayer";
import s from "./deypay.module.css";

const STEP_MS = 3200;

export default function UseCases() {
  const [active, setActive] = useState(0);
  const useCase = useCases[active];
  const player = useStepPlayer(useCase.steps.length, STEP_MS);
  const step = useCase.steps[Math.min(player.index, useCase.steps.length - 1)];
  const section = useRef<HTMLElement>(null);
  const tabs = useRef<(HTMLButtonElement | null)[]>([]);

  useInView(section, player.restart, player.pause);

  const choose = (next: number) => {
    setActive(next);
    player.restart();
  };

  const onTabKey = (event: KeyboardEvent<HTMLButtonElement>) => {
    const keys: Record<string, number> = {
      ArrowRight: (active + 1) % useCases.length,
      ArrowLeft: (active - 1 + useCases.length) % useCases.length,
      Home: 0,
      End: useCases.length - 1,
    };
    if (!(event.key in keys)) return;
    event.preventDefault();
    const next = keys[event.key];
    choose(next);
    tabs.current[next]?.focus();
  };

  return (
    <section ref={section} id="use-cases" aria-labelledby="use-cases-title" className="scroll-mt-20">
      <div className="mx-auto max-w-[76rem] px-5 py-20 sm:px-8 lg:py-28">
        <SectionHead id="use-cases-title" eyebrow="In action" title="See it work," accent="tap by tap." />

        {/* Scenario tabs: a row on desktop, a swipeable rail on phones. */}
        <div
          role="tablist"
          aria-label="Use cases"
          className={`${s.rail} -mx-5 mt-12 flex gap-2 overflow-x-auto px-5 sm:mx-0 sm:px-0 lg:mt-14 lg:grid lg:grid-cols-6 lg:gap-0 lg:overflow-visible lg:border-b lg:border-(--dp-line)`}
          data-dp-reveal
        >
          {useCases.map((item, index) => {
            const selected = index === active;
            return (
              <button
                key={item.id}
                ref={(node) => {
                  tabs.current[index] = node;
                }}
                id={`use-case-tab-${item.id}`}
                type="button"
                role="tab"
                aria-selected={selected}
                aria-controls="use-case-panel"
                tabIndex={selected ? 0 : -1}
                onClick={() => choose(index)}
                onKeyDown={onTabKey}
                className={`relative shrink-0 rounded-full px-4 py-2.5 text-left transition-colors lg:rounded-none lg:px-1 lg:pt-0 lg:pb-5 ${
                  selected
                    ? "bg-(--dp-ink) text-white lg:bg-transparent lg:text-(--dp-ink)"
                    : "bg-(--dp-paper) text-(--dp-ink-600) hover:text-(--dp-ink) lg:bg-transparent"
                }`}
              >
                <span className={`${s.mono} hidden text-[11px] tracking-[0.12em] lg:block ${selected ? "text-(--dp-plum)" : "text-(--dp-ink-500)"}`}>
                  0{index + 1}
                </span>
                <span className="block text-[14px] font-semibold whitespace-nowrap lg:mt-1.5 lg:text-[15px]">{item.label}</span>
                <span
                  aria-hidden="true"
                  className={`absolute right-0 -bottom-px left-0 hidden h-[2px] origin-left bg-(--dp-plum) transition-transform duration-500 lg:block ${
                    selected ? "scale-x-100" : "scale-x-0"
                  }`}
                />
              </button>
            );
          })}
        </div>

        <div
          id="use-case-panel"
          role="tabpanel"
          aria-labelledby={`use-case-tab-${useCase.id}`}
          className="mt-12 grid items-start gap-10 lg:mt-16 lg:grid-cols-[minmax(0,1fr)_auto] lg:grid-rows-[auto_1fr] lg:gap-x-20 lg:gap-y-0"
        >
          <div key={`${useCase.id}-intro`} className={`${s.detailIn} order-1`}>
            <p className="flex flex-wrap items-center gap-3">
              <span className={`${s.mono} text-[11px] tracking-[0.14em] text-(--dp-plum) uppercase`}>{useCase.persona}</span>
              {useCase.soon && <SoonTag />}
            </p>
            <h3 className="mt-3 text-[1.75rem] leading-tight font-semibold tracking-[-0.03em] text-(--dp-ink) sm:text-[2.1rem]">
              {useCase.title}
            </h3>
          </div>

          <div key={`${useCase.id}-steps`} className={`${s.detailIn} order-3 lg:col-start-1 lg:row-start-2`}>
            <ol className="border-t border-(--dp-line) lg:mt-9" aria-label={`Steps: ${useCase.label}`}>
              {useCase.steps.map((item, index) => {
                const current = index === player.index;
                const done = index < player.index;
                return (
                  <li key={item.label} className="border-b border-(--dp-line)">
                    <button
                      type="button"
                      aria-current={current ? "step" : undefined}
                      onClick={() => {
                        player.pause();
                        player.go(index);
                      }}
                      className="group relative flex w-full items-start gap-4 py-4 text-left"
                    >
                      <span
                        className={`${s.mono} mt-0.5 flex size-7 shrink-0 items-center justify-center rounded-full text-[11px] transition-colors duration-300 ${
                          current
                            ? "bg-(--dp-plum) text-white"
                            : done
                              ? "bg-(--dp-plum-100) text-(--dp-plum)"
                              : "bg-(--dp-paper) text-(--dp-ink-500)"
                        }`}
                      >
                        {index + 1}
                      </span>
                      <span className="min-w-0 flex-1">
                        <span
                          className={`block text-[15.5px] font-semibold transition-colors ${
                            current ? "text-(--dp-ink)" : "text-(--dp-ink-500) group-hover:text-(--dp-ink)"
                          }`}
                        >
                          {item.label}
                        </span>
                        {current && <span className={`${s.detailIn} mt-1 block text-[14px] leading-snug text-(--dp-ink-500)`}>{item.caption}</span>}
                      </span>
                      {current && player.playing && (
                        <span
                          key={`${useCase.id}-${index}`}
                          aria-hidden="true"
                          className={`${s.timer} absolute right-0 -bottom-px left-0 h-px bg-(--dp-plum)`}
                          style={{ "--dp-duration": `${STEP_MS}ms` } as CSSProperties}
                        />
                      )}
                    </button>
                  </li>
                );
              })}
            </ol>

            <div className="mt-6 flex items-center gap-2">
              <button
                type="button"
                onClick={() => {
                  player.pause();
                  player.go(player.index - 1);
                }}
                disabled={player.index === 0}
                aria-label="Previous step"
                className="flex size-11 items-center justify-center rounded-full border border-(--dp-line-strong) text-(--dp-ink) transition-colors hover:bg-(--dp-paper) disabled:opacity-35"
              >
                <ChevronLeft className="size-4" />
              </button>
              <button
                type="button"
                onClick={() => (player.playing ? player.pause() : player.play())}
                className="inline-flex h-11 items-center gap-2 rounded-full bg-(--dp-ink) px-5 text-[13.5px] font-semibold whitespace-nowrap text-white transition-colors hover:bg-(--dp-plum)"
              >
                {player.playing ? (
                  <>
                    <Pause className="size-4" /> Pause
                  </>
                ) : player.last ? (
                  <>
                    <RotateCcw className="size-4" /> Replay
                  </>
                ) : (
                  <>
                    <Play className="size-4" /> Play
                  </>
                )}
              </button>
              <button
                type="button"
                onClick={() => {
                  player.pause();
                  player.go(player.index + 1);
                }}
                disabled={player.last}
                aria-label="Next step"
                className="flex size-11 items-center justify-center rounded-full border border-(--dp-line-strong) text-(--dp-ink) transition-colors hover:bg-(--dp-paper) disabled:opacity-35"
              >
                <ChevronRight className="size-4" />
              </button>
              <span className={`${s.mono} ml-2 text-[12px] text-(--dp-ink-500)`} aria-live={player.playing ? "off" : "polite"}>
                Step {player.index + 1} of {useCase.steps.length}
              </span>
            </div>
          </div>

          <figure className="order-2 mx-auto flex flex-col items-center lg:col-start-2 lg:row-span-2 lg:row-start-1">
            <div className="relative">
              <div aria-hidden="true" className={s.halo} />
              <Phone
                screen={step.screen}
                screenKey={`${useCase.id}-${player.index}`}
                direction={player.direction}
                label={`DeyPay app, step ${player.index + 1} of ${useCase.steps.length}: ${step.caption}`}
                className="relative"
              />
            </div>
            <figcaption className="mt-5 text-[12px] text-(--dp-ink-400)">Example screens. Names and figures are illustrative.</figcaption>
          </figure>
        </div>
      </div>
    </section>
  );
}
