"use client";

import { AtSign, Banknote, Wallet } from "lucide-react";
import type * as React from "react";
import { ActionSheet, OptionList, type SheetOption } from "@/components/account/action-sheet";

// Where stablecoins can go (DEC-061). Bank payments are Pay and Cash Out, not Send.
export const sendDestinations = [
  { href: "/app/payments/send", title: "To DeyPay", text: "Send to another DeyPay user", icon: AtSign },
  { href: "/app/withdraw", title: "To Crypto Wallet", text: "Send USDC or USDT to an external wallet", icon: Wallet },
] as const satisfies readonly SheetOption[];

// Every way money comes into DeyPay. Each opens its existing flow.
export const depositSources = [
  { href: "/app/deposits", title: "External Wallet", text: "Receive USDC or USDT from a crypto wallet", icon: Wallet },
  { href: "/app/receive", title: "From a DeyPay User", text: "Share your username or QR code", icon: AtSign },
  { href: "/app/add-money", title: "From Naira", text: "Add money by bank transfer", icon: Banknote },
] as const satisfies readonly SheetOption[];

export function SendOptions({ onPick }: { onPick?: () => void }) {
  return <OptionList options={sendDestinations} onPick={onPick} />;
}

export function DepositOptions({ onPick }: { onPick?: () => void }) {
  return <OptionList options={depositSources} onPick={onPick} />;
}

/** "Send money": where the money goes. */
export function SendChooser({ children }: { children: React.ReactNode }) {
  return (
    <ActionSheet trigger={children} title="Send money" description="Choose where the money goes.">
      {close => <SendOptions onPick={close} />}
    </ActionSheet>
  );
}

/** "Deposit": the one entry point for money coming into DeyPay. */
export function DepositChooser({ children }: { children: React.ReactNode }) {
  return (
    <ActionSheet trigger={children} title="Deposit" description="Choose how the money comes in.">
      {close => <DepositOptions onPick={close} />}
    </ActionSheet>
  );
}
