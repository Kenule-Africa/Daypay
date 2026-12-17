import { ChevronDown, Search, SlidersHorizontal, X } from "lucide-react";
import Link from "next/link";
import {
  type ActivityFilters,
  activityPageQuery,
  activityStatusOptions,
  activityTypeOptions,
  hasFilters,
} from "@/lib/experience";
import { cn } from "@/lib/utils";

const control =
  "h-9 w-full min-w-0 rounded-control bg-paper-2 px-3 text-sm text-ink-900 outline-none transition-shadow focus:ring-2 focus:ring-brand-500/30";

/** Short chip names; the full names stay in the type list's labels. */
const CHIP: Record<string, string> = {
  deposit: "Deposits",
  withdrawal: "Withdrawals",
  sent: "Sent",
  received: "Received",
  onramp: "Add money",
  offramp: "Cash out",
  pay_anyone: "Bank payments",
  conversion: "Conversions",
};

function href(filters: ActivityFilters): string {
  const query = activityPageQuery(filters);
  return query ? `/app/activity?${query}` : "/app/activity";
}

/**
 * Search and filters for the history: a plain GET form, so it works before
 * any script loads and every filtered view has its own link. A slim search
 * bar, one-tap type chips that scroll sideways on phones, and a small
 * "Filters" panel (a native disclosure) for status and dates.
 */
export function ActivityFilterForm({ filters }: { filters: ActivityFilters }) {
  const active = hasFilters(filters);
  const extra = [filters.status, filters.from, filters.to].filter(Boolean).length;
  return (
    <form method="get" action="/app/activity" role="search" aria-label="Search activity" className="mb-5 grid gap-3">
      {filters.type && <input type="hidden" name="type" value={filters.type} />}
      {filters.asset && <input type="hidden" name="asset" value={filters.asset} />}
      <div className="flex items-center gap-2">
        <label className="relative min-w-0 flex-1">
          <span className="sr-only">Search by reference or name</span>
          <Search aria-hidden className="pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-ink-400" />
          <input
            type="search"
            name="q"
            defaultValue={filters.q ?? ""}
            maxLength={64}
            placeholder="Search reference, username or bank"
            className={cn(control, "h-10 rounded-full pl-9 pr-3")}
          />
        </label>
        <details className="group relative shrink-0">
          <summary
            className={cn(
              "inline-flex h-10 cursor-pointer list-none items-center gap-1.5 rounded-full px-3.5 text-sm font-medium transition-colors [&::-webkit-details-marker]:hidden",
              extra ? "bg-brand-50 text-brand-700" : "bg-paper-2 text-ink-800 hover:bg-paper-3",
            )}
          >
            <SlidersHorizontal aria-hidden className="size-4" />
            <span className="max-[359px]:sr-only">Filters</span>
            {extra > 0 && (
              <span className="inline-flex size-5 items-center justify-center rounded-full bg-brand-500 text-[0.6875rem] font-semibold text-white">
                {extra}
              </span>
            )}
            <ChevronDown aria-hidden className="size-3.5 transition-transform group-open:rotate-180" />
          </summary>
          <div className="absolute right-0 top-[calc(100%+0.5rem)] z-30 grid w-[min(20rem,calc(100vw-2rem))] gap-3 rounded-panel bg-surface p-4 shadow-soft ring-1 ring-ink-900/5">
            <label className="grid gap-1 text-xs font-medium text-ink-600">
              Status
              <select name="status" defaultValue={filters.status ?? ""} className={control}>
                <option value="">Any status</option>
                {activityStatusOptions.map(option => (
                  <option key={option.value} value={option.value}>
                    {option.label}
                  </option>
                ))}
              </select>
            </label>
            <div className="grid grid-cols-2 gap-2">
              <label className="grid gap-1 text-xs font-medium text-ink-600">
                From
                <input type="date" name="from" defaultValue={filters.from ?? ""} className={control} />
              </label>
              <label className="grid gap-1 text-xs font-medium text-ink-600">
                To
                <input type="date" name="to" defaultValue={filters.to ?? ""} className={control} />
              </label>
            </div>
            <button
              type="submit"
              className="inline-flex h-9 items-center justify-center rounded-control bg-ink-950 px-4 text-sm font-semibold text-white transition-colors hover:bg-ink-800"
            >
              Apply
            </button>
          </div>
        </details>
      </div>
      <nav aria-label="Transaction type" className="-mx-1 flex gap-1.5 overflow-x-auto px-1 pb-1 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
        {[{ value: undefined, label: "All" }, ...activityTypeOptions.map(o => ({ value: o.value, label: CHIP[o.value] ?? o.label }))].map(
          chip => {
            const selected = filters.type === chip.value;
            return (
              <Link
                key={chip.value ?? "all"}
                href={href({ ...filters, type: chip.value })}
                aria-current={selected ? "page" : undefined}
                className={cn(
                  "inline-flex h-8 shrink-0 items-center rounded-full px-3 text-[0.8125rem] font-medium transition-colors",
                  selected ? "bg-ink-950 text-white" : "bg-paper-2 text-ink-700 hover:bg-paper-3 hover:text-ink-900",
                )}
              >
                {chip.label}
              </Link>
            );
          },
        )}
      </nav>
      {active && (
        <Link href="/app/activity" className="inline-flex w-fit items-center gap-1 text-xs font-medium text-brand-600 hover:underline">
          <X aria-hidden className="size-3.5" /> Clear all
        </Link>
      )}
    </form>
  );
}
