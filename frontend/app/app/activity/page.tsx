import { ArrowDownLeft, ArrowUpRight } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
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
      <PageHeader
        eyebrow="Activity"
        title="All your activity"
        description="Deposits, withdrawals, transfers and NGN payments in one place, newest first. Only credited deposits and completed payments change your balance."
      />
      <div className="mb-6 flex flex-wrap gap-2">
        <Link
          href="/app/deposits"
          className="inline-flex h-11 items-center gap-2 rounded-control bg-paper-2 px-4 text-sm font-medium text-ink-800 hover:bg-paper-3"
        >
          <ArrowDownLeft aria-hidden className="size-4" /> Deposit
        </Link>
        <Link
          href="/app/withdraw"
          className="inline-flex h-11 items-center gap-2 rounded-control bg-paper-2 px-4 text-sm font-medium text-ink-800 hover:bg-paper-3"
        >
          <ArrowUpRight aria-hidden className="size-4" /> Withdraw
        </Link>
      </div>
      <ActivityFilterForm filters={filters} />
      {activity.state === "ok" ? (
        <ActivityList
          items={activity.items}
          next={activity.next}
          title={filtered ? "Matching activity" : "Activity"}
          query={activityPageQuery(filters)}
          empty={filtered ? "Nothing matches these filters. Try a wider date range or clear the search." : undefined}
        />
      ) : (
        <ActivityUnavailable
          title="We can't load your activity right now"
          text="Your history comes from DEYPAY's records, and they aren't responding. Nothing is shown rather than an incomplete history. Please try again in a moment."
        />
      )}
    </>
  );
}
