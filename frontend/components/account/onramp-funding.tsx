"use client";

import { CircleCheck, Landmark, LifeBuoy } from "lucide-react";
import { useRouter } from "next/navigation";
import * as React from "react";
import { BrandPulse } from "@/components/brand/brand-pulse";
import { FundingDeadline } from "@/components/account/funding-deadline";
import { BankLogo } from "@/components/ui/bank-logo";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Field, Input, inputClass } from "@/components/ui/field";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { Notice } from "@/components/ui/notice";
import type { PaymentOrder } from "@/lib/contracts";
import {
  canDeclarePayment,
  canReportIssue,
  issueBody,
  issueDraftProblems,
  type PaymentIssueDraft,
  readInstructions,
  verificationFailure,
  verificationPollMs,
  verificationView,
} from "@/lib/payments";
import { newIdempotencyKey } from "@/lib/transfers";
import { cn } from "@/lib/utils";
import { displayAmount } from "@/lib/wallets";

const row = "flex min-w-0 items-center justify-between gap-3 py-3";

function naira(value: string) {
  return (
    <span className="tabular-nums">
      {displayAmount(value) ?? value} <span className="text-[0.85em] text-ink-500">NGN</span>
    </span>
  );
}

/**
 * Re-reads the order from the DeyPay API (never the provider) at the pace
 * verificationPollMs sets, while the tab is visible, and stops once the order
 * is final. State lives on the server, so a reload resumes where it was.
 */
function VerificationPoll({ order }: { order: PaymentOrder }) {
  const router = useRouter();
  React.useEffect(() => {
    const delay = verificationPollMs(order, Date.now());
    if (delay === null) return;
    const timer = window.setTimeout(() => {
      if (document.visibilityState === "visible") router.refresh();
    }, delay);
    const visible = () => {
      if (document.visibilityState === "visible") router.refresh();
    };
    document.addEventListener("visibilitychange", visible);
    return () => {
      window.clearTimeout(timer);
      document.removeEventListener("visibilitychange", visible);
    };
    // A refreshed order arrives as a new object and schedules the next read.
  }, [order, router]);
  return null;
}

/** The partner's account details for the transfer, with copy actions and the deadline. */
function TransferDetails({ order }: { order: PaymentOrder }) {
  const instructions = readInstructions(order.payment_instructions);
  if (!instructions) return null;
  return (
    <dl className="mt-2 grid grid-cols-1 divide-y divide-brand-100 text-sm">
      <div className={row}>
        <div className="min-w-0">
          <dt className="text-ink-500">Amount</dt>
          <dd className="mt-0.5 font-display text-xl font-semibold text-ink-950" data-testid="pay-amount">
            {naira(instructions.amount)}
          </dd>
        </div>
        <CopyValue value={instructions.amount} label="amount" />
      </div>
      <div className={row}>
        <div className="min-w-0">
          <dt className="text-ink-500">Account number</dt>
          <dd className="mt-0.5 font-mono text-lg font-semibold tracking-wide text-ink-950" data-testid="pay-account">
            {instructions.account_number}
          </dd>
        </div>
        <CopyValue value={instructions.account_number} label="account number" />
      </div>
      <div className={row}>
        <div className="min-w-0">
          <dt className="text-ink-500">Bank and account name</dt>
          <dd className="mt-0.5 flex min-w-0 items-center gap-2 font-medium text-ink-900">
            <BankLogo code={instructions.bank_code} name={instructions.bank_name} className="size-6 shrink-0" />
            <span className="truncate">
              {instructions.bank_name} · {instructions.account_name}
            </span>
          </dd>
        </div>
      </div>
      <div className={row}>
        <div className="min-w-0">
          <dt className="text-ink-500">Reference</dt>
          <dd className="mt-0.5 truncate font-mono font-medium text-ink-900" data-testid="pay-reference">
            {order.reference}
          </dd>
        </div>
        <CopyValue value={order.reference} label="reference" />
      </div>
      <div className={row}>
        <div className="min-w-0">
          <dt className="text-ink-500">Pay before</dt>
          <dd className="mt-0.5">
            <FundingDeadline expiresAt={order.instructions_expire_at} />
          </dd>
        </div>
      </div>
    </dl>
  );
}

const EMPTY_DRAFT: PaymentIssueDraft = {
  transferred_at: "",
  originating_bank: "",
  amount: "",
  bank_reference: "",
  nip_session_id: "",
  note: "",
};

/**
 * "Report a payment issue": details of a transfer DeyPay hasn't recognised,
 * opened as a support case linked to this payment. It never asks for
 * passwords, PINs, card details or one-time codes, and it never credits.
 */
function IssueForm({ order, onClose }: { order: PaymentOrder; onClose: () => void }) {
  const send = useBlockingRequest();
  const router = useRouter();
  const instructions = readInstructions(order.payment_instructions);
  const [draft, setDraft] = React.useState<PaymentIssueDraft>({ ...EMPTY_DRAFT, amount: instructions?.amount ?? "" });
  const [key] = React.useState(newIdempotencyKey);
  const [shown, setShown] = React.useState<Partial<Record<keyof PaymentIssueDraft, string>>>({});
  const [error, setError] = React.useState<string | null>(null);
  const set = (name: keyof PaymentIssueDraft) => (event: React.ChangeEvent<HTMLInputElement | HTMLTextAreaElement>) =>
    setDraft(current => ({ ...current, [name]: event.target.value }));

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    const problems = issueDraftProblems(draft, Date.now());
    setShown(problems);
    if (Object.keys(problems).length > 0) return;
    setError(null);
    const result = await send(`/api/v1/onramp/orders/${order.id}/issues`, {
      method: "POST",
      json: issueBody(draft),
      headers: { "Idempotency-Key": key },
    });
    if (!result.ok) {
      setError(verificationFailure(result.code, result.status));
      if (result.code === "PAYMENT_ISSUE_OPEN") router.refresh();
      return;
    }
    onClose();
    router.refresh();
  }

  return (
    <form onSubmit={submit} noValidate className="mt-4 grid gap-4 rounded-panel bg-paper p-4 sm:p-5" data-testid="issue-form">
      <div>
        <h3 className="font-semibold text-ink-950">Report a payment issue</h3>
        <p className="mt-1 text-sm leading-relaxed text-ink-600">
          Tell us about the transfer you made. DeyPay will never ask for your banking password, PIN, card details or a
          one-time code.
        </p>
      </div>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field label="When you sent it" error={shown.transferred_at}>
          {c => (
            <Input id={c.id} type="datetime-local" value={draft.transferred_at} onChange={set("transferred_at")}
              aria-describedby={c.describedBy} invalid={c.invalid} />
          )}
        </Field>
        <Field label="Amount sent (NGN)" error={shown.amount}>
          {c => (
            <Input id={c.id} inputMode="decimal" autoComplete="off" value={draft.amount} onChange={set("amount")}
              aria-describedby={c.describedBy} invalid={c.invalid} />
          )}
        </Field>
        <Field label="Bank you sent from" error={shown.originating_bank}>
          {c => (
            <Input id={c.id} autoComplete="off" maxLength={80} value={draft.originating_bank} onChange={set("originating_bank")}
              aria-describedby={c.describedBy} invalid={c.invalid} />
          )}
        </Field>
        <Field label="Bank reference (optional)" error={shown.bank_reference}>
          {c => (
            <Input id={c.id} autoComplete="off" maxLength={64} value={draft.bank_reference} onChange={set("bank_reference")}
              aria-describedby={c.describedBy} invalid={c.invalid} />
          )}
        </Field>
        <Field label="Session ID (optional)" error={shown.nip_session_id} hint="The long number on your bank's transfer receipt.">
          {c => (
            <Input id={c.id} inputMode="numeric" autoComplete="off" maxLength={40} value={draft.nip_session_id}
              onChange={set("nip_session_id")} aria-describedby={c.describedBy} invalid={c.invalid} />
          )}
        </Field>
      </div>
      <Field label="Anything else (optional)" error={shown.note}>
        {c => (
          <textarea id={c.id} rows={3} maxLength={1000} value={draft.note} onChange={set("note")}
            aria-describedby={c.describedBy} aria-invalid={c.invalid || undefined}
            className={cn(inputClass, "h-auto min-h-24 py-3")} />
        )}
      </Field>
      {error && <Notice tone="error">{error}</Notice>}
      <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
        <Button type="button" variant="quiet" onClick={onClose}>
          Cancel
        </Button>
        <Button type="submit">Send report</Button>
      </div>
    </form>
  );
}

/**
 * The on-ramp's funding and verification panel (DEC-059): the transfer
 * details, "I've made the payment", what DeyPay is doing about it, and
 * "Report a payment issue". Reporting a transfer only asks DeyPay to check
 * sooner; the wallet is credited only when the payment partner settles it.
 */
export function OnrampFunding({ order }: { order: PaymentOrder }) {
  const send = useBlockingRequest();
  const router = useRouter();
  const [error, setError] = React.useState<string | null>(null);
  const [reporting, setReporting] = React.useState(false);
  const declarable = canDeclarePayment(order);
  const view = verificationView(order);
  const reportable = canReportIssue(order);
  const awaiting = order.status === "awaiting_payment" && readInstructions(order.payment_instructions) !== null;
  if (order.type !== "onramp") return null;
  if (!awaiting && !view && !reportable) return <VerificationPoll order={order} />;

  async function declare() {
    setError(null);
    const result = await send(`/api/v1/onramp/orders/${order.id}/payment-declaration`, { method: "POST" });
    if (!result.ok) {
      setError(verificationFailure(result.code, result.status));
      return;
    }
    router.refresh();
  }

  return (
    <section aria-label="Your bank transfer" className="mt-6 grid gap-4" data-testid="funding">
      <VerificationPoll order={order} />
      {view && (
        <div
          role="status"
          data-testid="verification"
          className={cn(
            "flex items-center gap-4 rounded-panel p-4 sm:p-5",
            view.tone === "neutral" ? "bg-brand-50 text-brand-900" : "bg-caution-soft text-caution",
          )}
        >
          {view.tone === "neutral" ? (
            <BrandPulse className="w-10" />
          ) : (
            <LifeBuoy aria-hidden className="size-6 shrink-0" />
          )}
          <div className="min-w-0">
            <p className="font-semibold">{view.title}</p>
            <p className="mt-0.5 text-sm leading-relaxed">{view.text}</p>
          </div>
        </div>
      )}
      {awaiting && (
        <div className="rounded-panel bg-brand-50 p-4 sm:p-5">
          <h2 className="flex items-center gap-2 font-semibold text-brand-800">
            <Landmark aria-hidden className="size-5" /> Transfer exactly this amount
          </h2>
          <TransferDetails order={order} />
          <p className="mt-2 text-xs leading-relaxed text-ink-600">
            Send the exact amount in one transfer. Any Nigerian bank account works; it doesn&apos;t need to be linked to
            DeyPay.
          </p>
          {declarable && (
            <Button type="button" size="lg" className="mt-4 w-full" onClick={declare} data-testid="declare-payment">
              <CircleCheck aria-hidden /> I&apos;ve made the payment
            </Button>
          )}
        </div>
      )}
      {error && <Notice tone="error">{error}</Notice>}
      {reportable && !reporting && (
        <Button type="button" variant="ghost" className="w-fit" onClick={() => setReporting(true)}>
          <LifeBuoy aria-hidden /> Report a payment issue
        </Button>
      )}
      {reporting && <IssueForm order={order} onClose={() => setReporting(false)} />}
    </section>
  );
}
