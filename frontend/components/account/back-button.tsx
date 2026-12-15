"use client";

import { ChevronLeft } from "lucide-react";
import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import * as React from "react";

// The screens visited inside DeyPay during this page load, oldest first. A reload or a direct
// visit starts it again, so the back control falls back to the screen's parent instead of
// leaving the app or doing nothing.
const visited: string[] = [];

/** Records in-app navigation; the account shell calls it once. */
export function useTrackNavigation() {
  const pathname = usePathname();
  React.useEffect(() => {
    if (visited[visited.length - 1] === pathname) return;
    if (visited[visited.length - 2] === pathname) visited.pop();
    else visited.push(pathname);
  }, [pathname]);
}

/** Whether going back stays inside DeyPay. Exported for tests. */
export function canGoBack(): boolean {
  return visited.length > 1;
}

/**
 * The one back control of a screen: returns to the previous DeyPay screen, or to `fallback`
 * (the screen's parent) after a reload or a direct visit. It is a real link, so it works before
 * the page is interactive too.
 */
export function BackButton({ fallback }: { fallback: string }) {
  const router = useRouter();
  return (
    <Link
      href={fallback}
      aria-label="Back"
      onClick={event => {
        if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button !== 0) return;
        if (!canGoBack()) return;
        event.preventDefault();
        router.back();
      }}
      className="-ml-1.5 inline-flex size-10 shrink-0 items-center justify-center rounded-full text-ink-900 transition-colors hover:bg-paper-2 active:bg-paper-3"
    >
      <ChevronLeft aria-hidden className="size-6" strokeWidth={2.1} />
    </Link>
  );
}
