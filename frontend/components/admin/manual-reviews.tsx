"use client";

import * as React from "react";
import { Panel, useCan } from "@/components/admin/console-shell";
import { ResourceState, useAdminResource } from "@/components/admin/resource";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { adminRequest } from "@/lib/admin-api";
import { humanize } from "@/lib/admin-format";

type Review = { id: string; customer_id: string; status: string; review_checks: string[]; single_reviewer: boolean;
  document_type: string; history: { decision: string; reviewer_id: string; at: string; reason: string }[] | null };
type Evidence = { legal_name: string; date_of_birth: string; residential_address: string; country: string; document: string; selfie: string };
const reasons: Record<string, string[]> = { APPROVE: ["CHECKS_PASSED"], REJECT: ["IDENTITY_UNVERIFIED","DOCUMENT_INVALID","COMPLIANCE_REVIEW"],
  CORRECTIONS: ["UNREADABLE_DOCUMENT","SELFIE_REQUIRED","DETAILS_INCOMPLETE","DOCUMENT_EXPIRED"], REVOKE: ["IDENTITY_UNVERIFIED","DOCUMENT_INVALID","COMPLIANCE_REVIEW"] };

function ReviewCase({ item, reload }: { item: Review; reload: () => void }) {
  const canDecide = useCan("KYC_REVIEW_DECIDE");
  const [evidence, setEvidence] = React.useState<Evidence | null>(null);
  const [message, setMessage] = React.useState("");
  const [busy, setBusy] = React.useState(false);
  const [checks, setChecks] = React.useState<Record<string, boolean>>({});
  const [decision, setDecision] = React.useState(item.status === "APPROVED" ? "REVOKE" : "APPROVE");
  const actionable = ["SUBMITTED","MANUAL_REVIEW","APPROVED"].includes(item.status);
  const path = "/api/v1/admin/kyc/manual/" + item.id;
  async function reveal() {
    setBusy(true);
    const r = await adminRequest<Evidence>(path + "/evidence", { method:"POST" });
    setBusy(false);
    if (r.ok) { setMessage(""); setEvidence(r.data); } else setMessage(r.message);
  }
  async function decide(e: React.FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const reason = new FormData(e.currentTarget).get("reason");
    setBusy(true);
    const r = await adminRequest<{result:string}>(path + "/decision", {method:"POST",json:{decision,reason,checks}});
    setBusy(false);
    if (!r.ok) {setMessage(r.message); return;}
    setEvidence(null); setChecks({});
    setMessage(r.data.result === "PROPOSED" ? "Proposal recorded. A second reviewer must confirm." : humanize(r.data.result));
    reload();
  }
  return <Panel><h3 className="font-semibold">{humanize(item.document_type)} · {humanize(item.status)}</h3>
    <p className="break-all text-sm">Case {item.id} · Customer {item.customer_id}</p>
    <p className="text-sm">{item.single_reviewer && item.status !== "APPROVED"
      ? "You can complete this review directly." : "A second authorized reviewer must confirm the decision."}</p>
    {item.history?.map((h,i) => <p key={i} className="break-words text-sm">{humanize(h.decision)} · {humanize(h.reason)} · {h.at} · {h.reviewer_id}</p>)}
    <Button variant="soft" className="mt-3" loading={busy} onClick={evidence ? () => setEvidence(null) : reveal}>{evidence ? "Close evidence" : "View evidence"}</Button>
    {evidence && <div className="mt-3 grid gap-3"><p>{evidence.legal_name} · {evidence.date_of_birth}</p><p>{evidence.residential_address}, {evidence.country}</p>
      {(["document","selfie"] as const).map(k => <figure key={k}><figcaption>{humanize(k)}</figcaption>
        {/* eslint-disable-next-line @next/next/no-img-element */}
        <img className="max-h-96 max-w-full object-contain" alt={k === "document" ? "Submitted identity document" : "Customer selfie"} src={"data:image/jpeg;base64," + evidence[k]} /></figure>)}
      {canDecide && actionable && <form onSubmit={decide} className="grid gap-3">
        <fieldset><legend>Record the checks you completed</legend>{item.review_checks.map(k => <label key={k} className="flex min-h-11 items-center gap-2">
          <input type="checkbox" checked={!!checks[k]} onChange={e => setChecks({...checks,[k]:e.target.checked})} />{humanize(k)}</label>)}</fieldset>
        <label>Decision <select value={decision} onChange={e=>setDecision(e.target.value)}>{(item.status === "APPROVED" ? ["REVOKE"] : ["APPROVE","REJECT","CORRECTIONS"]).map(k=><option key={k} value={k}>{humanize(k)}</option>)}</select></label>
        <label>Reason <select key={decision} name="reason">{reasons[decision].map(k=><option key={k} value={k}>{humanize(k)}</option>)}</select></label>
        <Button type="submit" loading={busy} disabled={decision === "APPROVE" && !item.review_checks.every(k=>checks[k])}>Record decision</Button>
      </form>}
    </div>}
    {message && <Notice className="mt-3">{message}</Notice>}
  </Panel>;
}

export function ManualReviews() {
  const [after,setAfter]=React.useState("");
  const {resource,reload}=useAdminResource<{items:Review[]}>("/api/v1/admin/kyc/manual"+(after?"?after="+after:""));
  return <ResourceState resource={resource} reload={reload}>{({items})=><div className="mb-5 grid gap-3">
    <h2 className="font-semibold">Manual identity cases</h2>
    {!items.length && <p>No cases on this page.</p>}
    {items.map(item=><ReviewCase item={item} key={item.id+item.status} reload={reload} />)}
    {items.length===50 && <Button onClick={()=>setAfter(items[49].id)}>Next cases</Button>}
    {after && <Button variant="soft" onClick={()=>setAfter("")}>First page</Button>}
  </div>}</ResourceState>;
}
