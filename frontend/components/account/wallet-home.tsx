"use client";

import {
  ArrowDownToLine,
  ArrowLeftRight,
  Banknote,
  ChevronRight,
  Eye,
  EyeOff,
  Info,
  QrCode,
  ScanFace,
  Send,
} from "lucide-react";
import Link from "next/link";
import { Popover } from "radix-ui";
import * as React from "react";
import { useAccount } from "@/components/account/account-context";
import { SendChooser } from "@/components/account/send-chooser";
import { TokenIcon } from "@/components/ui/token-icon";
import type { Wallet } from "@/lib/contracts";
import { KYC_PATH } from "@/lib/kyc";
import { cn } from "@/lib/utils";
import { displayAmount, nairaEstimate, stablecoinTotal } from "@/lib/wallets";

const HIDE_KEY = "deypay:hide-balance";
const HIDDEN = "••••••";

/** Remembers the balance visibility choice on this device. */
function useHiddenBalance(): [boolean, () => void] {
  const [hidden, setHidden] = React.useState(false);
  React.useEffect(() => {
    try {
      setHidden(window.localStorage.getItem(HIDE_KEY) === "1");
    } catch {
      // Storage can be unavailable; the balance simply shows.
    }
  }, []);
  const toggle = () =>
    setHidden(current => {
      try {
        window.localStorage.setItem(HIDE_KEY, current ? "0" : "1");
      } catch {
        // Keep the choice for this page only.
      }
      return !current;
    });
  return [hidden, toggle];
}

/** "≈ ₦1,234.56" → { sign: "≈", value: "₦1,234.56" }, or null when there is no estimate. */
function splitEstimate(text: string): string | null {
  return text.startsWith("≈ ₦") ? text.slice(2) : null;
}

const actions = [
  { href: "/app/deposits", label: "Deposit", icon: ArrowDownToLine },
  { label: "Send", icon: Send },
  { href: "/app/receive", label: "Receive", icon: QrCode },
  { href: "/app/convert", label: "Convert", icon: ArrowLeftRight },
  { href: "/app/cash-out", label: "Cash Out", icon: Banknote },
] as const;

function ActionButton({ label, icon: Icon, href }: { label: string; icon: typeof Send; href?: string }) {
  const inner = (
    <>
      <span className="inline-flex size-[3.25rem] items-center justify-center rounded-full bg-surface text-ink-900 shadow-soft transition-[background-color,color,transform,box-shadow] duration-300 ease-out-expo group-hover:-translate-y-0.5 group-hover:bg-brand-500 group-hover:text-white group-hover:shadow-glow group-active:scale-95 sm:size-14">
        <Icon aria-hidden className="size-[1.3rem]" strokeWidth={1.9} />
      </span>
      <span className="text-xs font-medium text-ink-700 sm:text-[0.8125rem]">{label}</span>
    </>
  );
  const className = "group flex w-full min-w-0 flex-col items-center gap-2 rounded-panel py-1";
  if (href) {
    return (
      <Link href={href} className={className}>
        {inner}
      </Link>
    );
  }
  return (
    <SendChooser>
      <button type="button" className={className}>
        {inner}
      </button>
    </SendChooser>
  );
}

export function WalletHome({
  wallets,
  setupNotice,
  children,
}: {
  wallets: Wallet[] | null;
  /** A short wallet-preparation message while addresses are being created. */
  setupNotice: string | null;
  /** The recent-transactions list, rendered on the server. */
  children: React.ReactNode;
}) {
  const { profile } = useAccount();
  const [hidden, toggle] = useHiddenBalance();
  const list = wallets ?? [];
  const usd = stablecoinTotal(list, "available");
  const ngn = list.length > 0 ? splitEstimate(nairaEstimate(list, "available")) : null;
  const empty = usd === "0.00";
  const verify = profile.account_status === "contact_verified" || profile.account_status === "kyc_required";

  return (
    <div className="grid gap-6 lg:grid-cols-[minmax(0,1.08fr)_minmax(0,1fr)] lg:items-start lg:gap-8">
      <h1 className="sr-only">Wallet</h1>
      <div className="grid gap-6">
        {/* Balance */}
        <section aria-label="Available balance" className="relative isolate overflow-hidden rounded-hero bg-ink-950 p-6 text-white shadow-pop sm:p-8">
          <div aria-hidden className="absolute -right-20 -top-24 -z-10 size-72 rounded-full bg-brand-500/45 blur-[90px]" />
          <div aria-hidden className="absolute -bottom-28 -left-16 -z-10 size-64 rounded-full bg-brand-800/60 blur-[90px]" />
          <div className="flex items-center justify-between gap-3">
            <span className="flex items-center gap-1.5 text-sm text-ink-300">
              Available balance
              <EstimateInfo />
            </span>
            <button
              type="button"
              onClick={toggle}
              aria-pressed={hidden}
              aria-label={hidden ? "Show balance" : "Hide balance"}
              className="-mr-2 inline-flex size-10 items-center justify-center rounded-full text-ink-300 transition-colors hover:bg-white/10 hover:text-white"
            >
              {hidden ? <EyeOff aria-hidden className="size-[1.15rem]" /> : <Eye aria-hidden className="size-[1.15rem]" />}
            </button>
          </div>

          {wallets === null ? (
            <p className="mt-4 text-[0.9375rem] text-ink-300">Your balance isn&apos;t available right now. Please try again shortly.</p>
          ) : (
            <>
              <p className="mt-3 min-w-0 font-display text-[2.35rem] font-semibold leading-none tracking-tight tabular-nums min-[380px]:text-[2.6rem] sm:text-5xl">
                {hidden ? HIDDEN : ngn ? (
                  <>
                    <span className="mr-1 align-top text-[0.5em] font-medium text-ink-400">≈</span>
                    <span className="break-all">{ngn}</span>
                  </>
                ) : usd ? `$${usd}` : "—"}
              </p>
              <p className="mt-3 text-[0.9375rem] tabular-nums text-ink-300">
                {hidden ? "Balance hidden" : ngn && usd ? `$${usd} USD` : ngn === null && usd ? "Naira estimate unavailable" : null}
              </p>
              {empty && !hidden && <p className="mt-5 text-sm text-brand-200">Ready when you are. Deposit to get started.</p>}
            </>
          )}
        </section>

        {/* Quick actions */}
        <nav aria-label="Quick actions">
          <ul className="grid grid-cols-5 gap-1">
            {actions.map(action => (
              <li key={action.label}>
                <ActionButton label={action.label} icon={action.icon} href={"href" in action ? action.href : undefined} />
              </li>
            ))}
          </ul>
        </nav>

        {setupNotice && (
          <Link href="/app/setup" className="flex items-center gap-3 rounded-panel bg-paper-2 p-4 text-sm text-ink-800 transition-colors hover:bg-paper-3">
            <span className="min-w-0 flex-1">
              {setupNotice}
              <span className="sr-only"> View wallet setup</span>
            </span>
            <ChevronRight aria-hidden className="size-4 shrink-0 text-ink-400" />
          </Link>
        )}

        {verify && (
          <Link
            href={KYC_PATH}
            className="group flex items-center gap-3.5 rounded-panel bg-brand-50 p-4 text-brand-900 transition-colors hover:bg-brand-100"
          >
            <span className="inline-flex size-10 shrink-0 items-center justify-center rounded-full bg-surface text-brand-600">
              <ScanFace aria-hidden className="size-5" />
            </span>
            <span className="min-w-0 flex-1">
              <span className="block text-[0.9375rem] font-semibold">Verify your identity</span>
              <span className="block text-sm text-brand-800/80">Needed to send, convert and cash out.</span>
            </span>
            <ChevronRight aria-hidden className="size-4 shrink-0 text-brand-500 transition-transform group-hover:translate-x-0.5" />
          </Link>
        )}

        {/* Assets */}
        {list.length > 0 && (
          <section aria-labelledby="assets-title" className="rounded-feature bg-surface p-2 shadow-soft sm:p-3">
            <h2 id="assets-title" className="px-3 pb-1 pt-3 font-display text-lg font-semibold text-ink-900 sm:px-4">
              Assets
            </h2>
            <ul>
              {list.map(wallet => {
                const amount = wallet.balance ? displayAmount(wallet.balance.available) : null;
                const naira = splitEstimate(nairaEstimate([wallet], "available"));
                return (
                  <li key={wallet.id}>
                    <Link
                      href={`/app/wallets/${wallet.id}`}
                      className="flex items-center gap-3.5 rounded-panel p-3 transition-colors hover:bg-paper sm:p-4"
                    >
                      <TokenIcon asset={wallet.asset} className="size-11" />
                      <span className="min-w-0 flex-1">
                        <span className="block font-semibold text-ink-900">{wallet.asset}</span>
                        <span className="block truncate text-sm text-ink-500">{wallet.asset_name}</span>
                      </span>
                      <span className="flex min-w-0 flex-col items-end">
                        <span className="font-semibold tabular-nums text-ink-950">
                          {hidden ? "••••" : amount ? `$${amount}` : "Unavailable"}
                        </span>
                        {!hidden && naira && <span className="text-xs tabular-nums text-ink-400">≈ {naira}</span>}
                      </span>
                    </Link>
                  </li>
                );
              })}
            </ul>
          </section>
        )}
      </div>

      <div className={cn("min-w-0", hidden && "[&_.tabular-nums]:blur-[6px]")}>{children}</div>
    </div>
  );
}

function EstimateInfo() {
  return (
    <Popover.Root>
      <Popover.Trigger
        aria-label="About this balance"
        className="inline-flex size-6 items-center justify-center rounded-full text-ink-400 transition-colors hover:bg-white/10 hover:text-white"
      >
        <Info aria-hidden className="size-3.5" />
      </Popover.Trigger>
      <Popover.Portal>
        <Popover.Content
          side="bottom"
          align="start"
          sideOffset={8}
          className="z-50 max-w-[17rem] rounded-panel bg-surface p-3.5 text-[0.8125rem] leading-relaxed text-ink-700 shadow-lift data-[state=open]:animate-fade"
        >
          Your money is held in USDC and USDT. Naira values are estimates at DeyPay&apos;s current display rate,
          not a conversion quote. You&apos;ll always see the exact rate before you convert or cash out.
          <Popover.Arrow className="fill-surface" />
        </Popover.Content>
      </Popover.Portal>
    </Popover.Root>
  );
}
