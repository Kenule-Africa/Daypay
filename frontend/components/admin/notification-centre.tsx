"use client";

import { Bell, CheckCheck, ChevronRight, RotateCw } from "lucide-react";
import Link from "next/link";
import { useParams, useRouter } from "next/navigation";
import * as React from "react";
import { AdminPage, Panel } from "@/components/admin/console-shell";
import { ResourceState, useAdminResource } from "@/components/admin/resource";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { AppLoader } from "@/components/brand/app-loader";
import { adminPath, adminRequest, isUuid } from "@/lib/admin-api";
import {
  CATEGORIES,
  PRIORITIES,
  badgeCount,
  healthLabel,
  healthTone,
  inboxQuery,
  infrastructureEvidence,
  notificationHref,
  priorityLabel,
  priorityTone,
  relativeTime,
  reportSections,
  stateLabel,
  type AdminNotification,
  type InboxFilters,
  type NotificationPage,
  type NotificationSummary,
} from "@/lib/admin-alerts";
import { formatTime } from "@/lib/admin-format";
import { cn } from "@/lib/utils";

const SUMMARY_PATH = "/api/v1/admin/inbox/summary";
const POLL_MS = 60_000;

function PriorityBadge({ priority }: { priority: string }) {
  return (
    <span className={cn("inline-flex shrink-0 rounded-full px-2 py-0.5 text-[0.6875rem] font-semibold", priorityTone(priority))}>
      {priorityLabel(priority)}
    </span>
  );
}

function markRead(id: string) {
  return adminRequest(`/api/v1/admin/inbox/${id}/read`, { method: "POST", json: {} });
}

/** One notification: title, body, priority, category, age and state. */
function NotificationRow({
  item,
  compact,
  onOpen,
  onRead,
}: {
  item: AdminNotification;
  compact?: boolean;
  onOpen: (item: AdminNotification) => void;
  onRead?: (item: AdminNotification) => void;
}) {
  const unread = item.read_at === null;
  const state = stateLabel(item);
  return (
    <li className={cn("group relative flex gap-3 rounded-panel transition-colors", compact ? "px-3 py-2.5" : "p-4", unread ? "bg-brand-50/60" : "hover:bg-paper-2/60")}>
      <span
        aria-hidden
        className={cn("mt-1.5 size-2 shrink-0 rounded-full", unread ? (item.priority === "CRITICAL" ? "bg-danger" : "bg-brand-500") : "bg-transparent")}
      />
      <div className="min-w-0 flex-1">
        <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
          <PriorityBadge priority={item.priority} />
          <span className="text-xs text-ink-500">{item.category_label}</span>
          {state && <span className={cn("text-xs", state === "Resolved" ? "text-positive" : "text-ink-500")}>· {state}</span>}
        </div>
        <button
          type="button"
          onClick={() => onOpen(item)}
          className={cn(
            "mt-1 block w-full text-left text-ink-900 after:absolute after:inset-0 after:rounded-panel focus-visible:outline-none focus-visible:after:ring-2 focus-visible:after:ring-brand-500",
            compact ? "text-sm" : "text-[0.9375rem]",
            unread ? "font-semibold" : "font-medium",
          )}
        >
          {item.title}
        </button>
        <p className={cn("mt-0.5 text-ink-600", compact ? "line-clamp-2 text-xs leading-relaxed" : "text-sm leading-relaxed")}>{item.body}</p>
        <p className="mt-1 text-xs text-ink-400">
          <time dateTime={item.created_at} title={formatTime(item.created_at)}>
            {relativeTime(item.created_at)}
          </time>
          {item.reference && <span> · Ref {item.reference}</span>}
        </p>
      </div>
      {!compact && unread && onRead && (
        <Button size="sm" variant="ghost" className="relative z-10 shrink-0 self-start" onClick={() => onRead(item)}>
          Mark read
        </Button>
      )}
    </li>
  );
}

/**
 * The console's bell: unread count and the most recent notifications. It
 * polls the summary once a minute while the page is visible.
 */
export function NotificationBell({ tone = "light" }: { tone?: "light" | "dark" }) {
  const router = useRouter();
  const [summary, setSummary] = React.useState<NotificationSummary | null>(null);
  const [failed, setFailed] = React.useState(false);
  const [open, setOpen] = React.useState(false);
  const [marking, setMarking] = React.useState(false);
  const root = React.useRef<HTMLDivElement>(null);
  const panelId = React.useId();

  const load = React.useCallback(async () => {
    const result = await adminRequest<NotificationSummary>(SUMMARY_PATH);
    if (result.ok) {
      setSummary(result.data);
      setFailed(false);
    } else {
      setFailed(true);
    }
  }, []);

  React.useEffect(() => {
    load();
    const timer = window.setInterval(() => {
      if (document.visibilityState === "visible") load();
    }, POLL_MS);
    const onVisible = () => document.visibilityState === "visible" && load();
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      window.clearInterval(timer);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [load]);

  React.useEffect(() => {
    if (!open) return;
    load();
    const onKey = (event: KeyboardEvent) => event.key === "Escape" && setOpen(false);
    const onPointer = (event: PointerEvent) => {
      if (root.current && !root.current.contains(event.target as Node)) setOpen(false);
    };
    document.addEventListener("keydown", onKey);
    document.addEventListener("pointerdown", onPointer);
    return () => {
      document.removeEventListener("keydown", onKey);
      document.removeEventListener("pointerdown", onPointer);
    };
  }, [open, load]);

  async function openItem(item: AdminNotification) {
    setOpen(false);
    if (item.read_at === null) await markRead(item.id);
    load();
    router.push(notificationHref(item));
  }

  async function readAll() {
    setMarking(true);
    await adminRequest("/api/v1/admin/inbox/read-all", { method: "POST", json: {} });
    setMarking(false);
    load();
  }

  const badge = badgeCount(summary?.unread ?? 0);
  const urgent = (summary?.unread_attention ?? 0) > 0;
  const label = badge ? `Notifications, ${summary?.unread} unread` : "Notifications";

  return (
    <div ref={root} className="relative">
      <button
        type="button"
        aria-label={label}
        aria-expanded={open}
        aria-controls={panelId}
        onClick={() => setOpen(v => !v)}
        className={cn(
          "relative inline-flex size-10 items-center justify-center rounded-control transition-colors",
          tone === "dark" ? "text-ink-300 hover:bg-white/10 hover:text-white" : "text-ink-700 hover:bg-ink-900/5 hover:text-ink-900",
        )}
      >
        <Bell aria-hidden className="size-5" />
        {badge && (
          <span
            className={cn(
              "absolute right-1 top-1 inline-flex h-[1.125rem] min-w-[1.125rem] items-center justify-center rounded-full px-1 text-[0.625rem] font-semibold leading-none text-white ring-2",
              urgent ? "bg-danger" : "bg-brand-500",
              tone === "dark" ? "ring-ink-950" : "ring-paper",
            )}
          >
            {badge}
          </span>
        )}
      </button>
      {open && (
        <div
          id={panelId}
          role="dialog"
          aria-label="Recent notifications"
          className="fixed inset-x-3 top-[3.75rem] z-40 flex max-h-[min(34rem,calc(100dvh-5rem))] flex-col overflow-hidden rounded-feature bg-surface text-ink-900 shadow-pop sm:absolute sm:inset-x-auto sm:right-0 sm:top-full sm:mt-2 sm:w-[24rem]"
        >
          <div className="flex items-center justify-between gap-3 px-4 pb-2 pt-4">
            <h2 className="font-display text-base font-semibold">Notifications</h2>
            {badge && (
              <Button size="sm" variant="ghost" loading={marking} onClick={readAll}>
                <CheckCheck aria-hidden /> Mark all read
              </Button>
            )}
          </div>
          <div className="min-h-0 flex-1 overflow-y-auto px-1.5 pb-1.5">
            {summary === null && !failed ? (
              <AppLoader placement="inline" label="Loading" className="py-8" />
            ) : failed && summary === null ? (
              <div className="grid gap-2 px-3 py-6 text-sm text-ink-600">
                <p>Notifications could not be loaded.</p>
                <Button size="sm" variant="quiet" className="w-fit" onClick={load}>
                  <RotateCw aria-hidden /> Try again
                </Button>
              </div>
            ) : summary && summary.recent.length === 0 ? (
              <p className="px-3 py-8 text-center text-sm text-ink-500">You have no notifications.</p>
            ) : (
              <ul className="grid gap-1">
                {summary?.recent.map(item => (
                  <NotificationRow key={item.id} item={item} compact onOpen={openItem} />
                ))}
              </ul>
            )}
          </div>
          <Link
            href="/admin/inbox"
            onClick={() => setOpen(false)}
            className="flex items-center justify-center gap-1 border-t border-ink-900/[0.06] px-4 py-3 text-sm font-medium text-brand-700 hover:bg-paper-2/60"
          >
            View all notifications <ChevronRight aria-hidden className="size-4" />
          </Link>
        </div>
      )}
    </div>
  );
}

function FilterSelect({
  label,
  value,
  onChange,
  options,
}: {
  label: string;
  value: string;
  onChange: (value: string) => void;
  options: { value: string; label: string }[];
}) {
  const id = React.useId();
  return (
    <div className="flex min-w-0 items-center">
      <label htmlFor={id} className="sr-only">
        {label}
      </label>
      <select
        id={id}
        value={value}
        onChange={e => onChange(e.target.value)}
        className="h-9 min-w-0 rounded-full bg-surface pl-3.5 pr-8 text-sm text-ink-800 shadow-[inset_0_0_0_1px_rgb(18_16_25/0.1)] outline-none focus-visible:shadow-[inset_0_0_0_2px_var(--color-brand-500)]"
      >
        <option value="">{label}: all</option>
        {options.map(option => (
          <option key={option.value} value={option.value}>
            {option.label}
          </option>
        ))}
      </select>
    </div>
  );
}

/** The full notification history with filters, paging and read state. */
export function Inbox() {
  const router = useRouter();
  const [filters, setFilters] = React.useState<InboxFilters>({ unread: false, category: "", priority: "" });
  const [items, setItems] = React.useState<AdminNotification[] | null>(null);
  const [next, setNext] = React.useState<NotificationPage["next"]>(null);
  const [unread, setUnread] = React.useState(0);
  const [error, setError] = React.useState<string | null>(null);
  const [loadingMore, setLoadingMore] = React.useState(false);
  const [marking, setMarking] = React.useState(false);
  const [version, setVersion] = React.useState(0);

  React.useEffect(() => {
    const controller = new AbortController();
    setItems(null);
    setError(null);
    adminRequest<NotificationPage>(adminPath("/inbox", inboxQuery(filters)), { signal: controller.signal })
      .then(result => {
        if (!result.ok) return setError(result.message);
        setItems(result.data.items);
        setNext(result.data.next);
        setUnread(result.data.unread);
      })
      .catch(() => undefined);
    return () => controller.abort();
  }, [filters, version]);

  async function more() {
    if (!next) return;
    setLoadingMore(true);
    const result = await adminRequest<NotificationPage>(adminPath("/inbox", inboxQuery(filters, next)));
    setLoadingMore(false);
    if (!result.ok) return setError(result.message);
    setItems(current => [...(current ?? []), ...result.data.items]);
    setNext(result.data.next);
    setUnread(result.data.unread);
  }

  const markLocal = (id: string) =>
    setItems(current => current?.map(item => (item.id === id ? { ...item, read_at: item.read_at ?? new Date().toISOString() } : item)) ?? null);

  async function read(item: AdminNotification) {
    const result = await markRead(item.id);
    if (!result.ok) return setError(result.message);
    markLocal(item.id);
    setUnread(u => Math.max(0, u - 1));
  }

  async function open(item: AdminNotification) {
    if (item.read_at === null) await read(item);
    router.push(notificationHref(item));
  }

  async function readAll() {
    setMarking(true);
    const result = await adminRequest("/api/v1/admin/inbox/read-all", { method: "POST", json: {} });
    setMarking(false);
    if (!result.ok) return setError(result.message);
    setVersion(v => v + 1);
  }

  const filtered = filters.unread || filters.category || filters.priority;

  return (
    <AdminPage
      title="Notifications"
      description="Alerts for work your roles can act on, recovery notices, daily reminders and weekly health reports. Emails link back here; nothing can be approved from an email."
      actions={
        unread > 0 ? (
          <Button variant="quiet" size="sm" loading={marking} onClick={readAll}>
            <CheckCheck aria-hidden /> Mark all as read
          </Button>
        ) : undefined
      }
    >
      <div className="flex flex-wrap items-center gap-2">
        <div role="group" aria-label="Show" className="inline-flex rounded-full bg-paper-2 p-0.5">
          {[
            { value: false, label: "All" },
            { value: true, label: `Unread${unread > 0 ? ` (${unread > 99 ? "99+" : unread})` : ""}` },
          ].map(option => (
            <button
              key={String(option.value)}
              type="button"
              aria-pressed={filters.unread === option.value}
              onClick={() => setFilters(f => ({ ...f, unread: option.value }))}
              className={cn(
                "h-8 rounded-full px-3.5 text-sm font-medium transition-colors",
                filters.unread === option.value ? "bg-surface text-ink-900 shadow-soft" : "text-ink-600 hover:text-ink-900",
              )}
            >
              {option.label}
            </button>
          ))}
        </div>
        <FilterSelect label="Priority" value={filters.priority} onChange={priority => setFilters(f => ({ ...f, priority }))} options={PRIORITIES} />
        <FilterSelect label="Category" value={filters.category} onChange={category => setFilters(f => ({ ...f, category }))} options={CATEGORIES} />
        {filtered && (
          <button type="button" onClick={() => setFilters({ unread: false, category: "", priority: "" })} className="h-9 px-2 text-sm font-medium text-brand-700 hover:underline">
            Clear
          </button>
        )}
      </div>

      <Panel className="p-2 sm:p-3">
        {error && (
          <div className="grid gap-3 p-3">
            <Notice tone="error" title="Could not load notifications">
              {error}
            </Notice>
            <Button variant="quiet" size="sm" className="w-fit" onClick={() => setVersion(v => v + 1)}>
              <RotateCw aria-hidden /> Try again
            </Button>
          </div>
        )}
        {!error && items === null && <AppLoader placement="inline" label="Loading" className="py-10" />}
        {!error && items !== null && items.length === 0 && (
          <div className="grid justify-items-center gap-2 px-4 py-12 text-center">
            <span className="inline-flex size-11 items-center justify-center rounded-full bg-paper-2 text-ink-500">
              <Bell aria-hidden className="size-5" />
            </span>
            <p className="font-medium text-ink-900">{filtered ? "No notifications match these filters" : "No notifications yet"}</p>
            <p className="max-w-sm text-sm text-ink-500">
              {filtered ? "Try a different filter." : "Alerts appear here when something needs your roles' attention."}
            </p>
          </div>
        )}
        {items !== null && items.length > 0 && (
          <ul className="grid gap-1">
            {items.map(item => (
              <NotificationRow key={item.id} item={item} onOpen={open} onRead={read} />
            ))}
          </ul>
        )}
        {next && items && (
          <div className="flex justify-center p-3">
            <Button variant="quiet" size="sm" loading={loadingMore} onClick={more}>
              Show older
            </Button>
          </div>
        )}
      </Panel>
    </AdminPage>
  );
}

type Report = {
  id: string;
  kind: string;
  scheduled_for: string;
  generated_at: string;
  recipients: number;
  content: Record<string, unknown>;
};

/** A weekly health report, rendered from its stored evidence. */
export function HealthReport() {
  const params = useParams<{ id: string }>();
  const id = isUuid(params.id) ? params.id : null;
  const { resource, reload } = useAdminResource<Report>(id ? `/api/v1/admin/reports/${id}` : null);
  if (!id) {
    return (
      <AdminPage title="Health report">
        <Notice tone="error">This report link is not valid.</Notice>
      </AdminPage>
    );
  }
  return (
    <ResourceState resource={resource} reload={reload}>
      {report => {
        const content = report.content ?? {};
        const status = typeof content.status === "string" ? content.status : "UNKNOWN";
        const period = (content.period ?? {}) as { from?: string; to?: string };
        const issues = Array.isArray(content.issues) ? (content.issues as { title: string; priority: string; link: string; since: string }[]) : [];
        return (
          <AdminPage
            title="Weekly health report"
            description={
              <>
                {period.from ?? "—"} to {period.to ?? "—"}. Generated {formatTime(report.generated_at)} for {report.recipients} recipient
                {report.recipients === 1 ? "" : "s"}.
              </>
            }
          >
            <Panel>
              <div className="flex flex-wrap items-center gap-3">
                <span className={cn("inline-flex rounded-full px-3 py-1 text-sm font-semibold", healthTone(status))}>{healthLabel(status)}</span>
                <p className="text-[0.9375rem] text-ink-700">{String(content.status_note ?? "")}</p>
              </div>
              <p className="mt-3 text-xs leading-relaxed text-ink-500">
                Built only from records DeyPay keeps. Items the application cannot observe (availability probes, RPC, backups, certificates) are
                reported as Unknown. Internal monitoring cannot detect every complete outage; use the independent uptime monitor described in the
                production runbook.
              </p>
            </Panel>

            {issues.length > 0 && (
              <Panel title="Open issues">
                <ul className="grid gap-2">
                  {issues.map((issue, index) => (
                    <li key={index} className="flex flex-wrap items-center justify-between gap-2 rounded-panel bg-paper-2/60 p-3">
                      <div className="min-w-0">
                        <div className="flex items-center gap-2">
                          <PriorityBadge priority={issue.priority} />
                          <span className="text-sm font-medium text-ink-900">{issue.title}</span>
                        </div>
                        <p className="mt-0.5 text-xs text-ink-500">Since {issue.since}</p>
                      </div>
                      <Link href={notificationHref({ link: issue.link, report_id: null })} className="text-sm font-medium text-brand-700 hover:underline">
                        Open
                      </Link>
                    </li>
                  ))}
                </ul>
              </Panel>
            )}

            <div className="grid gap-6 xl:grid-cols-3">
              {reportSections(content).map(section => (
                <Panel key={section.heading} title={section.heading}>
                  <dl className="grid gap-0">
                    {section.rows.map(([label, value]) => (
                      <div key={label} className="flex items-baseline justify-between gap-4 border-b border-ink-900/[0.05] py-2 last:border-0">
                        <dt className="text-sm text-ink-600">{label}</dt>
                        <dd className="text-right text-sm font-medium text-ink-900 [overflow-wrap:anywhere]">{value}</dd>
                      </div>
                    ))}
                  </dl>
                </Panel>
              ))}
            </div>

            <Panel title="Evidence" description="What each infrastructure status is based on.">
              <ul className="grid gap-2 sm:grid-cols-2">
                {infrastructureEvidence(content).map(item => (
                  <li key={item.label} className="rounded-panel bg-paper-2/60 p-3">
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-sm font-medium text-ink-900">{item.label}</span>
                      <span className={cn("rounded-full px-2 py-0.5 text-[0.6875rem] font-semibold", healthTone(item.status))}>{healthLabel(item.status)}</span>
                    </div>
                    {item.evidence && <p className="mt-1 text-xs leading-relaxed text-ink-500">{item.evidence}</p>}
                  </li>
                ))}
              </ul>
            </Panel>
          </AdminPage>
        );
      }}
    </ResourceState>
  );
}
