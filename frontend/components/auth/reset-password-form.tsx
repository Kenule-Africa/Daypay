"use client";

import { CircleCheckBig, KeyRound, ShieldAlert } from "lucide-react";
import Link from "next/link";
import * as React from "react";
import { AuthHeading } from "@/components/auth/auth-heading";
import { NewPasswordFields } from "@/components/auth/new-password-fields";
import { useFragmentToken } from "@/components/auth/use-fragment-token";
import { StateIcon } from "@/components/auth/verify-email";
import { AppLoader } from "@/components/brand/app-loader";
import { Button } from "@/components/ui/button";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { Notice } from "@/components/ui/notice";
import { describeFailure } from "@/lib/api";
import { newPasswordReady } from "@/lib/validation";

/**
 * POST /api/v1/auth/reset-password with the link token and new password. The
 * ingress routes it to the isolated verifier; the request never carries the
 * session cookie, matching the backend's own reset page.
 */
export function ResetPasswordForm() {
  const sendBlocking = useBlockingRequest();
  const token = useFragmentToken();
  const [password, setPassword] = React.useState("");
  const [confirmation, setConfirmation] = React.useState("");
  const [rejected, setRejected] = React.useState<string | null>(null);
  const [failure, setFailure] = React.useState<string | null>(null);
  const [pending, setPending] = React.useState(false);
  const [outcome, setOutcome] = React.useState<"form" | "done" | "invalid">("form");

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (!token) return;
    if (!newPasswordReady(password, confirmation)) return;
    setRejected(null);
    setFailure(null);
    setPending(true);
    const result = await sendBlocking("/api/v1/auth/reset-password", {
      method: "POST",
      session: "omit",
      json: { token, password },
    });
    setPending(false);
    setPassword("");
    setConfirmation("");
    if (result.ok) setOutcome("done");
    else if (result.status === 422 && result.reason === "password_rejected")
      setRejected("We can't accept this password. It may be commonly used or appear in a known data breach. Choose a different one.");
    else if (result.status === 422) setOutcome("invalid");
    else if (result.status === 429) setFailure("Too many attempts. Wait a minute, then try again.");
    else if (result.status === 503)
      setFailure("Password reset is temporarily unavailable. Your link still works, so try again in a few minutes.");
    else setFailure(describeFailure(result, "Password reset"));
  }

  if (token === undefined) return <AppLoader />;

  if (outcome === "done") {
    return (
      <div className="animate-rise">
        <StateIcon tone="positive">
          <CircleCheckBig aria-hidden className="size-7" />
        </StateIcon>
        <AuthHeading
          title="Password updated"
          description="Your password has been reset and every session has been signed out. Sign in with your new password."
        />
        <Button asChild size="lg" className="mt-8 w-full">
          <Link href="/login?reason=reset">Sign in</Link>
        </Button>
      </div>
    );
  }

  if (!token || outcome === "invalid") {
    return (
      <div className="animate-rise">
        <StateIcon tone={token ? "danger" : "brand"}>
          {token ? <ShieldAlert aria-hidden className="size-7" /> : <KeyRound aria-hidden className="size-7" />}
        </StateIcon>
        <AuthHeading
          title={token ? "This reset link can't be used" : "Open your reset link"}
          description={
            token
              ? "The link is invalid, has expired or was already used. Request a new password reset email."
              : "Open the password reset link from your email on this device."
          }
        />
        <Button asChild size="lg" className="mt-8 w-full">
          <Link href="/forgot-password">Request a new link</Link>
        </Button>
      </div>
    );
  }

  return (
    <>
      <AuthHeading
        title="Choose a new password"
        description="Resetting your password signs you out on every device, including this one."
      />
      <form noValidate onSubmit={submit} className="mt-8 grid animate-rise gap-5 [animation-delay:80ms]">
        <NewPasswordFields
          password={password}
          confirmation={confirmation}
          onPasswordChange={value => {
            setPassword(value);
            setRejected(null);
          }}
          onConfirmationChange={setConfirmation}
          error={rejected}
          disabled={pending}
          label="New password"
          confirmLabel="Confirm new password"
        />
        {failure && <Notice tone="error">{failure}</Notice>}
        <Button type="submit" size="lg" disabled={pending || !newPasswordReady(password, confirmation)}>
          Reset password
        </Button>
      </form>
    </>
  );
}
