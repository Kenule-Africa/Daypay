"use client";

import { LifeBuoy, Send, XCircle } from "lucide-react";
import { useRouter } from "next/navigation";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { Field, Input } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { request } from "@/lib/api";
import type { SupportCase } from "@/lib/contracts";
import { supportCategories, supportDraftProblems, supportFailure } from "@/lib/experience";
import { newIdempotencyKey } from "@/lib/transfers";

const textArea =
  "min-h-36 w-full rounded-control border border-ink-900/10 bg-surface px-3.5 py-3 text-[0.9375rem] text-ink-900 outline-none transition-colors focus:border-brand-500 focus:ring-2 focus:ring-brand-500/20 aria-[invalid=true]:border-danger";

/**
 * Opens a support case (POST /api/v1/support/tickets). Retries reuse one
 * Idempotency-Key, so a slow network never opens the case twice. Text only:
 * DeyPay never asks for a password, PIN, code or document here.
 */
export function NewSupportCase({ reference }: { reference?: string }) {
  const router = useRouter();
  const [category, setCategory] = React.useState(reference ? "pending_transaction" : "");
  const [subject, setSubject] = React.useState("");
  const [description, setDescription] = React.useState("");
  const [transaction, setTransaction] = React.useState(reference ?? "");
  const [key] = React.useState(newIdempotencyKey);
  const [problems, setProblems] = React.useState<string[]>([]);
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    const found = supportDraftProblems({ category, subject, description });
    setProblems(found);
    if (found.length > 0) return;
    setPending(true);
    const result = await request<SupportCase>("/api/v1/support/tickets", {
      method: "POST",
      headers: { "Idempotency-Key": key },
      json: {
        category,
        subject: subject.trim(),
        description: description.trim(),
        transaction_reference: transaction.trim() || null,
      },
    });
    setPending(false);
    if (!result.ok) {
      setError(supportFailure(result.code, result.status));
      return;
    }
    router.push(`/app/support/${result.data.id}`);
  }

  return (
    <form onSubmit={submit} noValidate className="grid max-w-2xl gap-5 rounded-feature bg-surface p-5 shadow-soft sm:p-7">
      <Field label="What is it about?" error={problems.includes("category") ? "Choose a topic." : undefined}>
        {({ id, describedBy, invalid }) => (
          <select
            id={id}
            aria-describedby={describedBy}
            aria-invalid={invalid || undefined}
            value={category}
            onChange={event => setCategory(event.target.value)}
            className="h-11 w-full rounded-control border border-ink-900/10 bg-surface px-3 text-[0.9375rem] text-ink-900"
          >
            <option value="">Choose a topic</option>
            {supportCategories.map(option => (
              <option key={option.value} value={option.value}>
                {option.label}
              </option>
            ))}
          </select>
        )}
      </Field>
      <Field label="Subject" error={problems.includes("subject") ? "Use 3 to 120 characters." : undefined}>
        {({ id, describedBy, invalid }) => (
          <Input
            id={id}
            aria-describedby={describedBy}
            invalid={invalid}
            value={subject}
            maxLength={120}
            onChange={event => setSubject(event.target.value)}
          />
        )}
      </Field>
      <Field
        label="Transaction reference (optional)"
        hint="From the receipt or activity. Only your own transactions can be linked."
      >
        {({ id, describedBy }) => (
          <Input
            id={id}
            aria-describedby={describedBy}
            value={transaction}
            maxLength={64}
            autoComplete="off"
            onChange={event => setTransaction(event.target.value)}
            className="font-mono"
          />
        )}
      </Field>
      <Field
        label="What happened?"
        error={problems.includes("description") ? "Tell us a little more (10 to 4,000 characters)." : undefined}
        hint="Never include your password, PIN, card details or confirmation codes."
      >
        {({ id, describedBy, invalid }) => (
          <textarea
            id={id}
            aria-describedby={describedBy}
            aria-invalid={invalid || undefined}
            value={description}
            maxLength={4000}
            onChange={event => setDescription(event.target.value)}
            className={textArea}
          />
        )}
      </Field>
      {error && <Notice tone="error">{error}</Notice>}
      <Button type="submit" loading={pending} className="w-full sm:w-fit">
        <LifeBuoy aria-hidden /> Send to support
      </Button>
    </form>
  );
}

/** Reply to and close one's own case. */
export function SupportReply({ supportCase }: { supportCase: SupportCase }) {
  const router = useRouter();
  const [message, setMessage] = React.useState("");
  const [pending, setPending] = React.useState<"reply" | "close" | null>(null);
  const [confirming, setConfirming] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [invalid, setInvalid] = React.useState(false);

  if (supportCase.status === "closed") {
    return (
      <Notice tone="info" title="This case is closed">
        Open a new case if you still need help.
      </Notice>
    );
  }

  async function reply(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    const body = message.trim();
    setInvalid(body.length === 0);
    if (!body) return;
    setPending("reply");
    const result = await request<SupportCase>(`/api/v1/support/tickets/${supportCase.id}/messages`, {
      method: "POST",
      json: { message: body },
    });
    setPending(null);
    if (!result.ok) {
      setError(supportFailure(result.code, result.status));
      return;
    }
    setMessage("");
    router.refresh();
  }

  async function close() {
    setPending("close");
    setError(null);
    const result = await request<SupportCase>(`/api/v1/support/tickets/${supportCase.id}/close`, { method: "POST" });
    setPending(null);
    setConfirming(false);
    if (!result.ok) {
      setError(supportFailure(result.code, result.status));
      return;
    }
    router.refresh();
  }

  return (
    <form onSubmit={reply} noValidate className="grid gap-3">
      <label htmlFor="support-reply" className="text-sm font-medium text-ink-800">
        Reply
      </label>
      <textarea
        id="support-reply"
        value={message}
        maxLength={4000}
        aria-invalid={invalid || undefined}
        onChange={event => setMessage(event.target.value)}
        className={textArea}
        placeholder="Add details or answer support's question"
      />
      {error && <Notice tone="error">{error}</Notice>}
      <div className="flex flex-wrap gap-2">
        <Button type="submit" loading={pending === "reply"} disabled={pending !== null}>
          <Send aria-hidden /> Send reply
        </Button>
        {confirming ? (
          <>
            <Button type="button" variant="quiet" onClick={() => setConfirming(false)}>
              Keep open
            </Button>
            <Button type="button" variant="danger" loading={pending === "close"} onClick={close}>
              Close case
            </Button>
          </>
        ) : (
          <Button type="button" variant="quiet" onClick={() => setConfirming(true)} disabled={pending !== null}>
            <XCircle aria-hidden /> Close case
          </Button>
        )}
      </div>
    </form>
  );
}
