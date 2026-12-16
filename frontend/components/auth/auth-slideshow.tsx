"use client";

import * as React from "react";
import { Badge } from "@/components/ui/badge";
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
      className="relative isolate m-3 ml-0 hidden overflow-hidden rounded-[1.75rem] bg-brand-900 text-paper lg:flex lg:flex-col"
    >
      {/* One soft light from above: the panel stays quiet beside the form. */}
      <div aria-hidden className="absolute inset-0 -z-10 bg-[radial-gradient(ellipse_80%_55%_at_50%_0%,rgb(108_60_255/0.42),transparent_70%)]" />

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

      <div aria-hidden className="px-10 pb-12 xl:px-14 xl:pb-14">
        <div key={slide.id} className="max-w-md animate-rise">
          {slide.soon && (
            <Badge tone="dark" className="mb-4">
              Coming soon
            </Badge>
          )}
          <p className="font-display text-[2.1rem] font-semibold leading-[1.08] tracking-tight text-white xl:text-[2.6rem]">{slide.title}</p>
          <p className="mt-3 text-[1.0625rem] leading-relaxed text-brand-100/80">{slide.line}</p>
        </div>
      </div>
    </aside>
  );
}
