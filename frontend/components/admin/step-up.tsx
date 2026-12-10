"use client";

import { AlertDialog as Dialog } from "radix-ui";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { Field, Input } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { adminRequest, registerStepUp } from "@/lib/admin-api";

/**
 * Sensitive actions need an authenticator code from the last five minutes.
 * When the API answers 428, this dialog collects a fresh code, confirms it
 * with `/auth/step-up` (which rotates the session) and the action retries.
 */
export function StepUpProvider({ children }: { children: React.ReactNode }) {
  const [open, setOpen] = React.useState(false);
  const [code, setCode] = React.useState("");
  const [error, setError] = React.useState<string | null>(null);
  const [pending, setPending] = React.useState(false);
  const resolver = React.useRef<((ok: boolean) => void) | null>(null);

  React.useEffect(() => {
    registerStepUp(
      () =>
        new Promise<boolean>(resolve => {
          resolver.current = resolve;
          setCode("");
          setError(null);
          setOpen(true);
        }),
    );
    return () => registerStepUp(null);
  }, []);

  const finish = (ok: boolean) => {
    resolver.current?.(ok);
    resolver.current = null;
    setOpen(false);
  };

  async function confirm(event: React.FormEvent) {
    event.preventDefault();
    if (!/^\d{6}$/.test(code.replace(/\s/g, ""))) {
      setError("Enter the six-digit code from your authenticator.");
      return;
    }
    setPending(true);
    const result = await adminRequest("/api/v1/admin/auth/step-up", { method: "POST", json: { code }, auth: true });
    setPending(false);
    if (result.ok) {
      finish(true);
      return;
    }
    if (result.status === 423 || result.code === "ADMIN_UNAUTHENTICATED") {
      finish(false);
      window.location.replace("/admin/sign-in?reason=expired");
      return;
    }
    setError(result.message);
  }

  return (
    <>
      {children}
      <Dialog.Root open={open} onOpenChange={next => !next && finish(false)}>
        <Dialog.Portal>
          <Dialog.Overlay className="fixed inset-0 z-50 bg-ink-950/45 backdrop-blur-[2px] data-[state=open]:animate-fade" />
          <Dialog.Content className="fixed inset-x-3 bottom-3 z-50 rounded-feature bg-surface p-6 shadow-pop data-[state=open]:animate-rise sm:inset-x-auto sm:bottom-auto sm:left-1/2 sm:top-1/2 sm:w-full sm:max-w-md sm:-translate-x-1/2 sm:-translate-y-1/2 sm:p-7">
            <Dialog.Title className="font-display text-xl font-semibold text-ink-900">Confirm it&apos;s you</Dialog.Title>
            <Dialog.Description className="mt-2 text-[0.9375rem] leading-relaxed text-ink-600">
              This action needs a current code from your authenticator app.
            </Dialog.Description>
            <form onSubmit={confirm} className="mt-5 grid gap-4">
              <Field label="Authentication code">
                {({ id, describedBy, invalid }) => (
                  <Input
                    id={id}
                    aria-describedby={describedBy}
                    invalid={invalid}
                    inputMode="numeric"
                    autoComplete="one-time-code"
                    maxLength={7}
                    autoFocus
                    value={code}
                    onChange={e => setCode(e.target.value)}
                  />
                )}
              </Field>
              {error && <Notice tone="error">{error}</Notice>}
              <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
                <Dialog.Cancel asChild>
                  <Button type="button" variant="quiet">
                    Cancel
                  </Button>
                </Dialog.Cancel>
                <Button type="submit" loading={pending}>
                  Confirm
                </Button>
              </div>
            </form>
          </Dialog.Content>
        </Dialog.Portal>
      </Dialog.Root>
    </>
  );
}
