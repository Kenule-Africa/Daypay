"use client";

import { Bell, CheckCheck } from "lucide-react";
import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import * as React from "react";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { describeFailure, request } from "@/lib/api";
import type { AppNotification } from "@/lib/contracts";
import { notificationHref, unreadBadge, when } from "@/lib/experience";
import { cn } from "@/lib/utils";

const POLL_MS = 60_000;

/**
 * The unread count beside the account navigation. It asks once on load, on
 * each page change and every minute while the page is visible; there is no
 * socket or push channel. Without an answer it shows the plain bell.
 */
export function NotificationBell({ surface = "light", className }: { surface?: "light" | "dark"; className?: string }) {
  const pathname = usePathname();
  const [unread, setUnread] = React.useState<number | null>(null);

  React.useEffect(() => {
    let stopped = false;
    const controller = new AbortController();
    const load = async () => {
      if (document.visibilityState !== "visible") return;
      try {
        const result = await request<{ unread: number }>("/api/v1/notifications/summary", { signal: controller.signal });
        if (!stopped && result.ok && typeof result.data?.unread === "number") setUnread(result.data.unread);
      } catch {
        // Aborted on navigation.
      }
    };
    load();
    const timer = window.setInterval(load, POLL_MS);
    const onVisible = () => load();
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      stopped = true;
      controller.abort();
      window.clearInterval(timer);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [pathname]);

  const badge = unreadBadge(unread ?? 0);
  return (
    <Link
      href="/app/notifications"
      aria-label={badge ? `Notifications, ${badge} unread` : "Notifications"}
      aria-current={pathname === "/app/notifications" ? "page" : undefined}
      className={cn(
        "relative inline-flex size-10 items-center justify-center rounded-full transition-colors",
        surface === "dark" ? "text-ink-300 hover:bg-white/10 hover:text-white" : "text-ink-700 hover:bg-paper-2",
        className,
      )}
    >
      <Bell aria-hidden className="size-5" />
      {badge && (
        <span
          aria-hidden
          className="absolute -right-0.5 -top-0.5 inline-flex min-w-5 items-center justify-center rounded-full bg-brand-600 px-1 text-[0.6875rem] font-semibold leading-5 text-white ring-2 ring-paper"
        >
          {badge}
        </span>
      )}
    </Link>
  );
}

const toneDot: Record<AppNotification["tone"], string> = {
  positive: "bg-positive",
  neutral: "bg-ink-400",
  caution: "bg-caution",
  danger: "bg-danger",
};

/** The notification history with mark read and mark all read. */
export function NotificationList({ items, unread }: { items: AppNotification[]; unread: number }) {
  const router = useRouter();
  const [read, setRead] = React.useState<Record<string, boolean>>({});
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  const isRead = (item: AppNotification) => Boolean(item.read_at) || read[item.id];

  const markOne = (id: string) => {
    setRead(current => ({ ...current, [id]: true }));
    void request(`/api/v1/notifications/${id}/read`, { method: "POST" });
  };

  const markAll = async () => {
    setPending(true);
    setError(null);
    const result = await request("/api/v1/notifications/read-all", { method: "POST" });
    setPending(false);
    if (!result.ok) {
      setError(describeFailure(result, "Notifications"));
      return;
    }
    setRead(Object.fromEntries(items.map(item => [item.id, true])));
    router.refresh();
  };

  const remaining = Math.max(0, unread - items.filter(item => !item.read_at && read[item.id]).length);

  return (
    <section aria-labelledby="notifications-title" className="rounded-feature bg-surface p-2 shadow-soft sm:p-3">
      <div className="flex flex-wrap items-center justify-between gap-2 px-3 pb-2 pt-3 sm:px-4">
        <h2 id="notifications-title" className="font-display text-lg font-semibold text-ink-900">
          {remaining > 0 ? `${remaining} unread` : "All caught up"}
        </h2>
        {remaining > 0 && (
          <button
            type="button"
            onClick={markAll}
            disabled={pending}
            className="inline-flex h-10 items-center gap-2 rounded-control px-3 text-sm font-medium text-brand-600 hover:bg-brand-50 disabled:opacity-60"
          >
            {pending ? <Spinner /> : <CheckCheck aria-hidden className="size-4" />} Mark all as read
          </button>
        )}
      </div>
      {error && (
        <Notice tone="error" className="mx-3 mb-2">
          {error}
        </Notice>
      )}
      {items.length === 0 ? (
        <p className="px-3 pb-4 pt-1 text-[0.9375rem] leading-relaxed text-ink-600 sm:px-4">
          No notifications yet. Completed payments, credited deposits, refunds and replies from support appear here.
        </p>
      ) : (
        <ul className="grid">
          {items.map(item => {
            const href = notificationHref(item.link);
            const unseen = !isRead(item);
            const content = (
              <>
                <span aria-hidden className={cn("mt-2 size-2 shrink-0 rounded-full", unseen ? toneDot[item.tone] : "bg-transparent")} />
                <span className="min-w-0 flex-1">
                  <span className={cn("block text-[0.9375rem] text-ink-900", unseen ? "font-semibold" : "font-medium")}>
                    {item.title}
                  </span>
                  <span className="mt-0.5 block text-sm leading-relaxed text-ink-600">{item.body}</span>
                  <span className="mt-1 block text-xs text-ink-500">
                    {when(item.created_at)}
                    {item.reference ? ` · ${item.reference}` : ""}
                  </span>
                </span>
                {unseen && <span className="sr-only">Unread</span>}
              </>
            );
            return (
              <li key={item.id}>
                {href ? (
                  <Link
                    href={href}
                    onClick={() => unseen && markOne(item.id)}
                    className="flex gap-3 rounded-panel p-3 transition-colors hover:bg-paper sm:p-4"
                  >
                    {content}
                  </Link>
                ) : (
                  <button
                    type="button"
                    onClick={() => unseen && markOne(item.id)}
                    className="flex w-full gap-3 rounded-panel p-3 text-left transition-colors hover:bg-paper sm:p-4"
                  >
                    {content}
                  </button>
                )}
              </li>
            );
          })}
        </ul>
      )}
    </section>
  );
}
