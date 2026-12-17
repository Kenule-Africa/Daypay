import type { Metadata } from "next";
import { Suspense } from "react";
import { ActivityList, ActivityUnavailable, HistorySkeleton } from "@/components/account/activity";
import { ActivityFilterForm } from "@/components/account/activity-filters";
import { PageHeader } from "@/components/account/page-header";
import { activityFilterQuery, activityFilters, activityPageQuery, hasFilters, type ActivityFilters } from "@/lib/experience";
import { loadActivity, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Transactions" };

type Search = Record<string, string | string[] | undefined>;

function one(value: string | string[] | undefined): string | undefined {
  return typeof value === "string" ? value : undefined;
}

/**
 * History. The session is checked before anything streams, so a signed-out
 * visit still redirects with its own status; only the list waits behind a
 * skeleton (no route-level loading file, DEC-057). Loading, unavailable and
 * empty each have their own state.
 */
export default async function ActivityPage({ searchParams }: { searchParams: Promise<Search> }) {
  await requireCustomer("/app/activity");
  const search = await searchParams;
  const filters = activityFilters({
    type: one(search.type),
    status: one(search.status),
    from: one(search.from),
    to: one(search.to),
    q: one(search.q),
    asset: one(search.asset),
  });
  const before = one(search.before);
  const beforeId = one(search.before_id);
  return (
    <>
      <PageHeader title="Transactions" back={{ href: "/app", label: "Wallet" }} />
      <ActivityFilterForm filters={filters} />
      <Suspense key={JSON.stringify([filters, before, beforeId])} fallback={<HistorySkeleton />}>
        <History filters={filters} before={before} beforeId={beforeId} />
      </Suspense>
    </>
  );
}

async function History({ filters, before, beforeId }: { filters: ActivityFilters; before?: string; beforeId?: string }) {
  const activity = await loadActivity(before, beforeId, 20, activityFilterQuery(filters));
  const filtered = hasFilters(filters);
  if (activity.state !== "ok") {
    return (
      <ActivityUnavailable
        title="Transactions aren't loading"
        text="Nothing is lost. We show nothing rather than an incomplete history. Please try again in a moment."
      />
    );
  }
  return (
    <ActivityList
      items={activity.items}
      next={activity.next}
      title={filtered ? "Matching transactions" : before ? "Older" : "Latest"}
      query={activityPageQuery(filters)}
      empty={
        filtered
          ? "Nothing matches these filters. Try a wider date range or clear the search."
          : before
            ? "No older transactions."
            : undefined
      }
    />
  );
}
