"use client";

import Link from "next/link";
import * as React from "react";
import { AdminPage, Panel, useCan } from "@/components/admin/console-shell";
import { ResourceState, useAdminResource } from "@/components/admin/resource";
import { Button } from "@/components/ui/button";
import { Field, inputClass } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { adminRequest } from "@/lib/admin-api";
import {
  MUTABLE_CATEGORIES,
  WEEKDAYS,
  categoryLabel,
  healthLabel,
  healthTone,
  relativeTime,
  settingsChanges,
  toggleMuted,
  weekdayName,
} from "@/lib/admin-alerts";
import { formatTime } from "@/lib/admin-format";
import { cn } from "@/lib/utils";

type OrgSettings = {
  weekly_enabled: boolean;
  weekly_weekday: number;
  weekly_time: string;
  daily_enabled: boolean;
  daily_time: string;
  timezone: string;
  informational_email: boolean;
  escalation_minutes: number;
  oversight_enabled: boolean;
  hourly_email_cap: number;
  updated_at: string | null;
  updated_by: string | null;
};

type Recipient = { list: string; user_id: string; name: string; status: string };

type View = {
  mine: { email_muted: string[]; informational_email: boolean | null; informational_email_default: boolean; daily_reminder: boolean };
  mutable_categories: string[];
  mandatory: string;
  can_manage: boolean;
  settings: OrgSettings | null;
  recipients: Recipient[] | null;
  latest_run: { started_at: string; finished_at: string | null; revision: string | null } | null;
  reports: { id: string; kind: string; scheduled_for: string; status: string | null; recipients: number }[] | null;
};

const LISTS = [
  { value: "WEEKLY_REPORT", label: "Weekly health report", hint: "Administrators who may see configuration or revenue." },
  { value: "ESCALATION", label: "Escalations", hint: "Told when action items stay open past the escalation time." },
  { value: "OVERSIGHT", label: "Critical oversight", hint: "Also told about every critical alert. When empty, administrators who manage roles are told." },
];

function Toggle({ label, hint, checked, onChange, disabled }: { label: string; hint?: string; checked: boolean; onChange: (v: boolean) => void; disabled?: boolean }) {
  const id = React.useId();
  return (
    <div className="flex items-start justify-between gap-4 py-3">
      <div className="min-w-0">
        <label htmlFor={id} className="text-sm font-medium text-ink-900">
          {label}
        </label>
        {hint && <p className="mt-0.5 text-xs leading-relaxed text-ink-500">{hint}</p>}
      </div>
      <button
        id={id}
        type="button"
        role="switch"
        aria-checked={checked}
        disabled={disabled}
        onClick={() => onChange(!checked)}
        className={cn(
          "relative h-6 w-11 shrink-0 rounded-full transition-colors disabled:cursor-not-allowed disabled:opacity-50",
          checked ? "bg-brand-500" : "bg-ink-900/15",
        )}
      >
        <span className={cn("absolute top-0.5 size-5 rounded-full bg-white shadow-soft transition-[left]", checked ? "left-[1.375rem]" : "left-0.5")} />
      </button>
    </div>
  );
}

function MyPreferences({ view, onSaved }: { view: View; onSaved: () => void }) {
  const [muted, setMuted] = React.useState<string[]>(view.mine.email_muted);
  const [informational, setInformational] = React.useState<string>(
    view.mine.informational_email === null ? "" : view.mine.informational_email ? "true" : "false",
  );
  const [daily, setDaily] = React.useState(view.mine.daily_reminder);
  const [pending, setPending] = React.useState(false);
  const [message, setMessage] = React.useState<{ tone: "error" | "success"; text: string } | null>(null);

  async function save() {
    setPending(true);
    setMessage(null);
    const result = await adminRequest("/api/v1/admin/alert-settings/mine", {
      method: "POST",
      json: { email_muted: muted, informational_email: informational === "" ? null : informational === "true", daily_reminder: daily },
    });
    setPending(false);
    setMessage(result.ok ? { tone: "success", text: "Your notification preferences are saved." } : { tone: "error", text: result.message });
    if (result.ok) onSaved();
  }

  return (
    <Panel title="Your email preferences" description="Every notification always appears in the console. These choices only change what is also emailed to you.">
      <Notice tone="info" className="mb-4">
        {view.mandatory}
      </Notice>
      <fieldset>
        <legend className="text-sm font-medium text-ink-900">Email me about</legend>
        <div className="mt-2 grid gap-x-6 sm:grid-cols-2">
          {MUTABLE_CATEGORIES.map(category => (
            <Toggle key={category} label={categoryLabel(category)} checked={!muted.includes(category)} onChange={() => setMuted(m => toggleMuted(m, category))} />
          ))}
        </div>
      </fieldset>
      <div className="mt-2 grid gap-4 border-t border-ink-900/[0.06] pt-4 sm:grid-cols-2">
        <Field label="Informational emails" hint={`Organisation default: ${view.mine.informational_email_default ? "emailed" : "console only"}.`}>
          {({ id, describedBy }) => (
            <select id={id} aria-describedby={describedBy} className={inputClass} value={informational} onChange={e => setInformational(e.target.value)}>
              <option value="">Use the organisation default</option>
              <option value="true">Email me</option>
              <option value="false">Console only</option>
            </select>
          )}
        </Field>
        <div className="sm:pt-5">
          <Toggle label="Daily outstanding-action summary" hint="Sent only on days when something is waiting for your roles." checked={daily} onChange={setDaily} />
        </div>
      </div>
      {message && (
        <Notice tone={message.tone} className="mt-3">
          {message.text}
        </Notice>
      )}
      <Button variant="ink" className="mt-4 w-full sm:w-fit" loading={pending} onClick={save}>
        Save preferences
      </Button>
    </Panel>
  );
}

function OrganisationSettings({ settings, canManage, onSaved }: { settings: OrgSettings; canManage: boolean; onSaved: () => void }) {
  const [draft, setDraft] = React.useState<OrgSettings>(settings);
  const [reason, setReason] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [message, setMessage] = React.useState<{ tone: "error" | "success"; text: string } | null>(null);
  const set = <K extends keyof OrgSettings>(key: K, value: OrgSettings[K]) => setDraft(d => ({ ...d, [key]: value }));
  const changes = settingsChanges(settings, draft);
  const dirty = Object.keys(changes).length > 0;

  async function save() {
    setMessage(null);
    if (reason.trim().length < 10) return setMessage({ tone: "error", text: "Give a reason of at least 10 characters; it is recorded in the audit log." });
    setPending(true);
    const result = await adminRequest("/api/v1/admin/alert-settings", { method: "POST", json: { settings: changes, reason: reason.trim() } });
    setPending(false);
    if (!result.ok) return setMessage({ tone: "error", text: result.message });
    setReason("");
    setMessage({ tone: "success", text: "Organisation alert settings are updated." });
    onSaved();
  }

  const readOnly = !canManage;
  const number = (value: string, fallback: number) => (/^\d{1,5}$/.test(value) ? Number(value) : fallback);

  return (
    <Panel
      title="Organisation schedule and delivery"
      description={
        readOnly
          ? "Only administrators who manage roles can change these settings."
          : "Changes need a recent authenticator confirmation and are recorded in the audit log."
      }
    >
      <div className="grid gap-x-8 lg:grid-cols-2">
        <div>
          <Toggle label="Weekly health report" checked={draft.weekly_enabled} onChange={v => set("weekly_enabled", v)} disabled={readOnly} />
          <div className="grid grid-cols-2 gap-3 pb-3">
            <Field label="Day">
              {({ id }) => (
                <select id={id} disabled={readOnly} className={inputClass} value={draft.weekly_weekday} onChange={e => set("weekly_weekday", Number(e.target.value))}>
                  {WEEKDAYS.map((day, index) => (
                    <option key={day} value={index + 1}>
                      {day}
                    </option>
                  ))}
                </select>
              )}
            </Field>
            <Field label="Time">
              {({ id }) => <input id={id} type="time" disabled={readOnly} className={inputClass} value={draft.weekly_time} onChange={e => set("weekly_time", e.target.value)} />}
            </Field>
          </div>
          <Toggle label="Daily outstanding-action summary" checked={draft.daily_enabled} onChange={v => set("daily_enabled", v)} disabled={readOnly} />
          <div className="grid grid-cols-2 gap-3 pb-3">
            <Field label="Time">
              {({ id }) => <input id={id} type="time" disabled={readOnly} className={inputClass} value={draft.daily_time} onChange={e => set("daily_time", e.target.value)} />}
            </Field>
            <Field label="Time zone">
              {({ id }) => (
                <input id={id} disabled={readOnly} autoComplete="off" className={inputClass} value={draft.timezone} onChange={e => set("timezone", e.target.value)} />
              )}
            </Field>
          </div>
        </div>
        <div>
          <Toggle
            label="Email informational notices"
            hint="Default for administrators who have not chosen; critical and action alerts are always emailed."
            checked={draft.informational_email}
            onChange={v => set("informational_email", v)}
            disabled={readOnly}
          />
          <Toggle
            label="Critical oversight"
            hint="Copy every critical alert to the oversight list."
            checked={draft.oversight_enabled}
            onChange={v => set("oversight_enabled", v)}
            disabled={readOnly}
          />
          <div className="grid grid-cols-2 gap-3 py-3">
            <Field label="Escalate after (minutes)">
              {({ id }) => (
                <input
                  id={id}
                  inputMode="numeric"
                  disabled={readOnly}
                  className={inputClass}
                  value={String(draft.escalation_minutes)}
                  onChange={e => set("escalation_minutes", number(e.target.value, draft.escalation_minutes))}
                />
              )}
            </Field>
            <Field label="Emails per hour, per person">
              {({ id }) => (
                <input
                  id={id}
                  inputMode="numeric"
                  disabled={readOnly}
                  className={inputClass}
                  value={String(draft.hourly_email_cap)}
                  onChange={e => set("hourly_email_cap", number(e.target.value, draft.hourly_email_cap))}
                />
              )}
            </Field>
          </div>
          <p className="text-xs leading-relaxed text-ink-500">Critical alerts are never held back by the hourly limit.</p>
        </div>
      </div>
      <p className="mt-3 text-xs text-ink-500">
        Weekly report: {draft.weekly_enabled ? `${weekdayName(draft.weekly_weekday)} at ${draft.weekly_time} (${draft.timezone})` : "off"}.
        {settings.updated_at && ` Last changed ${formatTime(settings.updated_at)}${settings.updated_by ? ` by ${settings.updated_by}` : ""}.`}
      </p>
      {canManage && (
        <div className="mt-4 grid gap-3 border-t border-ink-900/[0.06] pt-4">
          <Field label="Reason for the change" hint="Recorded in the audit log with the before and after values.">
            {({ id, describedBy }) => (
              <textarea id={id} aria-describedby={describedBy} rows={2} className={cn(inputClass, "h-auto py-3")} value={reason} onChange={e => setReason(e.target.value)} />
            )}
          </Field>
          {message && <Notice tone={message.tone}>{message.text}</Notice>}
          <Button variant="ink" className="w-full sm:w-fit" disabled={!dirty} loading={pending} onClick={save}>
            Save organisation settings
          </Button>
        </div>
      )}
    </Panel>
  );
}

function Recipients({ recipients, canManage, onSaved }: { recipients: Recipient[]; canManage: boolean; onSaved: () => void }) {
  const canDirectory = useCan("ADMIN_DIRECTORY_VIEW");
  const directory = useAdminResource<{ administrators?: { id: string; display_name: string; status: string }[] }>(
    canManage && canDirectory ? "/api/v1/admin/administrators" : null,
  );
  const [list, setList] = React.useState(LISTS[0].value);
  const [administrator, setAdministrator] = React.useState("");
  const [reason, setReason] = React.useState("");
  const [pending, setPending] = React.useState<string | null>(null);
  const [message, setMessage] = React.useState<{ tone: "error" | "success"; text: string } | null>(null);
  const active =
    directory.resource.state === "ready" ? (directory.resource.data.administrators ?? []).filter(a => a.status === "ACTIVE") : [];

  async function change(target: { list: string; administrator: string; member: boolean }) {
    setMessage(null);
    if (reason.trim().length < 10) return setMessage({ tone: "error", text: "Give a reason of at least 10 characters first; it is recorded in the audit log." });
    if (!target.administrator) return setMessage({ tone: "error", text: "Choose an administrator." });
    const key = `${target.list}:${target.administrator}:${target.member}`;
    setPending(key);
    const result = await adminRequest("/api/v1/admin/alert-settings/recipients", { method: "POST", json: { ...target, reason: reason.trim() } });
    setPending(null);
    if (!result.ok) return setMessage({ tone: "error", text: result.message });
    setMessage({ tone: "success", text: target.member ? "Recipient added." : "Recipient removed." });
    setAdministrator("");
    onSaved();
  }

  return (
    <Panel title="Recipient lists" description="Who receives the weekly report, escalations and critical oversight copies, in addition to role-based routing.">
      <div className="grid gap-4 lg:grid-cols-3">
        {LISTS.map(item => {
          const members = recipients.filter(r => r.list === item.value);
          return (
            <section key={item.value} className="rounded-panel bg-paper-2/60 p-4">
              <h3 className="text-sm font-semibold text-ink-900">{item.label}</h3>
              <p className="mt-0.5 text-xs leading-relaxed text-ink-500">{item.hint}</p>
              {members.length === 0 ? (
                <p className="mt-3 text-sm text-ink-500">No one is on this list.</p>
              ) : (
                <ul className="mt-3 grid gap-1.5">
                  {members.map(member => (
                    <li key={member.user_id} className="flex items-center justify-between gap-2 text-sm">
                      <span className="min-w-0 truncate text-ink-800">
                        {member.name}
                        {member.status !== "ACTIVE" && <span className="text-xs text-ink-500"> · {member.status.toLowerCase()}</span>}
                      </span>
                      {canManage && (
                        <Button
                          size="sm"
                          variant="ghost"
                          loading={pending === `${item.value}:${member.user_id}:false`}
                          onClick={() => change({ list: item.value, administrator: member.user_id, member: false })}
                        >
                          Remove
                        </Button>
                      )}
                    </li>
                  ))}
                </ul>
              )}
            </section>
          );
        })}
      </div>
      {canManage && (
        <div className="mt-5 grid gap-3 border-t border-ink-900/[0.06] pt-4 sm:grid-cols-2">
          <Field label="List">
            {({ id }) => (
              <select id={id} className={inputClass} value={list} onChange={e => setList(e.target.value)}>
                {LISTS.map(item => (
                  <option key={item.value} value={item.value}>
                    {item.label}
                  </option>
                ))}
              </select>
            )}
          </Field>
          <Field label="Administrator" hint={active.length === 0 ? "Paste the administrator's ID from the Administrators page." : undefined}>
            {({ id, describedBy }) =>
              active.length > 0 ? (
                <select id={id} className={inputClass} value={administrator} onChange={e => setAdministrator(e.target.value)}>
                  <option value="">Choose…</option>
                  {active.map(a => (
                    <option key={a.id} value={a.id}>
                      {a.display_name}
                    </option>
                  ))}
                </select>
              ) : (
                <input id={id} aria-describedby={describedBy} autoComplete="off" className={inputClass} value={administrator} onChange={e => setAdministrator(e.target.value.trim())} />
              )
            }
          </Field>
          <Field label="Reason" className="sm:col-span-2" hint="Used for the next add or remove; recorded in the audit log.">
            {({ id, describedBy }) => (
              <textarea id={id} aria-describedby={describedBy} rows={2} className={cn(inputClass, "h-auto py-3")} value={reason} onChange={e => setReason(e.target.value)} />
            )}
          </Field>
          {message && <Notice tone={message.tone} className="sm:col-span-2">{message.text}</Notice>}
          <Button
            variant="ink"
            className="w-full sm:col-span-2 sm:w-fit"
            loading={pending === `${list}:${administrator}:true`}
            onClick={() => change({ list, administrator, member: true })}
          >
            Add to list
          </Button>
        </div>
      )}
    </Panel>
  );
}

function Monitoring({ view }: { view: View }) {
  const run = view.latest_run;
  const [now] = React.useState(() => Date.now());
  const stale = !run || now - new Date(run.started_at).getTime() > 5 * 60_000;
  return (
    <Panel title="Monitoring and reports" description="The admin process checks for alert conditions every minute. A stopped check cannot alert about itself; the independent uptime monitor covers a complete outage.">
      {stale || !run ? (
        <Notice tone="warning" title={run ? "Alert checks have stopped" : "Alert checks have not run yet"}>
          {run
            ? `The last check started ${relativeTime(run.started_at)} (${formatTime(run.started_at)}). Check that the admin process is running with alerts enabled.`
            : "No alert check has been recorded. Alerts start once the admin process runs with alerts enabled."}
        </Notice>
      ) : (
        <p className="text-sm text-ink-700">
          Last check {relativeTime(run.started_at)}
          {run.revision && <span className="text-ink-500"> · revision {run.revision.slice(0, 12)}</span>}
        </p>
      )}
      <h3 className="mt-5 text-sm font-semibold text-ink-900">Recent weekly reports</h3>
      {view.reports && view.reports.length > 0 ? (
        <ul className="mt-2 grid gap-1.5">
          {view.reports.map(report => (
            <li key={report.id}>
              <Link href={`/admin/reports/${report.id}`} className="flex items-center justify-between gap-3 rounded-panel bg-paper-2/60 px-3 py-2.5 text-sm hover:bg-paper-2">
                <span className="text-ink-800">{formatTime(report.scheduled_for)}</span>
                <span className={cn("rounded-full px-2 py-0.5 text-[0.6875rem] font-semibold", healthTone(report.status ?? "UNKNOWN"))}>
                  {healthLabel(report.status ?? "UNKNOWN")}
                </span>
              </Link>
            </li>
          ))}
        </ul>
      ) : (
        <p className="mt-2 text-sm text-ink-500">No weekly report has been generated yet.</p>
      )}
    </Panel>
  );
}

/** Personal email preferences, and organisation alert settings for those allowed. */
export function AlertSettings() {
  const { resource, reload } = useAdminResource<View>("/api/v1/admin/alert-settings");
  return (
    <AdminPage title="Alert settings" description="How you are told about work that needs attention, and when health reports and reminders are sent.">
      <ResourceState resource={resource} reload={reload}>
        {view => (
          <>
            <MyPreferences key={JSON.stringify(view.mine)} view={view} onSaved={reload} />
            {view.settings && <OrganisationSettings key={view.settings.updated_at ?? "initial"} settings={view.settings} canManage={view.can_manage} onSaved={reload} />}
            {view.recipients && <Recipients recipients={view.recipients} canManage={view.can_manage} onSaved={reload} />}
            {view.settings && <Monitoring view={view} />}
          </>
        )}
      </ResourceState>
    </AdminPage>
  );
}
