import { ArrowRight, LifeBuoy } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { ActivityUnavailable } from "@/components/account/activity";
import { PageHeader } from "@/components/account/page-header";
import { StatusPill } from "@/components/account/status-pill";
import { supportCategoryLabel, supportStatus, when } from "@/lib/experience";
import { loadSupportCases, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Support" };

type Search = Record<string, string | string[] | undefined>;

function one(value: string | string[] | undefined): string | undefined {
  return typeof value === "string" ? value : undefined;
}

export default async function SupportPage({ searchParams }: { searchParams: Promise<Search> }) {
  await requireCustomer("/app/support");
  const search = await searchParams;
  const list = await loadSupportCases(one(search.before), one(search.before_id));
  return (
    <>
      <PageHeader
        eyebrow="Support"
        title="Help with your account"
        description="Open a case about a transaction or your account and follow the conversation here. Support never asks for your password, PIN or confirmation codes."
      />
      <div className="mb-6">
        <Link
          href="/app/support/new"
          className="inline-flex h-11 items-center gap-2 rounded-control bg-brand-500 px-5 text-[0.9375rem] font-medium text-white shadow-glow hover:bg-brand-600"
        >
          <LifeBuoy aria-hidden className="size-[1.125rem]" /> New case
        </Link>
      </div>
      {list.state !== "ok" ? (
        <ActivityUnavailable title="We can't load your cases right now" text="Your cases are safe. Please try again in a moment." />
      ) : (
        <section aria-label="Your support cases" className="rounded-feature bg-surface p-2 shadow-soft sm:p-3">
          {list.items.length === 0 ? (
            <p className="p-4 text-[0.9375rem] leading-relaxed text-ink-600">
              No cases yet. If something looks wrong with a transaction, open a case from its receipt or here.
            </p>
          ) : (
            <ul className="grid">
              {list.items.map(item => {
                const status = supportStatus[item.status] ?? supportStatus.open;
                return (
                  <li key={item.id}>
                    <Link
                      href={`/app/support/${item.id}`}
                      className="flex items-center gap-3 rounded-panel p-3 transition-colors hover:bg-paper sm:p-4"
                    >
                      <span className="min-w-0 flex-1">
                        <span className="block truncate font-medium text-ink-900">{item.subject}</span>
                        <span className="block truncate text-sm text-ink-500">
                          {`${supportCategoryLabel(item.category)} · ${item.reference} · Updated ${when(item.updated_at)}`}
                        </span>
                      </span>
                      <StatusPill label={status.label} tone={status.tone} />
                    </Link>
                  </li>
                );
              })}
            </ul>
          )}
          {list.next && (
            <div className="flex justify-center p-3">
              <Link
                href={`/app/support?${new URLSearchParams({ before: list.next.before, before_id: list.next.before_id }).toString()}`}
                className="inline-flex items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline"
              >
                Older cases <ArrowRight aria-hidden className="size-4" />
              </Link>
            </div>
          )}
        </section>
      )}
    </>
  );
}
