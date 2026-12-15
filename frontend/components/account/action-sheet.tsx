"use client";

import { ChevronRight, X } from "lucide-react";
import Link from "next/link";
import { Dialog } from "radix-ui";
import * as React from "react";
import { cn } from "@/lib/utils";

export type SheetOption = {
  href: string;
  title: string;
  text: string;
  icon: React.ComponentType<{ className?: string; "aria-hidden"?: boolean }>;
  /** Why this option can't be used yet. It is then shown without a link. */
  unavailable?: string;
};

/** A list of destinations, each opening an existing flow. Used in sheets and on full pages. */
export function OptionList({ options, onPick, className }: { options: readonly SheetOption[]; onPick?: () => void; className?: string }) {
  return (
    <ul className={cn("grid grid-cols-1 gap-1", className)}>
      {options.map(({ href, title, text, icon: Icon, unavailable }) => (
        <li key={href}>
          {unavailable ? (
            <div aria-disabled="true" className="flex min-h-16 items-center gap-3.5 rounded-panel p-3 opacity-70">
              <span className="inline-flex size-11 shrink-0 items-center justify-center rounded-full bg-paper-2 text-ink-400">
                <Icon aria-hidden className="size-5" />
              </span>
              <span className="min-w-0 flex-1">
                <span className="block font-semibold text-ink-700">{title}</span>
                <span className="block text-sm leading-snug text-ink-500">{unavailable}</span>
              </span>
            </div>
          ) : (
            <Link
              href={href}
              onClick={onPick}
              className="group flex min-h-16 items-center gap-3.5 rounded-panel p-3 transition-colors hover:bg-paper"
            >
              <span className="inline-flex size-11 shrink-0 items-center justify-center rounded-full bg-brand-50 text-brand-600 transition-colors group-hover:bg-brand-500 group-hover:text-white">
                <Icon aria-hidden className="size-5" />
              </span>
              <span className="min-w-0 flex-1">
                <span className="block font-semibold text-ink-900">{title}</span>
                <span className="block text-sm leading-snug text-ink-500">{text}</span>
              </span>
              <ChevronRight aria-hidden className="size-4 shrink-0 text-ink-300 transition-transform group-hover:translate-x-0.5" />
            </Link>
          )}
        </li>
      ))}
    </ul>
  );
}

/**
 * A sheet rising from the bottom on phones and a small centred dialog on larger screens.
 * `trigger` opens it; `children` receives a function that closes it.
 */
export function ActionSheet({
  trigger,
  title,
  description,
  heading,
  children,
}: {
  trigger: React.ReactNode;
  title: string;
  /** Read by assistive technology; not shown. */
  description: string;
  /** Shown instead of the plain title, for example with an icon. */
  heading?: React.ReactNode;
  children: (close: () => void) => React.ReactNode;
}) {
  const [open, setOpen] = React.useState(false);
  const close = React.useCallback(() => setOpen(false), []);
  return (
    <Dialog.Root open={open} onOpenChange={setOpen}>
      <Dialog.Trigger asChild>{trigger}</Dialog.Trigger>
      <Dialog.Portal>
        <Dialog.Overlay className="fixed inset-0 z-50 bg-ink-950/40 backdrop-blur-[2px] data-[state=open]:animate-fade" />
        <Dialog.Content className="fixed inset-x-0 bottom-0 z-50 max-h-[88dvh] overflow-y-auto rounded-t-[1.75rem] bg-surface px-4 pb-[max(1.25rem,env(safe-area-inset-bottom))] pt-3 shadow-pop data-[state=open]:animate-rise sm:inset-x-auto sm:bottom-auto sm:left-1/2 sm:top-1/2 sm:w-full sm:max-w-md sm:-translate-x-1/2 sm:-translate-y-1/2 sm:rounded-feature sm:p-5">
          <span aria-hidden className="mx-auto mb-3 block h-1 w-10 rounded-full bg-paper-3 sm:hidden" />
          <div className="flex items-center justify-between gap-3 px-2 pb-2">
            <Dialog.Title className="min-w-0 font-display text-xl font-semibold text-ink-950">{heading ?? title}</Dialog.Title>
            <Dialog.Close
              aria-label="Close"
              className="inline-flex size-9 shrink-0 items-center justify-center rounded-full text-ink-500 transition-colors hover:bg-paper hover:text-ink-900"
            >
              <X aria-hidden className="size-4" />
            </Dialog.Close>
          </div>
          <Dialog.Description className="sr-only">{description}</Dialog.Description>
          {children(close)}
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
