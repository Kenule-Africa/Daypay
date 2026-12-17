"use client";

import { useParams } from "next/navigation";
import * as React from "react";
import { ActionForm } from "@/components/admin/action-form";
import { EnrollAuthenticator, RecoveryCodes } from "@/components/admin/auth-forms";
import { AdminPage, Panel, useAdmin, useCan } from "@/components/admin/console-shell";
import { ListScreen } from "@/components/admin/list-screen";
import { RecordTable, RecordView, StatusTag, defaultLinks, type LinkFor } from "@/components/admin/record-view";
import { ResourceState, useAdminResource } from "@/components/admin/resource";
import { Button } from "@/components/ui/button";
import { Field, inputClass } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { adminRequest, isUuid } from "@/lib/admin-api";
import { humanize } from "@/lib/admin-format";
import { cn } from "@/lib/utils";

type Dict = Record<string, unknown>;
const options = (values: string[]) => values.map(value => ({ value, label: humanize(value.toLowerCase()) }));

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

/* ------------------------------------------------------------ providers */

const SECTIONS = [
  { value: "SUMMARY", label: "Summary" },
  { value: "OPERATIONS", label: "Provider operations" },
  { value: "WEBHOOKS", label: "Webhooks" },
  { value: "JOBS", label: "Jobs" },
] as const;

/**
 * Provider diagnostics. The only recovery offered is requeueing a
 * dead-lettered status check, which re-reads the provider and moves no money;
 * there is no webhook replay or unrestricted retry.
 */
export function Providers() {
  const [section, setSection] = React.useState<(typeof SECTIONS)[number]["value"]>("SUMMARY");
  const canRecover = useCan("PROVIDER_OPERATIONS_RECOVER");
  const summary = useAdminResource<Dict>(section === "SUMMARY" ? "/api/v1/admin/providers?section=SUMMARY" : null);
  const [job, setJob] = React.useState("");
  return (
    <AdminPage title="Providers & jobs" description="Provider operations, received webhooks and background jobs. Credentials are never shown; raw webhook bodies are opened only from their encrypted evidence.">
      <Tabs value={section} onChange={setSection} items={[...SECTIONS]} />
      {section === "SUMMARY" ? (
        <ResourceState resource={summary.resource} reload={summary.reload}>
          {data => (
            <>
              {Object.entries(data)
                .filter(([key]) => key !== "section")
                .map(([key, value]) => (
                  <Panel key={key} title={humanize(key)}>
                    {Array.isArray(value) ? <RecordTable rows={value as never[]} /> : <RecordView value={value as never} depth={1} />}
                  </Panel>
                ))}
            </>
          )}
        </ResourceState>
      ) : (
        <ListScreen
          key={section}
          path="/providers"
          initial={{ section }}
          cursor="time-only"
          timeKey={section === "WEBHOOKS" ? "received_at" : "created_at"}
          filters={[{ name: "status", label: "Status", kind: "text", placeholder: section === "JOBS" ? "e.g. DEAD_LETTER" : "Status" }]}
          empty="Nothing recorded."
        />
      )}
      {section === "SUMMARY" && canRecover && (
        <>
          <Panel
            title="Request a deposit inspection"
            description="Asks the chain observer to read one transaction for transfers to a DeyPay deposit address. It records only what the chain shows and credits nothing by itself: finality, screening and once-only crediting still apply. Your authenticator is required."
          >
            <ActionForm
              path="/api/v1/admin/deposits/recoveries"
              fields={[
                {
                  name: "network",
                  label: "Network",
                  kind: "select",
                  required: true,
                  options: [
                    { value: "polygon", label: "Polygon" },
                    { value: "solana", label: "Solana" },
                  ],
                },
                { name: "tx_hash", label: "Transaction hash", kind: "text", required: true },
                { name: "recipient", label: "DeyPay deposit address", kind: "text", required: true },
                { name: "reason", label: "Reason", kind: "reason" },
              ]}
              submit="Request inspection"
            />
          </Panel>
          <Panel
            title="Check wallet-history access now"
            description="While the provider refuses wallet-history reads on the current plan, recovery from history is paused and re-checked every six hours. After a plan change, check now."
          >
            <ActionForm path="/api/v1/admin/deposits/history/recheck" fields={[{ name: "reason", label: "Reason", kind: "reason" }]} submit="Check now" />
          </Panel>
        </>
      )}
      {section === "WEBHOOKS" && <WebhookEvidencePanel />}
      {section === "JOBS" && canRecover && (
        <Panel
          title="Requeue a status check"
          description="Only a dead-lettered provider status check can be requeued (rows marked recoverable). It re-reads the provider; it never resubmits an operation."
        >
          <Field label="Job ID">
            {({ id }) => <input id={id} className={inputClass} value={job} onChange={e => setJob(e.target.value.trim())} autoComplete="off" />}
          </Field>
          {isUuid(job) && (
            <div className="mt-4">
              <ActionForm path={`/api/v1/admin/jobs/${job}/requeue`} fields={[{ name: "reason", label: "Reason", kind: "reason" }]} submit="Requeue" />
            </div>
          )}
        </Panel>
      )}
    </AdminPage>
  );
}

/* ------------------------------------------------------------ webhook evidence */

type EvidenceStatus = {
  evidence: "NONE" | "STORED" | "HELD" | "DELETED";
  provider: string;
  event_type: string;
  received_at: string;
  key_version: string | null;
  byte_length: number | null;
  payload_sha256: string | null;
  hold_reason: string | null;
  expires_at: string | null;
  retention_days: number | null;
  can_open: boolean;
  can_manage: boolean;
};

/**
 * DEC-061: the encrypted raw body of one verified webhook. State is shown to
 * anyone who sees provider operations; opening it needs its own permission and
 * the authenticator, and is audited before anything is shown. Recovery goes
 * through the deposit inspection on the Summary tab, never by replaying the
 * webhook.
 */
function WebhookEvidencePanel() {
  const [webhook, setWebhook] = React.useState("");
  const canManage = useCan("WEBHOOK_EVIDENCE_MANAGE");
  return (
    <>
      <Panel
        title="Webhook evidence"
        description="Each verified webhook body is kept encrypted with a versioned key that the database never holds. Paste a webhook ID from the list to see what is kept."
      >
        <Field label="Webhook ID">
          {({ id }) => (
            <input id={id} className={inputClass} value={webhook} onChange={e => setWebhook(e.target.value.trim())} autoComplete="off" />
          )}
        </Field>
        {isUuid(webhook) && <WebhookEvidence key={webhook} id={webhook} />}
      </Panel>
      {canManage && (
        <Panel
          title="Evidence retention"
          description="Unheld evidence is deleted this many days after it was stored (30 to 3650). Leave empty to keep evidence until someone deletes it. Your authenticator is required."
        >
          <ActionForm
            path="/api/v1/admin/webhook-evidence/retention"
            fields={[
              { name: "retention_days", label: "Retention in days", kind: "text", placeholder: "e.g. 365" },
              { name: "reason", label: "Reason", kind: "reason" },
            ]}
            transform={body => ({ ...body, retention_days: retentionDays(body.retention_days) })}
            submit="Save retention"
          />
        </Panel>
      )}
    </>
  );
}

/** Empty clears the period; anything that isn't a whole number is sent as typed and refused by the server. */
function retentionDays(value: unknown): unknown {
  if (value === undefined || value === "") return null;
  const days = Number(value);
  return Number.isInteger(days) ? days : value;
}

function WebhookEvidence({ id }: { id: string }) {
  const { resource, reload } = useAdminResource<EvidenceStatus>(`/api/v1/admin/webhooks/${id}/evidence`);
  const [opened, setOpened] = React.useState<Dict | null>(null);
  const [opening, setOpening] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  async function open() {
    setOpening(true);
    setError(null);
    const result = await adminRequest<Dict>(`/api/v1/admin/webhooks/${id}/evidence/open`, { method: "POST", json: {} });
    setOpening(false);
    if (result.ok) setOpened(result.data);
    else setError(result.message);
  }

  return (
    <div className="mt-4 grid grid-cols-1 gap-4">
      <ResourceState resource={resource} reload={reload}>
        {status => (
          <>
            <dl className="grid grid-cols-1 gap-x-6 gap-y-2 text-sm sm:grid-cols-2" data-testid="evidence-status">
              <div className="flex flex-wrap gap-2">
                <dt className="text-ink-500">Evidence</dt>
                <dd>
                  <StatusTag value={status.evidence} />
                </dd>
              </div>
              <div className="flex flex-wrap gap-2">
                <dt className="text-ink-500">Webhook</dt>
                <dd className="text-ink-900">
                  {status.provider} · {status.event_type}
                </dd>
              </div>
              {status.key_version && (
                <div className="flex flex-wrap gap-2">
                  <dt className="text-ink-500">Key version</dt>
                  <dd className="tabular-nums text-ink-900">{status.key_version}</dd>
                </div>
              )}
              {status.byte_length !== null && (
                <div className="flex flex-wrap gap-2">
                  <dt className="text-ink-500">Size</dt>
                  <dd className="tabular-nums text-ink-900">{status.byte_length} bytes</dd>
                </div>
              )}
              {status.payload_sha256 && (
                <div className="flex min-w-0 flex-wrap gap-2 sm:col-span-2">
                  <dt className="text-ink-500">Body SHA-256</dt>
                  <dd className="min-w-0 break-all font-mono text-xs text-ink-900">{status.payload_sha256}</dd>
                </div>
              )}
              {status.hold_reason && (
                <div className="flex min-w-0 flex-wrap gap-2 sm:col-span-2">
                  <dt className="text-ink-500">Held because</dt>
                  <dd className="min-w-0 break-words text-ink-900">{status.hold_reason}</dd>
                </div>
              )}
              <div className="flex flex-wrap gap-2 sm:col-span-2">
                <dt className="text-ink-500">Retention</dt>
                <dd className="text-ink-900">
                  {status.evidence === "HELD"
                    ? "Kept while held"
                    : status.expires_at
                      ? `Deleted after ${new Date(status.expires_at).toLocaleDateString()}`
                      : status.evidence === "STORED"
                        ? "Kept until deleted (no retention period is set)"
                        : "—"}
                </dd>
              </div>
            </dl>
            {status.evidence === "NONE" && (
              <Notice tone="info" live={false}>
                No evidence is kept for this webhook. It was received before the evidence key was installed, or while it was missing.
              </Notice>
            )}
            {(status.evidence === "STORED" || status.evidence === "HELD") && status.can_open && !opened && (
              <div>
                <Button type="button" variant="soft" onClick={() => void open()} disabled={opening}>
                  Open evidence
                </Button>
                <p className="mt-2 text-xs text-ink-500">Opening is recorded in the audit log with your name.</p>
              </div>
            )}
            {error && <Notice tone="error">{error}</Notice>}
            {opened && (
              <div className="grid min-w-0 grid-cols-1 gap-2">
                <p className="text-sm text-ink-600">
                  Integrity verified against the recorded body digest. Recover a missing deposit with a deposit inspection on the
                  Summary tab.
                </p>
                <pre className="max-h-96 min-w-0 overflow-auto rounded-panel bg-paper p-4 text-xs leading-relaxed text-ink-900" data-testid="evidence-body">
                  {JSON.stringify(opened.body, null, 2)}
                </pre>
              </div>
            )}
            {status.can_manage && status.evidence === "STORED" && (
              <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
                <ActionForm
                  path={`/api/v1/admin/webhooks/${id}/evidence/hold`}
                  fields={[{ name: "reason", label: "Hold reason", kind: "reason" }]}
                  submit="Place on hold"
                  onDone={reload}
                />
                <ActionForm
                  path={`/api/v1/admin/webhooks/${id}/evidence/delete`}
                  fields={[{ name: "reason", label: "Deletion reason", kind: "reason" }]}
                  submit="Delete evidence"
                  tone="danger"
                  onDone={reload}
                />
              </div>
            )}
            {status.can_manage && status.evidence === "HELD" && (
              <ActionForm
                path={`/api/v1/admin/webhooks/${id}/evidence/release`}
                fields={[{ name: "reason", label: "Release reason", kind: "reason" }]}
                submit="Release hold"
                onDone={reload}
              />
            )}
          </>
        )}
      </ResourceState>
    </div>
  );
}

/* ------------------------------------------------------------ notifications */

export function Notifications() {
  return (
    <AdminPage title="Email delivery" description="Delivery state of transactional email. Recipients are masked and message bodies are never stored here.">
      <ListScreen
        path="/notifications/emails"
        cursor="time-only"
        filters={[
          { name: "status", label: "Status", kind: "text", placeholder: "e.g. BOUNCED" },
        ]}
        empty="No email deliveries."
      />
    </AdminPage>
  );
}

/* ------------------------------------------------------------ audit */

const auditLinks: LinkFor = (field, value, row) => {
  if (field === "actor_id" && row.actor_type === "ADMIN") return `/admin/administrators/${value}`;
  if (field === "actor_id" && row.actor_type === "CUSTOMER") return `/admin/customers/${value}`;
  if (field === "user_id") return undefined;
  return defaultLinks(field, value, row);
};

export function Audit() {
  return (
    <AdminPage title="Audit log" description="Append-only record of administrative and security events. It cannot be edited or deleted from here or anywhere else.">
      <ListScreen
        path="/audit"
        linkFor={auditLinks}
        filters={[
          { name: "action", label: "Action", kind: "text", placeholder: "e.g. CUSTOMER_RESTRICTED" },
          { name: "resource_type", label: "Resource type", kind: "text" },
          { name: "actor", label: "Actor ID", kind: "text" },
          { name: "resource", label: "Resource ID", kind: "text" },
        ]}
        empty="No events match."
      />
    </AdminPage>
  );
}

/* ------------------------------------------------------------ administrators */

const ROLES = [
  "PLATFORM_ADMINISTRATION",
  "SECURITY_OPERATIONS",
  "COMPLIANCE_OPERATIONS",
  "FINANCE_OPERATIONS",
  "TREASURY_OPERATIONS",
  "CUSTOMER_SUPPORT",
  "READ_ONLY_AUDITOR",
];

export function Administrators() {
  const { resource, reload } = useAdminResource<Dict>("/api/v1/admin/administrators");
  const canProvision = useCan("ADMIN_PROVISION");
  return (
    <AdminPage
      title="Administrators"
      description="Accounts are provisioned, reset, reactivated and granted roles only through two-person approval. Invitation links are shown once to the approver."
    >
      <ResourceState resource={resource} reload={reload}>
        {data => (
          <>
            <Panel>
              <RecordTable
                rows={(data.administrators as never[]) ?? []}
                linkFor={(field, value) => (field === "id" ? `/admin/administrators/${value}` : undefined)}
                empty="No administrators."
              />
            </Panel>
            <Panel title="Roles">
              <RecordTable rows={(data.roles as never[]) ?? []} />
            </Panel>
          </>
        )}
      </ResourceState>
      {canProvision && (
        <Panel title="Invite an administrator" description="Creates an approval request. Another administrator with provisioning permission approves it and receives the one-time invitation link.">
          <ProvisionForm onDone={reload} />
        </Panel>
      )}
    </AdminPage>
  );
}

function ProvisionForm({ onDone }: { onDone: () => void }) {
  const [email, setEmail] = React.useState("");
  const [name, setName] = React.useState("");
  const [roles, setRoles] = React.useState<string[]>([]);
  const [reason, setReason] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [message, setMessage] = React.useState<{ tone: "error" | "success"; text: string } | null>(null);
  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (roles.length === 0 || reason.trim().length < 10) {
      setMessage({ tone: "error", text: "Choose at least one role and give a reason of at least 10 characters." });
      return;
    }
    setPending(true);
    const result = await adminRequest("/api/v1/admin/approvals", {
      method: "POST",
      json: { action: "ADMIN_PROVISION", payload: { email: email.trim(), display_name: name.trim(), roles }, reason: reason.trim() },
    });
    setPending(false);
    if (!result.ok) return setMessage({ tone: "error", text: result.message });
    setMessage({ tone: "success", text: "Request created. It now waits for a second administrator's approval." });
    setEmail("");
    setName("");
    setRoles([]);
    setReason("");
    onDone();
  }
  return (
    <form className="grid gap-4" onSubmit={submit} noValidate>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field label="Work email">
          {({ id }) => <input id={id} type="email" className={inputClass} value={email} onChange={e => setEmail(e.target.value)} autoComplete="off" />}
        </Field>
        <Field label="Display name">
          {({ id }) => <input id={id} className={inputClass} value={name} onChange={e => setName(e.target.value)} autoComplete="off" />}
        </Field>
      </div>
      <fieldset className="grid gap-2">
        <legend className="mb-1 text-sm font-medium text-ink-700">Roles</legend>
        <div className="grid gap-2 sm:grid-cols-2">
          {ROLES.map(role => (
            <label key={role} className="flex min-h-11 items-center gap-3 rounded-control bg-paper-2 px-3 text-sm">
              <input
                type="checkbox"
                className="size-4 accent-brand-500"
                checked={roles.includes(role)}
                onChange={e => setRoles(current => (e.target.checked ? [...current, role] : current.filter(r => r !== role)))}
              />
              {humanize(role.toLowerCase())}
            </label>
          ))}
        </div>
      </fieldset>
      <Field label="Reason">
        {({ id }) => <textarea id={id} rows={3} className={cn(inputClass, "h-auto py-3")} value={reason} onChange={e => setReason(e.target.value)} />}
      </Field>
      {message && <Notice tone={message.tone}>{message.text}</Notice>}
      <Button type="submit" loading={pending} className="w-full sm:w-fit">
        Request invitation
      </Button>
    </form>
  );
}

export function AdministratorDetail() {
  const { id } = useParams<{ id: string }>();
  const valid = isUuid(id);
  const { resource, reload } = useAdminResource<Dict>(valid ? `/api/v1/admin/administrators/${id}` : null);
  const me = useAdmin();
  const canStatus = useCan("ADMIN_STATUS_CONTROL");
  const canSessions = useCan("ADMIN_SESSION_CONTROL");
  const canRoles = useCan("ADMIN_ROLE_MANAGE");
  const canProvision = useCan("ADMIN_PROVISION");
  if (!valid) return <Notice tone="error">This administrator link is not valid.</Notice>;
  const self = me.id === id;
  const request = (action: string, payload: Dict = {}) => ({ action, target_id: id, payload });
  return (
    <AdminPage title="Administrator" description={self ? "This is your own account. Changes to it must be made by another administrator." : undefined}>
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const held = ((data.assignments as Dict[]) ?? []).map(a => String(a.role));
          return (
            <>
              <Panel>
                <RecordView value={data as never} />
              </Panel>
              {!self && (
                <div className="grid gap-6 xl:grid-cols-2">
                  {canStatus && data.status === "ACTIVE" && (
                    <Panel title="Suspend" description="Takes effect at once and ends every session. Reactivation needs two-person approval.">
                      <ActionForm path={`/api/v1/admin/administrators/${id}/suspend`} fields={[{ name: "reason", label: "Reason", kind: "reason" }]} submit="Suspend" tone="danger" onDone={reload} />
                    </Panel>
                  )}
                  {canStatus && data.status === "SUSPENDED" && (
                    <Panel title="Request reactivation">
                      <ActionForm path="/api/v1/admin/approvals" fixed={request("ADMIN_REACTIVATE")} fields={[{ name: "reason", label: "Reason", kind: "reason" }]} submit="Request reactivation" onDone={reload} />
                    </Panel>
                  )}
                  {canSessions && (
                    <Panel title="End sessions">
                      <ActionForm path={`/api/v1/admin/administrators/${id}/sessions/end`} fields={[{ name: "reason", label: "Reason", kind: "reason" }]} submit="End all sessions" tone="danger" onDone={reload} />
                    </Panel>
                  )}
                  {canProvision && (
                    <Panel title="Request a reset" description="For a lost authenticator. Approval issues a new one-time invitation; the old password, authenticator and recovery codes stop working.">
                      <ActionForm path="/api/v1/admin/approvals" fixed={request("ADMIN_RESET")} fields={[{ name: "reason", label: "Reason", kind: "reason" }]} submit="Request reset" onDone={reload} />
                    </Panel>
                  )}
                  {canRoles && (
                    <Panel title="Grant a role" description="Needs a second administrator's approval.">
                      <ActionForm
                        path="/api/v1/admin/approvals"
                        fields={[
                          { name: "role", label: "Role", kind: "select", required: true, options: options(ROLES.filter(r => !held.includes(r))) },
                          { name: "reason", label: "Reason", kind: "reason" },
                        ]}
                        submit="Request grant"
                        onDone={reload}
                        transform={body => ({ ...request("ROLE_GRANT", { role: body.role }), reason: body.reason })}
                      />
                    </Panel>
                  )}
                  {canRoles && held.length > 0 && (
                    <Panel title="Remove a role" description="Takes effect at once.">
                      <ActionForm
                        path={`/api/v1/admin/administrators/${id}/roles/remove`}
                        fields={[
                          { name: "role", label: "Role", kind: "select", required: true, options: options(held) },
                          { name: "reason", label: "Reason", kind: "reason" },
                        ]}
                        submit="Remove role"
                        tone="danger"
                        onDone={reload}
                      />
                    </Panel>
                  )}
                </div>
              )}
            </>
          );
        }}
      </ResourceState>
    </AdminPage>
  );
}

/* ------------------------------------------------------------ emergency */

const SCOPES = ["ALL", "EXTERNAL_WITHDRAWAL", "INTERNAL_TRANSFER", "ONRAMP", "OFFRAMP", "PAY_ANYONE", "CONVERSION"];

export function Emergency() {
  const canSuspend = useCan("EMERGENCY_SUSPEND");
  const canRestore = useCan("EMERGENCY_RESTORE");
  const canConfig = useCan("CONFIGURATION_VIEW");
  const suspensions = useAdminResource<Dict>(canSuspend || canRestore ? "/api/v1/admin/emergency" : null);
  const configuration = useAdminResource<Dict>(canConfig ? "/api/v1/admin/configuration" : null);
  return (
    <AdminPage
      title="Emergency controls"
      description="Suspension stops new financial operations in its scope at once. Funds already in flight, refunds and reconciliation continue. Lifting a suspension needs two administrators."
    >
      {(canSuspend || canRestore) && (
        <ResourceState resource={suspensions.resource} reload={suspensions.reload}>
          {data => {
            const active = (data.active as Dict[]) ?? [];
            const asOptions = (key: string) => ((data[key] as string[]) ?? []).map(v => ({ value: v, label: v }));
            return (
              <>
                <Panel title="Active suspensions">
                  {active.length === 0 ? (
                    <p className="text-sm text-ink-500">Nothing is suspended.</p>
                  ) : (
                    <ul className="grid gap-3">
                      {active.map(item => (
                        <li key={String(item.id)} className="grid gap-3 rounded-panel bg-danger-soft/40 p-4">
                          <p className="flex flex-wrap items-center gap-2 text-sm font-medium text-ink-900">
                            <StatusTag value="SUSPENDED" /> {humanize(String(item.scope).toLowerCase())}
                            {item.network ? ` · ${item.network}` : ""}
                            {item.provider ? ` · ${item.provider}` : ""}
                          </p>
                          <RecordView value={item as never} depth={2} />
                          {canRestore &&
                            (item.restore_request ? (
                              <p className="text-sm text-ink-600">A restore request is waiting on the approvals page.</p>
                            ) : (
                              <ActionForm
                                path="/api/v1/admin/approvals"
                                fixed={{ action: "EMERGENCY_RESTORE", target_id: item.id, payload: {} }}
                                fields={[{ name: "reason", label: "Reason", kind: "reason" }]}
                                submit="Request restore"
                                onDone={suspensions.reload}
                              />
                            ))}
                        </li>
                      ))}
                    </ul>
                  )}
                </Panel>
                {canSuspend && (
                  <Panel title="Suspend operations" description="Requires a recent authenticator confirmation. Narrow the scope with a network or provider where you can.">
                    <ActionForm
                      path="/api/v1/admin/emergency"
                      fields={[
                        { name: "scope", label: "Scope", kind: "select", required: true, options: options(SCOPES) },
                        { name: "network", label: "Network (optional)", kind: "select", options: asOptions("networks") },
                        { name: "provider", label: "Provider (optional)", kind: "select", options: asOptions("providers") },
                        { name: "reason", label: "Reason", kind: "reason" },
                      ]}
                      submit="Suspend now"
                      tone="danger"
                      onDone={suspensions.reload}
                    />
                  </Panel>
                )}
                <Panel title="History">
                  <RecordTable rows={(data.history as never[]) ?? []} empty="No past suspensions." />
                </Panel>
              </>
            );
          }}
        </ResourceState>
      )}
      {canConfig && (
        <ResourceState resource={configuration.resource} reload={configuration.reload}>
          {data => {
            const { pricing, provider_bands: bands, funding_fees: funding, limits, ...rest } = data;
            return (
              <>
                <Panel
                  title="Pricing"
                  description="Read-only. The DeyPay fee per service and its history. Only the database administrator changes it, through the versioned pricing procedure with an approval reference; a quote already accepted keeps the policy it was priced with."
                >
                  <RecordTable rows={(pricing as never[]) ?? []} empty="No pricing recorded." />
                </Panel>
                <Panel
                  title="Payment partner limits"
                  description="The partner's per-payment band for each corridor, as it last stated it. A band not confirmed in the last two hours is not applied; DeyPay's own limits always apply as well."
                >
                  <RecordTable rows={(bands as never[]) ?? []} empty="No partner limits recorded yet." />
                </Panel>
                <Panel title="Funding network fees" description="Read-only. What a payment reserves for the network cost of funding it.">
                  <RecordTable rows={(funding as never[]) ?? []} empty="No funding fees configured." />
                </Panel>
                <Panel title="Customer limits" description="Read-only. Per payment, rolling 24 hours and rolling 30 days, per asset.">
                  <RecordTable rows={(limits as never[]) ?? []} empty="No limits configured." />
                </Panel>
                <Panel title="Configuration" description="Read-only. Assets, networks, limits and capabilities change only through reviewed migrations and deployment.">
                  <RecordView value={rest as never} depth={1} />
                </Panel>
              </>
            );
          }}
        </ResourceState>
      )}
    </AdminPage>
  );
}

/* ------------------------------------------------------------ settings */

function PasswordChange() {
  const [current, setCurrent] = React.useState("");
  const [next, setNext] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [message, setMessage] = React.useState<{ tone: "error" | "success"; text: string } | null>(null);
  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (next.length < 12) return setMessage({ tone: "error", text: "Use at least 12 characters, with upper- and lower-case letters, a digit and a special character." });
    setPending(true);
    const result = await adminRequest("/api/v1/admin/auth/password", { method: "POST", json: { current_password: current, new_password: next } });
    setPending(false);
    setCurrent("");
    setNext("");
    setMessage(result.ok ? { tone: "success", text: "Password changed. Your other sessions have ended." } : { tone: "error", text: result.message });
  }
  return (
    <form className="grid gap-4" onSubmit={submit} noValidate>
      <Field label="Current password">
        {({ id }) => <input id={id} type="password" autoComplete="current-password" className={inputClass} value={current} onChange={e => setCurrent(e.target.value)} />}
      </Field>
      <Field label="New password" hint="12–128 characters with upper- and lower-case letters, a digit and a special character.">
        {({ id, describedBy }) => (
          <input id={id} aria-describedby={describedBy} type="password" autoComplete="new-password" className={inputClass} value={next} onChange={e => setNext(e.target.value)} />
        )}
      </Field>
      {message && <Notice tone={message.tone}>{message.text}</Notice>}
      <Button type="submit" variant="ink" loading={pending} className="w-full sm:w-fit">
        Change password
      </Button>
    </form>
  );
}

export function Settings() {
  const { resource, reload } = useAdminResource<Dict>("/api/v1/admin/auth/security");
  const [replacing, setReplacing] = React.useState(false);
  const [codes, setCodes] = React.useState<string[] | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  async function endSession(session: string) {
    setError(null);
    const result = await adminRequest(`/api/v1/admin/auth/sessions/${session}`, { method: "DELETE" });
    if (!result.ok) setError(result.message);
    reload();
  }
  return (
    <AdminPage title="Your security" description="Your sessions, authenticator and password. Sessions end after inactivity and cannot be kept signed in.">
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const sessions = (data.sessions as Dict[]) ?? [];
          return (
            <>
              <Panel title="Account">
                <RecordView value={Object.fromEntries(Object.entries(data).filter(([k]) => k !== "sessions" && k !== "activity")) as never} depth={1} />
              </Panel>
              <Panel title="Sessions">
                {error && <Notice tone="error" className="mb-3">{error}</Notice>}
                <ul className="grid gap-2">
                  {sessions.map(session => (
                    <li key={String(session.id)} className="flex flex-wrap items-center justify-between gap-3 rounded-panel bg-paper-2/60 p-4">
                      <div className="min-w-0 text-sm">
                        <p className="font-medium text-ink-900">
                          {String(session.device ?? "Browser")} {session.current === true && <span className="text-brand-700">· This session</span>}
                        </p>
                        <RecordView value={{ created_at: session.created_at, last_seen_at: session.last_seen_at, expires_at: session.expires_at } as never} depth={2} />
                      </div>
                      {session.current !== true && (
                        <Button size="sm" variant="danger" onClick={() => endSession(String(session.id))}>
                          End
                        </Button>
                      )}
                    </li>
                  ))}
                </ul>
              </Panel>
              <Panel title="Recent activity">
                <RecordTable rows={(data.activity as never[]) ?? []} empty="No activity." />
              </Panel>
            </>
          );
        }}
      </ResourceState>
      <div className="grid gap-6 xl:grid-cols-2">
        <Panel title="Password">
          <PasswordChange />
        </Panel>
        <Panel title="Authenticator" description="Replacing it ends your other sessions and issues new recovery codes; the old codes stop working.">
          {codes ? (
            <RecoveryCodes
              codes={codes}
              onContinue={() => {
                setCodes(null);
                setReplacing(false);
                reload();
              }}
            />
          ) : replacing ? (
            <EnrollAuthenticator onDone={setCodes} />
          ) : (
            <Button variant="quiet" onClick={() => setReplacing(true)}>
              Replace authenticator
            </Button>
          )}
        </Panel>
      </div>
    </AdminPage>
  );
}
