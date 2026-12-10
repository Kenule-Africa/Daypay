import { ArrowRight, Settings2 } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { ActivityUnavailable } from "@/components/account/activity";
import { NotificationList } from "@/components/account/notifications";
import { PageHeader } from "@/components/account/page-header";
import { loadNotifications, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Notifications" };

type Search = Record<string, string | string[] | undefined>;

function one(value: string | string[] | undefined): string | undefined {
  return typeof value === "string" ? value : undefined;
}

export default async function NotificationsPage({ searchParams }: { searchParams: Promise<Search> }) {
  await requireCustomer("/app/notifications");
  const search = await searchParams;
  const list = await loadNotifications(one(search.before), one(search.before_id));
  return (
    <>
      <PageHeader
        eyebrow="Notifications"
        title="Notifications"
        description="Updates about your money and your support cases, newest first. A notification never replaces the receipt: open it for the full record."
      />
      <div className="mb-6">
        <Link
          href="/app/preferences#notifications"
          className="inline-flex h-11 items-center gap-2 rounded-control bg-paper-2 px-4 text-sm font-medium text-ink-800 hover:bg-paper-3"
        >
          <Settings2 aria-hidden className="size-4" /> Email preferences
        </Link>
      </div>
      {list.state === "ok" ? (
        <>
          <NotificationList items={list.items} unread={list.unread ?? 0} />
          {list.next && (
            <div className="flex justify-center p-3">
              <Link
                href={`/app/notifications?${new URLSearchParams({ before: list.next.before, before_id: list.next.before_id }).toString()}`}
                className="inline-flex items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline"
              >
                Older notifications <ArrowRight aria-hidden className="size-4" />
              </Link>
            </div>
          )}
        </>
      ) : (
        <ActivityUnavailable
          title="We can't load your notifications right now"
          text="Nothing is lost: notifications are kept with your account. Please try again in a moment."
        />
      )}
    </>
  );
}
