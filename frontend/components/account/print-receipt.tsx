"use client";

import { Check, Download, Printer, Share2 } from "lucide-react";
import * as React from "react";
import { type ReceiptState, receiptFileName, receiptText } from "@/lib/receipts";

const action =
  "inline-flex size-9 items-center justify-center rounded-control text-ink-600 transition-colors hover:bg-paper-2 hover:text-ink-900 print:hidden";

/** The receipt's visible lines: label and value pairs, headings and notes. */
function visibleLines(receipt: Element): string[] {
  const lines: string[] = [];
  receipt.querySelectorAll("[data-receipt-line], dt, dd").forEach(node => {
    if (node.closest("[data-receipt-actions]")) return;
    if (node.tagName === "DT") {
      const value = node.nextElementSibling;
      lines.push(`${node.textContent ?? ""}: ${value?.textContent ?? ""}`);
    } else if (node.tagName !== "DD") {
      lines.push(node.textContent ?? "");
    }
  });
  return lines;
}

/**
 * Print (or save as PDF through the print dialog), download a text copy and
 * share. Sharing uses the device's share sheet where there is one, otherwise
 * copies the text; the page link only opens for the signed-in owner.
 */
export function ReceiptActions({ state, reference, title }: { state: ReceiptState; reference?: string; title: string }) {
  const [copied, setCopied] = React.useState(false);
  const ref = React.useRef<HTMLSpanElement>(null);

  const text = () => {
    const receipt = ref.current?.closest("[data-receipt]");
    return receiptText(receipt ? visibleLines(receipt) : [], state, new Date());
  };

  const download = () => {
    const blob = new Blob([text()], { type: "text/plain;charset=utf-8" });
    const url = URL.createObjectURL(blob);
    const link = document.createElement("a");
    link.href = url;
    link.download = receiptFileName(reference);
    link.rel = "noopener";
    document.body.appendChild(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  };

  const share = async () => {
    const body = text();
    if (typeof navigator.share === "function") {
      try {
        await navigator.share({ title, text: body });
        return;
      } catch (error) {
        if (error instanceof DOMException && error.name === "AbortError") return;
      }
    }
    try {
      await navigator.clipboard.writeText(body);
      setCopied(true);
      setTimeout(() => setCopied(false), 2000);
    } catch {
      download();
    }
  };

  return (
    <span ref={ref} data-receipt-actions className="flex items-center gap-0.5 print:hidden">
      <button type="button" onClick={share} aria-label={copied ? "Receipt copied" : "Share this receipt"} className={action}>
        {copied ? <Check aria-hidden className="size-4 text-positive" /> : <Share2 aria-hidden className="size-4" />}
      </button>
      <button type="button" onClick={download} aria-label="Download this receipt" className={action}>
        <Download aria-hidden className="size-4" />
      </button>
      <button type="button" onClick={() => window.print()} aria-label="Print or save this receipt as PDF" className={action}>
        <Printer aria-hidden className="size-4" />
      </button>
      <span aria-live="polite" className="sr-only">
        {copied ? "Receipt copied to the clipboard" : ""}
      </span>
    </span>
  );
}

/** Kept for existing imports: printing only. */
export function PrintReceipt() {
  return (
    <button type="button" onClick={() => window.print()} aria-label="Print or save this receipt" className={action}>
      <Printer aria-hidden className="size-4" />
    </button>
  );
}
