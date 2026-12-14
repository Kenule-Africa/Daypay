"use client";

import { AlertTriangle, ArrowRight, Check, RefreshCw, ShieldCheck } from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import * as React from "react";
import { Spinner } from "@/components/ui/spinner";
import { request } from "@/lib/api";
import type { WalletSetup } from "@/lib/contracts";
import { cn } from "@/lib/utils";
import {
  addressProgress,
  isSetupSettled,
  pollDelay,
  setupMessage,
  setupSteps,
  type StepState,
} from "@/lib/wallet-setup";

const DASHBOARD = "/app/wallets";

function StepMark({ state }: { state: StepState }) {
  const base = "inline-flex size-8 shrink-0 items-center justify-center rounded-full transition-colors duration-500";
  switch (state) {
    case "done":
      return (
        <span className={cn(base, "bg-positive text-white")}>
          <Check aria-hidden className="size-4" />
        </span>
      );
    case "current":
      return (
        <span className={cn(base, "bg-brand-50 text-brand-600")}>
          <Spinner />
        </span>
      );
    case "retrying":
      return (
        <span className={cn(base, "bg-caution-soft text-caution")}>
          <RefreshCw aria-hidden className="size-4 motion-safe:animate-spin [animation-duration:2.5s]" />
        </span>
      );
    case "error":
      return (
        <span className={cn(base, "bg-danger-soft text-danger")}>
          <AlertTriangle aria-hidden className="size-4" />
        </span>
      );
    default:
      return <span className={cn(base, "bg-paper-2")} />;
  }
}

const stateText: Record<StepState, string> = {
  done: "Done",
  current: "In progress",
  retrying: "Retrying automatically",
  error: "Needs attention",
  pending: "Waiting",
};

/**
 * The automatic wallet setup screen. It shows only what the backend has
 * persisted (GET /api/v1/wallets/setup), checks again at a bounded pace while
 * setup is in progress, and opens the wallet dashboard once every address is
 * verified. It never requests a wallet or an address itself.
 */
export function WalletSetupProgress({ initial }: { initial: WalletSetup | null }) {
  const router = useRouter();
  const [setup, setSetup] = React.useState<WalletSetup | null>(initial);
  const [unreachable, setUnreachable] = React.useState(initial === null);
  const settled = setup !== null && isSetupSettled(setup.stage);

  React.useEffect(() => {
    if (settled) return;
    let attempt = 0;
    let timer: number | undefined;
    let cancelled = false;
    const check = async () => {
      if (document.visibilityState === "visible") {
        const result = await request<WalletSetup>("/api/v1/wallets/setup");
        if (cancelled) return;
        if (result.ok && result.data?.stage) {
          setSetup(result.data);
          setUnreachable(false);
          if (isSetupSettled(result.data.stage)) return;
        } else {
          setUnreachable(true);
        }
      }
      attempt += 1;
      timer = window.setTimeout(check, pollDelay(attempt));
    };
    timer = window.setTimeout(check, initial ? pollDelay(0) : 0);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [settled, initial]);

  // Open the dashboard once the backend confirms every address.
  React.useEffect(() => {
    if (setup?.stage !== "ready") return;
    const timer = window.setTimeout(() => router.replace(DASHBOARD), 1200);
    return () => window.clearTimeout(timer);
  }, [setup?.stage, router]);

  const steps = setup ? setupSteps(setup) : null;
  const message = setup ? setupMessage(setup) : null;
  const progress = setup && setup.stage !== "ready" ? addressProgress(setup) : null;

  return (
    <section
      aria-labelledby="setup-title"
      className="mx-auto w-full max-w-xl rounded-hero bg-surface p-6 shadow-soft sm:p-10"
    >
      <span
        className={cn(
          "inline-flex size-14 items-center justify-center rounded-feature transition-colors duration-500",
          setup?.stage === "ready" ? "bg-positive-soft text-positive" : "bg-brand-50 text-brand-600",
        )}
      >
        {setup?.stage === "ready" ? <Check aria-hidden className="size-7" /> : <ShieldCheck aria-hidden className="size-7" />}
      </span>
      <div role="status" aria-live="polite" className="mt-6">
        <h1 id="setup-title" className="font-display text-2xl font-semibold tracking-[-0.02em] text-ink-950 sm:text-3xl">
          {message?.title ?? "Setting up your secure wallet"}
        </h1>
        <p className="mt-2 text-[0.9375rem] leading-relaxed text-ink-600">
          {message?.detail ?? "Checking your wallet setup…"}
        </p>
      </div>

      {steps && (
        <ol className="mt-8 grid gap-0" aria-label="Wallet setup progress">
          {steps.map((step, index) => (
            <li
              key={step.key}
              data-step={step.key}
              data-state={step.state}
              aria-current={step.state === "current" || step.state === "retrying" ? "step" : undefined}
              className="relative flex gap-4 pb-6 last:pb-0"
            >
              {index < steps.length - 1 && (
                <span
                  aria-hidden
                  className={cn(
                    "absolute left-4 top-9 h-[calc(100%-2.5rem)] w-px -translate-x-1/2 transition-colors duration-500",
                    step.state === "done" ? "bg-positive" : "bg-paper-3",
                  )}
                />
              )}
              <StepMark state={step.state} />
              <span className="min-w-0 pt-1">
                <span
                  className={cn(
                    "block font-medium transition-colors duration-500",
                    step.state === "pending" ? "text-ink-400" : "text-ink-900",
                  )}
                >
                  {step.label}
                </span>
                <span className="block text-sm text-ink-500">
                  {step.key === "addresses" && progress && step.state !== "pending" ? progress : stateText[step.state]}
                </span>
              </span>
            </li>
          ))}
        </ol>
      )}

      {setup?.stage === "attention" && (
        <Link href="/app/support" className="mt-4 inline-flex min-h-11 items-center underline">Contact support</Link>
      )}

      {setup?.stage === "retrying" && setup.retry_at && (
        <p className="mt-4 text-sm text-ink-600">Next retry after <time dateTime={setup.retry_at}>{new Date(setup.retry_at).toUTCString()}</time>.</p>
      )}

      {unreachable && !settled && (
        <p className="mt-6 text-sm text-ink-500">
          We can&apos;t reach DEYPAY right now. Your wallet setup continues on our side; this page checks again
          automatically.
        </p>
      )}

      <div className="mt-8 flex flex-col gap-3 sm:flex-row sm:items-center">
        {setup?.stage === "ready" ? (
          <Link
            href={DASHBOARD}
            className="inline-flex h-11 items-center justify-center gap-2 rounded-control bg-brand-500 px-5 text-[0.9375rem] font-medium text-white hover:bg-brand-600"
          >
            Open my wallet <ArrowRight aria-hidden className="size-4" />
          </Link>
        ) : (
          <Link
            href="/app"
            className="inline-flex h-11 items-center justify-center gap-2 rounded-control bg-paper-2 px-5 text-[0.9375rem] font-medium text-ink-800 hover:bg-paper-3"
          >
            Continue to my account
          </Link>
        )}
      </div>
    </section>
  );
}
