"use client";

import { Search } from "lucide-react";
import * as React from "react";
import { RecordTable, RecordView, defaultLinks, listRows, type LinkFor } from "@/components/admin/record-view";
import { Panel } from "@/components/admin/console-shell";
import { ResourceState, useAdminResource } from "@/components/admin/resource";
import { Button } from "@/components/ui/button";
import { inputClass } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { adminPath, adminRequest } from "@/lib/admin-api";
import { cn } from "@/lib/utils";

export type Filter =
  | { name: string; label: string; kind: "text"; placeholder?: string }
  | { name: string; label: string; kind: "select"; options: { value: string; label: string }[] }
  | { name: string; label: string; kind: "date" };

type Json = Parameters<typeof RecordTable>[0]["rows"][number];

/**
 * A filtered administrative list with keyset paging ("Load more" asks for
 * rows older than the last one shown). Other parts of the answer, such as
 * summaries, are shown beneath the list.
 */
export function ListScreen({
  path,
  filters = [],
  initial = {},
  timeKey = "created_at",
  cursor = "time",
  linkFor = defaultLinks,
  empty,
  title,
  description,
}: {
  path: string;
  filters?: Filter[];
  initial?: Record<string, string>;
  timeKey?: string;
  /** `time`: before + before_id; `sequence`: before_sequence; `none`. */
  cursor?: "time" | "sequence" | "time-only" | "none";
  linkFor?: LinkFor;
  empty?: string;
  title?: string;
  description?: React.ReactNode;
}) {
  const [draft, setDraft] = React.useState<Record<string, string>>(initial);
  const [query, setQuery] = React.useState<Record<string, string>>(initial);
  const { resource, reload } = useAdminResource<unknown>(adminPath(path, query));
  const [more, setMore] = React.useState<Json[]>([]);
  const [loadingMore, setLoadingMore] = React.useState(false);
  const [moreError, setMoreError] = React.useState<string | null>(null);
  const [exhausted, setExhausted] = React.useState(false);

  React.useEffect(() => {
    setMore([]);
    setExhausted(false);
    setMoreError(null);
  }, [query]);

  async function loadMore(rows: Json[]) {
    const last = rows[rows.length - 1] as Record<string, unknown> | undefined;
    if (!last) return;
    const page: Record<string, string> = { ...query };
    if (cursor === "sequence") page.before_sequence = String(last.posting_sequence ?? "");
    else {
      page.before = String(last[timeKey] ?? "");
      if (cursor === "time") page.before_id = String(last.id ?? "");
    }
    setLoadingMore(true);
    const result = await adminRequest<unknown>(adminPath(path, page));
    setLoadingMore(false);
    if (!result.ok) return setMoreError(result.message);
    const next = listRows(result.data);
    if (next.length === 0) setExhausted(true);
    setMore(current => [...current, ...next]);
  }

  return (
    <Panel title={title} description={description}>
      {filters.length > 0 && (
        <form
          className="mb-5 grid gap-3 sm:grid-cols-2 lg:grid-cols-4"
          onSubmit={event => {
            event.preventDefault();
            setQuery({ ...draft });
          }}
        >
          {filters.map(filter => (
            <label key={filter.name} className="grid gap-1.5 text-sm">
              <span className="font-medium text-ink-700">{filter.label}</span>
              {filter.kind === "select" ? (
                <select className={inputClass} value={draft[filter.name] ?? ""} onChange={e => setDraft({ ...draft, [filter.name]: e.target.value })}>
                  <option value="">Any</option>
                  {filter.options.map(o => (
                    <option key={o.value} value={o.value}>
                      {o.label}
                    </option>
                  ))}
                </select>
              ) : (
                <input
                  className={inputClass}
                  type={filter.kind === "date" ? "date" : "search"}
                  placeholder={filter.kind === "text" ? filter.placeholder : undefined}
                  value={draft[filter.name] ?? ""}
                  onChange={e => setDraft({ ...draft, [filter.name]: e.target.value })}
                />
              )}
            </label>
          ))}
          <div className="flex items-end">
            <Button type="submit" variant="ink" className="w-full sm:w-fit">
              <Search aria-hidden /> Apply
            </Button>
          </div>
        </form>
      )}
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const primary = listRows(data);
          const rows = [...primary, ...more];
          const rest =
            data && typeof data === "object" && !Array.isArray(data)
              ? Object.fromEntries(
                  Object.entries(data as Record<string, Json>).filter(
                    ([key, value]) => value !== primary && !["limit", "kind", "section"].includes(key),
                  ),
                )
              : {};
          const limit = Number((data as { limit?: number } | null)?.limit ?? 50);
          return (
            <div className="grid gap-5">
              <RecordTable rows={rows} linkFor={linkFor} empty={empty} />
              {cursor !== "none" && rows.length >= limit && !exhausted && (
                <Button variant="quiet" className={cn("w-full sm:w-fit")} loading={loadingMore} onClick={() => loadMore(rows)}>
                  Load more
                </Button>
              )}
              {moreError && <Notice tone="error">{moreError}</Notice>}
              {Object.keys(rest).length > 0 && <RecordView value={rest as Json} linkFor={linkFor} depth={1} />}
            </div>
          );
        }}
      </ResourceState>
    </Panel>
  );
}
