"use client";

import Link from "next/link";
import * as React from "react";
import { explorerUrl, formatMinor, formatTime, humanize, isAsset, isChainValue, middleTruncate, shortId, statusLabel, tokenUnits } from "@/lib/admin-format";
import { cn } from "@/lib/utils";

type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
type JsonObject = { [key: string]: Json };

const isObject = (value: unknown): value is JsonObject =>
  !!value && typeof value === "object" && !Array.isArray(value);

/** Renders one field. Amounts use their own row's asset; never another row's. */
function Cell({ name, value, row, linkFor }: { name: string; value: Json; row: JsonObject; linkFor?: LinkFor }) {
  if (value === null || value === undefined || value === "") return <span className="text-ink-400">—</span>;
  if (name.endsWith("_minor")) {
    const sibling = row[name.replace(/_minor$/, "_asset")];
    const asset = isAsset(row.asset) ? row.asset : isAsset(sibling) ? sibling : null;
    return <span className="tabular-nums">{formatMinor(value as string, asset)}</span>;
  }
  // Base units read as token units, exactly (DEC-061): 1010247 at 6 decimals is 1.010247.
  if (name.endsWith("base_units") && typeof value === "string" && typeof row.token_decimals === "number") {
    const units = tokenUnits(value, row.token_decimals);
    const symbol = isAsset(row.asset) ? row.asset.symbol : typeof row.asset === "string" ? row.asset : "";
    if (units) {
      return (
        <span className="tabular-nums" title={`${value} base units`}>
          {units} {symbol}
        </span>
      );
    }
  }
  // Long hashes and addresses never stretch a table: both ends stay visible, the explorer is one click.
  if (typeof value === "string" && isChainValue(value) && (/hash|address|recipient|sender|receiver|token|contract/.test(name))) {
    const network = typeof row.network_code === "string" ? row.network_code : isObject(row.network) ? row.network.code : (row.network ?? row.chain);
    const href = explorerUrl(network, value, /hash/.test(name) ? "tx" : "address");
    const text = middleTruncate(value);
    return href ? (
      <a href={href} target="_blank" rel="noopener noreferrer" title={value} className="whitespace-nowrap font-mono text-[0.8125rem] text-brand-700 underline-offset-4 hover:underline">
        {text}
      </a>
    ) : (
      <span title={value} className="whitespace-nowrap font-mono text-[0.8125rem] text-ink-700">
        {text}
      </span>
    );
  }
  if (isAsset(value)) return <span className="font-medium">{value.symbol}</span>;
  if (typeof value === "boolean") return <span>{value ? "Yes" : "No"}</span>;
  if (name.endsWith("_at") || name === "at" || name === "since") return <span className="whitespace-nowrap">{formatTime(value)}</span>;
  if (typeof value === "string" && /^[A-Z][A-Z0-9_]{2,}$/.test(value) && (name === "status" || name.endsWith("_status") || name === "stage")) {
    return <StatusTag value={value} />;
  }
  if (typeof value === "string" && /^[0-9a-f-]{36}$/i.test(value)) {
    const href = linkFor?.(name, value, row);
    return href ? (
      <Link href={href} className="font-mono text-[0.8125rem] text-brand-700 underline-offset-4 hover:underline" title={value}>
        {shortId(value)}
      </Link>
    ) : (
      <span className="font-mono text-[0.8125rem] text-ink-600" title={value}>
        {shortId(value)}
      </span>
    );
  }
  if (Array.isArray(value)) {
    if (value.every(v => typeof v !== "object" || v === null)) return <span className="[overflow-wrap:anywhere]">{value.join(", ") || "—"}</span>;
    return <span className="text-ink-500">{value.length} entries</span>;
  }
  if (isObject(value)) {
    return (
      <span className="text-ink-600">
        {Object.entries(value)
          .slice(0, 4)
          .map(([k, v]) => `${humanize(k)}: ${typeof v === "object" ? "…" : String(v)}`)
          .join(" · ")}
      </span>
    );
  }
  return <span className="[overflow-wrap:anywhere]">{String(value)}</span>;
}

const STATUS_TONES: Record<string, string> = {
  COMPLETED: "bg-positive-soft text-positive",
  CREDITED: "bg-positive-soft text-positive",
  APPROVED: "bg-positive-soft text-positive",
  EXECUTED: "bg-positive-soft text-positive",
  ACTIVE: "bg-positive-soft text-positive",
  RESOLVED: "bg-positive-soft text-positive",
  MATCHED: "bg-positive-soft text-positive",
  FAILED: "bg-danger-soft text-danger",
  DECLINED: "bg-danger-soft text-danger",
  REJECTED: "bg-danger-soft text-danger",
  SUSPENDED: "bg-danger-soft text-danger",
  DEAD_LETTER: "bg-danger-soft text-danger",
  MISMATCHED: "bg-danger-soft text-danger",
};

export function StatusTag({ value }: { value: string }) {
  const tone =
    STATUS_TONES[value] ??
    (/REVIEW|PENDING|OPEN|QUEUED|UNCERTAIN|OVERDUE|EXPIRED|UNKNOWN/.test(value)
      ? "bg-caution-soft text-caution"
      : "bg-paper-2 text-ink-700");
  return <span className={cn("inline-flex max-w-full rounded-full px-2.5 py-0.5 text-xs font-medium [overflow-wrap:anywhere]", tone)}>{statusLabel(value)}</span>;
}

export type LinkFor = (field: string, value: string, row: JsonObject) => string | undefined;

const HIDDEN = new Set(["precision"]);

/** Rows as a table on wide screens and as stacked records on phones. */
export function RecordTable({
  rows,
  linkFor,
  columns,
  empty = "Nothing to show.",
}: {
  rows: Json[];
  linkFor?: LinkFor;
  columns?: string[];
  empty?: string;
}) {
  const objects = rows.filter(isObject);
  if (objects.length === 0) return <p className="rounded-panel bg-paper-2 px-4 py-6 text-center text-sm text-ink-500">{empty}</p>;
  const keys =
    columns ??
    Array.from(
      objects.slice(0, 25).reduce((set, row) => {
        Object.keys(row).forEach(k => !HIDDEN.has(k) && set.add(k));
        return set;
      }, new Set<string>()),
    ).slice(0, 9);
  return (
    <>
      <div className="hidden overflow-x-auto md:block">
        <table className="w-full min-w-[40rem] text-left text-sm">
          <thead>
            <tr className="text-xs uppercase tracking-wide text-ink-500">
              {keys.map(key => (
                <th key={key} scope="col" className="px-3 pb-2 font-medium">
                  {humanize(key)}
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {objects.map((row, index) => (
              <tr key={String(row.id ?? index)} className="odd:bg-paper-2/60">
                {keys.map(key => (
                  <td key={key} className="px-3 py-2.5 align-top text-ink-800 first:rounded-l-control last:rounded-r-control">
                    <Cell name={key} value={row[key] ?? null} row={row} linkFor={linkFor} />
                  </td>
                ))}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <ul className="grid gap-2 md:hidden">
        {objects.map((row, index) => (
          <li key={String(row.id ?? index)} className="rounded-panel bg-paper-2/70 p-4">
            <dl className="grid grid-cols-[minmax(0,40%)_minmax(0,1fr)] gap-x-3 gap-y-1.5 text-sm [overflow-wrap:anywhere]">
              {keys.map(key => (
                <React.Fragment key={key}>
                  <dt className="text-ink-500">{humanize(key)}</dt>
                  <dd className="min-w-0 text-ink-800">
                    <Cell name={key} value={row[key] ?? null} row={row} linkFor={linkFor} />
                  </dd>
                </React.Fragment>
              ))}
            </dl>
          </li>
        ))}
      </ul>
    </>
  );
}

/** An object: scalar fields as a definition grid, arrays as tables, objects as sub-sections. */
export function RecordView({ value, linkFor, depth = 0 }: { value: Json; linkFor?: LinkFor; depth?: number }) {
  if (Array.isArray(value)) return <RecordTable rows={value} linkFor={linkFor} />;
  if (!isObject(value)) return <Cell name="value" value={value} row={{}} />;
  const scalars = Object.entries(value).filter(([, v]) => !Array.isArray(v) && (!isObject(v) || isAsset(v)));
  const nested = Object.entries(value).filter(([, v]) => Array.isArray(v) || (isObject(v) && !isAsset(v)));
  const Heading = depth === 0 ? "h2" : "h3";
  return (
    <div className="grid gap-6">
      {scalars.length > 0 && (
        <dl className="grid gap-x-6 gap-y-3 [overflow-wrap:anywhere] sm:grid-cols-2 xl:grid-cols-3">
          {scalars.map(([key, v]) => (
            <div key={key} className="min-w-0">
              <dt className="text-xs uppercase tracking-wide text-ink-500">{humanize(key)}</dt>
              <dd className="mt-1 text-[0.9375rem] text-ink-900">
                <Cell name={key} value={v} row={value} linkFor={linkFor} />
              </dd>
            </div>
          ))}
        </dl>
      )}
      {nested.map(([key, v]) => (
        <section key={key} className={cn(depth === 0 && "rounded-panel bg-paper-2/50 p-4 sm:p-5")}>
          <Heading className="mb-3 font-display text-base font-semibold text-ink-900">{humanize(key)}</Heading>
          {depth > 2 ? (
            <pre className="overflow-x-auto rounded-control bg-paper-2 p-3 text-xs">{JSON.stringify(v, null, 2)}</pre>
          ) : (
            <RecordView value={v} linkFor={linkFor} depth={depth + 1} />
          )}
        </section>
      ))}
    </div>
  );
}

/** The arrays an administrative list answer may carry. */
export function listRows(data: unknown): Json[] {
  if (Array.isArray(data)) return data as Json[];
  if (isObject(data)) {
    for (const key of ["rows", "items", "customers", "transactions", "deliveries", "entries", "events", "cases", "journals", "requests", "reviews"]) {
      if (Array.isArray(data[key])) return data[key] as Json[];
    }
  }
  return [];
}

/** Cursor for the next page: the last row's time and id. */
export function nextCursor(rows: Json[], timeKey = "created_at"): { before: string; before_id: string } | null {
  const last = rows[rows.length - 1];
  if (!isObject(last) || typeof last.id !== "string" || typeof last[timeKey] !== "string") return null;
  return { before: last[timeKey] as string, before_id: last.id };
}

export const defaultLinks: LinkFor = (field, value) => {
  if (field === "customer_id" || field === "user_id" || field === "owner_id") return `/admin/customers/${value}`;
  if (field === "transaction_id") return `/admin/transactions/${value}`;
  if (field === "journal_id") return `/admin/ledger/journals/${value}`;
  return undefined;
};
