"use client";

import * as React from "react";
import { Badge } from "@/components/ui/badge";
import { cn } from "@/lib/utils";
import { SlideArt, slides } from "./showcase";

const INTERVAL_MS = 6000;

/**
 * The desktop story panel. Slides advance on their own and pause while the pointer is over the
 * panel or the tab is hidden. With reduced motion they do not advance. There are no counters,
 * dots or controls: the panel supports the form and never competes with it.
 */
export function AuthSlideshow() {
  const [index, setIndex] = React.useState(0);
  const [paused, setPaused] = React.useState(false);
  const [still, setStill] = React.useState(true);

  React.useEffect(() => {
    const query = window.matchMedia("(prefers-reduced-motion: reduce)");
    const update = () => setStill(query.matches);
    update();
    query.addEventListener("change", update);
    return () => query.removeEventListener("change", update);
  }, []);

  React.useEffect(() => {
    if (still || paused) return;
    const timer = window.setInterval(() => {
      if (document.visibilityState === "visible") setIndex(current => (current + 1) % slides.length);
    }, INTERVAL_MS);
    return () => window.clearInterval(timer);
  }, [still, paused]);

  const slide = slides[index];
  return (
    <aside
      onPointerEnter={() => setPaused(true)}
      onPointerLeave={() => setPaused(false)}
      className="relative isolate hidden overflow-hidden rounded-[2rem] bg-ink-950 text-paper lg:flex lg:flex-col"
    >
      <div aria-hidden className="absolute -left-32 -top-32 -z-10 size-[30rem] animate-breathe rounded-full bg-brand-600/35 blur-[120px]" />
      <div aria-hidden className="absolute -bottom-48 -right-24 -z-10 size-[28rem] rounded-full bg-brand-800/45 blur-[120px]" />
      <div
        aria-hidden
        className="absolute inset-0 -z-10 opacity-[0.07] [background-image:radial-gradient(rgb(255_255_255)_1px,transparent_1px)] [background-size:22px_22px] [mask-image:radial-gradient(ellipse_70%_60%_at_50%_40%,black,transparent)]"
      />

      {/* The story, for assistive technology, without the motion. */}
      <ul className="sr-only">
        {slides.map(item => (
          <li key={item.id}>
            {item.title} {item.line}
            {item.soon ? " Coming soon." : ""}
          </li>
        ))}
      </ul>

      <div aria-hidden className="flex flex-1 items-center justify-center px-8 text-[15px] xl:text-[17px] [@media(min-height:820px)]:text-[18px]">
        <div key={slide.id} className="animate-slide-in">
          <SlideArt id={slide.id} />
        </div>
      </div>

      <div aria-hidden className="px-10 pb-10 xl:px-14 xl:pb-14">
        <div key={slide.id} className="max-w-md animate-rise">
          {slide.soon && (
            <Badge tone="dark" className="mb-4">
              Coming soon
            </Badge>
          )}
          <p className="font-display text-[2.4rem] font-semibold leading-[1.05] tracking-tight text-white xl:text-5xl">{slide.title}</p>
          <p className="mt-3 text-[1.0625rem] leading-relaxed text-ink-300">{slide.line}</p>
        </div>
        <p className={cn("mt-10 text-sm text-ink-500")}>DeyPay is a product of Kenule Africa.</p>
      </div>
    </aside>
  );
}
