"use client";

import { Check, Copy } from "lucide-react";
import * as React from "react";
import { cn } from "@/lib/utils";

/** An icon button that copies one value, announcing the result. */
export function CopyValue({ value, label, className }: { value: string; label: string; className?: string }) {
  const [copied, setCopied] = React.useState(false);
  return (
    <button
      type="button"
      aria-label={copied ? `${label} copied` : `Copy ${label}`}
      onClick={async () => {
        try {
          await navigator.clipboard.writeText(value);
          setCopied(true);
          window.setTimeout(() => setCopied(false), 2000);
        } catch {
          setCopied(false);
        }
      }}
      className={cn(
        "inline-flex size-9 shrink-0 items-center justify-center rounded-full text-ink-500 transition-colors hover:bg-ink-900/5 hover:text-ink-900",
        copied && "text-positive hover:text-positive",
        className,
      )}
    >
      {copied ? <Check aria-hidden className="size-4" /> : <Copy aria-hidden className="size-4" />}
      <span aria-live="polite" className="sr-only">
        {copied ? "Copied" : ""}
      </span>
    </button>
  );
}

/** A value shown in full with its copy button beside it: references, addresses, hashes. */
export function CopyText({ value, label, className }: { value: string; label: string; className?: string }) {
  return (
    <span className="flex min-w-0 items-start gap-1">
      <span className={cn("min-w-0 break-all pt-1 font-mono", className)}>{value}</span>
      <CopyValue value={value} label={label} className="-mr-2 size-8" />
    </span>
  );
}
