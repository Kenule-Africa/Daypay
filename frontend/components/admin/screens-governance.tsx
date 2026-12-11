"use client";

import { useParams } from "next/navigation";
import { ActionForm } from "@/components/admin/action-form";
import { AdminPage, Panel, useCan } from "@/components/admin/console-shell";
import { ListScreen } from "@/components/admin/list-screen";
import { RecordView } from "@/components/admin/record-view";
import { ResourceState, useAdminResource } from "@/components/admin/resource";
import { Notice } from "@/components/ui/notice";

const isUuid = (value: string) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value);

export function RiskCases() {
  const canManage = useCan("RISK_CASE_MANAGE");
  return (
    <AdminPage
      title="Risk cases"
      description="Internal investigations. Resolving a case records the outcome and does not release a hold, approve identity, credit funds or lift a restriction."
    >
      <ListScreen
        path="/risk-cases"
        cursor="none"
        linkFor={(field, value) =>
          field === "id" ? `/admin/risk-cases/${value}` : field === "customer_id" ? `/admin/customers/${value}` : field === "transaction_id" ? `/admin/transactions/${value}` : undefined
        }
        empty="No risk cases."
      />
      {canManage && (
        <Panel title="Open a case" description="Associate a customer, a transaction, or both. Provider evidence and operator observations stay separate.">
          <ActionForm
            path="/api/v1/admin/risk-cases"
            submit="Open case"
            fields={[
              { name: "customer", label: "Customer", kind: "text", hint: "Customer identifier, if the case is about a person." },
              { name: "transaction", label: "Transaction", kind: "text", hint: "Transaction identifier, if the case is about a payment." },
              { name: "category", label: "Category", kind: "text", required: true, placeholder: "UNUSUAL_ACTIVITY" },
              {
                name: "severity",
                label: "Severity",
                kind: "select",
                required: true,
                options: ["LOW", "MEDIUM", "HIGH", "CRITICAL"].map(value => ({ value, label: value })),
              },
              { name: "summary", label: "Summary", kind: "reason", min: 10 },
            ]}
          />
        </Panel>
      )}
    </AdminPage>
  );
}

export function RiskCase() {
  const { id } = useParams<{ id: string }>();
  const valid = isUuid(id);
  const { resource, reload } = useAdminResource<Record<string, unknown>>(valid ? `/api/v1/admin/risk-cases/${id}` : null);
  const canManage = useCan("RISK_CASE_MANAGE");
  if (!valid) return <Notice tone="error">This case link is not valid.</Notice>;
  return (
    <AdminPage title="Risk case">
      <ResourceState resource={resource} reload={reload}>
        {data => (
          <Panel>
            <RecordView
              value={data as never}
              linkFor={(field, value) =>
                field === "customer_id" ? `/admin/customers/${value}` : field === "transaction_id" ? `/admin/transactions/${value}` : undefined
              }
            />
          </Panel>
        )}
      </ResourceState>
      {canManage && (
        <>
          <Panel title="Investigation note">
            <ActionForm path={`/api/v1/admin/risk-cases/${id}/notes`} fields={[{ name: "note", label: "Note", kind: "reason", min: 10 }]} submit="Add note" onDone={reload} />
          </Panel>
          <Panel title="Evidence" description="Provider evidence cites a provider record. An operator observation is this team's note and is not a screening result.">
            <ActionForm
              path={`/api/v1/admin/risk-cases/${id}/evidence`}
              submit="Attach"
              onDone={reload}
              fields={[
                { name: "source", label: "Source", kind: "select", required: true, options: [{ value: "PROVIDER", label: "Provider evidence" }, { value: "OPERATOR", label: "Operator observation" }] },
                { name: "reference", label: "Reference", kind: "text", required: true },
                { name: "note", label: "Note", kind: "reason", min: 10 },
              ]}
            />
          </Panel>
          <Panel title="Assignment">
            <ActionForm path={`/api/v1/admin/risk-cases/${id}/assignment`} fields={[{ name: "assignee", label: "Administrator", kind: "text", required: true }]} submit="Assign" onDone={reload} />
          </Panel>
          <Panel title="Status" description="Resolved cases stay resolved. This does not move money or change a customer's standing.">
            <ActionForm
              path={`/api/v1/admin/risk-cases/${id}/status`}
              submit="Update status"
              onDone={reload}
              fields={[
                { name: "status", label: "Status", kind: "select", required: true, options: ["INVESTIGATING", "ESCALATED", "RESOLVED"].map(value => ({ value, label: value })) },
                { name: "note", label: "Note", kind: "reason", min: 10 },
              ]}
            />
          </Panel>
        </>
      )}
    </AdminPage>
  );
}

export function AccessReviews() {
  const canPrepare = useCan("ADMIN_DIRECTORY_VIEW");
  const canDecide = useCan("ADMIN_STATUS_CONTROL", "ADMIN_ROLE_MANAGE");
  return (
    <AdminPage
      title="Access reviews"
      description="Periodic review of administrator access. A decision records retain, modify or revoke. Role changes still go through the existing two-person procedures. Nobody reviews their own access."
    >
      <ListScreen
        path="/access-reviews"
        cursor="none"
        linkFor={(field, value) => (field === "id" ? `/admin/administrators/${value}` : undefined)}
        empty="No administrators."
      />
      {canPrepare && (
        <Panel title="Prepare due reviews" description="Opens a review for each active administrator who has none in the current interval.">
          <ActionForm path="/api/v1/admin/access-reviews" fields={[]} submit="Prepare reviews" />
        </Panel>
      )}
      {canDecide && (
        <Panel title="Record a decision" description="Modify and revoke are instructions for the existing role and status procedures. This form does not change roles by itself.">
          <ActionForm
            path="/api/v1/admin/access-reviews/decisions"
            fields={[
              { name: "review", label: "Review", kind: "text", required: true, hint: "The open review identifier." },
              { name: "decision", label: "Decision", kind: "select", required: true, options: ["RETAIN", "MODIFY", "REVOKE"].map(value => ({ value, label: value })) },
              { name: "note", label: "Note", kind: "reason", min: 10 },
            ]}
            submit="Record decision"
          />
        </Panel>
      )}
    </AdminPage>
  );
}
