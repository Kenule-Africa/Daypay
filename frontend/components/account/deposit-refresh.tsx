"use client";

import { RefreshCw } from "lucide-react";
import { useRouter } from "next/navigation";
import * as React from "react";

/**
 * Re-renders the page from the server, at a bounded pace, while something is
 * still in progress: an address being prepared or a deposit being confirmed.
 * It pauses while the tab is hidden, stops after `limit` refreshes and on
 * unmount, and never changes a balance itself. If the session ended in the
 * meantime, the server sends the customer to sign in.
 */
export function DepositRefresh({
  active,
  intervalMs = 20_000,
  limit = 30,
}: {
  active: boolean;
  intervalMs?: number;
  limit?: number;
}) {
  const router = useRouter();
  const [stopped, setStopped] = React.useState(false);

  React.useEffect(() => {
    if (!active) return;
    let refreshes = 0;
    const timer = window.setInterval(() => {
      if (document.visibilityState !== "visible") return;
      refreshes += 1;
      router.refresh();
      if (refreshes >= limit) {
        window.clearInterval(timer);
        setStopped(true);
      }
    }, intervalMs);
    return () => window.clearInterval(timer);
  }, [active, intervalMs, limit, router]);

  if (!active) return null;
  return (
    <p className="inline-flex items-center gap-1.5 text-xs text-ink-500">
      <RefreshCw aria-hidden className="size-3.5" />
      {stopped ? "Refresh the page for the latest status." : "This page updates automatically."}
    </p>
  );
}
