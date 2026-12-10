"use client";

import { ArrowRight, ScanFace, X } from "lucide-react";
import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import * as React from "react";
import { useAccount } from "@/components/account/account-context";
import { Button } from "@/components/ui/button";
import { ConfirmAction, ConfirmCancel, ConfirmContent, ConfirmDialog } from "@/components/ui/dialog";
import type { AccountStatus } from "@/lib/contracts";
import { KYC_PATH } from "@/lib/kyc";

// The backend enforces eligibility; these prompts only invite. A customer who
// can still verify is one whose email is confirmed but who isn't verified or
// already in progress.
function invited(status: AccountStatus): boolean {
  return status === "contact_verified" || status === "kyc_required";
}

function readFlag(store: Storage | undefined, key: string): boolean {
  try {
    return store?.getItem(key) === "1";
  } catch {
    return false;
  }
}

function writeFlag(store: Storage | undefined, key: string) {
  try {
    store?.setItem(key, "1");
  } catch {
    // Storage can be unavailable (private mode); the prompt simply returns.
  }
}

/** Shown once per customer on this device, on the dashboard. */
export function KycWelcome() {
  const { profile } = useAccount();
  const router = useRouter();
  const [open, setOpen] = React.useState(false);
  const key = `deypay:kyc-welcome:${profile.id}`;

  React.useEffect(() => {
    if (invited(profile.account_status) && !readFlag(window.localStorage, key)) setOpen(true);
  }, [profile.account_status, key]);

  function close(next: boolean) {
    if (!next) writeFlag(window.localStorage, key);
    setOpen(next);
  }

  return (
    <ConfirmDialog open={open} onOpenChange={close}>
      <ConfirmContent
        title="Verify your identity"
        description="Before you add money, send, convert or cash out, we need to confirm who you are. You'll need a valid ID document and your phone's camera. It takes about three minutes."
      >
        <ConfirmCancel asChild>
          <Button variant="quiet">Not now</Button>
        </ConfirmCancel>
        <ConfirmAction asChild>
          <Button
            onClick={() => {
              writeFlag(window.localStorage, key);
              router.push(KYC_PATH);
            }}
          >
            Verify now <ArrowRight aria-hidden />
          </Button>
        </ConfirmAction>
      </ConfirmContent>
    </ConfirmDialog>
  );
}

/** A quiet reminder across the account, dismissible for this browser session. */
export function KycReminder() {
  const { profile } = useAccount();
  const pathname = usePathname();
  const key = `deypay:kyc-reminder:${profile.id}`;
  const [hidden, setHidden] = React.useState(true);

  React.useEffect(() => {
    setHidden(readFlag(window.sessionStorage, key));
  }, [key]);

  if (hidden || !invited(profile.account_status) || pathname === KYC_PATH || pathname === "/app") return null;

  return (
    <div className="mb-5 flex items-start gap-3 rounded-panel bg-brand-50 p-3.5 text-brand-800 sm:items-center sm:p-4 lg:mb-7">
      <ScanFace aria-hidden className="mt-0.5 size-5 shrink-0 sm:mt-0" />
      <p className="min-w-0 flex-1 text-sm leading-relaxed">
        Verify your identity to add money, send, convert and cash out.{" "}
        <Link href={KYC_PATH} className="font-semibold underline underline-offset-2">
          Verify now
        </Link>
      </p>
      <button
        type="button"
        aria-label="Dismiss reminder"
        onClick={() => {
          writeFlag(window.sessionStorage, key);
          setHidden(true);
        }}
        className="-m-1.5 inline-flex size-9 shrink-0 items-center justify-center rounded-full text-brand-700 transition-colors hover:bg-brand-100"
      >
        <X aria-hidden className="size-4" />
      </button>
    </div>
  );
}
