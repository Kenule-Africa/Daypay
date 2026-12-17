"use client";

import { useParams } from "next/navigation";
import Link from "next/link";
import * as React from "react";
import { ActionForm, type ActionField } from "@/components/admin/action-form";
import { AdminPage, Panel, useCan } from "@/components/admin/console-shell";
import { ListScreen } from "@/components/admin/list-screen";
import { RecordTable, RecordView, StatusTag, defaultLinks, type LinkFor } from "@/components/admin/record-view";
import { ResourceState, useAdminResource } from "@/components/admin/resource";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { adminPath, isUuid } from "@/lib/admin-api";
import { formatMinor, formatTime, humanize, isAsset, observedHolding, type RevenueRoute } from "@/lib/admin-format";
import { cn } from "@/lib/utils";

type Dict = Record<string, unknown>;
const options = (values: string[]) => values.map(value => ({ value, label: humanize(value.toLowerCase()) }));

const transactionLinks: LinkFor = (field, value, row) =>
  field === "id" && !("chart_code" in row) ? `/admin/transactions/${value}` : defaultLinks(field, value, row);

function Invalid({ what }: { what: string }) {
  return <Notice tone="error">This {what} link is not valid.</Notice>;
}

function Tabs<T extends string>({ value, onChange, items }: { value: T; onChange: (v: T) => void; items: { value: T; label: string }[] }) {
  return (
    <div role="tablist" className="flex gap-1 overflow-x-auto rounded-control bg-paper-2 p-1">
      {items.map(item => (
        <button
          key={item.value}
          role="tab"
          type="button"
          aria-selected={value === item.value}
          onClick={() => onChange(item.value)}
          className={cn(
            "h-9 shrink-0 rounded-[0.6rem] px-3.5 text-sm font-medium transition-colors",
            value === item.value ? "bg-surface text-ink-900 shadow-soft" : "text-ink-600 hover:text-ink-900",
          )}
        >
          {item.label}
        </button>
      ))}
    </div>
  );
}

/* ------------------------------------------------------------ transactions */

function csvCell(value: unknown): string {
  const text =
    value === null || value === undefined
      ? ""
      : isAsset(value)
        ? (value.symbol ?? "")
        : typeof value === "object"
          ? JSON.stringify(value)
          : String(value);
  // Neutralise spreadsheet formulas and quote every cell.
  const safe = /^[=+\-@\t\r]/.test(text) ? `'${text}` : text;
  return `"${safe.replace(/"/g, '""')}"`;
}

function downloadCsv(rows: Dict[], name: string) {
  const columns = new Set<string>();
  for (const row of rows) for (const key of Object.keys(row)) columns.add(key);
  const keys = Array.from(columns);
  const lines = [keys.map(csvCell).join(","), ...rows.map(row => keys.map(k => csvCell(row[k])).join(","))];
  const url = URL.createObjectURL(new Blob([lines.join("\r\n")], { type: "text/csv;charset=utf-8" }));
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = name;
  anchor.click();
  URL.revokeObjectURL(url);
}

export function Transactions() {
  const canExport = useCan("TRANSACTION_EXPORT");
  const [exported, setExported] = React.useState<Dict | null>(null);
  return (
    <AdminPage title="Transactions" description="Every customer transaction. Amounts show in their own asset; nothing here is combined across currencies.">
      <ListScreen
        path="/transactions"
        linkFor={transactionLinks}
        filters={[
          { name: "q", label: "Reference or hash", kind: "text", placeholder: "Reference, hash or ID" },
          { name: "type", label: "Type", kind: "text", placeholder: "e.g. DEPOSIT" },
          { name: "status", label: "Status", kind: "text", placeholder: "e.g. COMPLETED" },
          { name: "customer", label: "Customer ID", kind: "text" },
        ]}
        empty="No transactions match."
      />
      {canExport && (
        <Panel title="Export" description="Up to 5,000 transactions in the period. The export and your reason are recorded in the audit log.">
          <ActionForm
            path="/api/v1/admin/transactions/export"
            fields={[
              { name: "from", label: "From", kind: "datetime", required: true },
              { name: "to", label: "To", kind: "datetime", required: true },
              { name: "type", label: "Type (optional)", kind: "text" },
              { name: "reason", label: "Reason", kind: "reason" },
            ]}
            submit="Prepare export"
            tone="ink"
            onDone={data => setExported(data as Dict)}
          />
          {exported && Array.isArray(exported.rows) && (
            <div className="mt-4 flex flex-wrap items-center gap-3">
              <Button variant="soft" onClick={() => downloadCsv(exported.rows as Dict[], "deypay-transactions.csv")}>
                Download CSV ({String(exported.count)} rows)
              </Button>
              {exported.truncated === true && <Notice tone="warning">Truncated at 5,000 rows. Narrow the period.</Notice>}
            </div>
          )}
        </Panel>
      )}
    </AdminPage>
  );
}

export function TransactionDetail() {
  const { id } = useParams<{ id: string }>();
  const valid = isUuid(id);
  const { resource, reload } = useAdminResource<Dict>(valid ? `/api/v1/admin/transactions/${id}` : null);
  if (!valid) return <Invalid what="transaction" />;
  return (
    <AdminPage title="Transaction">
      <ResourceState resource={resource} reload={reload}>
        {data => (
          <Panel>
            <RecordView value={data as never} linkFor={defaultLinks} />
          </Panel>
        )}
      </ResourceState>
    </AdminPage>
  );
}

/* ------------------------------------------------------------ operations */

const KINDS = [
  { value: "DEPOSIT", label: "Deposits" },
  { value: "WITHDRAWAL", label: "Withdrawals" },
  { value: "PAYMENT_ORDER", label: "Payment orders" },
  { value: "REFUND", label: "Refunds" },
] as const;

export function Operations() {
  const [kind, setKind] = React.useState<(typeof KINDS)[number]["value"]>("DEPOSIT");
  return (
    <AdminPage
      title="Deposits & payouts"
      description="Provider-backed operations by kind. Items needing a decision are on the review page."
      actions={
        <Button asChild variant="soft" size="sm">
          <Link href="/admin/operations/reviews">Open review queue</Link>
        </Button>
      }
    >
      <Tabs value={kind} onChange={setKind} items={[...KINDS]} />
      <ListScreen
        key={kind}
        path="/operations"
        initial={{ kind }}
        filters={[{ name: "status", label: "Status", kind: "text", placeholder: "e.g. UNDER_REVIEW" }]}
        empty="Nothing of this kind."
      />
    </AdminPage>
  );
}

const DEPOSIT_RESOLUTIONS = options(["RESUME", "FAIL", "REINSTATE", "REVERSED"]);
const WITHDRAWAL_RESOLUTIONS = options(["RESUME", "CANCEL", "LINK_PROVIDER_REFERENCE", "RETURN_TO_RECONCILIATION", "NOT_EXECUTED", "RECHECK_CHAIN"]);
const PAYMENT_RESOLUTIONS = options(["NOT_CREATED", "RESUME_LOOKUP", "LINK_SETTLEMENT_DEPOSIT", "LINK_REFUND_DEPOSIT", "CLOSE_REFUND", "CLOSE_LATE_RECORD"]);
const EVIDENCE: ActionField[] = [
  { name: "evidence_reference", label: "Evidence reference", kind: "text", hint: "Provider ticket, statement or explorer reference" },
  { name: "evidence_sha256", label: "Evidence SHA-256 (optional)", kind: "text", hint: "64 hex characters" },
];

type ReviewPermissions = {
  withdrawal_request?: boolean;
  withdrawal_approve?: boolean;
  deposit_screening?: boolean;
  deposit_review?: boolean;
  provider_recover?: boolean;
};

const RECOVERY_FIELDS = ["automatic_recovery", "recovering_since", "escalated_at", "next_check_at", "check_attempts", "last_failure_code", "last_failure_at"];

/**
 * DEC-062: a withdrawal the workers are still investigating. Nothing here
 * decides its outcome; one operator may only ask for a fresh check sooner.
 */
function AutomaticRecovery({ item, canRecheck, onDone }: { item: Dict; canRecheck: boolean; onDone: () => void }) {
  const escalated = typeof item.escalated_at === "string";
  return (
    <div className={`grid gap-3 rounded-panel p-4 ${escalated ? "bg-caution-soft/50" : "bg-paper-2"}`}>
      <p className="text-sm text-ink-700">
        {escalated ? "Still recovering after 24 hours: investigate with the provider. " : "Recovering automatically. "}
        {typeof item.next_check_at === "string" && <>Next check {formatTime(item.next_check_at)}. </>}
        {typeof item.last_failure_code === "string" && <>Last check could not complete ({humanize(item.last_failure_code)}). </>}
        No approval is needed for the workers to finish it.
      </p>
      {canRecheck && (
        <ActionForm
          path={`/api/v1/admin/withdrawals/${item.withdrawal_id}/rechecks`}
          fields={[{ name: "reason", label: "Reason for checking now", kind: "reason" }]}
          submit="Check now"
          onDone={onDone}
        />
      )}
    </div>
  );
}

function OpenResolution({ resolution, path, canApprove, onDone }: { resolution: Dict; path: string; canApprove: boolean; onDone: () => void }) {
  return (
    <div className="grid gap-3 rounded-panel bg-caution-soft/50 p-4">
      <p className="text-sm font-medium text-ink-900">
        Proposed: <StatusTag value={String(resolution.resolution)} /> by {String(resolution.requested_by ?? "another administrator")}
      </p>
      <RecordView value={resolution as never} depth={2} />
      {resolution.mine === true ? (
        <p className="text-sm text-ink-600">You proposed this; a different administrator must decide.</p>
      ) : (
        canApprove && (
          <div className="grid gap-3 sm:grid-cols-2">
            <ActionForm path={path} fixed={{ approve: true }} fields={[]} submit="Approve and apply" onDone={onDone} />
            <ActionForm path={path} fixed={{ approve: false }} fields={[]} submit="Reject" tone="danger" onDone={onDone} />
          </div>
        )
      )}
    </div>
  );
}

/**
 * Every review path is an existing, bounded state transition with its own
 * evidence rules; there is no generic complete, fail or release action.
 */
export function OperationReviews() {
  const { resource, reload } = useAdminResource<Dict>("/api/v1/admin/withdrawals/reviews");
  const [open, setOpen] = React.useState<string | null>(null);
  return (
    <AdminPage title="Operations needing review" description="Deposits held for screening or review, uncertain withdrawals and payment-order cases. Proposals need a second administrator.">
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const can = (data.permissions ?? {}) as ReviewPermissions;
          const deposits = (data.deposits as Dict[] | null) ?? [];
          const withdrawals = (data.withdrawals as Dict[] | null) ?? [];
          const payments = (data.payments as Dict[] | null) ?? [];
          const toggle = (key: string) => (
            <Button size="sm" variant={open === key ? "quiet" : "soft"} onClick={() => setOpen(open === key ? null : key)}>
              {open === key ? "Close" : "Review"}
            </Button>
          );
          const done = () => {
            setOpen(null);
            reload();
          };
          return (
            <>
              {(can.deposit_review || can.deposit_screening) && (
                <Panel title="Deposits" description="Screening clears or rejects a held deposit; review resolutions follow the deposit's recorded state.">
                  {deposits.length === 0 && <p className="text-sm text-ink-500">No deposits are held.</p>}
                  <ul className="grid gap-3">
                    {deposits.map(item => {
                      const key = `d:${item.id}`;
                      return (
                        <li key={key} className="grid gap-3 rounded-panel bg-paper-2/60 p-4">
                          <RecordView value={item as never} depth={2} linkFor={defaultLinks} />
                          {toggle(key)}
                          {open === key && (
                            <div className="grid gap-4 lg:grid-cols-2">
                              {can.deposit_screening && item.status === "SCREENING" && (
                                <ActionForm
                                  path={`/api/v1/admin/deposits/${item.id}/screening`}
                                  fields={[
                                    { name: "decision", label: "Screening decision", kind: "select", required: true, options: options(["CLEARED", "REJECTED"]) },
                                    { name: "reason", label: "Reason", kind: "reason" },
                                  ]}
                                  submit="Record screening"
                                  onDone={done}
                                />
                              )}
                              {can.deposit_review && item.status !== "SCREENING" && (
                                <ActionForm
                                  path={`/api/v1/admin/deposits/${item.id}/review`}
                                  fields={[
                                    { name: "resolution", label: "Resolution", kind: "select", required: true, options: DEPOSIT_RESOLUTIONS },
                                    { name: "reason", label: "Reason", kind: "reason" },
                                  ]}
                                  submit="Resolve"
                                  onDone={done}
                                />
                              )}
                            </div>
                          )}
                        </li>
                      );
                    })}
                  </ul>
                </Panel>
              )}
              {(can.withdrawal_request || can.withdrawal_approve) && (
                <>
                  <Panel title="Withdrawals" description="Uncertain or failed withdrawals. A proposal never re-sends funds; it records what the evidence shows.">
                    {withdrawals.length === 0 && <p className="text-sm text-ink-500">No withdrawals need review.</p>}
                    <ul className="grid gap-3">
                      {withdrawals.map(item => {
                        const key = `w:${item.withdrawal_id}`;
                        const resolution = item.resolution as Dict | null;
                        return (
                          <li key={key} className="grid gap-3 rounded-panel bg-paper-2/60 p-4">
                            <RecordView
                              value={Object.fromEntries(Object.entries(item).filter(([name]) => name !== "resolution" && !RECOVERY_FIELDS.includes(name))) as never}
                              depth={2}
                              linkFor={defaultLinks}
                            />
                            {item.automatic_recovery === true && <AutomaticRecovery item={item} canRecheck={!!can.provider_recover} onDone={done} />}
                            {resolution ? (
                              <OpenResolution
                                resolution={resolution}
                                path={`/api/v1/admin/withdrawal-resolutions/${resolution.id}/decision`}
                                canApprove={!!can.withdrawal_approve}
                                onDone={done}
                              />
                            ) : (
                              can.withdrawal_request && (
                                <>
                                  {toggle(key)}
                                  {open === key && (
                                    <ActionForm
                                      path={`/api/v1/admin/withdrawals/${item.withdrawal_id}/resolutions`}
                                      fields={[
                                        { name: "resolution", label: "Proposed resolution", kind: "select", required: true, options: WITHDRAWAL_RESOLUTIONS },
                                        { name: "provider_reference", label: "Provider reference (when linking)", kind: "text" },
                                        ...EVIDENCE,
                                        { name: "reason", label: "Reason", kind: "reason" },
                                      ]}
                                      submit="Propose resolution"
                                      onDone={done}
                                    />
                                  )}
                                </>
                              )
                            )}
                          </li>
                        );
                      })}
                    </ul>
                  </Panel>
                  <Panel title="Payment orders and refunds" description="NGN payment cases. Linking a deposit or closing a case follows the order's recorded settlement evidence.">
                    {payments.length === 0 && <p className="text-sm text-ink-500">No payment cases need review.</p>}
                    <ul className="grid gap-3">
                      {payments.map(item => {
                        const key = `p:${item.order_id}:${item.refund_id ?? ""}:${item.late_record_id ?? ""}`;
                        const resolution = item.resolution as Dict | null;
                        return (
                          <li key={key} className="grid gap-3 rounded-panel bg-paper-2/60 p-4">
                            <RecordView value={{ ...item, resolution: undefined } as never} depth={2} linkFor={defaultLinks} />
                            {resolution ? (
                              <OpenResolution
                                resolution={resolution}
                                path={`/api/v1/admin/payment-resolutions/${resolution.id}/decision`}
                                canApprove={!!can.withdrawal_approve}
                                onDone={done}
                              />
                            ) : (
                              can.withdrawal_request && (
                                <>
                                  {toggle(key)}
                                  {open === key && (
                                    <ActionForm
                                      path={`/api/v1/admin/payment-orders/${item.order_id}/resolutions`}
                                      fixed={{ refund_id: item.refund_id ?? undefined, late_record_id: item.late_record_id ?? undefined }}
                                      fields={[
                                        { name: "resolution", label: "Proposed resolution", kind: "select", required: true, options: PAYMENT_RESOLUTIONS },
                                        { name: "deposit_id", label: "Deposit ID (when linking)", kind: "text" },
                                        {
                                          name: "outcome",
                                          label: "Outcome (when closing)",
                                          kind: "select",
                                          options: options(["SHORTFALL_ACCEPTED", "DISCREPANCY_EXPLAINED"]),
                                        },
                                        ...EVIDENCE,
                                        { name: "reason", label: "Reason", kind: "reason" },
                                      ]}
                                      submit="Propose resolution"
                                      onDone={done}
                                    />
                                  )}
                                </>
                              )
                            )}
                          </li>
                        );
                      })}
                    </ul>
                  </Panel>
                </>
              )}
              {!can.deposit_review && !can.deposit_screening && !can.withdrawal_request && !can.withdrawal_approve && (
                <Notice tone="warning">Your roles do not include operation reviews.</Notice>
              )}
            </>
          );
        }}
      </ResourceState>
    </AdminPage>
  );
}

/* ------------------------------------------------------------ ledger */

const journalLinks: LinkFor = (field, value, row) => (field === "id" && "posting_sequence" in row ? `/admin/ledger/journals/${value}` : defaultLinks(field, value, row));

export function Ledger() {
  const { resource, reload } = useAdminResource<Dict>("/api/v1/admin/ledger");
  return (
    <AdminPage
      title="Ledger"
      description="Platform accounts are company positions; customer balances are liabilities and are shown separately. Balances change only through posted journals."
      actions={
        <Button asChild variant="soft" size="sm">
          <Link href="/admin/ledger/corrections">Corrections</Link>
        </Button>
      }
    >
      <ResourceState resource={resource} reload={reload}>
        {data => (
          <>
            {Object.entries(data).map(([key, value]) => (
              <Panel key={key} title={humanize(key)}>
                {Array.isArray(value) ? <RecordTable rows={value as never[]} linkFor={defaultLinks} /> : <RecordView value={value as never} depth={1} />}
              </Panel>
            ))}
          </>
        )}
      </ResourceState>
      <ListScreen
        title="Journals"
        path="/ledger/journals"
        cursor="sequence"
        linkFor={journalLinks}
        filters={[
          { name: "event_type", label: "Event type", kind: "text" },
          { name: "account", label: "Account ID", kind: "text" },
        ]}
        empty="No journals."
      />
    </AdminPage>
  );
}

export function JournalDetail() {
  const { id } = useParams<{ id: string }>();
  const valid = isUuid(id);
  const { resource, reload } = useAdminResource<Dict>(valid ? `/api/v1/admin/ledger/journals/${id}` : null);
  if (!valid) return <Invalid what="journal" />;
  return (
    <AdminPage title="Journal" description="Posted journals are immutable. A mistake is corrected by a reversal or adjustment journal under dual control.">
      <ResourceState resource={resource} reload={reload}>
        {data => (
          <Panel>
            <RecordView value={data as never} linkFor={(field, value, row) => (field === "reversed_by" ? `/admin/ledger/journals/${value}` : defaultLinks(field, value, row))} />
          </Panel>
        )}
      </ResourceState>
    </AdminPage>
  );
}

const LINES_HINT =
  'Balanced per asset, e.g. [{"account_id":"…","asset_id":"…","direction":"DEBIT","amount_minor":"100"},{"account_id":"…","asset_id":"…","direction":"CREDIT","amount_minor":"100"}]. Reversals take no lines.';

export function Corrections() {
  const [status, setStatus] = React.useState("");
  const { resource, reload } = useAdminResource<Dict>(adminPath("/corrections", { status }));
  const canRequest = useCan("LEDGER_CORRECTION_REQUEST");
  const canApprove = useCan("LEDGER_CORRECTION_APPROVE");
  return (
    <AdminPage
      title="Ledger corrections"
      description="Reversals and adjustments are proposed by one administrator, approved by another, then posted as new journals. Nothing edits a balance directly."
    >
      <Tabs
        value={status}
        onChange={setStatus}
        items={[
          { value: "", label: "All" },
          { value: "PENDING", label: "Pending" },
          { value: "APPROVED", label: "Approved" },
          { value: "EXECUTED", label: "Executed" },
          { value: "REJECTED", label: "Rejected" },
        ]}
      />
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const items = (data.corrections as Dict[]) ?? [];
          if (items.length === 0) return <Panel><p className="text-sm text-ink-500">No corrections.</p></Panel>;
          return (
            <div className="grid gap-4">
              {items.map(item => (
                <Panel key={String(item.id)}>
                  <RecordView value={item as never} depth={1} linkFor={(f, v, r) => (f === "target_journal" || f === "journal_id" || f === "posted_journal" ? `/admin/ledger/journals/${v}` : defaultLinks(f, v, r))} />
                  {canApprove && item.can_decide === true && (
                    <div className="mt-4">
                      <ActionForm
                        path={`/api/v1/admin/corrections/${item.id}/decision`}
                        fields={[
                          { name: "approve", label: "Approve", kind: "boolean" },
                          { name: "reason", label: "Reason", kind: "reason" },
                        ]}
                        submit="Record decision"
                        onDone={reload}
                      />
                    </div>
                  )}
                  {canApprove && item.can_execute === true && (
                    <div className="mt-4">
                      <ActionForm
                        path={`/api/v1/admin/corrections/${item.id}/execute`}
                        fields={[]}
                        submit="Post correction journal"
                        tone="ink"
                        description="Posts the approved journal once. Balances are re-checked at posting."
                        onDone={reload}
                      />
                    </div>
                  )}
                </Panel>
              ))}
            </div>
          );
        }}
      </ResourceState>
      {canRequest && (
        <Panel title="Propose a correction" description="Requires a recent authenticator confirmation. You cannot approve your own proposal.">
          <ActionForm
            path="/api/v1/admin/corrections"
            fields={[
              { name: "type", label: "Type", kind: "select", required: true, options: options(["REVERSAL", "ADJUSTMENT"]) },
              { name: "target_journal", label: "Journal to reverse (reversals only)", kind: "text" },
              { name: "lines", label: "Lines (adjustments)", kind: "json", hint: LINES_HINT },
              { name: "evidence_reference", label: "Evidence reference", kind: "text", required: true },
              { name: "reason", label: "Reason", kind: "reason" },
            ]}
            submit="Propose"
            onDone={reload}
          />
        </Panel>
      )}
    </AdminPage>
  );
}

/* ------------------------------------------------------------ treasury */

type RevenueRow = {
  asset: string;
  precision: number;
  operation_type: string;
  earned_fee_minor: string;
  collected_fee_minor: string;
  pending_fee_minor: string;
};

type ReadState = {
  resume_page: number | null;
  provider: string;
  environment: string;
  operation: string;
  configured: boolean;
  verification: string;
  verification_fresh: boolean;
  verified_at: string | null;
  availability: string;
  failure: string | null;
  http_status: number | null;
  failures: number | null;
  retry_at: string | null;
  attempted_at: string | null;
  succeeded_at: string | null;
  in_progress: boolean;
  recheck_allowed: boolean;
};

function RevenueMonitor({ data, reload }: { data: Dict; reload: () => void }) {
  const recover = useCan("PROVIDER_OPERATIONS_RECOVER");
  const reconcile = useCan("RECONCILIATION_OPERATE");
  const reads = (data.sync ?? []) as ReadState[];
  const routes = (data.wallet ?? []) as RevenueRoute[];
  const report = (data.report ?? []) as RevenueRow[];
  const assets = [...new Set([...routes, ...report].map(row => row.asset))].sort();
  const counts = data.receipt_counts as Record<string, number> | undefined;
  return (
    <div className="grid min-w-0 gap-6 text-sm">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h3 className="font-semibold">Corporate wallet</h3>
        <Button size="sm" variant="quiet" onClick={reload}>Refresh observations</Button>
      </div>
      {!reads.length && <Notice tone="warning">No corporate wallet status available.</Notice>}
      {reads.map(read => (
        <section key={read.provider + read.operation} className="grid min-w-0 gap-2 rounded-control bg-paper-2 p-4">
          <div className="flex flex-wrap justify-between gap-2 font-semibold">
            <span>{read.provider} · {read.environment} · {humanize(read.operation)}</span>
            <span>{read.in_progress ? "Checking" : humanize(read.availability)}</span>
          </div>
          {!read.configured && <Notice tone="warning">Provider disabled in configuration.</Notice>}
          {read.operation === "VERIFY" && (
            <p>Wallet · {humanize(read.verification)} · {read.verification_fresh ? "Current" : "Verification unavailable or stale"} · {formatTime(read.verified_at)}</p>
          )}
          <div className="grid gap-2 text-ink-600 sm:grid-cols-2">
            <span>Last attempt · {formatTime(read.attempted_at)}</span>
            <span>Last success · {read.succeeded_at ? formatTime(read.succeeded_at) : "Unconfirmed"}</span>
          </div>
          {read.failure && (
            <Notice tone="warning">
              {humanize(read.failure)} {read.http_status && "(HTTP " + read.http_status + ")"} · {read.failures} consecutive failures.
              {" "}Next retry · {formatTime(read.retry_at)}
            </Notice>
          )}
          {read.operation === "HISTORY" && (
            <p>
              {(read.resume_page ?? 0) > 2 && <>Rechecking page {read.resume_page} after page one. Next pass · {formatTime(read.retry_at)}. </>}
              A short page ends a scan. Confirm receipt coverage through reconciliation.
            </p>
          )}
          {read.operation === "BALANCE" && read.failure === "BALANCE_INCOMPLETE" && (
            <p>Some registered routes were missing or unusable. Check each observation below.</p>
          )}
          {recover && read.recheck_allowed && (
            <ActionForm path="/api/v1/admin/revenue/recheck" fixed={{ provider: read.provider, operation: read.operation }}
              fields={[{ name: "reason", label: "Reason for rechecking access", kind: "reason" }]}
              submit="Schedule read" onDone={reload} />
          )}
        </section>
      ))}
      <h3 className="font-semibold">Provider holdings and ledger positions · latest observations</h3>
      {!routes.length && <p>Holdings unavailable.</p>}
      <div className="grid min-w-0 gap-4 lg:grid-cols-2">
        {assets.map(asset => {
          const positions = routes.filter(row => row.asset === asset);
          const networks = (data.network_fees as Array<{
            asset: string; network_code: string; earned_minor: string; collected_minor: string;
          }>).filter(row => row.asset === asset);
          const fees = report.filter(row => row.asset === asset);
          const precision = positions[0]?.precision ?? fees[0]?.precision;
          const amount = (minor: string) => formatMinor(minor, { symbol: asset, precision });
          const sum = (field: "earned_fee_minor" | "collected_fee_minor" | "pending_fee_minor") =>
            amount(String(fees.reduce((value, row) => value + BigInt(row[field]), BigInt(0))));
          return (
            <article key={asset} className="grid min-w-0 content-start gap-3 break-words rounded-control border border-ink-100 p-4 tabular-nums">
              <h4 className="font-semibold">{asset} · Provider holdings</h4>
              <p className="text-xl font-semibold">{observedHolding(positions)}</p>
              {positions.map(row => (
                <div key={row.network_code} className="grid gap-1 border-t border-ink-100 pt-3">
                  <strong>{humanize(row.network_code)} · {observedHolding([row])}</strong>
                  <span className="text-ink-500">{formatTime(row.reported_at)}</span>
                  <span>Treasury · {amount(row.treasury_minor)}</span>
                  <span>Pending settlement · {amount(row.pending_settlement_minor)}</span>
                  <span>Uncollected in custody · {amount(row.uncollected_in_custody_minor)}</span>
                </div>
              ))}
              <div className="grid gap-1 border-t border-ink-100 pt-3">
                <strong>Fees for orders created in the selected period</strong>
                <span>Earned · {sum("earned_fee_minor")}</span>
                <span>Collected · {sum("collected_fee_minor")}</span>
                <span>Pending collection · {sum("pending_fee_minor")}</span>
                {networks.map(row => <span key={row.network_code}>
                  {humanize(row.network_code)} · {amount(row.earned_minor)} earned · {amount(row.collected_minor)} collected
                </span>)}
                {fees.map(row => <span key={row.operation_type}>{humanize(row.operation_type)} · {amount(row.earned_fee_minor)} earned</span>)}
              </div>
            </article>
          );
        })}
      </div>
      <div className="grid gap-2">
        <h3 className="font-semibold">Recorded receipts · all time</h3>
        {counts && <p>{counts.matched} matched · {counts.unmatched} unmatched · {counts.ambiguous} ambiguous</p>}
        {data.open_cases != null && <p>Open reconciliation cases across operations · {String(data.open_cases)}</p>}
        {reconcile && <Link className="inline-flex min-h-11 items-center underline" href="/admin/reconciliation">Review reconciliation</Link>}
      </div>
      <h3 className="font-semibold">Recent synchronisation incidents</h3>
      <RecordTable rows={(data.incidents as never[]) ?? []} empty="No recorded synchronisation incidents." />
      <details>
        <summary className="cursor-pointer py-3 font-semibold">Fee detail, exceptions and unmatched receipts</summary>
        <RecordView value={{ report: data.report, fees_under_review: data.fees_under_review, unmatched_receipts: data.unmatched_receipts } as never} depth={1} linkFor={defaultLinks} />
      </details>
    </div>
  );
}

export function Treasury() {
  const canTreasury = useCan("TREASURY_VIEW");
  const canRevenue = useCan("REVENUE_VIEW");
  const treasury = useAdminResource<Dict>(canTreasury ? "/api/v1/admin/treasury" : null);
  const [period, setPeriod] = React.useState<{ from?: string; to?: string }>({});
  const revenue = useAdminResource<Dict>(canRevenue ? adminPath("/revenue", period) : null);
  const [draft, setDraft] = React.useState({ from: "", to: "" });
  return (
    <AdminPage
      title="Treasury & revenue"
      description="Custody holdings, customer liabilities and earned fees, each per asset. Revenue is recognised fees only, never transaction volume."
    >
      {canTreasury && (
        <ResourceState resource={treasury.resource} reload={treasury.reload}>
          {data => (
            <>
              {Object.entries(data).filter(([key]) => key !== "revenue_wallet").map(([key, value]) => (
                <Panel key={key} title={humanize(key)}>
                  {Array.isArray(value) ? <RecordTable rows={value as never[]} /> : <RecordView value={value as never} depth={1} />}
                </Panel>
              ))}
            </>
          )}
        </ResourceState>
      )}
      {canRevenue && (
        <Panel title="Revenue" description="Fee income recognised in the ledger for the period (defaults to the last 30 days).">
          <form
            className="mb-5 grid gap-3 sm:grid-cols-[1fr_1fr_auto]"
            onSubmit={event => {
              event.preventDefault();
              const iso = (v: string) => (v ? new Date(v).toISOString() : undefined);
              setPeriod({ from: iso(draft.from), to: iso(draft.to) });
            }}
          >
            {(["from", "to"] as const).map(name => (
              <label key={name} className="grid gap-1.5 text-sm">
                <span className="font-medium capitalize text-ink-700">{name}</span>
                <input
                  type="date"
                  className="h-11 rounded-control bg-paper-2 px-3 text-[0.9375rem]"
                  value={draft[name]}
                  onChange={e => setDraft({ ...draft, [name]: e.target.value })}
                />
              </label>
            ))}
            <div className="flex items-end">
              <Button type="submit" variant="ink" className="w-full sm:w-fit">
                Apply
              </Button>
            </div>
          </form>
          <ResourceState resource={revenue.resource} reload={revenue.reload}>
            {data => <RevenueMonitor data={data} reload={revenue.reload} />}
          </ResourceState>
        </Panel>
      )}
    </AdminPage>
  );
}

/* ------------------------------------------------------------ reconciliation */

const runLinks: LinkFor = (field, value, row) =>
  field === "id" && "type" in row && "started_at" in row
    ? `/admin/reconciliation/runs/${value}`
    : field === "run_id"
      ? `/admin/reconciliation/runs/${value}`
      : defaultLinks(field, value, row);

function CaseUpdate({ item, operators, onDone }: { item: Dict; operators: Dict[]; onDone: () => void }) {
  return (
    <ActionForm
      path={`/api/v1/admin/reconciliation/cases/${item.id}`}
      fields={[
        { name: "status", label: "Status", kind: "select", options: options(["OPEN", "INVESTIGATING", "RESOLVED"]) },
        {
          name: "assigned_to",
          label: "Assign to",
          kind: "select",
          options: operators.map(o => ({ value: String(o.id), label: String(o.name) })),
        },
        { name: "note", label: "Note", kind: "text" },
        { name: "evidence", label: "Evidence (required to resolve)", kind: "text" },
      ]}
      submit="Update case"
      onDone={onDone}
    />
  );
}

export function Reconciliation() {
  const { resource, reload } = useAdminResource<Dict>("/api/v1/admin/reconciliation");
  const canOperate = useCan("RECONCILIATION_OPERATE");
  const [open, setOpen] = React.useState<string | null>(null);
  return (
    <AdminPage title="Reconciliation" description="Ledger, settlement and custody runs, and the cases they raise. Resolving a case records evidence; it never moves money.">
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const cases = (data.cases as Dict[]) ?? [];
          const operators = (data.operators as Dict[]) ?? [];
          return (
            <>
              <Panel title="Open cases">
                {cases.length === 0 && <p className="text-sm text-ink-500">No open cases.</p>}
                <ul className="grid gap-3">
                  {cases.map(item => (
                    <li key={String(item.id)} className="grid gap-3 rounded-panel bg-paper-2/60 p-4">
                      <RecordView value={item as never} depth={2} linkFor={runLinks} />
                      {canOperate && (
                        <>
                          <Button size="sm" variant="soft" className="w-fit" onClick={() => setOpen(open === item.id ? null : String(item.id))}>
                            {open === item.id ? "Close" : "Update"}
                          </Button>
                          {open === item.id && (
                            <CaseUpdate
                              item={item}
                              operators={operators}
                              onDone={() => {
                                setOpen(null);
                                reload();
                              }}
                            />
                          )}
                        </>
                      )}
                    </li>
                  ))}
                </ul>
              </Panel>
              <Panel title="Runs">
                <RecordTable rows={(data.runs as never[]) ?? []} linkFor={runLinks} empty="No runs yet." />
              </Panel>
              <Panel title="Requested runs">
                <RecordTable rows={(data.requests as never[]) ?? []} linkFor={runLinks} empty="No requests." />
              </Panel>
            </>
          );
        }}
      </ResourceState>
      {canOperate && (
        <Panel title="Request a run" description="The administration worker runs it read-only against the ledger and recorded provider evidence.">
          <ActionForm
            path="/api/v1/admin/reconciliation/requests"
            fields={[
              { name: "suite", label: "Suite", kind: "select", required: true, options: options(["LEDGER", "SETTLEMENT", "CUSTODY"]) },
              { name: "period_start", label: "Period start", kind: "datetime", required: true },
              { name: "period_end", label: "Period end", kind: "datetime", required: true },
            ]}
            submit="Request run"
            onDone={reload}
          />
        </Panel>
      )}
    </AdminPage>
  );
}

export function ReconciliationRun() {
  const { id } = useParams<{ id: string }>();
  const valid = isUuid(id);
  const { resource, reload } = useAdminResource<Dict>(valid ? `/api/v1/admin/reconciliation/runs/${id}` : null);
  if (!valid) return <Invalid what="run" />;
  return (
    <AdminPage title="Reconciliation run">
      <ResourceState resource={resource} reload={reload}>
        {data => (
          <Panel>
            <RecordView value={data as never} linkFor={runLinks} />
          </Panel>
        )}
      </ResourceState>
    </AdminPage>
  );
}
