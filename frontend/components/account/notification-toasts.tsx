"use client";

import { ArrowDownLeft, BadgeCheck, CircleAlert, CircleCheck, Info, LifeBuoy, ShieldAlert, X } from "lucide-react";
import Link from "next/link";
import { usePathname } from "next/navigation";
import * as React from "react";
import { lowerUnread, subscribeUnread } from "@/components/account/notifications";
import { request } from "@/lib/api";
import type { AppNotification } from "@/lib/contracts";
import { notificationHeadline, notificationHref } from "@/lib/experience";
import { cn } from "@/lib/utils";

const SHOW_MS = 6500;
const MAX_TOASTS = 3;

// Screens where a banner could sit over a confirmation step; toasts wait until the customer leaves.
const QUIET = [
  "/app/payments/send",
  "/app/withdraw",
  "/app/convert",
  "/app/cash-out",
  "/app/pay-anyone",
  "/app/add-money",
  "/app/verification",
];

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

/**
 * In-app banners for notifications that arrive while DeyPay is open. Built only from the
 * notification API, so every banner reflects an event the backend has recorded. Whatever is
 * already unread when the account opens is history: it stays in the notification centre and is
 * never replayed as new, including after a reload. Banners never cover payment confirmation
 * screens: they wait until the customer leaves them.
 */
export function NotificationToasts() {
  const pathname = usePathname();
  const [toasts, setToasts] = React.useState<Shown[]>([]);
  const mark = React.useRef<string | null | undefined>(undefined);
  const seen = React.useRef(new Set<string>());
  const queue = React.useRef<Shown[]>([]);
  const quiet = QUIET.some(base => pathname === base || pathname.startsWith(`${base}/`));
  const quietRef = React.useRef(quiet);
  quietRef.current = quiet;

  const release = React.useCallback(() => {
    if (quietRef.current || queue.current.length === 0) return;
    const next = queue.current.splice(0, MAX_TOASTS);
    setToasts(current => [...next, ...current].slice(0, MAX_TOASTS));
  }, []);

  const check = React.useCallback(async () => {
    const result = await request<AppNotification[]>("/api/v1/notifications?limit=10&unread=true");
    if (!result.ok || !Array.isArray(result.data)) return;
    const items = result.data;
    const newest = items.reduce<string | null>((max, item) => (max === null || item.created_at > max ? item.created_at : max), null);
    if (mark.current === undefined) {
      // First look: everything already here is history.
      mark.current = newest;
      for (const item of items) seen.current.add(item.id);
      return;
    }
    const baseline = mark.current;
    const fresh = items
      .filter(item => !seen.current.has(item.id) && (baseline === null || item.created_at >= baseline))
      .sort((a, b) => b.created_at.localeCompare(a.created_at));
    for (const item of items) seen.current.add(item.id);
    if (newest && (mark.current === null || newest > mark.current)) mark.current = newest;
    if (fresh.length === 0) return;
    queue.current = [...fresh.map(item => ({ ...item, key: item.id })), ...queue.current].slice(0, MAX_TOASTS);
    release();
  }, [release]);

  // Set the baseline once, then look again whenever the shared unread count rises.
  React.useEffect(() => {
    void check();
    let last: number | null = null;
    return subscribeUnread(value => {
      if (value !== null && last !== null && value > last) void check();
      if (value !== null) last = value;
    });
  }, [check]);

  React.useEffect(() => {
    if (!quiet) release();
  }, [quiet, release]);

  const dismiss = React.useCallback((key: string) => setToasts(current => current.filter(item => item.key !== key)), []);

  if (toasts.length === 0) return null;
  return (
    <section
      aria-label="New notifications"
      className="pointer-events-none fixed inset-x-3 top-[max(0.75rem,env(safe-area-inset-top))] z-50 flex flex-col items-center gap-2 sm:inset-x-auto sm:right-5 sm:top-5 sm:w-[23rem] print:hidden"
    >
      {toasts.map(item => (
        <Toast key={item.key} item={item} onDismiss={dismiss} />
      ))}
    </section>
  );
}

function Toast({ item, onDismiss }: { item: Shown; onDismiss: (key: string) => void }) {
  const [paused, setPaused] = React.useState(false);
  const Icon = iconFor(item);
  const href = notificationHref(item.link);
  const headline = notificationHeadline(item);
  const important = item.tone === "danger" || item.tone === "caution";

  React.useEffect(() => {
    if (paused || important) return;
    const timer = window.setTimeout(() => onDismiss(item.key), SHOW_MS);
    return () => window.clearTimeout(timer);
  }, [paused, important, item.key, onDismiss]);

  const body = (
    <>
      <span className={cn("inline-flex size-10 shrink-0 items-center justify-center rounded-full", toneClass[item.tone])}>
        <Icon aria-hidden className="size-5" />
      </span>
      <span className="min-w-0 flex-1 pr-6">
        <span className="block font-display text-[0.9375rem] font-semibold text-ink-950">{headline}</span>
        <span className="mt-0.5 block text-sm leading-snug text-ink-600">{item.body}</span>
      </span>
    </>
  );

  return (
    <div
      role={important ? "alert" : "status"}
      onPointerEnter={() => setPaused(true)}
      onPointerLeave={() => setPaused(false)}
      onFocus={() => setPaused(true)}
      onBlur={() => setPaused(false)}
      className="pointer-events-auto relative w-full max-w-md animate-toast-in rounded-panel bg-surface/95 shadow-lift ring-1 ring-ink-900/5 backdrop-blur-xl"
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
          className="flex items-start gap-3 rounded-panel p-3.5"
        >
          {body}
        </Link>
      ) : (
        <div className="flex items-start gap-3 p-3.5">{body}</div>
      )}
      <button
        type="button"
        aria-label="Dismiss"
        onClick={() => onDismiss(item.key)}
        className="absolute right-2 top-2 inline-flex size-8 items-center justify-center rounded-full text-ink-400 transition-colors hover:bg-paper hover:text-ink-800"
      >
        <X aria-hidden className="size-4" />
      </button>
    </div>
  );
}
