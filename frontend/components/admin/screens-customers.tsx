"use client";

import { useParams } from "next/navigation";
import * as React from "react";
import { ManualReviews } from "./manual-reviews";
import { ActionForm } from "@/components/admin/action-form";
import { AdminPage, Panel, useCan } from "@/components/admin/console-shell";
import { ListScreen } from "@/components/admin/list-screen";
import { RecordTable, RecordView, StatusTag } from "@/components/admin/record-view";
import { ResourceState, useAdminResource } from "@/components/admin/resource";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { adminRequest, isUuid } from "@/lib/admin-api";
import { humanize } from "@/lib/admin-format";

type Dict = Record<string, unknown>;

const customerLinks = (field: string, value: string) =>
  field === "id" ? `/admin/customers/${value}` : field === "transaction_id" ? `/admin/transactions/${value}` : undefined;

export function Customers() {
  return (
    <AdminPage
      title="Customers"
      description="Search by exact customer ID, username, verified phone or email, or an email prefix of three or more characters. Contact details are masked unless revealed with a recorded reason."
    >
      <ListScreen
        path="/customers"
        linkFor={customerLinks}
        filters={[
          { name: "q", label: "Search", kind: "text", placeholder: "Username, email or ID" },
          {
            name: "status",
            label: "Status",
            kind: "select",
            options: ["REGISTERED", "CONTACT_VERIFIED", "KYC_REQUIRED", "KYC_PENDING", "KYC_APPROVED", "KYC_REJECTED", "RESTRICTED", "SUSPENDED", "CLOSED"].map(v => ({
              value: v,
              label: humanize(v.toLowerCase()),
            })),
          },
        ]}
        empty="No customers match."
      />
    </AdminPage>
  );
}

const RESTRICTIONS = [
  { value: "FINANCIAL_HOLD", label: "Financial hold (no spending)" },
  { value: "COMPLIANCE_REVIEW", label: "Compliance review" },
  { value: "ACCOUNT_SUSPENDED", label: "Suspend account (ends sessions)" },
];
const REASONS = ["SUSPECTED_FRAUD", "SANCTIONS_REVIEW", "AML_REVIEW", "ACCOUNT_TAKEOVER", "CUSTOMER_REQUEST", "LEGAL_ORDER", "CHARGEBACK_RISK", "OTHER"].map(v => ({
  value: v,
  label: humanize(v.toLowerCase()),
}));

export function CustomerDetail() {
  const { id } = useParams<{ id: string }>();
  const valid = isUuid(id);
  const { resource, reload } = useAdminResource<Dict>(valid ? `/api/v1/admin/customers/${id}` : null);
  const [revealed, setRevealed] = React.useState<Dict | null>(null);
  const canRestrict = useCan("CUSTOMER_RESTRICT");
  const canRevoke = useCan("CUSTOMER_SESSION_REVOKE");
  const canNote = useCan("CUSTOMER_NOTE");
  const canReveal = useCan("CUSTOMER_PII_VIEW");
  if (!valid) return <Notice tone="error">This customer link is not valid.</Notice>;
  return (
    <AdminPage title="Customer" description="Restrictions never move money. Lifting one needs a second administrator's approval.">
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const restrictions = (data.restrictions as Dict[]) ?? [];
          const entries = Object.entries(data).filter(([key]) => key !== "permissions");
          const scalars = Object.fromEntries(entries.filter(([, v]) => !Array.isArray(v) && (v === null || typeof v !== "object")));
          return (
            <>
              <Panel title="Profile">
                <RecordView value={scalars as never} depth={1} linkFor={customerLinks} />
              </Panel>
              {revealed && (
                <Panel title="Contact details" description="Revealed for your recorded reason. Leave this page when you no longer need them.">
                  <RecordView value={revealed as never} depth={1} />
                </Panel>
              )}
              {entries
                .filter(([key, value]) => !(key in scalars) && value !== null)
                .map(([key, value]) => (
                  <Panel key={key} title={humanize(key)}>
                    {Array.isArray(value) ? (
                      <RecordTable rows={value as never[]} linkFor={customerLinks} empty={`No ${humanize(key).toLowerCase()}.`} />
                    ) : (
                      <RecordView value={value as never} depth={1} linkFor={customerLinks} />
                    )}
                  </Panel>
                ))}
              <div className="grid gap-6 xl:grid-cols-2">
                {canReveal && !revealed && (
                  <Panel title="Reveal contact details" description="Recorded in the audit log with your reason. Requires a recent authenticator confirmation.">
                    <ActionForm
                      path={`/api/v1/admin/customers/${id}/reveal`}
                      fields={[{ name: "reason", label: "Reason", kind: "reason" }]}
                      submit="Reveal"
                      tone="ink"
                      onDone={value => setRevealed(value as Dict)}
                    />
                  </Panel>
                )}
                {canRestrict && (
                  <Panel title="Restrict account" description="Spending stops at once; in-flight operations, refunds and reconciliation continue.">
                    <ActionForm
                      path={`/api/v1/admin/customers/${id}/restrictions`}
                      fields={[
                        { name: "type", label: "Restriction", kind: "select", required: true, options: RESTRICTIONS },
                        { name: "reason_code", label: "Reason", kind: "select", required: true, options: REASONS },
                        { name: "note", label: "Note", kind: "reason" },
                      ]}
                      submit="Apply restriction"
                      tone="danger"
                      onDone={reload}
                    />
                  </Panel>
                )}
                {canRestrict &&
                  restrictions
                    .filter(r => r.active === true && !r.restore_request)
                    .map(restriction => (
                      <Panel key={String(restriction.id)} title="Request lifting a restriction" description="A different administrator with restriction approval must approve.">
                        <p className="mb-3 text-sm text-ink-600">
                          <StatusTag value={String(restriction.type ?? restriction.restriction_type ?? "RESTRICTION")} />
                        </p>
                        <ActionForm
                          path="/api/v1/admin/approvals"
                          fixed={{ action: "CUSTOMER_RESTORE", target_id: id, payload: { restriction_id: restriction.id } }}
                          fields={[{ name: "reason", label: "Reason", kind: "reason" }]}
                          submit="Request lifting"
                          onDone={reload}
                        />
                      </Panel>
                    ))}
                {canRevoke && (
                  <Panel title="End sessions" description="Signs the customer out everywhere.">
                    <ActionForm
                      path={`/api/v1/admin/customers/${id}/sessions/end`}
                      fields={[{ name: "reason", label: "Reason", kind: "reason" }]}
                      submit="End all sessions"
                      tone="danger"
                      onDone={reload}
                    />
                  </Panel>
                )}
                {canNote && (
                  <Panel title="Add internal note" description="Visible to administrators only. Notes cannot be edited or deleted.">
                    <ActionForm
                      path={`/api/v1/admin/customers/${id}/notes`}
                      fields={[
                        {
                          name: "category",
                          label: "Category",
                          kind: "select",
                          required: true,
                          options: ["GENERAL", "COMPLIANCE", "FINANCE", "SUPPORT", "SECURITY"].map(v => ({ value: v, label: humanize(v.toLowerCase()) })),
                        },
                        { name: "body", label: "Note", kind: "reason", min: 2 },
                      ]}
                      submit="Add note"
                      tone="ink"
                      onDone={reload}
                    />
                  </Panel>
                )}
              </div>
            </>
          );
        }}
      </ResourceState>
    </AdminPage>
  );
}

/**
 * Manual identity review under the existing evidence rules (DEC-043, PR #45):
 * approval is possible only where the queue marks it approvable; otherwise
 * the blockers are shown and only a decline or the provider's next step remains.
 */
export function KycReview() {
  const { resource, reload } = useAdminResource<Dict>("/api/v1/admin/kyc");
  const [open, setOpen] = React.useState<string | null>(null);
  return (
    <AdminPage title="Identity review" description="Review submitted evidence and verification decisions.">
      <ManualReviews />
      <ResourceState resource={resource} reload={reload}>
        {data => {
          const items = ((data.verifications as Dict[]) ?? []).map((item): Dict => ({ ...item, id: item.id ?? item.verification_id }));
          if (items.length === 0) return <Panel><p className="text-sm text-ink-500">No hosted verification cases are waiting for review.</p></Panel>;
          return (
            <div className="grid gap-4">
              {items.map(item => {
                const approvable = item.approvable === true;
                const blockers = (item.approval_blockers as string[]) ?? [];
                return (
                  <Panel key={String(item.id)}>
                    <RecordView value={item as never} depth={1} />
                    {!approvable && blockers.length > 0 && (
                      <Notice tone="warning" title="Approval is not available" className="mt-4">
                        {blockers.map(b => humanize(b.toLowerCase())).join("; ")}
                      </Notice>
                    )}
                    {data.can_decide === true && (
                      <div className="mt-4">
                        {open === item.id ? (
                          <ActionForm
                            path={`/api/v1/admin/kyc/${item.id}/decision`}
                            fields={[
                              {
                                name: "decision",
                                label: "Decision",
                                kind: "select",
                                required: true,
                                options: [...(approvable ? [{ value: "APPROVE", label: "Approve" }] : []), { value: "DECLINE", label: "Decline" }],
                              },
                              { name: "reason", label: "Reason", kind: "reason" },
                            ]}
                            submit="Record decision"
                            onDone={() => {
                              setOpen(null);
                              reload();
                            }}
                          />
                        ) : (
                          <Button size="sm" onClick={() => setOpen(String(item.id))}>
                            Review
                          </Button>
                        )}
                      </div>
                    )}
                  </Panel>
                );
              })}
            </div>
          );
        }}
      </ResourceState>
    </AdminPage>
  );
}

export function SupportQueue() {
  return (
    <AdminPage title="Support" description="Customer support cases and disputes.">
      <ListScreen
        path="/support"
        cursor="none"
        linkFor={(field, value) => (field === "id" ? `/admin/support/${value}` : field === "customer_id" ? `/admin/customers/${value}` : undefined)}
        filters={[
          {
            name: "status",
            label: "Status",
            kind: "select",
            options: ["OPEN", "IN_PROGRESS", "AWAITING_CUSTOMER", "RESOLVED", "CLOSED"].map(v => ({ value: v, label: humanize(v.toLowerCase()) })),
          },
        ]}
        empty="No cases."
      />
    </AdminPage>
  );
}

export function SupportCase() {
  const { id } = useParams<{ id: string }>();
  const valid = isUuid(id);
  const { resource, reload } = useAdminResource<Dict>(valid ? `/api/v1/admin/support/${id}` : null);
  const canRespond = useCan("SUPPORT_CASE_RESPOND");
  if (!valid) return <Notice tone="error">This case link is not valid.</Notice>;
  return (
    <AdminPage title="Support case">
      <ResourceState resource={resource} reload={reload}>
        {data => (
          <>
            <Panel>
              <RecordView value={data as never} linkFor={(field, value) => (field === "customer_id" ? `/admin/customers/${value}` : undefined)} />
            </Panel>
            {canRespond && (
              <Panel title="Respond" description="Replies are sent to the customer unless marked internal.">
                <ActionForm
                  path={`/api/v1/admin/support/${id}/responses`}
                  fields={[
                    { name: "body", label: "Message", kind: "reason", min: 2 },
                    { name: "internal_only", label: "Internal note only", kind: "boolean" },
                    {
                      name: "status",
                      label: "Set status",
                      kind: "select",
                      options: ["IN_PROGRESS", "AWAITING_CUSTOMER", "RESOLVED", "CLOSED"].map(v => ({ value: v, label: humanize(v.toLowerCase()) })),
                    },
                  ]}
                  submit="Send"
                  onDone={reload}
                />
              </Panel>
            )}
          </>
        )}
      </ResourceState>
    </AdminPage>
  );
}

/** Used by settings to replace or confirm session controls. */
export async function endSession(id: string) {
  return adminRequest(`/api/v1/admin/auth/sessions/${id}`, { method: "DELETE" });
}
