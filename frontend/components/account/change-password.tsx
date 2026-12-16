"use client";

import { ArrowLeft, Check, ChevronRight, KeyRound } from "lucide-react";
import Link from "next/link";
import * as React from "react";
import { useAccount } from "@/components/account/account-context";
import { NewPasswordFields } from "@/components/auth/new-password-fields";
import { Button } from "@/components/ui/button";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { Field, PasswordInput } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { describeFailure, endSession, request } from "@/lib/api";
import { cn } from "@/lib/utils";
import { newPasswordReady } from "@/lib/validation";

type Step = "current" | "new" | "done";

const STEPS: { id: Exclude<Step, "done">; label: string }[] = [
  { id: "current", label: "Current password" },
  { id: "new", label: "New password" },
];

const REASONS: Record<string, { step: "current" | "new"; text: string }> = {
  current_password_incorrect: { step: "current", text: "That isn't your current password." },
  password_rejected: { step: "new", text: "Choose a different password. This one is too common or has appeared in a data breach." },
  password_unchanged: { step: "new", text: "Choose a password different from your current one." },
};

/**
 * Changing the password in steps (DEC-057): the current password, then the
 * new one, then the outcome. POST /api/v1/auth/password checks both together,
 * so the current password is verified when the new one is submitted; a wrong
 * one returns the customer to the first step with the new password kept.
 * Success keeps this session and signs out every other one.
 */
export function ChangePasswordFlow() {
  const sendBlocking = useBlockingRequest();
  const [step, setStep] = React.useState<Step>("current");
  const [current, setCurrent] = React.useState("");
  const [password, setPassword] = React.useState("");
  const [confirmation, setConfirmation] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [errors, setErrors] = React.useState<{ current?: string; new?: string }>({});
  const [failure, setFailure] = React.useState<string | null>(null);

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (!newPasswordReady(password, confirmation) || pending) return;
    setPending(true);
    setErrors({});
    setFailure(null);
    const result = await sendBlocking("/api/v1/auth/password", {
      method: "POST",
      json: { current_password: current, new_password: password },
    });
    setPending(false);
    if (result.ok) {
      setCurrent("");
      setPassword("");
      setConfirmation("");
      setStep("done");
      return;
    }
    const reason = result.reason ? REASONS[result.reason] : undefined;
    if (result.status === 422 && reason) {
      setErrors({ [reason.step]: reason.text });
      setStep(reason.step);
    } else if (result.status === 409) {
      endSession("expired");
    } else {
      setFailure(describeFailure(result, "Password change"));
    }
  }

  if (step === "done") {
    return (
      <section className="rounded-feature bg-surface p-6 text-center shadow-soft" aria-live="polite">
        <span className="mx-auto inline-flex size-14 items-center justify-center rounded-full bg-positive-soft text-positive">
          <Check aria-hidden className="size-7" strokeWidth={2.4} />
        </span>
        <h2 className="mt-4 font-display text-lg font-semibold text-ink-950">Password changed</h2>
        <p className="mx-auto mt-1.5 max-w-sm text-sm leading-relaxed text-ink-600">
          You&apos;re still signed in here. Every other device has been signed out.
        </p>
        <Button asChild variant="ink" className="mt-6 w-full sm:w-auto">
          <Link href="/app/security">Back to Security</Link>
        </Button>
      </section>
    );
  }

  const index = STEPS.findIndex(item => item.id === step);
  return (
    <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
      <ol className="grid grid-cols-2 gap-2" aria-label="Steps">
        {STEPS.map((item, position) => (
          <li key={item.id} aria-current={item.id === step ? "step" : undefined} className="min-w-0">
            <span className={cn("block h-1.5 rounded-full", position <= index ? "bg-brand-500" : "bg-paper-3")} />
            <span className={cn("mt-2 block truncate text-xs", position <= index ? "font-medium text-ink-800" : "text-ink-400")}>
              {`${position + 1}. ${item.label}`}
            </span>
          </li>
        ))}
      </ol>

      {step === "current" ? (
        <form
          className="mt-6 grid grid-cols-1 gap-4"
          noValidate
          onSubmit={event => {
            event.preventDefault();
            if (current.length === 0) return;
            setErrors(previous => ({ ...previous, current: undefined }));
            setStep("new");
          }}
        >
          <div>
            <h2 className="font-display text-lg font-semibold text-ink-950">Enter your current password</h2>
            <p className="mt-1 text-sm text-ink-500">This keeps your account safe if someone else has your phone.</p>
          </div>
          <Field label="Current password" error={errors.current}>
            {({ id, describedBy, invalid }) => (
              <PasswordInput
                id={id}
                aria-describedby={describedBy}
                invalid={invalid}
                autoComplete="current-password"
                value={current}
                onChange={event => setCurrent(event.target.value)}
              />
            )}
          </Field>
          <Button type="submit" variant="ink" disabled={current.length === 0} className="w-full sm:w-auto sm:justify-self-start">
            Continue <ChevronRight aria-hidden />
          </Button>
          <ForgotPassword />
        </form>
      ) : (
        <form className="mt-6 grid grid-cols-1 gap-4" noValidate onSubmit={submit}>
          <div>
            <h2 className="font-display text-lg font-semibold text-ink-950">Choose a new password</h2>
            <p className="mt-1 text-sm text-ink-500">Your other devices will be signed out.</p>
          </div>
          <NewPasswordFields
            label="New password"
            confirmLabel="Confirm new password"
            password={password}
            confirmation={confirmation}
            onPasswordChange={setPassword}
            onConfirmationChange={setConfirmation}
            error={errors.new}
            disabled={pending}
          />
          {failure && <Notice tone="error">{failure}</Notice>}
          <div className="flex flex-col gap-3 sm:flex-row">
            <Button type="submit" variant="ink" loading={pending} disabled={!newPasswordReady(password, confirmation) || pending} className="w-full sm:w-auto">
              <KeyRound aria-hidden /> Change password
            </Button>
            <Button type="button" variant="quiet" disabled={pending} onClick={() => setStep("current")} className="w-full sm:w-auto">
              <ArrowLeft aria-hidden /> Back
            </Button>
          </div>
        </form>
      )}
    </section>
  );
}

/** Forgotten current password: the reset email (POST /api/v1/auth/forgot-password). */
function ForgotPassword() {
  const { profile } = useAccount();
  const [pending, setPending] = React.useState(false);
  const [message, setMessage] = React.useState<{ tone: "success" | "error"; text: string } | null>(null);

  async function send() {
    setPending(true);
    setMessage(null);
    const result = await request("/api/v1/auth/forgot-password", {
      method: "POST",
      session: "omit",
      json: { email: profile.email },
    });
    setPending(false);
    setMessage(
      result.ok
        ? { tone: "success", text: `We've sent a reset link to ${profile.email}. It works once and expires after a short time.` }
        : { tone: "error", text: describeFailure(result, "Password recovery") },
    );
  }

  return (
    <div className="rounded-panel bg-paper px-4 py-3.5 text-sm text-ink-600">
      Forgotten it? We can email a reset link to <span className="font-medium text-ink-900">{profile.email}</span>. Resetting signs you
      out on every device.
      <div>
        <Button type="button" variant="ghost" size="sm" className="-ml-3 mt-1 text-brand-600" onClick={send} loading={pending}>
          Email me a reset link
        </Button>
      </div>
      {message && (
        <Notice tone={message.tone} className="mt-2">
          {message.text}
        </Notice>
      )}
    </div>
  );
}
