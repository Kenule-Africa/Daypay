"use client";

import { ArrowRight, ScanFace } from "lucide-react";
import Link from "next/link";
import type { AccountStatus } from "@/lib/contracts";
import { KYC_PATH, rememberKycReturn } from "@/lib/kyc";

/**
 * Shown on a payment link to a signed-in payer who isn't verified yet. The
 * backend refuses the transfer anyway (KYC_REQUIRED); this explains why and
 * brings the customer back to the same link after verifying.
 */
export function PayVerify({ token, status }: { token: string; status: AccountStatus }) {
  const pending = status === "kyc_pending";
  return (
    <section className="rounded-feature bg-surface p-6 shadow-soft sm:p-8">
      <span className="inline-flex size-11 items-center justify-center rounded-full bg-brand-50 text-brand-600">
        <ScanFace aria-hidden className="size-5" />
      </span>
      <h2 className="mt-4 font-display text-lg font-semibold text-ink-950">
        {pending ? "Your verification is in progress" : "Verify your identity to pay"}
      </h2>
      <p className="mt-2 text-[0.9375rem] leading-relaxed text-ink-600">
        {pending
          ? "You can pay this request once your identity is verified. We'll notify you, and this link stays valid until it expires."
          : "Sending money needs a verified identity. It takes about three minutes; you'll come back to this request afterwards."}
      </p>
      <Link
        href={KYC_PATH}
        onClick={() => rememberKycReturn(`/pay/${token}`)}
        className="mt-5 inline-flex h-11 items-center gap-2 rounded-control bg-brand-500 px-5 text-[0.9375rem] font-medium text-white shadow-glow hover:bg-brand-600"
      >
        {pending ? "Check verification" : "Verify now"} <ArrowRight aria-hidden className="size-[1.125rem]" />
      </Link>
    </section>
  );
}
