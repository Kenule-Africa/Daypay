"use client";

import { Check, Copy, KeyRound, ShieldCheck } from "lucide-react";
import * as React from "react";
import { BrandLogo } from "@/components/brand/logo";
import { Button } from "@/components/ui/button";
import { Field, Input, PasswordInput } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { adminRequest } from "@/lib/admin-api";

function AuthFrame({ title, description, children }: { title: string; description: React.ReactNode; children: React.ReactNode }) {
  return (
    <main className="min-h-dvh lg:grid lg:grid-cols-[minmax(0,1fr)_minmax(0,34rem)]">
      <div className="hidden flex-col justify-between bg-ink-950 p-12 text-paper lg:flex">
        <BrandLogo surface="dark" className="h-7" label="DeyPay" />
        <div className="max-w-md">
          <p className="text-xs font-semibold uppercase tracking-[0.2em] text-brand-300">Administration</p>
          <p className="mt-4 font-display text-3xl font-semibold leading-tight">
            Restricted to authorised DeyPay operators.
          </p>
          <p className="mt-4 text-[0.9375rem] leading-relaxed text-ink-300">
            Every sign-in needs a password and an authenticator code. Actions are recorded in the audit log under your name.
          </p>
        </div>
        <p className="text-xs text-ink-500">Sessions end after 10 minutes without activity and after 8 hours in all.</p>
      </div>
      <div className="flex min-h-dvh flex-col px-5 py-6 sm:px-10">
        <div className="lg:hidden">
          <BrandLogo className="h-6" label="DeyPay" />
        </div>
        <div className="mx-auto my-auto w-full max-w-form py-10">
          <span className="inline-flex size-12 items-center justify-center rounded-feature bg-brand-50 text-brand-600">
            <ShieldCheck aria-hidden className="size-6" />
          </span>
          <h1 className="mt-6 font-display text-2xl font-semibold text-ink-950 sm:text-3xl">{title}</h1>
          <div className="mt-2 text-[0.9375rem] leading-relaxed text-ink-500">{description}</div>
          <div className="mt-8">{children}</div>
        </div>
      </div>
    </main>
  );
}

function CodeInput({ value, onChange, label = "Authentication code" }: { value: string; onChange: (v: string) => void; label?: string }) {
  return (
    <Field label={label} hint="The six-digit code shown in your authenticator app.">
      {({ id, describedBy, invalid }) => (
        <Input
          id={id}
          aria-describedby={describedBy}
          invalid={invalid}
          inputMode="numeric"
          autoComplete="one-time-code"
          maxLength={7}
          autoFocus
          value={value}
          onChange={e => onChange(e.target.value)}
        />
      )}
    </Field>
  );
}

const go = (path: string) => window.location.replace(path);

export function AdminSignIn() {
  const [stage, setStage] = React.useState<"password" | "code" | "recovery">("password");
  const [email, setEmail] = React.useState("");
  const [password, setPassword] = React.useState("");
  const [code, setCode] = React.useState("");
  const [error, setError] = React.useState<string | null>(null);
  const [pending, setPending] = React.useState(false);
  const [notice, setNotice] = React.useState<string | null>(null);

  React.useEffect(() => {
    const reason = new URLSearchParams(window.location.search).get("reason");
    if (reason === "expired") setNotice("Your session ended. Sign in again to continue.");
    adminRequest<{ stage: string }>("/api/v1/admin/auth/session", { auth: true }).then(result => {
      if (result.ok && result.data.stage === "ACTIVE") go("/admin");
      if (result.ok && result.data.stage === "PASSWORD") setStage("code");
    });
  }, []);

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    setPending(true);
    if (stage === "password") {
      const result = await adminRequest<{ stage: string }>("/api/v1/admin/auth/sign-in", {
        method: "POST",
        json: { email, password },
        auth: true,
      });
      setPending(false);
      setPassword("");
      if (!result.ok) return setError(result.message);
      setStage("code");
      return;
    }
    const result =
      stage === "code"
        ? await adminRequest("/api/v1/admin/auth/mfa", { method: "POST", json: { code }, auth: true })
        : await adminRequest("/api/v1/admin/auth/recovery", { method: "POST", json: { recovery_code: code }, auth: true });
    setPending(false);
    setCode("");
    if (result.ok) return go("/admin");
    if (result.code === "ADMIN_UNAUTHENTICATED" || result.status === 423) {
      setStage("password");
    }
    setError(result.message);
  }

  return (
    <AuthFrame
      title={stage === "password" ? "Sign in to administration" : stage === "code" ? "Enter your authenticator code" : "Use a recovery code"}
      description={
        stage === "password"
          ? "Use the address and password set from your invitation."
          : stage === "code"
            ? "Open your authenticator app and enter the current code."
            : "Each recovery code works once. Replace your authenticator after signing in."
      }
    >
      <form onSubmit={submit} className="grid gap-5" noValidate>
        {notice && stage === "password" && <Notice tone="info">{notice}</Notice>}
        {stage === "password" ? (
          <>
            <Field label="Work email">
              {({ id, describedBy }) => (
                <Input id={id} aria-describedby={describedBy} type="email" autoComplete="username" required value={email} onChange={e => setEmail(e.target.value)} />
              )}
            </Field>
            <Field label="Password">
              {({ id, describedBy }) => (
                <PasswordInput id={id} aria-describedby={describedBy} autoComplete="current-password" required value={password} onChange={e => setPassword(e.target.value)} />
              )}
            </Field>
          </>
        ) : stage === "code" ? (
          <CodeInput value={code} onChange={setCode} />
        ) : (
          <Field label="Recovery code" hint="Ten characters, for example ABCDE-FGHJK.">
            {({ id, describedBy }) => (
              <Input id={id} aria-describedby={describedBy} autoComplete="off" autoCapitalize="characters" spellCheck={false} value={code} onChange={e => setCode(e.target.value)} />
            )}
          </Field>
        )}
        {error && <Notice tone="error">{error}</Notice>}
        <Button type="submit" size="lg" loading={pending}>
          {stage === "password" ? "Continue" : "Sign in"}
        </Button>
        {stage !== "password" && (
          <Button
            type="button"
            variant="ghost"
            onClick={() => {
              setStage(stage === "code" ? "recovery" : "code");
              setCode("");
              setError(null);
            }}
          >
            <KeyRound aria-hidden /> {stage === "code" ? "Use a recovery code instead" : "Use my authenticator instead"}
          </Button>
        )}
      </form>
    </AuthFrame>
  );
}

type Enrollment = { secret: string; otpauth_uri: string; qr_svg: string; account: string; issuer: string };

/** Authenticator enrollment for an invited (or reset) administrator, or a replacement from settings. */
export function EnrollAuthenticator({ onDone }: { onDone: (codes: string[]) => void }) {
  const [enrollment, setEnrollment] = React.useState<Enrollment | null>(null);
  const [code, setCode] = React.useState("");
  const [error, setError] = React.useState<string | null>(null);
  const [pending, setPending] = React.useState(false);

  async function start() {
    setError(null);
    setPending(true);
    const result = await adminRequest<Enrollment>("/api/v1/admin/auth/enrollment", { method: "POST", auth: true });
    setPending(false);
    if (!result.ok) return setError(result.message);
    setEnrollment(result.data);
  }

  async function confirm(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    setPending(true);
    const result = await adminRequest<{ recovery_codes: string[] }>("/api/v1/admin/auth/enrollment/confirm", {
      method: "POST",
      json: { code },
      auth: true,
    });
    setPending(false);
    setCode("");
    if (!result.ok) return setError(result.message);
    setEnrollment(null);
    onDone(result.data.recovery_codes);
  }

  if (!enrollment) {
    return (
      <div className="grid gap-4">
        <p className="text-[0.9375rem] leading-relaxed text-ink-600">
          You&apos;ll need an authenticator app such as Google Authenticator, Microsoft Authenticator, 1Password or Authy.
        </p>
        {error && <Notice tone="error">{error}</Notice>}
        <Button size="lg" onClick={start} loading={pending}>
          Set up authenticator
        </Button>
      </div>
    );
  }
  const groups = enrollment.secret.match(/.{1,4}/g)?.join(" ") ?? enrollment.secret;
  return (
    <form onSubmit={confirm} className="grid gap-5" noValidate>
      <div className="grid justify-items-center gap-3 rounded-feature bg-paper-2 p-5">
        {/* The SVG is generated by the API and shown as an image, so it cannot run script. */}
        {/* eslint-disable-next-line @next/next/no-img-element */}
        <img
          src={`data:image/svg+xml;utf8,${encodeURIComponent(enrollment.qr_svg)}`}
          alt="QR code to add DeyPay Admin to your authenticator app"
          className="size-52 rounded-control bg-white p-2"
        />
        <p className="text-center text-sm text-ink-600">Scan with your authenticator app, or enter this key:</p>
        <code className="break-all text-center font-mono text-sm font-semibold tracking-wider text-ink-900">{groups}</code>
        <p className="text-xs text-ink-500">Account: {enrollment.account}</p>
      </div>
      <CodeInput value={code} onChange={setCode} label="Code from the app" />
      {error && <Notice tone="error">{error}</Notice>}
      <Button type="submit" size="lg" loading={pending}>
        Confirm authenticator
      </Button>
    </form>
  );
}

export function RecoveryCodes({ codes, onContinue }: { codes: string[]; onContinue: () => void }) {
  const [saved, setSaved] = React.useState(false);
  const [copied, setCopied] = React.useState(false);
  return (
    <div className="grid gap-5">
      <Notice tone="warning" title="Save these recovery codes now">
        They are shown once. Each signs you in a single time if you lose your authenticator. Store them in your password manager, not in email or chat.
      </Notice>
      <ol className="grid grid-cols-2 gap-2 rounded-feature bg-paper-2 p-4 font-mono text-sm font-semibold tracking-wider text-ink-900">
        {codes.map(code => (
          <li key={code}>{code}</li>
        ))}
      </ol>
      <Button
        variant="quiet"
        onClick={async () => {
          await navigator.clipboard?.writeText(codes.join("\n"));
          setCopied(true);
        }}
      >
        {copied ? <Check aria-hidden /> : <Copy aria-hidden />} {copied ? "Copied" : "Copy codes"}
      </Button>
      <label className="flex items-start gap-3 text-sm text-ink-700">
        <input type="checkbox" className="mt-0.5 size-4 accent-brand-500" checked={saved} onChange={e => setSaved(e.target.checked)} />
        I have stored these codes somewhere safe.
      </label>
      <Button size="lg" disabled={!saved} onClick={onContinue}>
        Continue
      </Button>
    </div>
  );
}

export function AdminInvitation() {
  const [token, setToken] = React.useState<string | null>(null);
  const [stage, setStage] = React.useState<"password" | "enroll" | "codes" | "invalid">("password");
  const [password, setPassword] = React.useState("");
  const [confirmation, setConfirmation] = React.useState("");
  const [error, setError] = React.useState<string | null>(null);
  const [pending, setPending] = React.useState(false);
  const [codes, setCodes] = React.useState<string[]>([]);

  React.useEffect(() => {
    const value = window.location.hash.slice(1);
    // The token leaves the address bar and history at once.
    window.history.replaceState(null, "", window.location.pathname);
    if (/^[0-9a-f]{64}$/.test(value)) setToken(value);
    else setStage("invalid");
  }, []);

  async function accept(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    if (password !== confirmation) return setError("The passwords do not match.");
    setPending(true);
    const result = await adminRequest("/api/v1/admin/auth/invitation", { method: "POST", json: { token, password }, auth: true });
    setPending(false);
    if (!result.ok) {
      if (result.code === "ADMIN_UNAUTHENTICATED") return setStage("invalid");
      return setError(result.message);
    }
    setPassword("");
    setConfirmation("");
    setStage("enroll");
  }

  if (stage === "invalid") {
    return (
      <AuthFrame title="This invitation can't be used" description="It may have expired, been used already, or been replaced.">
        <Notice tone="warning">Ask an administrator with provisioning rights to issue a new invitation.</Notice>
      </AuthFrame>
    );
  }
  if (stage === "codes") {
    return (
      <AuthFrame title="Your recovery codes" description="Your account is active.">
        <RecoveryCodes codes={codes} onContinue={() => go("/admin")} />
      </AuthFrame>
    );
  }
  if (stage === "enroll") {
    return (
      <AuthFrame title="Add your authenticator" description="An authenticator code is required at every sign-in and for sensitive actions.">
        <EnrollAuthenticator
          onDone={value => {
            setCodes(value);
            setStage("codes");
          }}
        />
      </AuthFrame>
    );
  }
  return (
    <AuthFrame title="Set your password" description="Choose a password used only for DeyPay administration.">
      <form onSubmit={accept} className="grid gap-5" noValidate>
        <Field label="New password" hint="At least 12 characters with upper- and lower-case letters, a digit and a symbol.">
          {({ id, describedBy }) => (
            <PasswordInput id={id} aria-describedby={describedBy} autoComplete="new-password" value={password} onChange={e => setPassword(e.target.value)} />
          )}
        </Field>
        <Field label="Confirm password">
          {({ id, describedBy }) => (
            <PasswordInput id={id} aria-describedby={describedBy} autoComplete="new-password" value={confirmation} onChange={e => setConfirmation(e.target.value)} />
          )}
        </Field>
        {error && <Notice tone="error">{error}</Notice>}
        <Button type="submit" size="lg" loading={pending} disabled={!token}>
          Continue
        </Button>
      </form>
    </AuthFrame>
  );
}
