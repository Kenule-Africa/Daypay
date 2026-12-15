import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { PageHeader } from "@/components/account/page-header";
import { ActivityUnavailable } from "@/components/account/activity";
import { StatusPill } from "@/components/account/status-pill";
import { SupportReply } from "@/components/account/support";
import { supportCategoryLabel, supportStatus, when } from "@/lib/experience";
import { loadSupportCase, requireCustomer } from "@/lib/server/session";
import { cn } from "@/lib/utils";

export const metadata: Metadata = { title: "Support case" };

export default async function SupportCasePage({ params }: { params: Promise<{ caseId: string }> }) {
  const { caseId } = await params;
  await requireCustomer(`/app/support/${caseId}`);
  const result = await loadSupportCase(caseId);
  if (result.state === "not_found") notFound();
  const back = <PageHeader title="Support case" back={{ href: "/app/support" }} />;
  if (result.state !== "ok") {
    return (
      <>
        {back}
        <ActivityUnavailable title="We can't load this case right now" text="Please try again in a moment." />
      </>
    );
  }
  const item = result.item;
  const status = supportStatus[item.status] ?? supportStatus.open;
  return (
    <>
      {back}
      <div className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,1fr)_18rem] lg:gap-6">
        <section className="min-w-0 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
          <div className="flex flex-wrap items-start justify-between gap-3">
            <h2 className="min-w-0 break-words font-display text-lg font-semibold text-ink-950 sm:text-xl">{item.subject}</h2>
            <StatusPill label={status.label} tone={status.tone} />
          </div>
          <ol className="mt-6 grid gap-3" aria-label="Conversation">
            {(item.messages ?? []).map(message => (
              <li
                key={message.id}
                className={cn(
                  "max-w-[85%] rounded-panel p-4",
                  message.author === "customer" ? "justify-self-end bg-brand-50" : "justify-self-start bg-paper",
                )}
              >
                <p className="text-xs font-semibold text-ink-500">
                  {`${message.author === "customer" ? "You" : "DeyPay support"} · ${when(message.created_at)}`}
                </p>
                <p className="mt-1 whitespace-pre-wrap break-words text-sm leading-relaxed text-ink-900">
                  {message.body}
                </p>
              </li>
            ))}
          </ol>
          <div className="mt-6 border-t border-ink-900/[0.06] pt-5">
            <SupportReply supportCase={item} />
          </div>
        </section>
        <aside className="h-fit rounded-feature bg-surface p-5 text-sm shadow-soft">
          <dl className="grid grid-cols-1 gap-3">
            <div>
              <dt className="text-ink-500">Case</dt>
              <dd className="mt-0.5 font-mono font-medium text-ink-900">{item.reference}</dd>
            </div>
            <div>
              <dt className="text-ink-500">Topic</dt>
              <dd className="mt-0.5 font-medium text-ink-900">{supportCategoryLabel(item.category)}</dd>
            </div>
            <div>
              <dt className="text-ink-500">Transaction</dt>
              <dd className="mt-0.5 font-mono font-medium text-ink-900">{item.transaction_reference ?? "—"}</dd>
            </div>
            <div>
              <dt className="text-ink-500">Opened</dt>
              <dd className="mt-0.5 font-medium text-ink-900">{when(item.created_at)}</dd>
            </div>
          </dl>
          <p className="mt-4 text-xs leading-relaxed text-ink-500">
            Support can explain and investigate. Any correction to money follows DeyPay&apos;s reviewed processes, never
            this conversation alone.
          </p>
        </aside>
      </div>
    </>
  );
}
