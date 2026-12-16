"use client";

import * as React from "react";
import { SLOW_AFTER_MS, SLOW_MESSAGE } from "@/lib/loading";
import { cn } from "@/lib/utils";
import { BrandPulse } from "./brand-pulse";

type Placement = "screen" | "area" | "inline";

/**
 * A non-blocking DeyPay loading state: the pulsing mark alone, never with
 * text, unless it has waited longer than SLOW_AFTER_MS.
 * - screen: covers the viewport over a frosted surface (session checks)
 * - area: fills the page content below the app's own navigation
 * - inline: a small mark inside a section that is still loading
 * Blocking actions use the shared overlay (components/ui/loading-overlay).
 */
export function AppLoader({ placement = "screen", label = "Loading", className }: { placement?: Placement; label?: string; className?: string }) {
  const slow = useSlow(placement !== "inline");
  return (
    <div
      role="status"
      aria-live="polite"
      className={cn(
        "flex items-center justify-center",
        placement === "screen" && "fixed inset-0 z-[70] bg-white/75 backdrop-blur-[6px]",
        placement === "area" && "relative min-h-[60dvh] w-full",
        placement === "inline" && "py-6",
        className,
      )}
    >
      <BrandPulse priority={placement !== "inline"} className={placement === "inline" ? "w-8" : "w-14"} />
      <span className="sr-only">{slow ? SLOW_MESSAGE : label}</span>
      {slow && <SlowNote />}
    </div>
  );
}

/** The understated note beneath a centered logo; positioned so the logo never moves. */
export function SlowNote() {
  return (
    <p aria-hidden className="absolute left-1/2 top-[calc(50%+3rem)] -translate-x-1/2 animate-fade whitespace-nowrap text-[0.8125rem] text-ink-400">
      {SLOW_MESSAGE}
    </p>
  );
}

function useSlow(enabled: boolean) {
  const [slow, setSlow] = React.useState(false);
  React.useEffect(() => {
    if (!enabled) return;
    const timer = window.setTimeout(() => setSlow(true), SLOW_AFTER_MS);
    return () => window.clearTimeout(timer);
  }, [enabled]);
  return slow;
}
