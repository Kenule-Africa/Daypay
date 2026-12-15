"use client";

import { History, KeyRound, LogOut, MonitorSmartphone, RotateCw, ShieldCheck } from "lucide-react";
import * as React from "react";
import { useAccount } from "@/components/account/account-context";
import { PageHeader, Section } from "@/components/account/page-header";
import { useSignOut } from "@/components/account/use-sign-out";
import { NewPasswordFields } from "@/components/auth/new-password-fields";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmAction, ConfirmCancel, ConfirmContent, ConfirmDialog, ConfirmTrigger } from "@/components/ui/dialog";
import { Field, PasswordInput } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { formatMoment } from "@/lib/account";
import { describeFailure, endSession, request } from "@/lib/api";
import type { SecurityEvent, Session } from "@/lib/contracts";
import { cn } from "@/lib/utils";
import { newPasswordReady } from "@/lib/validation";

/** Fired after a password change, which signs out every other session. */
const SESSIONS_CHANGED = "deypay:sessions-changed";

type Load = { state: "loading" } | { state: "error"; text: string } | { state: "ready"; sessions: Session[] };

export function SecurityCenter() {
  return (
    <>
      <PageHeader title="Security" back={{ href: "/app/profile", label: "Profile" }} />
      <div className="grid gap-5 lg:gap-6">
        <Sessions />
        <ChangePassword />
        <LoginActivity />
        <SignOutSection />
      </div>
    </>
  );
}

/** GET /api/v1/auth/sessions and DELETE /api/v1/auth/sessions/{id}, served by the isolated verifier. */
function Sessions() {
  const [load, setLoad] = React.useState<Load>({ state: "loading" });
  const [revoking, setRevoking] = React.useState<string | null>(null);
  const [message, setMessage] = React.useState<{ tone: "success" | "error"; text: string } | null>(null);

  const refresh = React.useCallback(async () => {
    const result = await request<Session[]>("/api/v1/auth/sessions");
    if (result.ok) {
      const sessions = [...(result.data ?? [])].sort(
        (a, b) => Number(b.is_current) - Number(a.is_current) || b.created_at.localeCompare(a.created_at),
      );
      setLoad({ state: "ready", sessions });
    } else if (result.status !== 401) {
      setLoad({ state: "error", text: describeFailure(result, "Session management") });
    }
  }, []);

  React.useEffect(() => {
    void refresh();
    const changed = () => void refresh();
    window.addEventListener(SESSIONS_CHANGED, changed);
    return () => window.removeEventListener(SESSIONS_CHANGED, changed);
  }, [refresh]);

  async function revoke(session: Session): Promise<boolean> {
    const result = await request(`/api/v1/auth/sessions/${encodeURIComponent(session.session_id)}`, { method: "DELETE" });
    if (result.ok && session.is_current) {
      endSession("signed_out");
      return true;
    }
    // 404: the session had already ended, which is the outcome the customer wanted.
    if (result.ok || result.status === 404) return true;
    setMessage({ tone: "error", text: `That session wasn't signed out. ${describeFailure(result, "Session management")}` });
    return false;
  }

  async function revokeOne(session: Session) {
    setRevoking(session.session_id);
    setMessage(null);
    const done = await revoke(session);
    setRevoking(null);
    if (done && !session.is_current) {
      setMessage({ tone: "success", text: "That session has been signed out." });
      await refresh();
    }
  }

  async function revokeOthers(sessions: Session[]) {
    setRevoking("others");
    setMessage(null);
    let all = true;
    for (const session of sessions.filter(s => !s.is_current)) {
      if (!(await revoke(session))) {
        all = false;
        break;
      }
    }
    setRevoking(null);
    if (all) setMessage({ tone: "success", text: "All other sessions have been signed out." });
    await refresh();
  }

  const others = load.state === "ready" ? load.sessions.filter(s => !s.is_current) : [];

  return (
    <Section
      title="Active sessions"
      description="Each sign-in creates a session. Sign out any you don't recognise."
      action={
        others.length > 0 ? (
          <ConfirmDialog>
            <ConfirmTrigger asChild>
              <Button variant="soft" size="sm" loading={revoking === "others"} disabled={revoking !== null}>
                Sign out all others
              </Button>
            </ConfirmTrigger>
            <ConfirmContent
              title="Sign out all other sessions?"
              description={`This signs out ${others.length} other ${others.length === 1 ? "session" : "sessions"}. You'll stay signed in here.`}
            >
              <ConfirmCancel asChild>
                <Button variant="quiet">Cancel</Button>
              </ConfirmCancel>
              <ConfirmAction asChild>
                <Button variant="ink" onClick={() => load.state === "ready" && revokeOthers(load.sessions)}>
                  Sign out others
                </Button>
              </ConfirmAction>
            </ConfirmContent>
          </ConfirmDialog>
        ) : null
      }
    >
      {load.state === "loading" && (
        <ul aria-busy className="grid grid-cols-1 gap-2" aria-label="Loading sessions">
          {[0, 1].map(i => (
            <li key={i} className="flex animate-pulse items-center gap-4 py-2">
              <span className="size-10 rounded-full bg-paper-2" />
              <span className="grid flex-1 gap-2">
                <span className="h-3.5 w-40 rounded bg-paper-2" />
                <span className="h-3 w-56 rounded bg-paper-2" />
              </span>
            </li>
          ))}
        </ul>
      )}
      {load.state === "error" && (
        <div>
          <Notice tone="error">{load.text}</Notice>
          <Button variant="soft" className="mt-4" onClick={() => { setLoad({ state: "loading" }); void refresh(); }}>
            <RotateCw aria-hidden /> Try again
          </Button>
        </div>
      )}
      {load.state === "ready" && (
        <ul className="grid grid-cols-1 gap-1">
          {load.sessions.map(session => (
            <li key={session.session_id} className="flex flex-wrap items-center gap-x-4 gap-y-3 rounded-panel py-3 sm:flex-nowrap">
              <span
                className={cn(
                  "inline-flex size-10 shrink-0 items-center justify-center rounded-full",
                  session.is_current ? "bg-brand-50 text-brand-600" : "bg-paper text-ink-500",
                )}
              >
                <MonitorSmartphone aria-hidden className="size-[1.1rem]" />
              </span>
              <div className="min-w-0 flex-1">
                <p className="flex flex-wrap items-center gap-2 font-medium text-ink-900">
                  <span className="min-w-0 [overflow-wrap:anywhere]">{session.device ?? (session.is_current ? "This device" : "Another session")}</span>
                  {session.is_current && <Badge tone="live">Current</Badge>}
                  {session.remembered && <Badge tone="soon">Kept signed in</Badge>}
                </p>
                <p className="text-sm text-ink-500 [overflow-wrap:anywhere]">
                  Signed in {formatMoment(session.created_at)}
                  {session.last_active_at && <> · Last active {formatMoment(session.last_active_at)}</>}
                  {" "}· Expires {formatMoment(session.expires_at)}
                </p>
              </div>
              {session.is_current ? (
                <ConfirmDialog>
                  <ConfirmTrigger asChild>
                    <Button variant="ghost" size="sm" disabled={revoking !== null} className="ml-14 sm:ml-0">
                      Sign out
                    </Button>
                  </ConfirmTrigger>
                  <ConfirmContent title="Sign out of this device?" description="You'll need to sign in again to use DeyPay here.">
                    <ConfirmCancel asChild>
                      <Button variant="quiet">Cancel</Button>
                    </ConfirmCancel>
                    <ConfirmAction asChild>
                      <Button variant="ink" onClick={() => revokeOne(session)}>
                        Sign out
                      </Button>
                    </ConfirmAction>
                  </ConfirmContent>
                </ConfirmDialog>
              ) : (
                <Button
                  variant="danger"
                  size="sm"
                  loading={revoking === session.session_id}
                  disabled={revoking !== null}
                  onClick={() => revokeOne(session)}
                  className="ml-14 sm:ml-0"
                >
                  Sign out
                </Button>
              )}
            </li>
          ))}
        </ul>
      )}
      {message && (
        <Notice tone={message.tone} className="mt-4">
          {message.text}
        </Notice>
      )}
    </Section>
  );
}

const PASSWORD_REASONS: Record<string, { field: "current" | "new"; text: string }> = {
  current_password_incorrect: { field: "current", text: "That isn't your current password." },
  password_rejected: {
    field: "new",
    text: "Choose a different password. This one is too common or has appeared in a data breach.",
  },
  password_unchanged: { field: "new", text: "Choose a password different from your current one." },
};

/**
 * POST /api/v1/auth/password (isolated verifier). Changing the password keeps
 * this session (with a fresh token) and signs out every other session.
 */
function ChangePassword() {
  const [current, setCurrent] = React.useState("");
  const [password, setPassword] = React.useState("");
  const [confirmation, setConfirmation] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [errors, setErrors] = React.useState<{ current?: string; new?: string }>({});
  const [message, setMessage] = React.useState<{ tone: "success" | "error"; text: string } | null>(null);
  const ready = current.length > 0 && newPasswordReady(password, confirmation) && !pending;

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (!ready) return;
    setPending(true);
    setErrors({});
    setMessage(null);
    const result = await request("/api/v1/auth/password", {
      method: "POST",
      json: { current_password: current, new_password: password },
    });
    setPending(false);
    if (result.ok) {
      setCurrent("");
      setPassword("");
      setConfirmation("");
      setMessage({ tone: "success", text: "Your password has been changed. Your other sessions have been signed out." });
      window.dispatchEvent(new Event(SESSIONS_CHANGED));
      return;
    }
    const reason = result.reason ? PASSWORD_REASONS[result.reason] : undefined;
    if (result.status === 422 && reason) {
      setErrors({ [reason.field]: reason.text });
    } else if (result.status === 409) {
      endSession("expired");
    } else {
      setMessage({ tone: "error", text: describeFailure(result, "Password change") });
    }
  }

  return (
    <Section
      title="Password"
      description="Changing your password keeps you signed in here and signs out your other sessions."
    >
      <form onSubmit={submit} className="grid max-w-md gap-4" noValidate>
        <Field label="Current password" error={errors.current}>
          {({ id, describedBy, invalid }) => (
            <PasswordInput
              id={id}
              aria-describedby={describedBy}
              invalid={invalid}
              autoComplete="current-password"
              value={current}
              disabled={pending}
              onChange={e => setCurrent(e.target.value)}
            />
          )}
        </Field>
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
        <div>
          <Button type="submit" variant="ink" loading={pending} disabled={!ready}>
            <KeyRound aria-hidden /> Change password
          </Button>
        </div>
      </form>
      {message && (
        <Notice tone={message.tone} className="mt-4">
          {message.text}
        </Notice>
      )}
      <PasswordReset />
    </Section>
  );
}

/** Forgotten current password: the reset email (POST /api/v1/auth/forgot-password). */
function PasswordReset() {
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
        ? { tone: "success", text: `We've sent a password reset link to ${profile.email}. It works once and expires after a short time.` }
        : { tone: "error", text: describeFailure(result, "Password recovery") },
    );
  }

  return (
    <div className="mt-6 border-t border-ink-900/[0.06] pt-5">
      <p className="text-sm text-ink-600">
        Forgotten your current password? We can email a reset link to{" "}
        <span className="font-medium text-ink-900">{profile.email}</span>. Resetting signs you out on every device.
      </p>
      <Button variant="soft" size="sm" className="mt-3" onClick={send} loading={pending}>
        Email me a reset link
      </Button>
      {message && (
        <Notice tone={message.tone} className="mt-4">
          {message.text}
        </Notice>
      )}
    </div>
  );
}

const ACTIVITY_LABELS: Record<SecurityEvent["activity"], string> = {
  sign_in: "Signed in",
  sign_in_failed: "Failed sign-in attempt",
  password_changed: "Password changed",
  password_change_failed: "Password change refused",
  password_reset: "Password reset",
  session_ended: "Session ended",
  other: "Account activity",
};

const DETAIL_LABELS: Record<NonNullable<SecurityEvent["detail"]>, string> = {
  signed_out: "signed out",
  revoked: "signed out from security settings",
  password_changed: "after a password change",
  password_reset: "after a password reset",
  account_changed: "after an account change",
  ended: "ended",
};

type ActivityLoad = { state: "loading" } | { state: "error"; text: string } | { state: "ready"; events: SecurityEvent[] };

/** GET /api/v1/auth/activity: the last 90 days, newest first. */
function LoginActivity() {
  const [load, setLoad] = React.useState<ActivityLoad>({ state: "loading" });

  const refresh = React.useCallback(async () => {
    const result = await request<SecurityEvent[]>("/api/v1/auth/activity");
    if (result.ok) setLoad({ state: "ready", events: result.data ?? [] });
    else if (result.status !== 401) setLoad({ state: "error", text: describeFailure(result, "Login activity") });
  }, []);

  React.useEffect(() => {
    void refresh();
    const changed = () => void refresh();
    window.addEventListener(SESSIONS_CHANGED, changed);
    return () => window.removeEventListener(SESSIONS_CHANGED, changed);
  }, [refresh]);

  return (
    <Section
      title="Login activity"
      description="Sign-ins and security changes on your account over the last 90 days. If something looks unfamiliar, change your password."
    >
      {load.state === "loading" && (
        <ul aria-busy className="grid grid-cols-1 gap-2" aria-label="Loading login activity">
          {[0, 1, 2].map(i => (
            <li key={i} className="flex animate-pulse items-center gap-4 py-2">
              <span className="size-9 rounded-full bg-paper-2" />
              <span className="h-3.5 w-48 rounded bg-paper-2" />
            </li>
          ))}
        </ul>
      )}
      {load.state === "error" && (
        <div>
          <Notice tone="error">{load.text}</Notice>
          <Button variant="soft" className="mt-4" onClick={() => { setLoad({ state: "loading" }); void refresh(); }}>
            <RotateCw aria-hidden /> Try again
          </Button>
        </div>
      )}
      {load.state === "ready" && load.events.length === 0 && (
        <p className="text-sm text-ink-500">No sign-in activity in the last 90 days.</p>
      )}
      {load.state === "ready" && load.events.length > 0 && (
        <ol className="grid divide-y divide-ink-900/[0.06]">
          {load.events.map((event, index) => {
            const warning = event.activity === "sign_in_failed" || event.activity === "password_change_failed";
            return (
              <li key={`${event.occurred_at}-${index}`} className="flex items-start gap-3 py-3">
                <span
                  className={cn(
                    "mt-0.5 inline-flex size-9 shrink-0 items-center justify-center rounded-full",
                    warning ? "bg-caution-soft text-caution" : "bg-paper text-ink-500",
                  )}
                >
                  <History aria-hidden className="size-4" />
                </span>
                <div className="min-w-0 flex-1">
                  <p className="flex flex-wrap items-center gap-2 text-[0.9375rem] font-medium text-ink-900">
                    {ACTIVITY_LABELS[event.activity]}
                    {event.detail && event.activity === "session_ended" && (
                      <span className="font-normal text-ink-500">· {DETAIL_LABELS[event.detail]}</span>
                    )}
                    {event.is_current && <Badge tone="live">This session</Badge>}
                  </p>
                  <p className="text-sm text-ink-500 [overflow-wrap:anywhere]">
                    {formatMoment(event.occurred_at)}
                    {event.device && <> · {event.device}</>}
                  </p>
                </div>
              </li>
            );
          })}
        </ol>
      )}
    </Section>
  );
}

function SignOutSection() {
  const { signOut, pending, error } = useSignOut();
  return (
    <Section title="Sign out" description="End your session on this device.">
      <div className="flex flex-wrap items-center gap-3">
        <Button variant="ink" onClick={signOut} loading={pending}>
          <LogOut aria-hidden /> Sign out of DeyPay
        </Button>
        <span className="flex items-center gap-2 text-sm text-ink-500">
          <ShieldCheck aria-hidden className="size-4 text-positive" /> Your session ends on our servers, not just in this browser.
        </span>
      </div>
      {error && (
        <Notice tone="error" className="mt-4">
          {error}
        </Notice>
      )}
    </Section>
  );
}
