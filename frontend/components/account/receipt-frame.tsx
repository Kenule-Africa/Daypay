import { Check, LifeBuoy, ShieldAlert } from "lucide-react";
import Link from "next/link";
import type { ReactNode } from "react";
import { BrandLogo, BRAND } from "@/components/brand/logo";
import { ReceiptActions } from "@/components/account/print-receipt";
import { type ReceiptState, receiptNotice } from "@/lib/receipts";

/**
 * The shared DeyPay receipt: the official logo in the header and the official
 * mark as a faint watermark behind the details. The watermark is the
 * unaltered mark at low opacity, layered underneath the content, so it never
 * covers an amount, reference or status, and it prints with the receipt.
 * Every financial product's receipt uses this frame. A record that is not a
 * completed payment carries a "Not proof of payment" notice on screen, in
 * print and in the downloaded copy.
 */
export function ReceiptFrame({
  title,
  state,
  reference,
  celebrate,
  children,
}: {
  title: string;
  state: ReceiptState;
  /** The public reference, for the download name and the support link. */
  reference?: string;
  /**
   * The DeyPay success moment, shown only when the record is final and successful (proof):
   * "Money don land!" for money in, "Confam!" for money out, with a specific line.
   */
  celebrate?: { direction: "in" | "out"; line: string };
  children: ReactNode;
}) {
  const notice = state === "proof" ? null : receiptNotice[state];
  const help = `/app/support/new${reference ? `?reference=${encodeURIComponent(reference)}` : ""}`;
  return (
    <section
      aria-label={title}
      data-receipt
      data-receipt-state={state}
      className="relative isolate overflow-hidden rounded-feature bg-surface p-6 shadow-soft sm:p-8 print:shadow-none print:ring-1 print:ring-ink-900/10"
    >
      {/* eslint-disable-next-line @next/next/no-img-element -- a fixed, pre-sized local asset */}
      <img
        src={BRAND.mark.src}
        width={BRAND.mark.width}
        height={BRAND.mark.height}
        alt=""
        aria-hidden
        data-receipt-watermark
        className="pointer-events-none absolute -bottom-6 -right-8 -z-10 h-auto w-56 select-none opacity-[0.05] sm:w-80 print:opacity-[0.06]"
      />
      <header className="mb-6 flex items-center justify-between gap-3 border-b border-ink-900/[0.06] pb-4">
        <BrandLogo className="h-6" label="DeyPay" />
        <span className="flex items-center gap-2">
          <span className="text-xs font-semibold uppercase tracking-[0.12em] text-ink-500" data-receipt-line>
            {state === "proof" ? "Receipt" : "Transaction record"}
          </span>
          <ReceiptActions state={state} reference={reference} title={title} />
        </span>
      </header>
      {state === "proof" && celebrate && (
        <div className="mb-6 flex items-center gap-4 rounded-panel bg-positive-soft/70 p-4 print:hidden" data-receipt-celebration>
          <span className="inline-flex size-12 shrink-0 animate-pop items-center justify-center rounded-full bg-positive text-white shadow-[0_10px_24px_-10px_rgb(19_115_76/0.7)]">
            <Check aria-hidden className="size-6" strokeWidth={2.6} />
          </span>
          <div className="min-w-0 animate-rise">
            <p className="font-display text-2xl font-semibold leading-tight text-ink-950">
              {celebrate.direction === "in" ? "Money don land!" : "Confam!"}
            </p>
            <p className="mt-0.5 text-[0.9375rem] text-ink-700">{celebrate.line}</p>
          </div>
        </div>
      )}
      {notice && (
        <div
          role="note"
          data-receipt-notice
          className="mb-6 flex gap-3 rounded-panel border border-caution/25 bg-caution-soft p-4 text-caution"
        >
          <ShieldAlert aria-hidden className="mt-0.5 size-5 shrink-0" />
          <div className="min-w-0">
            <p className="font-semibold">{notice.title}</p>
            <p className="mt-0.5 text-sm leading-relaxed">{notice.text}</p>
          </div>
        </div>
      )}
      {children}
      <div className="mt-6 flex flex-wrap items-center justify-between gap-3 border-t border-ink-900/[0.06] pt-4 print:hidden">
        <p className="text-xs text-ink-500">Receipts reflect DeyPay&apos;s records at the time you open them.</p>
        <Link href={help} className="inline-flex items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline">
          <LifeBuoy aria-hidden className="size-4" /> Report a problem
        </Link>
      </div>
    </section>
  );
}
