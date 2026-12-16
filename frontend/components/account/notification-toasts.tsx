"use client";

import { ArrowDownLeft, BadgeCheck, CircleAlert, CircleCheck, Info, LifeBuoy, ShieldAlert, X } from "lucide-react";
import { BRAND } from "@/components/brand/logo-assets";
import Link from "next/link";
import * as React from "react";
import { currentUnread, lowerUnread, subscribeUnread } from "@/components/account/notifications";
import { request } from "@/lib/api";
import type { AppNotification } from "@/lib/contracts";
import { notificationHeadline, notificationHref } from "@/lib/experience";
import { cn } from "@/lib/utils";

/** Every pop-up leaves on its own after this long; the notification centre keeps it. */
const SHOW_MS = 3000;
/** At most this many pop-ups are on screen; later arrivals wait their turn. */
const MAX_VISIBLE = 3;
/** The notification list's page size, and so the most arrivals one fetch can name. */
const FETCH_LIMIT = 10;

function iconFor(item: AppNotification) {
  const type = item.type.toUpperCase();
  if (item.category === "support") return LifeBuoy;
  if (type.startsWith("KYC_APPROVED")) return BadgeCheck;
  if (type.startsWith("PASSWORD") || type.startsWith("SIGN_IN") || type.startsWith("SESSION") || type.startsWith("RESET")) return ShieldAlert;
  if (item.tone === "danger") return CircleAlert;
  if (type === "PAYMENT_RECEIVED" || type === "DEPOSIT_CREDITED") return ArrowDownLeft;
  if (item.tone === "positive") return CircleCheck;
  return Info;
}

const toneClass: Record<AppNotification["tone"], string> = {
  positive: "bg-positive-soft text-positive",
  neutral: "bg-brand-50 text-brand-600",
  caution: "bg-caution-soft text-caution",
  danger: "bg-danger-soft text-danger",
};

type Shown = AppNotification & { key: string };

const CLAIMED_KEY = "deypay:toasted";
const CLAIMED_LIMIT = 100;

/**
 * Of `ids`, the ones this tab may show: another open DeyPay tab may have
 * shown them already. Tabs take turns through a Web Lock and remember shown
 * ids in local storage, so one arrival makes one pop-up, not one per tab.
 * Without storage or locks each tab simply shows its own.
 */
async function claim(ids: string[]): Promise<string[]> {
  const take = () => {
    try {
      const raw = window.localStorage.getItem(CLAIMED_KEY);
      const shown: string[] = raw ? (JSON.parse(raw) as string[]) : [];
      const known = new Set(Array.isArray(shown) ? shown : []);
      const mine = ids.filter(id => !known.has(id));
      if (mine.length > 0) {
        window.localStorage.setItem(CLAIMED_KEY, JSON.stringify([...known, ...mine].slice(-CLAIMED_LIMIT)));
      }
      return mine;
    } catch {
      return ids;
    }
  };
  try {
    if (typeof navigator !== "undefined" && navigator.locks) {
      return await navigator.locks.request("deypay-toasts", take);
    }
  } catch {
    // Fall through: show them here.
  }
  return take();
}

/**
 * In-app pop-ups for notifications that arrive while DeyPay is open, on every signed-in screen,
 * including during a payment. Built only from the notification API, so every pop-up reflects an
 * event the backend has recorded. Whatever is already unread when the account opens is history:
 * it stays in the notification centre and is never replayed as new, including after a reload.
 * Pop-ups never block the page: each leaves after SHOW_MS or when dismissed, arrivals beyond
 * MAX_VISIBLE wait in a first-in, first-out queue, and dismissing one never marks it read, so the
 * notification centre still holds it.
 */
export function NotificationToasts() {
  const [queue, setQueue] = React.useState<Shown[]>([]);
  const seen = React.useRef(new Set<string>());
  // How many notifications arrived (the unread count rose) and have not been fetched yet.
  const arrived = React.useRef(0);

  // Nothing is fetched until the shared unread count rises, so opening the app never replays
  // history. On a rise of n, the n newest unread items are the new ones.
  const flush = React.useCallback(async () => {
    if (arrived.current === 0) return;
    const count = Math.min(arrived.current, FETCH_LIMIT);
    arrived.current = 0;
    const result = await request<AppNotification[]>(`/api/v1/notifications?limit=${FETCH_LIMIT}&unread=true`);
    if (!result.ok || !Array.isArray(result.data)) return;
    const fresh = [...result.data]
      .sort((a, b) => b.created_at.localeCompare(a.created_at))
      .slice(0, count)
      .filter(item => !seen.current.has(item.id))
      .reverse();
    for (const item of fresh) seen.current.add(item.id);
    if (fresh.length === 0) return;
    const mine = new Set(await claim(fresh.map(item => item.id)));
    const shown = fresh.filter(item => mine.has(item.id));
    if (shown.length === 0) return;
    // Oldest first, behind anything already waiting.
    setQueue(current => [...current, ...shown.map(item => ({ ...item, key: item.id }))]);
  }, []);

  React.useEffect(() => {
    let last: number | null = currentUnread();
    return subscribeUnread(value => {
      if (value !== null && last !== null && value > last) {
        arrived.current += value - last;
        void flush();
      }
      if (value !== null) last = value;
    });
  }, [flush]);

  const dismiss = React.useCallback((key: string) => setQueue(current => current.filter(item => item.key !== key)), []);

  if (queue.length === 0) return null;
  return (
    <section
      aria-label="New notifications"
      className="pointer-events-none fixed inset-x-3 top-[max(0.75rem,env(safe-area-inset-top))] z-50 flex flex-col items-center gap-2 sm:inset-x-auto sm:right-5 sm:top-5 sm:w-[23rem] print:hidden"
    >
      {queue.slice(0, MAX_VISIBLE).map(item => (
        <Toast key={item.key} item={item} onDismiss={dismiss} />
      ))}
    </section>
  );
}

/**
 * One compact pop-up: the DeyPay tile, a one-line title and at most two lines
 * of message. Tapping it opens the related screen; its tone icon tells good
 * news from a warning at a glance.
 */
function Toast({ item, onDismiss }: { item: Shown; onDismiss: (key: string) => void }) {
  const Icon = iconFor(item);
  const href = notificationHref(item.link);
  const headline = notificationHeadline(item);
  const important = item.tone === "danger" || item.tone === "caution";

  // The clock starts when the pop-up appears, so a queued one gets its full time on screen.
  React.useEffect(() => {
    const timer = window.setTimeout(() => onDismiss(item.key), SHOW_MS);
    return () => window.clearTimeout(timer);
  }, [item.key, onDismiss]);

  const body = (
    <>
      <span className="relative inline-flex size-10 shrink-0 items-center justify-center rounded-[0.8rem] bg-brand-50">
        {/* eslint-disable-next-line @next/next/no-img-element -- a fixed, pre-sized local asset */}
        <img src={BRAND.mark.src} width={BRAND.mark.width} height={BRAND.mark.height} alt="" aria-hidden className="h-5 w-auto" />
        <span
          aria-hidden
          className={cn("absolute -bottom-1 -right-1 inline-flex size-[1.125rem] items-center justify-center rounded-full ring-2 ring-surface", toneClass[item.tone])}
        >
          <Icon className="size-2.5" strokeWidth={2.4} />
        </span>
      </span>
      <span className="min-w-0 flex-1 pr-5">
        <span className="block truncate text-[0.9375rem] font-semibold leading-snug text-ink-950">{headline}</span>
        <span className="mt-0.5 line-clamp-2 text-[0.8125rem] leading-snug text-ink-600">{item.body}</span>
      </span>
    </>
  );

  return (
    <div
      role={important ? "alert" : "status"}
      className="pointer-events-auto relative w-full max-w-md animate-toast-in rounded-[1.25rem] bg-surface/96 shadow-lift backdrop-blur-xl"
    >
      {href ? (
        <Link
          href={href}
          onClick={() => {
            if (!item.read_at) {
              lowerUnread(1);
              void request(`/api/v1/notifications/${item.id}/read`, { method: "POST" });
            }
            onDismiss(item.key);
          }}
          className="flex items-center gap-3 rounded-[1.25rem] px-3.5 py-3"
        >
          {body}
        </Link>
      ) : (
        <div className="flex items-center gap-3 px-3.5 py-3">{body}</div>
      )}
      <button
        type="button"
        aria-label="Dismiss"
        onClick={() => onDismiss(item.key)}
        className="absolute right-1.5 top-1.5 inline-flex size-7 items-center justify-center rounded-full text-ink-400 transition-colors hover:bg-paper hover:text-ink-800"
      >
        <X aria-hidden className="size-3.5" />
      </button>
    </div>
  );
}
