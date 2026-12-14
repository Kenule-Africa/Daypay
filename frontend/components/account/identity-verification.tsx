"use client";

import { ArrowRight, BadgeCheck, CircleAlert, Clock, IdCard, RotateCw, ScanFace, ShieldCheck, UserRoundCheck } from "lucide-react";
import Link from "next/link";
import * as React from "react";
import { PageHeader, Section } from "@/components/account/page-header";
import { ManualVerification } from "./manual-verification";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { formatMoment } from "@/lib/account";
import { describeFailure, type ApiFailure } from "@/lib/api";
import { kycCopy, kycReturnPath, kycStatus, kycWaiting, returnedFromKyc, safeSessionUrl, startKyc, type KycStatus } from "@/lib/kyc";

type Load = { state: "loading" } | { state: "error"; text: string } | { state: "ready"; kyc: KycStatus };

const badgeTone = { positive: "live", caution: "caution", danger: "danger", neutral: "soon" } as const;

const checks = [
  { icon: IdCard, title: "ID document", text: "A photo of your passport, driver's licence, national ID card or voter's card." },
  { icon: ScanFace, title: "Liveness check", text: "A short selfie video that shows a real person is present." },
  { icon: UserRoundCheck, title: "Face match", text: "Your selfie is compared with the photo on your document." },
];

function startFailure(result: ApiFailure): React.ReactNode {
  switch (result.code) {
    case "PROFILE_REQUIRED":
      return (
        <>
          Add your legal first and last name to your{" "}
          <Link href="/app/profile" className="font-medium underline underline-offset-2">
            profile
          </Link>{" "}
          first. They must match your ID document.
        </>
      );
    case "KYC_UNAVAILABLE":
      return "Identity verification isn't available yet. Please try again later.";
    case "KYC_RATE_LIMITED":
      return "You've started several verifications today. Please try again tomorrow.";
    case "KYC_ALREADY_APPROVED":
      return "Your identity is already verified.";
    case "KYC_NOT_ALLOWED":
      return "This account can't start identity verification. Contact support for help.";
    default:
      return describeFailure(result, "Identity verification");
  }
}

/**
 * Identity verification with Didit. `returned` is set when Didit sends the
 * customer back here; it is recorded only to show "submitted" and to check
 * sooner, never as a result.
 */
export function IdentityVerification({ returned }: { returned: boolean }) {
  const [load, setLoad] = React.useState<Load>({ state: "loading" });
  const [pending, setPending] = React.useState(false);
  const [failure, setFailure] = React.useState<React.ReactNode>(null);
  const polls = React.useRef(0);
  const [returnTo, setReturnTo] = React.useState<string | null>(null);
  React.useEffect(() => setReturnTo(kycReturnPath()), []);

  const refresh = React.useCallback(async () => {
    const result = await kycStatus();
    if (result.ok) setLoad({ state: "ready", kyc: result.data });
    else if (result.status !== 401) setLoad({ state: "error", text: describeFailure(result, "Identity verification") });
  }, []);

  React.useEffect(() => {
    let active = true;
    (async () => {
      if (returned) {
        const result = await returnedFromKyc();
        if (!active) return;
        if (result.ok) {
          setLoad({ state: "ready", kyc: result.data });
          window.history.replaceState(null, "", window.location.pathname);
          return;
        }
      }
      if (active) await refresh();
    })();
    return () => {
      active = false;
    };
  }, [returned, refresh]);

  // While the hosted session is being prepared, or a result is awaited, look
  // again with a bounded backoff.
  const kyc = load.state === "ready" ? load.kyc : null;
  const preparing = kyc?.status === "in_progress" && !kyc.session_url;
  const waiting = kyc ? kycWaiting(kyc.status) : false;
  React.useEffect(() => {
    if (!preparing && !waiting) {
      polls.current = 0;
      return;
    }
    if (polls.current >= 40) return;
    const delay = preparing ? 2500 : Math.min(30_000, 5_000 + polls.current * 2_500);
    const timer = window.setTimeout(() => {
      polls.current += 1;
      void refresh();
    }, delay);
    return () => window.clearTimeout(timer);
  }, [preparing, waiting, refresh, kyc?.updated_at, load]);

  async function begin() {
    setPending(true);
    setFailure(null);
    const result = await startKyc();
    setPending(false);
    if (result.ok) {
      polls.current = 0;
      setLoad({ state: "ready", kyc: result.data });
    } else {
      setFailure(startFailure(result));
    }
  }

  function open(url: string) {
    window.location.assign(url);
  }

  return (
    <>
      <PageHeader
        eyebrow="Identity verification"
        title="Verify your identity"
        description="Verify your identity before sending, converting or withdrawing funds. You can receive and hold eligible stablecoin deposits while you wait."
      />
      <div className="grid gap-5 lg:grid-cols-[1.15fr_0.85fr] lg:gap-6">
        <Section title="Your verification" description="Your status updates here automatically.">
          {load.state === "loading" && (
            <div className="flex items-center gap-3 text-ink-600">
              <Spinner label="Loading your verification" />
              <span aria-hidden>Loading…</span>
            </div>
          )}
          {load.state === "error" && (
            <div>
              <Notice tone="error">{load.text}</Notice>
              <Button variant="soft" className="mt-4" onClick={() => { setLoad({ state: "loading" }); void refresh(); }}>
                <RotateCw aria-hidden /> Try again
              </Button>
            </div>
          )}
          {kyc && (
            <div aria-live="polite">
              <div className="flex flex-wrap items-center gap-3">
                <StatusIcon state={kyc.status} />
                <Badge tone={badgeTone[kycCopy[kyc.status].tone]}>{kycCopy[kyc.status].label}</Badge>
                {kyc.updated_at && <span className="text-sm text-ink-500">Updated {formatMoment(kyc.updated_at)}</span>}
              </div>
              <p className="mt-4 max-w-prose text-[0.9375rem] leading-relaxed text-ink-700">
                {preparing ? "We're preparing your secure verification session…" : kycCopy[kyc.status].text}
              </p>
              <div className="mt-6 flex flex-wrap items-center gap-3">
                {kyc.can_start && (
                  <Button size="lg" onClick={begin} loading={pending}>
                    {kyc.status === "not_started" ? "Start verification" : "Start a new verification"} <ArrowRight aria-hidden />
                  </Button>
                )}
                {preparing && <Spinner label="Preparing your session" />}
                {safeSessionUrl(kyc.session_url) && (
                  <Button size="lg" onClick={() => open(safeSessionUrl(kyc.session_url) as string)}>
                    {kyc.status === "submitted" ? "Return to verification" : "Continue to verification"} <ArrowRight aria-hidden />
                  </Button>
                )}
                {kyc.status === "approved" && returnTo && (
                  <Button asChild size="lg">
                    <Link href={returnTo}>
                      Return to your payment <ArrowRight aria-hidden />
                    </Link>
                  </Button>
                )}
                {kyc.status === "approved" && (
                  <Button asChild variant="soft" size="lg">
                    <Link href="/app/wallets">
                      Go to wallets <ArrowRight aria-hidden />
                    </Link>
                  </Button>
                )}
              </div>
              {kyc.manual?.reason && <p className="mt-3 text-sm">{kyc.manual.reason.toLowerCase().replaceAll("_", " ")}</p>}
              {kyc.manual?.eligible && <ManualVerification types={kyc.manual.document_types} onDone={refresh} />}
              {kyc.session_expires_at && kyc.session_url && (
                <p className="mt-3 text-sm text-ink-500">This session link works until {formatMoment(kyc.session_expires_at)}.</p>
              )}
              {waiting && (
                <p className="mt-4 text-sm text-ink-500">
                  You can leave this page. We&apos;ll send you a notification and an email when there&apos;s a result.
                </p>
              )}
              {failure && (
                <Notice tone="error" className="mt-4">
                  {failure}
                </Notice>
              )}
            </div>
          )}
        </Section>
        <Section title="What you'll need" description="Use your phone or a device with a camera, in good light.">
          <ul className="grid gap-4">
            {(kyc?.can_start || kyc?.session_url ? checks : [
              {icon: IdCard, title: "Identity document", text: "Use one accepted, legible and unexpired identity document."},
              {icon: ScanFace, title: "Recent selfie", text: "Take a clear photo of your face in good light."},
              {icon: UserRoundCheck, title: "Personal details", text: "Use the legal name and date of birth on your document."},
            ]).map(({ icon: Icon, title, text }) => (
              <li key={title} className="flex items-start gap-3">
                <span className="inline-flex size-10 shrink-0 items-center justify-center rounded-full bg-brand-50 text-brand-600">
                  <Icon aria-hidden className="size-[1.1rem]" />
                </span>
                <span>
                  <span className="block font-medium text-ink-900">{title}</span>
                  <span className="block text-sm text-ink-500">{text}</span>
                </span>
              </li>
            ))}
          </ul>
          <p className="mt-5 flex items-start gap-2 text-sm text-ink-500">
            <ShieldCheck aria-hidden className="mt-0.5 size-4 shrink-0 text-positive" />
            {kyc?.session_url || kyc?.can_start ? "Didit processes your document and selfie for this hosted verification." : "DeyPay encrypts submitted evidence. Only authorized reviewers can open it."}
          </p>
        </Section>
      </div>
    </>
  );
}

function StatusIcon({ state }: { state: KycStatus["status"] }) {
  const tone = kycCopy[state].tone;
  const Icon = state === "approved" ? BadgeCheck : tone === "danger" ? CircleAlert : kycWaiting(state) ? Clock : ScanFace;
  const colour =
    tone === "positive" ? "bg-positive-soft text-positive" : tone === "danger" ? "bg-danger-soft text-danger" : tone === "caution" ? "bg-caution-soft text-caution" : "bg-paper-2 text-ink-600";
  return (
    <span className={`inline-flex size-10 items-center justify-center rounded-full ${colour}`}>
      <Icon aria-hidden className="size-[1.1rem]" />
    </span>
  );
}
