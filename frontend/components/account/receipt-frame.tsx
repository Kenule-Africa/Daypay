import type { ReactNode } from "react";
import { BrandLogo, BRAND } from "@/components/brand/logo";
import { PrintReceipt } from "@/components/account/print-receipt";

/**
 * The shared DeyPay receipt: the official logo in the header and the official
 * mark as a faint watermark behind the details. The watermark is the
 * unaltered mark at low opacity, layered underneath the content, so it never
 * covers an amount, reference or status, and it prints with the receipt.
 * Every financial product's receipt uses this frame.
 */
export function ReceiptFrame({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section
      aria-label={title}
      data-receipt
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
          <span className="text-xs font-semibold uppercase tracking-[0.12em] text-ink-500">Receipt</span>
          <PrintReceipt />
        </span>
      </header>
      {children}
    </section>
  );
}
