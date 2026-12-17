"use client";

import { ArrowLeftRight, Bell, CheckCheck, LifeBuoy, ShieldCheck, Undo2 } from "lucide-react";
import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import * as React from "react";
import { Notice } from "@/components/ui/notice";
import { SYNC_EVENT } from "@/components/account/live-sync";
import { Spinner } from "@/components/ui/spinner";
import { describeFailure, request } from "@/lib/api";
import type { AppNotification } from "@/lib/contracts";
import { notificationHeadline, notificationHref, unreadBadge, when } from "@/lib/experience";
import { cn } from "@/lib/utils";

// How often a visible page asks for the unread count. There is no push
// channel; a hidden page never asks, and a page asks at once when shown again
// (DEC-057: was 30 s; halving it halves the worst-case delay of a pop-up).
const POLL_MS = 15_000;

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
    window.addEventListener(SYNC_EVENT, refreshWhenShown);
  }
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) {
      window.clearInterval(poller);
      document.removeEventListener("visibilitychange", refreshWhenShown);
      window.removeEventListener(SYNC_EVENT, refreshWhenShown);
    }
  };
}

/**
 * The unread count beside the account navigation. The server supplies it with
 * each account render; the page then asks every 15 seconds while visible and
 * when it becomes visible again, and at once when the live sync stream reports
 * a committed change (DEC-061). The same count drives the in-app toasts.
 * Without an answer it shows the plain bell.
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

const toneIcon: Record<AppNotification["tone"], string> = {
  positive: "bg-positive-soft text-positive",
  neutral: "bg-paper-2 text-ink-600",
  caution: "bg-caution-soft text-caution",
  danger: "bg-danger-soft text-danger",
};

const categoryIcon: Record<AppNotification["category"], typeof Bell> = {
  payment_activity: ArrowLeftRight,
  status_update: ShieldCheck,
  refund: Undo2,
  support: LifeBuoy,
};

const LAGOS = "Africa/Lagos";
const dayKey = (date: Date) => date.toLocaleDateString("en-CA", { timeZone: LAGOS });

/** "Today", "Yesterday" or "12 Dec 2026", in Lagos time like every DeyPay date. */
function dayLabel(value: string, now = new Date()): string {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return "Earlier";
  const yesterday = new Date(now.getTime() - 86_400_000);
  if (dayKey(date) === dayKey(now)) return "Today";
  if (dayKey(date) === dayKey(yesterday)) return "Yesterday";
  return date.toLocaleDateString("en-NG", { day: "numeric", month: "short", year: "numeric", timeZone: LAGOS });
}

function timeOf(value: string): string {
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? "" : date.toLocaleTimeString("en-NG", { hour: "numeric", minute: "2-digit", timeZone: LAGOS });
}

/** The notification history, grouped by day, with mark read and mark all read. */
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

  if (items.length === 0) {
    return (
      <section aria-label="Notifications" className="flex flex-col items-center px-6 py-16 text-center">
        <span className="inline-flex size-12 items-center justify-center rounded-full bg-paper-2 text-ink-400">
          <Bell aria-hidden className="size-5" />
        </span>
        <p className="mt-4 text-[0.9375rem] font-semibold text-ink-900">No notifications yet</p>
        <p className="mt-1 text-sm text-ink-500">Payments and account updates will appear here.</p>
      </section>
    );
  }

  const groups: { label: string; items: AppNotification[] }[] = [];
  for (const item of items) {
    const label = dayLabel(item.created_at);
    const last = groups.at(-1);
    if (last?.label === label) last.items.push(item);
    else groups.push({ label, items: [item] });
  }

  return (
    <section aria-label="Notifications" className="grid grid-cols-1 gap-5">
      <div className="flex min-h-9 items-center justify-between gap-3">
        <p className="text-sm text-ink-500" aria-live="polite">
          {remaining > 0 ? `${remaining} unread` : "All caught up"}
        </p>
        {remaining > 0 && (
          <button
            type="button"
            onClick={markAll}
            disabled={pending}
            className="-mr-2 inline-flex h-9 items-center gap-1.5 rounded-full px-3 text-sm font-medium text-brand-600 transition-colors hover:bg-brand-50 disabled:opacity-60"
          >
            {pending ? <Spinner /> : <CheckCheck aria-hidden className="size-4" />} Mark all read
          </button>
        )}
      </div>
      {error && <Notice tone="error">{error}</Notice>}
      {groups.map(group => (
        <div key={group.label} className="grid grid-cols-1 gap-2">
          <h2 className="px-1 text-xs font-semibold uppercase tracking-[0.1em] text-ink-400">{group.label}</h2>
          <ul className="grid grid-cols-1 overflow-hidden rounded-feature bg-surface shadow-soft">
            {group.items.map(item => {
              const href = notificationHref(item.link);
              const unseen = !isRead(item);
              const Icon = categoryIcon[item.category] ?? Bell;
              const content = (
                <>
                  <span className={cn("inline-flex size-9 shrink-0 items-center justify-center rounded-full", toneIcon[item.tone])}>
                    <Icon aria-hidden className="size-4" />
                  </span>
                  <span className="min-w-0 flex-1">
                    <span className="flex items-baseline gap-2">
                      <span className={cn("min-w-0 flex-1 truncate text-sm text-ink-900", unseen ? "font-semibold" : "font-medium")}>
                        {notificationHeadline(item)}
                      </span>
                      <time dateTime={item.created_at} title={when(item.created_at)} className="shrink-0 text-xs tabular-nums text-ink-400">
                        {timeOf(item.created_at)}
                      </time>
                    </span>
                    <span className="mt-0.5 line-clamp-2 block text-sm leading-snug text-ink-500">{item.body}</span>
                    {item.reference && <span className="mt-1 block truncate text-xs tabular-nums text-ink-400">{item.reference}</span>}
                  </span>
                  <span
                    aria-hidden
                    className={cn("mt-1.5 size-2 shrink-0 rounded-full", unseen ? "bg-brand-500" : "bg-transparent")}
                  />
                  {unseen && <span className="sr-only">Unread</span>}
                </>
              );
              const row = cn(
                "flex w-full gap-3 px-4 py-3.5 text-left transition-colors hover:bg-paper",
                unseen && "bg-brand-50/40",
              );
              return (
                <li key={item.id}>
                  {href ? (
                    <Link href={href} onClick={() => unseen && markOne(item.id)} className={row}>
                      {content}
                    </Link>
                  ) : (
                    <button type="button" onClick={() => unseen && markOne(item.id)} className={row}>
                      {content}
                    </button>
                  )}
                </li>
              );
            })}
          </ul>
        </div>
      ))}
    </section>
  );
}
