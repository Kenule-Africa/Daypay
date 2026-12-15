"use client";

import {
  ArrowDownToLine,
  ArrowLeftRight,
  AtSign,
  Banknote,
  ChevronRight,
  Eye,
  EyeOff,
  History,
  Info,
  ScanFace,
  Send,
  Wallet as WalletIcon,
} from "lucide-react";
import Link from "next/link";
import { Popover } from "radix-ui";
import * as React from "react";
import { useAccount } from "@/components/account/account-context";
import { ActionSheet, OptionList, type SheetOption } from "@/components/account/action-sheet";
import { DepositChooser, SendChooser } from "@/components/account/send-chooser";
import { TokenIcon } from "@/components/ui/token-icon";
import type { Wallet } from "@/lib/contracts";
import { KYC_PATH } from "@/lib/kyc";
import { cn } from "@/lib/utils";
import { assetShares, displayAmount, nairaEstimate, restrictionText, stablecoinTotal } from "@/lib/wallets";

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

/** "≈ ₦1,234.56" → "₦1,234.56", or null when there is no estimate. */
function splitEstimate(text: string): string | null {
  return text.startsWith("≈ ₦") ? text.slice(2) : null;
}

/** Large balances step down in size so they stay on one line on the narrowest phones. */
function amountSize(whole: string): string {
  if (whole.length > 12) return "text-[1.75rem] min-[380px]:text-[2rem] sm:text-[2.75rem]";
  if (whole.length > 9) return "text-[2.1rem] min-[380px]:text-[2.4rem] sm:text-[3rem]";
  return "text-[2.5rem] min-[380px]:text-[2.75rem] sm:text-[3.25rem]";
}

/** "₦1,234.56" → ["₦", "1,234", ".56"]: the whole naira carry the weight, the kobo recede. */
function amountParts(text: string): [string, string, string] {
  const match = /^(\D*)([\d,]+)(\.\d+)?$/.exec(text);
  return match ? [match[1], match[2], match[3] ?? ""] : ["", text, ""];
}

// The quick actions. Deposit and Send open choosers; each option leads straight into its flow.
const actions = [
  { label: "Deposit", icon: ArrowDownToLine, chooser: DepositChooser },
  { label: "Send", icon: Send, chooser: SendChooser },
  { label: "Convert", icon: ArrowLeftRight, href: "/app/convert" },
  { label: "Cash Out", icon: Banknote, href: "/app/cash-out" },
] as const;

function ActionButton({ action }: { action: (typeof actions)[number] }) {
  const { label, icon: Icon } = action;
  const className = "group flex w-full min-w-0 flex-col items-center gap-2 rounded-panel py-1 outline-offset-4";
  const inner = (
    <>
      <span className="inline-flex size-12 items-center justify-center rounded-full bg-white/[0.08] text-white ring-1 ring-inset ring-white/[0.12] transition-[background-color,transform] duration-300 ease-out-expo group-hover:-translate-y-0.5 group-hover:bg-brand-500 group-hover:ring-brand-400 group-active:scale-95 sm:size-[3.25rem]">
        <Icon aria-hidden className="size-[1.2rem]" strokeWidth={1.9} />
      </span>
      <span className="text-xs font-medium text-white/80 sm:text-[0.8125rem]">{label}</span>
    </>
  );
  if ("href" in action) {
    return (
      <Link href={action.href} className={className}>
        {inner}
      </Link>
    );
  }
  const Chooser = action.chooser;
  return (
    <Chooser>
      <button type="button" className={className}>
        {inner}
      </button>
    </Chooser>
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
  const verify = profile.account_status === "contact_verified" || profile.account_status === "kyc_required";

  return (
    <div className="grid grid-cols-1 gap-6 lg:grid-cols-[minmax(0,1.08fr)_minmax(0,1fr)] lg:items-start lg:gap-8">
      <h1 className="sr-only">Wallet</h1>
      <div className="grid min-w-0 grid-cols-1 gap-6">
        <BalanceCard wallets={wallets} hidden={hidden} toggle={toggle} />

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

        {list.length > 0 && (
          <section aria-labelledby="assets-title" className="rounded-feature bg-surface p-2 shadow-soft sm:p-3">
            <h2 id="assets-title" className="px-3 pb-1 pt-3 font-display text-lg font-semibold text-ink-900 sm:px-4">
              Assets
            </h2>
            <ul>
              {list.map(wallet => (
                <li key={wallet.id}>
                  <AssetRow wallet={wallet} hidden={hidden} />
                </li>
              ))}
            </ul>
          </section>
        )}
      </div>

      <div className={cn("min-w-0", hidden && "[&_.tabular-nums]:blur-[6px]")}>{children}</div>
    </div>
  );
}

function BalanceCard({ wallets, hidden, toggle }: { wallets: Wallet[] | null; hidden: boolean; toggle: () => void }) {
  const list = wallets ?? [];
  const usd = stablecoinTotal(list, "available");
  const ngn = list.length > 0 ? splitEstimate(nairaEstimate(list, "available")) : null;
  const empty = usd === "0.00";
  const shares = assetShares(list);
  const headline = ngn ?? (usd ? `$${usd}` : null);
  const [symbol, whole, fraction] = headline ? amountParts(headline) : ["", "—", ""];

  return (
    <section
      aria-label="Available balance"
      className="relative isolate overflow-hidden rounded-hero bg-ink-950 text-white shadow-pop ring-1 ring-inset ring-white/[0.06]"
    >
      {/* One quiet light from the brand, nothing more. */}
      <div aria-hidden className="absolute -right-24 -top-32 -z-10 size-80 rounded-full bg-brand-600/35 blur-[100px]" />
      <div className="px-6 pb-6 pt-5 sm:px-8 sm:pb-7 sm:pt-7">
        <div className="flex items-center justify-between gap-3">
          <span className="flex items-center gap-1.5 text-[0.8125rem] font-medium tracking-wide text-ink-300">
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
            <p className="mt-4 min-w-0 font-display font-semibold leading-none tracking-tight tabular-nums">
              {hidden ? (
                <span className="text-[2.5rem] sm:text-5xl">{HIDDEN}</span>
              ) : (
                <>
                  <span className="sr-only">{ngn ? `≈ ${ngn}` : headline ?? "Unavailable"}</span>
                  <span aria-hidden className="flex min-w-0 flex-wrap items-baseline">
                    {ngn && <span className="mr-1.5 self-start pt-1 text-base font-medium text-ink-400">≈</span>}
                    <span className="mr-0.5 text-[1.6rem] font-medium text-ink-300 sm:text-3xl">{symbol}</span>
                    <span className={cn("min-w-0 break-all", amountSize(whole))}>{whole}</span>
                    <span className="text-[1.6rem] text-ink-400 sm:text-3xl">{fraction}</span>
                  </span>
                </>
              )}
            </p>
            <p className="mt-3 flex flex-wrap items-center gap-2 text-sm tabular-nums text-ink-300">
              {hidden ? (
                "Balance hidden"
              ) : ngn && usd ? (
                <span className="rounded-full bg-white/[0.07] px-2.5 py-1 font-medium text-ink-200">{`$${usd} USD`}</span>
              ) : ngn === null && usd ? (
                "Naira estimate unavailable"
              ) : null}
            </p>
            {!hidden && shares.length > 0 && (
              <div className="mt-5">
                <div aria-hidden className="flex h-1.5 gap-0.5 overflow-hidden rounded-full bg-white/[0.06]">
                  {shares.map((share, index) => (
                    <span
                      key={share.asset}
                      style={{ width: `${share.percent}%` }}
                      className={cn("h-full rounded-full", index === 0 ? "bg-brand-300" : "bg-white/70")}
                    />
                  ))}
                </div>
                <ul className="mt-2 flex flex-wrap gap-x-4 gap-y-1 text-xs text-ink-400" aria-label="Balance by asset">
                  {shares.map((share, index) => (
                    <li key={share.asset} className="inline-flex items-center gap-1.5">
                      <span aria-hidden className={cn("size-1.5 rounded-full", index === 0 ? "bg-brand-300" : "bg-white/70")} />
                      {`${share.asset} ${share.percent}%`}
                    </li>
                  ))}
                </ul>
              </div>
            )}
            {empty && !hidden && <p className="mt-4 text-sm text-brand-200">Ready when you are. Deposit to get started.</p>}
          </>
        )}
      </div>

      <nav aria-label="Quick actions" className="border-t border-white/[0.07] px-3 pb-4 pt-4 sm:px-5 sm:pb-5">
        <ul className="grid grid-cols-4 gap-1">
          {actions.map(action => (
            <li key={action.label}>
              <ActionButton action={action} />
            </li>
          ))}
        </ul>
      </nav>
    </section>
  );
}

/** An asset opens its actions in place: there is no separate screen repeating its balance. */
function AssetRow({ wallet, hidden }: { wallet: Wallet; hidden: boolean }) {
  const amount = wallet.balance ? displayAmount(wallet.balance.available) : null;
  const naira = splitEstimate(nairaEstimate([wallet], "available"));
  const asset = encodeURIComponent(wallet.asset);
  const options: SheetOption[] = [
    {
      href: `/app/deposits?asset=${asset}`,
      title: "Deposit",
      text: `Receive ${wallet.asset} from a crypto wallet`,
      icon: ArrowDownToLine,
      unavailable: wallet.capabilities.deposit ? undefined : "Not available yet",
    },
    {
      href: `/app/payments/send?asset=${asset}`,
      title: "To DeyPay",
      text: "Send to another DeyPay user",
      icon: AtSign,
      unavailable: wallet.capabilities.send && wallet.balance ? undefined : "Not available yet",
    },
    { href: `/app/withdraw?asset=${asset}`, title: "To Crypto Wallet", text: "Send to an external wallet", icon: WalletIcon },
    { href: `/app/convert?asset=${asset}`, title: "Convert", text: "Swap USDC and USDT", icon: ArrowLeftRight },
    { href: `/app/cash-out?asset=${asset}`, title: "Cash Out", text: "Receive naira in your bank account", icon: Banknote },
    { href: "/app/activity", title: "Transactions", text: "Everything you've sent and received", icon: History },
  ];
  return (
    <ActionSheet
      title={wallet.asset}
      description={`Actions for your ${wallet.asset} wallet.`}
      heading={
        <span className="flex min-w-0 items-center gap-3">
          <TokenIcon asset={wallet.asset} className="size-9" />
          <span className="min-w-0">
            <span className="block truncate">{wallet.asset}</span>
            <span className="block truncate font-sans text-sm font-normal tabular-nums text-ink-500">
              {hidden ? "Balance hidden" : amount ? `$${amount} available` : wallet.asset_name}
            </span>
          </span>
        </span>
      }
      trigger={
        <button
          type="button"
          aria-haspopup="dialog"
          data-asset={wallet.asset}
          className="flex w-full items-center gap-3.5 rounded-panel p-3 text-left transition-colors hover:bg-paper sm:p-4"
        >
          <TokenIcon asset={wallet.asset} className="size-11" />
          <span className="min-w-0 flex-1">
            <span className="block font-semibold text-ink-900">{wallet.asset}</span>
            <span className="block truncate text-sm text-ink-500">{wallet.asset_name}</span>
          </span>
          <span className="flex min-w-0 flex-col items-end">
            <span className="font-semibold tabular-nums text-ink-950">{hidden ? "••••" : amount ? `$${amount}` : "Unavailable"}</span>
            {!hidden && naira && <span className="text-xs tabular-nums text-ink-400">≈ {naira}</span>}
          </span>
          <ChevronRight aria-hidden className="size-4 shrink-0 text-ink-300" />
        </button>
      }
    >
      {close => (
        <>
          {wallet.restrictions.length > 0 && (
            <ul className="mx-2 mb-3 grid gap-1.5 rounded-panel bg-paper p-3">
              {wallet.restrictions.map(code => (
                <li key={code} className="flex items-start gap-2 text-sm leading-snug text-ink-600">
                  <Info aria-hidden className="mt-0.5 size-4 shrink-0 text-ink-400" />
                  {restrictionText[code]}
                </li>
              ))}
            </ul>
          )}
          <OptionList options={options} onPick={close} />
        </>
      )}
    </ActionSheet>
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
          Your money is held in USDC and USDT. Naira values are estimates at DeyPay&apos;s current display rate, not a
          conversion quote. You&apos;ll always see the exact rate before you convert or cash out.
          <Popover.Arrow className="fill-surface" />
        </Popover.Content>
      </Popover.Portal>
    </Popover.Root>
  );
}
