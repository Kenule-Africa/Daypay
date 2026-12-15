"use client";

import { ClipboardPaste } from "lucide-react";
import { useEffect, useRef, useState, type ClipboardEvent } from "react";
import { digitRun, readClipboard, readGrantedClipboard } from "@/lib/clipboard";

/**
 * Fills a digits-only field from the clipboard:
 * - pasting text that contains a run of `length` digits keeps just that run;
 * - returning to the app with such a run copied fills the still-empty field,
 *   but only where the browser already allows clipboard reads (never prompts).
 */
export function usePasteDigits(length: number, value: string, apply: (digits: string) => void, active = true) {
  const latest = useRef({ value, apply, active });
  latest.current = { value, apply, active };

  useEffect(() => {
    let last = "";
    const check = async () => {
      if (document.visibilityState !== "visible" || !latest.current.active || latest.current.value) return;
      const text = await readGrantedClipboard();
      const digits = text ? digitRun(text, length) : null;
      // Offer each copied value once, so clearing the field is respected.
      if (digits && digits !== last && !latest.current.value) {
        last = digits;
        latest.current.apply(digits);
      }
    };
    void check();
    window.addEventListener("focus", check);
    document.addEventListener("visibilitychange", check);
    return () => {
      window.removeEventListener("focus", check);
      document.removeEventListener("visibilitychange", check);
    };
  }, [length]);

  return (event: ClipboardEvent<HTMLInputElement>) => {
    const digits = digitRun(event.clipboardData.getData("text"), length);
    if (digits) {
      event.preventDefault();
      apply(digits);
    }
  };
}

/** A small "Paste" control for fields people usually copy from another app. */
export function PasteButton({ length, onDigits, label = "Paste" }: { length: number; onDigits: (digits: string) => void; label?: string }) {
  const [missed, setMissed] = useState(false);
  const [supported, setSupported] = useState(false);
  useEffect(() => setSupported(typeof navigator !== "undefined" && !!navigator.clipboard?.readText), []);
  useEffect(() => {
    if (!missed) return;
    const timer = window.setTimeout(() => setMissed(false), 2500);
    return () => window.clearTimeout(timer);
  }, [missed]);
  if (!supported) return null;

  return (
    <button
      type="button"
      onClick={async () => {
        const text = await readClipboard();
        const digits = text ? digitRun(text, length) : null;
        if (digits) onDigits(digits);
        else setMissed(true);
      }}
      className="inline-flex h-8 shrink-0 items-center gap-1.5 rounded-full bg-brand-50 px-3 text-xs font-semibold text-brand-700 transition-colors hover:bg-brand-100"
    >
      <ClipboardPaste aria-hidden className="size-3.5" />
      <span aria-live="polite">{missed ? "Nothing to paste" : label}</span>
    </button>
  );
}
