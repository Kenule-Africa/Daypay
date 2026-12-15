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
        title="Notifications"
        action={
          <Link
            href="/app/preferences#notifications"
            aria-label="Notification settings"
            title="Notification settings"
            className="-mr-1.5 inline-flex size-10 items-center justify-center rounded-full text-ink-700 transition-colors hover:bg-paper-2 hover:text-ink-900"
          >
            <Settings2 aria-hidden className="size-5" />
          </Link>
        }
      />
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
          title="Notifications aren't loading"
          text="Nothing is lost. Please try again in a moment."
        />
      )}
    </>
  );
}
