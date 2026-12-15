"use client";

import { RotateCw } from "lucide-react";
import * as React from "react";
import { Section } from "@/components/account/page-header";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { Switch } from "@/components/ui/switch";
import { describeFailure, request } from "@/lib/api";
import type { NotificationPreferences } from "@/lib/contracts";
import { marketingPreferenceFields, notificationPreferenceFields } from "@/lib/experience";

type Key = (typeof notificationPreferenceFields)[number]["key"] | (typeof marketingPreferenceFields)[number]["key"];

/**
 * GET and PATCH /api/v1/me/notification-preferences. Transactional email
 * categories default on; marketing topics stay off until the customer has
 * consented and switches each one on. Security and essential service
 * messages are not listed: they are always sent.
 */
export function NotificationPreferencesForm({ initial }: { initial: NotificationPreferences | null }) {
  const [preferences, setPreferences] = React.useState(initial);
  const [saving, setSaving] = React.useState<Key | null>(null);
  const [message, setMessage] = React.useState<{ tone: "success" | "error"; text: string } | null>(null);
  const [loading, setLoading] = React.useState(false);

  async function reload() {
    setLoading(true);
    const result = await request<NotificationPreferences>("/api/v1/me/notification-preferences");
    setLoading(false);
    if (result.ok && result.data) setPreferences(result.data);
    else if (!result.ok) setMessage({ tone: "error", text: describeFailure(result, "Notification preferences") });
  }

  async function change(key: Key, value: boolean) {
    setSaving(key);
    setMessage(null);
    const result = await request<NotificationPreferences>("/api/v1/me/notification-preferences", {
      method: "PATCH",
      json: { [key]: value },
    });
    setSaving(null);
    if (result.ok && result.data) {
      setPreferences(result.data);
      setMessage({ tone: "success", text: "Notification preference saved." });
    } else if (!result.ok && result.reason === "marketing_consent_required") {
      setMessage({
        tone: "error",
        text: "Turn on “Product news and offers” above first. Marketing topics need your consent.",
      });
    } else if (!result.ok) {
      setMessage({ tone: "error", text: `Your change wasn't saved. ${describeFailure(result, "Notification preferences")}` });
    }
  }

  if (!preferences) {
    return (
      <Section title="Email notifications by topic">
        <p className="text-ink-600">We couldn&apos;t load your notification topics right now.</p>
        <Button variant="soft" className="mt-5" onClick={reload} loading={loading}>
          <RotateCw aria-hidden /> Try again
        </Button>
        {message && (
          <Notice tone={message.tone} className="mt-4">
            {message.text}
          </Notice>
        )}
      </Section>
    );
  }

  const row = (field: { key: Key; label: string; detail: string }, disabled: boolean) => (
    <Row
      key={field.key}
      label={field.label}
      detail={field.detail}
      checked={preferences[field.key]}
      saving={saving === field.key}
      disabled={saving !== null || disabled}
      onChange={value => change(field.key, value)}
    />
  );

  return (
    <div id="notifications" className="grid scroll-mt-24 gap-5 lg:gap-6">
      <Section
        title="Email notifications by topic"
        description={
          preferences.email_notifications
            ? "In-app notifications are always kept. Security, sign-in and essential service emails are always sent."
            : "Optional emails are off for your account (Email notifications above). In-app notifications are still kept."
        }
      >
        <ul className="grid grid-cols-1 gap-1">{notificationPreferenceFields.map(field => row(field, !preferences.email_notifications))}</ul>
      </Section>
      <Section
        title="Marketing"
        description={
          preferences.marketing_consent
            ? "Choose the topics you want. You can switch them off at any time."
            : "Off unless you consent. Turn on “Product news and offers” above to choose topics."
        }
      >
        <ul className="grid grid-cols-1 gap-1">
          {marketingPreferenceFields.map(field => row(field, !preferences.marketing_consent && !preferences[field.key]))}
        </ul>
      </Section>
      <div aria-live="polite">{message && <Notice tone={message.tone}>{message.text}</Notice>}</div>
    </div>
  );
}

function Row({
  label,
  detail,
  checked,
  saving,
  disabled,
  onChange,
}: {
  label: string;
  detail: string;
  checked: boolean;
  saving: boolean;
  disabled: boolean;
  onChange: (value: boolean) => void;
}) {
  const id = React.useId();
  return (
    <li className="flex items-start gap-4 py-3">
      <div className="min-w-0 flex-1">
        <label htmlFor={id} className="font-medium text-ink-900">
          {label}
        </label>
        <p id={`${id}-description`} className="mt-0.5 text-sm leading-relaxed text-ink-500">
          {detail}
        </p>
      </div>
      <div className="flex items-center gap-3 pt-1.5">
        {saving && <Spinner label="Saving" className="text-ink-400" />}
        <Switch id={id} checked={checked} disabled={disabled} aria-describedby={`${id}-description`} onCheckedChange={onChange} />
      </div>
    </li>
  );
}
