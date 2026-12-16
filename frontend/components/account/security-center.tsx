"use client";

import { ChevronRight, History, KeyRound, LockKeyhole, LogOut, MonitorSmartphone, RotateCw, ShieldCheck } from "lucide-react";
import Link from "next/link";
import * as React from "react";
import { PageHeader, Section } from "@/components/account/page-header";
import { PIN_SETTINGS } from "@/components/account/transaction-pin";
import { useSignOut } from "@/components/account/use-sign-out";
import { AppLoader } from "@/components/brand/app-loader";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { ConfirmAction, ConfirmCancel, ConfirmContent, ConfirmDialog, ConfirmTrigger } from "@/components/ui/dialog";
import { Notice } from "@/components/ui/notice";
import { formatMoment } from "@/lib/account";
import { describeFailure, endSession, request } from "@/lib/api";
import type { SecurityEvent, Session } from "@/lib/contracts";
import { cn } from "@/lib/utils";

/** Fired after a password change, which signs out every other session. */
const SESSIONS_CHANGED = "deypay:sessions-changed";

type Load = { state: "loading" } | { state: "error"; text: string } | { state: "ready"; sessions: Session[] };

export function SecurityCenter() {
  return (
    <>
      <PageHeader title="Security" back={{ href: "/app/profile", label: "Profile" }} />
      <div className="grid grid-cols-1 gap-5 lg:gap-6">
        <SecurityLinks />
        <Sessions />
        <LoginActivity />
        <SignOutSection />
      </div>
    </>
  );
}

/**
 * The password and the transaction PIN, each managed on its own screen
 * (DEC-057). `#transaction-pin` keeps older links landing on the PIN row.
 */
function SecurityLinks() {
  const rows = [
    { id: "password", href: "/app/security/password", label: "Password", text: "Change it in two steps", icon: LockKeyhole },
    { id: "transaction-pin", href: PIN_SETTINGS, label: "Transaction PIN", text: "Create, change or reset", icon: KeyRound },
  ];
  return (
    <section aria-label="Password and PIN" className="overflow-hidden rounded-feature bg-surface shadow-soft">
      <ul>
        {rows.map(({ id, href, label, text, icon: Icon }) => (
          <li key={id} id={id} className="scroll-mt-24">
            <Link href={href} className="group flex min-h-16 items-center gap-3.5 px-4 py-3 transition-colors hover:bg-paper sm:px-5">
              <span className="inline-flex size-10 shrink-0 items-center justify-center rounded-full bg-paper-2 text-ink-700">
                <Icon aria-hidden className="size-[1.1rem]" />
              </span>
              <span className="min-w-0 flex-1">
                <span className="block font-medium text-ink-900">{label}</span>
                <span className="block truncate text-sm text-ink-500">{text}</span>
              </span>
              <ChevronRight aria-hidden className="size-4 shrink-0 text-ink-300 transition-transform group-hover:translate-x-0.5" />
            </Link>
          </li>
        ))}
      </ul>
    </section>
  );
}

/** GET /api/v1/auth/sessions and DELETE /api/v1/auth/sessions/{id}, served by the isolated verifier. */
function Sessions() {
  const sendBlocking = useBlockingRequest();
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
    const result = await sendBlocking(`/api/v1/auth/sessions/${encodeURIComponent(session.session_id)}`, { method: "DELETE" });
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
      description="Sign out any you don't recognise."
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
        <AppLoader placement="inline" label="Loading sessions" />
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
        <ul className="grid grid-cols-1">
          {load.sessions.map(session => (
            <li
              key={session.session_id}
              className="grid grid-cols-[2.5rem_minmax(0,1fr)] items-start gap-x-3.5 gap-y-2 py-3 sm:grid-cols-[2.5rem_minmax(0,1fr)_auto] sm:items-center"
              data-session
            >
              <span
                className={cn(
                  "inline-flex size-10 items-center justify-center rounded-full",
                  session.is_current ? "bg-brand-50 text-brand-600" : "bg-paper text-ink-500",
                )}
              >
                <MonitorSmartphone aria-hidden className="size-[1.1rem]" />
              </span>
              <div className="min-w-0">
                <p className="flex flex-wrap items-center gap-x-2 gap-y-1 font-medium text-ink-900">
                  <span className="min-w-0 [overflow-wrap:anywhere]">{session.device ?? (session.is_current ? "This device" : "Another session")}</span>
                  {session.is_current && <Badge tone="live">Current</Badge>}
                  {session.remembered && <Badge tone="soon">Kept signed in</Badge>}
                </p>
                <dl className="mt-1 grid grid-cols-1 gap-0.5 text-sm text-ink-500">
                  <div className="flex min-w-0 flex-wrap gap-x-1">
                    <dt>Signed in</dt>
                    <dd>{formatMoment(session.created_at)}</dd>
                  </div>
                  {session.last_active_at && (
                    <div className="flex min-w-0 flex-wrap gap-x-1">
                      <dt>Last active</dt>
                      <dd>{formatMoment(session.last_active_at)}</dd>
                    </div>
                  )}
                  <div className="flex min-w-0 flex-wrap gap-x-1">
                    <dt>Expires</dt>
                    <dd>{formatMoment(session.expires_at)}</dd>
                  </div>
                </dl>
              </div>
              <div className="col-start-2 sm:col-start-auto">
                {session.is_current ? (
                  <ConfirmDialog>
                    <ConfirmTrigger asChild>
                      <Button variant="quiet" size="sm" disabled={revoking !== null}>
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
                  >
                    Sign out
                  </Button>
                )}
              </div>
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
      description="Last 90 days. Anything unfamiliar? Change your password."
    >
      {load.state === "loading" && (
        <AppLoader placement="inline" label="Loading login activity" />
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
        <ol className="grid grid-cols-1">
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
                  <p className="flex flex-wrap items-center gap-2 text-sm font-medium text-ink-900">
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
