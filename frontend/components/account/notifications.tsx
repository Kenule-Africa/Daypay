"use client";

import { Bell, CheckCheck } from "lucide-react";
import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import * as React from "react";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { describeFailure, request } from "@/lib/api";
import type { AppNotification } from "@/lib/contracts";
import { notificationHeadline, notificationHref, unreadBadge, when } from "@/lib/experience";
import { cn } from "@/lib/utils";

const POLL_MS = 30_000;

// One unread count shared by every bell on the page (the desktop rail and the
// phone header), refreshed by a single poller while any bell is mounted.
let unreadCount: number | null = null;
const listeners = new Set<(value: number | null) => void>();
let poller: number | undefined;

function publishUnread(value: number | null) {
  unreadCount = value;
  for (const listener of listeners) listener(value);
}

/** The last known unread count, or null before the first reading. */
export function currentUnread(): number | null {
  return unreadCount;
}

/** Lowers the shared count after the customer reads notifications here. */
export function lowerUnread(by: number | "all") {
  if (by === "all") publishUnread(0);
  else if (unreadCount !== null) publishUnread(Math.max(0, unreadCount - by));
}

async function refreshUnread() {
  if (document.visibilityState !== "visible") return;
  try {
    const result = await request<{ unread: number }>("/api/v1/notifications/summary");
    if (result.ok && typeof result.data?.unread === "number") publishUnread(result.data.unread);
  } catch {
    // Keep the last known count.
  }
}

function refreshWhenShown() {
  if (document.visibilityState === "visible") void refreshUnread();
}

export function subscribeUnread(listener: (value: number | null) => void) {
  listeners.add(listener);
  if (listeners.size === 1) {
    poller = window.setInterval(refreshUnread, POLL_MS);
    document.addEventListener("visibilitychange", refreshWhenShown);
  }
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) {
      window.clearInterval(poller);
      document.removeEventListener("visibilitychange", refreshWhenShown);
    }
  };
}

/**
 * The unread count beside the account navigation. The server supplies it with
 * each account render; the page then asks every 30 seconds while visible and
 * when it becomes visible again. The same count drives the in-app toasts. There
 * is no socket or push channel. Without an answer it shows the plain bell.
 */
export function NotificationBell({
  initial,
  surface = "light",
  className,
}: {
  initial: number | null;
  surface?: "light" | "dark";
  className?: string;
}) {
  const pathname = usePathname();
  const [unread, setUnread] = React.useState<number | null>(unreadCount ?? initial);

  React.useEffect(() => subscribeUnread(setUnread), []);
  React.useEffect(() => {
    if (initial !== null) publishUnread(initial);
  }, [initial]);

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
    lowerUnread(1);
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
    lowerUnread("all");
    router.refresh();
  };

  const remaining = Math.max(0, unread - items.filter(item => !item.read_at && read[item.id]).length);

  return (
    <section aria-label="Notifications" className="rounded-feature bg-surface p-2 shadow-soft sm:p-3">
      <div className="flex min-h-12 flex-wrap items-center justify-between gap-2 px-3 py-1 sm:px-4">
        <p className="text-sm font-medium text-ink-500" aria-live="polite">
          {remaining > 0 ? `${remaining} unread` : "You're all caught up"}
        </p>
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
          Nothing here yet. Your money moves will show here.
        </p>
      ) : (
        <ul className="grid grid-cols-1">
          {items.map(item => {
            const href = notificationHref(item.link);
            const unseen = !isRead(item);
            const content = (
              <>
                <span aria-hidden className={cn("mt-2 size-2 shrink-0 rounded-full", unseen ? toneDot[item.tone] : "bg-transparent")} />
                <span className="min-w-0 flex-1">
                  <span className={cn("block text-[0.9375rem] text-ink-900", unseen ? "font-semibold" : "font-medium")}>
                    {notificationHeadline(item)}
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
