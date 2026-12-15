import type { Metadata } from "next";
import { ActivityList, ActivityUnavailable } from "@/components/account/activity";
import { ActivityFilterForm } from "@/components/account/activity-filters";
import { PageHeader } from "@/components/account/page-header";
import { activityFilterQuery, activityFilters, activityPageQuery, hasFilters } from "@/lib/experience";
import { loadActivity, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Activity" };

type Search = Record<string, string | string[] | undefined>;

function one(value: string | string[] | undefined): string | undefined {
  return typeof value === "string" ? value : undefined;
}

export default async function ActivityPage({ searchParams }: { searchParams: Promise<Search> }) {
  await requireCustomer("/app/activity");
  const search = await searchParams;
  const filters = activityFilters({
    type: one(search.type),
    status: one(search.status),
    from: one(search.from),
    to: one(search.to),
    q: one(search.q),
  });
  const activity = await loadActivity(one(search.before), one(search.before_id), 20, activityFilterQuery(filters));
  const filtered = hasFilters(filters);
  return (
    <>
      <PageHeader title="Transactions" back={{ href: "/app", label: "Wallet" }} />
      <ActivityFilterForm filters={filters} />
      {activity.state === "ok" ? (
        <ActivityList
          items={activity.items}
          next={activity.next}
          title={filtered ? "Matching transactions" : "Latest"}
          query={activityPageQuery(filters)}
          empty={filtered ? "Nothing matches these filters. Try a wider date range or clear the search." : undefined}
        />
      ) : (
        <ActivityUnavailable
          title="Transactions aren't loading"
          text="Nothing is lost. We show nothing rather than an incomplete history. Please try again in a moment."
        />
      )}
    </>
  );
}
