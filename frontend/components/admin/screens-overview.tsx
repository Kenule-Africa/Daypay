"use client";

import * as React from "react";
import { ActionForm } from "@/components/admin/action-form";
import { AdminPage, Panel, useCan } from "@/components/admin/console-shell";
import { RecordTable, RecordView } from "@/components/admin/record-view";
import { ResourceState, useAdminResource } from "@/components/admin/resource";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { formatTime, humanize } from "@/lib/admin-format";

type Dict = Record<string, unknown>;
const asDict = (v: unknown): Dict => (v && typeof v === "object" && !Array.isArray(v) ? (v as Dict) : {});

function Stats({ values }: { values: Dict }) {
  const entries = Object.entries(values).filter(([, v]) => typeof v === "number" || typeof v === "string" || v === null);
  return (
    <dl className="grid grid-cols-2 gap-3 sm:grid-cols-3 xl:grid-cols-4">
      {entries.map(([key, value]) => (
        <div key={key} className="rounded-panel bg-paper-2/70 px-4 py-3">
          <dt className="text-xs text-ink-500">{humanize(key)}</dt>
          <dd className="mt-1 font-display text-xl font-semibold tabular-nums text-ink-950">
            {typeof value === "string" && key.endsWith("_at") ? <span className="text-sm">{formatTime(value)}</span> : String(value ?? "—")}
          </dd>
        </div>
      ))}
    </dl>
  );
}

/**
 * Real figures only, each section shown to its permission holders. Volume
 * is gross completed value per asset (not revenue), customer balances are
 * liabilities (not company assets), and no figure adds different assets.
 */
export function Dashboard() {
  const { resource, reload } = useAdminResource<Dict>("/api/v1/admin/dashboard");
  return (
    <AdminPage title="Overview" description="Live operational figures. Amounts are shown per asset and are never combined across assets.">
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const volume = asDict(data.volume);
          const liabilities = asDict(data.customer_liabilities);
          const revenue = asDict(data.revenue);
          const reconciliation = asDict(data.reconciliation);
          return (
            <>
              {Number(data.suspensions) > 0 && (
                <Notice tone="warning" title="Financial operations are suspended">
                  {String(data.suspensions)} emergency suspension(s) are in force. See Emergency controls.
                </Notice>
              )}
              <Panel title="Waiting for approval">
                <Stats values={asDict(data.approvals)} />
              </Panel>
              {"attention" in data && (
                <Panel title="Needs attention">
                  <Stats values={asDict(data.attention)} />
                </Panel>
              )}
              <div className="grid gap-6 xl:grid-cols-2">
                {"customers" in data && (
                  <Panel title="Customers">
                    <Stats values={asDict(data.customers)} />
                  </Panel>
                )}
                {"identity_verification" in data && (
                  <Panel title="Identity verification">
                    <Stats values={asDict(data.identity_verification)} />
                  </Panel>
                )}
              </div>
              {"volume" in data && (
                <Panel title={String(volume.label ?? "Completed gross volume")} description="Gross value of completed transactions per operation and asset. This is not revenue.">
                  <div className="grid gap-6 xl:grid-cols-2">
                    <div>
                      <h3 className="mb-2 text-sm font-semibold text-ink-700">Last 24 hours</h3>
                      <RecordTable rows={(volume.last_24h as never[]) ?? []} empty="No completed transactions in the last 24 hours." />
                    </div>
                    <div>
                      <h3 className="mb-2 text-sm font-semibold text-ink-700">Last 7 days</h3>
                      <RecordTable rows={(volume.last_7d as never[]) ?? []} empty="No completed transactions in the last 7 days." />
                    </div>
                  </div>
                </Panel>
              )}
              {"customer_liabilities" in data && (
                <Panel title="Customer balances" description={String(liabilities.label ?? "")}>
                  <RecordTable rows={(liabilities.assets as never[]) ?? []} empty="No customer balances." />
                </Panel>
              )}
              {"revenue" in data && (
                <Panel title="Recognised revenue" description={String(revenue.label ?? "")}>
                  <RecordTable rows={(revenue.rows as never[]) ?? []} empty="No revenue recognised in this period." />
                </Panel>
              )}
              {"reconciliation" in data && (
                <Panel title="Reconciliation">
                  <div className="grid gap-4">
                    <Stats values={{ queued: reconciliation.queued, ...asDict(reconciliation.open_cases) }} />
                    <RecordTable rows={(reconciliation.latest_runs as never[]) ?? []} empty="No reconciliation has run yet." />
                  </div>
                </Panel>
              )}
              <div className="grid gap-6 xl:grid-cols-3">
                {"support" in data && (
                  <Panel title="Support">
                    <Stats values={asDict(data.support)} />
                  </Panel>
                )}
                {"providers" in data && (
                  <Panel title="Providers">
                    <Stats values={asDict(data.providers)} />
                  </Panel>
                )}
                {"email" in data && (
                  <Panel title="Email (24 hours)">
                    <Stats values={asDict(data.email)} />
                  </Panel>
                )}
                {"security" in data && (
                  <Panel title="Administrator security">
                    <Stats values={asDict(data.security)} />
                  </Panel>
                )}
              </div>
              <p className="text-xs text-ink-500">Generated {formatTime(data.generated_at)}</p>
            </>
          );
        }}
      </ResourceState>
    </AdminPage>
  );
}

const ACTIONS = [
  { value: "ADMIN_PROVISION", label: "Provision an administrator" },
  { value: "ADMIN_RESET", label: "Reset an administrator's credentials" },
  { value: "ROLE_GRANT", label: "Grant a role" },
  { value: "ADMIN_REACTIVATE", label: "Reactivate an administrator" },
  { value: "CUSTOMER_RESTORE", label: "Lift a customer restriction" },
  { value: "EMERGENCY_RESTORE", label: "Lift an emergency suspension" },
];

function Decide({ request, onDone }: { request: Dict; onDone: () => void }) {
  const [result, setResult] = React.useState<Dict | null>(null);
  if (result?.invitation_link) {
    return (
      <Notice tone="success" title="Approved. Hand over this one-time link">
        <p>Give it to the administrator through a separate, trusted channel. It is shown only now and expires in 24 hours.</p>
        <code className="mt-2 block break-all rounded-control bg-white/70 p-2 font-mono text-xs">{String(result.invitation_link)}</code>
        <Button className="mt-3" size="sm" variant="quiet" onClick={onDone}>
          Done
        </Button>
      </Notice>
    );
  }
  return (
    <ActionForm
      path={`/api/v1/admin/approvals/${request.id}/decision`}
      fields={[
        { name: "approve", label: "Decision", kind: "select", required: true, options: [{ value: "true", label: "Approve" }, { value: "false", label: "Reject" }] },
        { name: "reason", label: "Reason", kind: "reason", min: 3 },
      ]}
      submit="Record decision"
      onDone={data => {
        const value = asDict(data);
        if (value.invitation_link) setResult(value);
        else onDone();
      }}
    />
  );
}

export function Approvals() {
  const { resource, reload } = useAdminResource<Dict>("/api/v1/admin/approvals");
  const canRequest = useCan("ADMIN_PROVISION", "ADMIN_ROLE_MANAGE", "ADMIN_STATUS_CONTROL", "CUSTOMER_RESTRICT", "EMERGENCY_RESTORE");
  const [open, setOpen] = React.useState<string | null>(null);
  return (
    <AdminPage
      title="Approvals"
      description="Two-person control: a request is decided by a different administrator holding the approving permission, never by its requester or its subject."
    >
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const pending = (data.administrative as Dict[]) ?? [];
          return (
            <>
              <Panel title="Administrative requests">
                {pending.length === 0 ? (
                  <p className="text-sm text-ink-500">No requests are waiting.</p>
                ) : (
                  <ul className="grid gap-3">
                    {pending.map(request => (
                      <li key={String(request.id)} className="rounded-panel bg-paper-2/60 p-4">
                        <RecordView value={request as never} depth={1} />
                        {request.can_decide === true && (
                          <div className="mt-4">
                            {open === request.id ? (
                              <Decide
                                request={request}
                                onDone={() => {
                                  setOpen(null);
                                  reload();
                                }}
                              />
                            ) : (
                              <Button size="sm" onClick={() => setOpen(String(request.id))}>
                                Decide
                              </Button>
                            )}
                          </div>
                        )}
                        {request.mine === true && (
                          <div className="mt-4">
                            <ActionForm
                              path={`/api/v1/admin/approvals/${request.id}/cancel`}
                              fields={[{ name: "reason", label: "Reason for cancelling", kind: "reason", min: 3 }]}
                              submit="Cancel request"
                              tone="ink"
                              onDone={reload}
                            />
                          </div>
                        )}
                      </li>
                    ))}
                  </ul>
                )}
              </Panel>
              {(["corrections", "withdrawal_resolutions", "payment_resolutions", "kyc_proposals"] as const).map(key =>
                Array.isArray(data[key]) && (data[key] as unknown[]).length > 0 ? (
                  <Panel key={key} title={humanize(key)} description="Decided on their own pages, where the full record and evidence are shown.">
                    <RecordTable rows={data[key] as never[]} />
                  </Panel>
                ) : null,
              )}
              <Panel title="Recent decisions">
                <RecordTable rows={(data.recent as never[]) ?? []} empty="No decisions yet." />
              </Panel>
            </>
          );
        }}
      </ResourceState>
      {canRequest && (
        <Panel
          title="New request"
          description={
            <>
              Terms by action: provisioning <code>{`{"email","display_name","roles":[…]}`}</code>; role grant <code>{`{"role"}`}</code>;
              customer restore <code>{`{"restriction_id"}`}</code>; others <code>{"{}"}</code>. The target is the administrator,
              customer or suspension concerned (none for provisioning).
            </>
          }
        >
          <ActionForm
            path="/api/v1/admin/approvals"
            fields={[
              { name: "action", label: "Action", kind: "select", required: true, options: ACTIONS },
              { name: "target_id", label: "Target ID", kind: "text" },
              { name: "payload", label: "Terms (JSON)", kind: "json" },
              { name: "reason", label: "Reason", kind: "reason" },
            ]}
            submit="Submit for approval"
            onDone={reload}
          />
        </Panel>
      )}
    </AdminPage>
  );
}
