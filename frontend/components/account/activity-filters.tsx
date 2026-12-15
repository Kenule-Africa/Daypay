import { Search, X } from "lucide-react";
import Link from "next/link";
import {
  type ActivityFilters,
  activityStatusOptions,
  activityTypeOptions,
  hasFilters,
} from "@/lib/experience";
import { cn } from "@/lib/utils";

const control =
  "h-11 w-full min-w-0 rounded-control border border-ink-900/10 bg-surface px-3 text-sm text-ink-900 outline-none transition-colors focus:border-brand-500 focus:ring-2 focus:ring-brand-500/20";

/**
 * Search and filters for the activity history: a plain GET form, so it works
 * before any script loads and every filtered view has its own link. Phones
 * get two filters per row; desktops see them in one row.
 */
export function ActivityFilterForm({ filters }: { filters: ActivityFilters }) {
  const active = hasFilters(filters);
  const fields = (
    <div className="grid grid-cols-2 gap-3 lg:grid-cols-4">
      <label className="grid grid-cols-1 gap-1.5 text-sm font-medium text-ink-700">
        Type
        <select name="type" defaultValue={filters.type ?? ""} className={control}>
          <option value="">All types</option>
          {activityTypeOptions.map(option => (
            <option key={option.value} value={option.value}>
              {option.label}
            </option>
          ))}
        </select>
      </label>
      <label className="grid grid-cols-1 gap-1.5 text-sm font-medium text-ink-700">
        Status
        <select name="status" defaultValue={filters.status ?? ""} className={control}>
          <option value="">All statuses</option>
          {activityStatusOptions.map(option => (
            <option key={option.value} value={option.value}>
              {option.label}
            </option>
          ))}
        </select>
      </label>
      <label className="grid grid-cols-1 gap-1.5 text-sm font-medium text-ink-700">
        From
        <input type="date" name="from" defaultValue={filters.from ?? ""} className={control} />
      </label>
      <label className="grid grid-cols-1 gap-1.5 text-sm font-medium text-ink-700">
        To
        <input type="date" name="to" defaultValue={filters.to ?? ""} className={control} />
      </label>
    </div>
  );
  return (
    <form method="get" action="/app/activity" role="search" aria-label="Search activity" className="mb-6 grid gap-3">
      <div className="flex gap-2">
        <label className="relative min-w-0 flex-1">
          <span className="sr-only">Search by reference or name</span>
          <Search aria-hidden className="pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-ink-400" />
          <input
            type="search"
            name="q"
            defaultValue={filters.q ?? ""}
            maxLength={64}
            placeholder="Reference, username or bank"
            className={cn(control, "pl-9")}
          />
        </label>
        <button
          type="submit"
          className="inline-flex h-11 shrink-0 items-center justify-center rounded-control bg-ink-950 px-4 text-sm font-semibold text-white transition-colors hover:bg-ink-800"
        >
          Search
        </button>
      </div>
      {fields}
      {active && (
        <Link
          href="/app/activity"
          className="inline-flex w-fit items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline"
        >
          <X aria-hidden className="size-4" /> Clear search and filters
        </Link>
      )}
    </form>
  );
}
