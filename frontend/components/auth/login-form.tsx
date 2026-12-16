"use client";

import { ArrowRight, LockKeyhole, Mail } from "lucide-react";
import Link from "next/link";
import * as React from "react";
import { AuthHeading } from "@/components/auth/auth-heading";
import { AppLoader } from "@/components/brand/app-loader";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, Input, PasswordInput } from "@/components/ui/field";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { Notice } from "@/components/ui/notice";
import { describeFailure, refreshSession } from "@/lib/api";
import { validEmail } from "@/lib/validation";

type Reason = "expired" | "signed_out" | "reset" | null;

const reasons: Record<Exclude<Reason, null>, { tone: "info" | "success"; text: string }> = {
  expired: { tone: "info", text: "Your session has ended. Sign in again to continue." },
  signed_out: { tone: "success", text: "You've signed out of DeyPay." },
  reset: { tone: "success", text: "Your password has been reset. Sign in with your new password." },
};

export function LoginForm({ next, reason, canResume }: { next: string; reason: Reason; canResume: boolean }) {
  const [email, setEmail] = React.useState("");
  const [password, setPassword] = React.useState("");
  const [remember, setRemember] = React.useState(false);
  const rememberId = React.useId();
  const [errors, setErrors] = React.useState<{ email?: string; password?: string }>({});
  const [failure, setFailure] = React.useState<React.ReactNode>(null);
  const [pending, setPending] = React.useState(false);
  const [resuming, setResuming] = React.useState(canResume);
  const sendBlocking = useBlockingRequest();

  // A session that the account area rejected may only need rotation, for
  // example after an account status change. Try one refresh before asking for a password.
  React.useEffect(() => {
    if (!canResume) return;
    // Never retry within a minute, so a refresh the account area still rejects cannot loop.
    const key = "deypay:resume-attempt";
    const last = Number(window.sessionStorage.getItem(key) ?? 0);
    if (Date.now() - last < 60_000) {
      setResuming(false);
      return;
    }
    window.sessionStorage.setItem(key, String(Date.now()));
    let active = true;
    refreshSession().then(ok => {
      if (!active) return;
      if (ok) window.location.replace(next);
      else setResuming(false);
    });
    return () => {
      active = false;
    };
  }, [canResume, next]);

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    const found: typeof errors = {};
    if (!validEmail(email)) found.email = "Enter the email address you registered with.";
    if (!password) found.password = "Enter your password.";
    setErrors(found);
    setFailure(null);
    if (found.email || found.password) return;
    setPending(true);
    // The overlay stays up after success until the wallet replaces this page,
    // so there is no flash of the form or of an empty screen in between.
    const result = await sendBlocking(
      "/api/v1/auth/login",
      { method: "POST", session: "optional", json: { identifier: email.trim(), password, remember } },
      { keep: outcome => outcome.ok },
    );
    if (result.ok) {
      window.location.replace(next);
      return;
    }
    setPending(false);
    setPassword("");
    if (result.status === 400) {
      setErrors({ email: "Enter the email address you registered with." });
    } else if (result.status === 401) {
      setFailure(
        <>
          That email and password don&apos;t match an account that can sign in. If you registered recently,{" "}
          <Link href="/verify-email" className="font-medium underline underline-offset-2">
            confirm your email
          </Link>{" "}
          first.
        </>,
      );
    } else {
      setFailure(describeFailure(result, "Sign-in"));
    }
  }

  if (resuming) {
    return (
      <AppLoader label="Restoring your session" />
    );
  }

  const notice = reason ? reasons[reason] : null;

  return (
    <>
      <AuthHeading title="Welcome back" description="Sign in to your DeyPay account to pick up where you left off." />
      {notice && (
        <Notice tone={notice.tone} className="mt-7">
          {notice.text}
        </Notice>
      )}
      <form noValidate onSubmit={submit} className="mt-8 grid animate-rise gap-5 [animation-delay:60ms]">
        <Field label="Email address" error={errors.email}>
          {({ id, describedBy, invalid }) => (
            <Input
              id={id}
              type="email"
              inputMode="email"
              autoComplete="username"
              autoCapitalize="none"
              spellCheck={false}
              placeholder="you@example.com"
              leading={<Mail />}
              value={email}
              onChange={event => setEmail(event.target.value)}
              aria-describedby={describedBy}
              invalid={invalid}
            />
          )}
        </Field>
        <Field
          label="Password"
          error={errors.password}
          action={
            <Link href="/forgot-password" className="rounded-md text-sm font-medium text-brand-600 hover:text-brand-700">
              Forgot password?
            </Link>
          }
        >
          {({ id, describedBy, invalid }) => (
            <PasswordInput
              id={id}
              autoComplete="current-password"
              leading={<LockKeyhole />}
              value={password}
              onChange={event => setPassword(event.target.value)}
              aria-describedby={describedBy}
              invalid={invalid}
            />
          )}
        </Field>
        <div className="-mt-0.5 flex items-start gap-2.5">
          <Checkbox
            id={rememberId}
            checked={remember}
            onCheckedChange={value => setRemember(value === true)}
            disabled={pending}
            aria-describedby={`${rememberId}-hint`}
          />
          <label htmlFor={rememberId} className="text-sm text-ink-700">
            Keep me signed in
            <span id={`${rememberId}-hint`} className="block text-xs text-ink-500">
              For up to 30 days on this device. Don&apos;t use on shared devices.
            </span>
          </label>
        </div>
        {failure && <Notice tone="error">{failure}</Notice>}
        <Button type="submit" size="lg" disabled={pending} className="mt-1">
          Sign in <ArrowRight aria-hidden />
        </Button>
      </form>
      <p className="mt-8 text-center text-sm text-ink-500 sm:mt-10">
        New to DeyPay?{" "}
        <Link href="/register" className="rounded-md font-medium text-brand-600 hover:text-brand-700">
          Create an account
        </Link>
      </p>
    </>
  );
}
