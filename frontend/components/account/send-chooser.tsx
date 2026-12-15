"use client";

import { AtSign, ChevronRight, Landmark, Wallet, X } from "lucide-react";
import Link from "next/link";
import { Dialog } from "radix-ui";
import * as React from "react";

// Where money can go. Each option opens the existing flow; nothing about those flows changes.
export const sendDestinations = [
  { href: "/app/payments/send", title: "To DeyPay", text: "Send to another DeyPay user", icon: AtSign },
  { href: "/app/pay-anyone", title: "To Bank Account", text: "Pay naira into a Nigerian bank account", icon: Landmark },
  { href: "/app/withdraw", title: "To Crypto Wallet", text: "Send USDC or USDT to an external wallet", icon: Wallet },
] as const;

export function SendOptions({ onPick }: { onPick?: () => void }) {
  return (
    <ul className="grid grid-cols-1 gap-1">
      {sendDestinations.map(({ href, title, text, icon: Icon }) => (
        <li key={href}>
          <Link
            href={href}
            onClick={onPick}
            className="group flex items-center gap-3.5 rounded-panel p-3 transition-colors hover:bg-paper"
          >
            <span className="inline-flex size-11 shrink-0 items-center justify-center rounded-full bg-brand-50 text-brand-600 transition-colors group-hover:bg-brand-500 group-hover:text-white">
              <Icon aria-hidden className="size-5" />
            </span>
            <span className="min-w-0 flex-1">
              <span className="block font-semibold text-ink-900">{title}</span>
              <span className="block truncate text-sm text-ink-500">{text}</span>
            </span>
            <ChevronRight aria-hidden className="size-4 text-ink-300 transition-transform group-hover:translate-x-0.5" />
          </Link>
        </li>
      ))}
    </ul>
  );
}

/** "Send money": a sheet on phones and a small dialog on larger screens, listing the destinations. */
export function SendChooser({ children }: { children: React.ReactNode }) {
  const [open, setOpen] = React.useState(false);
  return (
    <Dialog.Root open={open} onOpenChange={setOpen}>
      <Dialog.Trigger asChild>{children}</Dialog.Trigger>
      <Dialog.Portal>
        <Dialog.Overlay className="fixed inset-0 z-50 bg-ink-950/40 backdrop-blur-[2px] data-[state=open]:animate-fade" />
        <Dialog.Content className="fixed inset-x-0 bottom-0 z-50 rounded-t-[1.75rem] bg-surface px-4 pb-[max(1.25rem,env(safe-area-inset-bottom))] pt-3 shadow-pop data-[state=open]:animate-rise sm:inset-x-auto sm:bottom-auto sm:left-1/2 sm:top-1/2 sm:w-full sm:max-w-md sm:-translate-x-1/2 sm:-translate-y-1/2 sm:rounded-feature sm:p-5">
          <span aria-hidden className="mx-auto mb-3 block h-1 w-10 rounded-full bg-paper-3 sm:hidden" />
          <div className="flex items-center justify-between px-2 pb-2">
            <Dialog.Title className="font-display text-xl font-semibold text-ink-950">Send money</Dialog.Title>
            <Dialog.Close
              aria-label="Close"
              className="inline-flex size-9 items-center justify-center rounded-full text-ink-500 transition-colors hover:bg-paper hover:text-ink-900"
            >
              <X aria-hidden className="size-4" />
            </Dialog.Close>
          </div>
          <Dialog.Description className="sr-only">Choose where the money goes.</Dialog.Description>
          <SendOptions onPick={() => setOpen(false)} />
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
