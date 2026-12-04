import { ArrowDownLeft, ArrowUpRight } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { ActivityList, ActivityUnavailable } from "@/components/account/activity";
import { PageHeader } from "@/components/account/page-header";
import { IconCredit } from "@/components/ui/token-icon";
import { loadActivity, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Activity" };

type Search = { before?: string | string[]; before_id?: string | string[] };

function one(value: string | string[] | undefined): string | undefined {
  return typeof value === "string" ? value : undefined;
}

export default async function ActivityPage({ searchParams }: { searchParams: Promise<Search> }) {
  await requireCustomer("/app/activity");
  const search = await searchParams;
  const activity = await loadActivity(one(search.before), one(search.before_id));
  return (
    <>
      <PageHeader
        eyebrow="Activity"
        title="All your activity"
        description="Deposits, withdrawals and DEYPAY transfers in one place, newest first. Only credited deposits and completed payments change your balance."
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
      {activity.state === "ok" ? (
        <>
          <ActivityList items={activity.items} next={activity.next} />
          <IconCredit className="mt-3 px-1" />
        </>
      ) : (
        <ActivityUnavailable
          title="We can't load your activity right now"
          text="Your history comes from DEYPAY's records, and they aren't responding. Nothing is shown rather than an incomplete history. Please try again in a moment."
        />
      )}
    </>
  );
}
