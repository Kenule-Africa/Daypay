"use client";

import { Clock } from "lucide-react";
import * as React from "react";
import { longClock } from "@/lib/live-quote";
import { cn } from "@/lib/utils";

/**
 * The bank transfer's own deadline from the payment order: a separate
 * lifecycle from the quote that priced it (DEC-057). Passing it never
 * changes the account details shown, and a late transfer is never assumed
 * impossible: it is recorded and followed up against the reference.
 */
export function FundingDeadline({ expiresAt }: { expiresAt: string | null }) {
  const [now, setNow] = React.useState<number | null>(null);
  React.useEffect(() => {
    setNow(Date.now());
    const tick = window.setInterval(() => setNow(Date.now()), 1000);
    const visible = () => setNow(Date.now());
    document.addEventListener("visibilitychange", visible);
    return () => {
      window.clearInterval(tick);
      document.removeEventListener("visibilitychange", visible);
    };
  }, []);
  const at = expiresAt ? Date.parse(expiresAt) : Number.NaN;
  if (Number.isNaN(at)) return <span className="text-ink-500">No deadline given</span>;
  const left = now === null ? null : Math.max(0, Math.ceil((at - now) / 1000));
  const lagosDay = (ms: number) => new Date(ms).toLocaleDateString("en-CA", { timeZone: "Africa/Lagos" });
  // the date is shown too whenever the deadline is not today in Lagos
  const time =
    now !== null && lagosDay(at) !== lagosDay(now)
      ? new Date(at).toLocaleString("en-NG", { dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Lagos" })
      : new Date(at).toLocaleTimeString("en-NG", { timeStyle: "short", timeZone: "Africa/Lagos" });
  return (
    <span className="inline-flex flex-wrap items-center gap-2" data-testid="funding-deadline">
      <span className="font-medium text-ink-900">By {time}</span>
      {left !== null && (
        <span
          role="timer"
          className={cn(
            "inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-xs font-semibold tabular-nums",
            left === 0 ? "bg-paper-2 text-ink-600" : left <= 300 ? "bg-caution-soft text-caution" : "bg-surface text-ink-600",
          )}
        >
          <Clock aria-hidden className="size-3" />
          {left === 0 ? "Time passed" : longClock(left)}
        </span>
      )}
    </span>
  );
}
