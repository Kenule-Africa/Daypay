"use client";

import { Printer } from "lucide-react";

/** Opens the browser's print dialog, which can also save the receipt as a PDF. */
export function PrintReceipt() {
  return (
    <button
      type="button"
      onClick={() => window.print()}
      aria-label="Print or save this receipt"
      className="inline-flex size-9 items-center justify-center rounded-control text-ink-600 transition-colors hover:bg-paper-2 hover:text-ink-900 print:hidden"
    >
      <Printer aria-hidden className="size-4" />
    </button>
  );
}
