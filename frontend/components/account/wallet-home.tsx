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
  Landmark,
  ScanFace,
  Send,
  Wallet as WalletIcon,
} from "lucide-react";
import Image from "next/image";
import Link from "next/link";
import { Popover } from "radix-ui";
import * as React from "react";
import { useAccount } from "@/components/account/account-context";
import { ActionSheet, OptionList, type SheetOption } from "@/components/account/action-sheet";
import { DepositChooser, SendChooser } from "@/components/account/send-chooser";
import { BRAND } from "@/components/brand/logo-assets";
import { TokenIcon } from "@/components/ui/token-icon";
import type { Wallet } from "@/lib/contracts";
import { KYC_PATH } from "@/lib/kyc";
import { cn } from "@/lib/utils";
import { briefAmount, nairaEstimate, restrictionText, stablecoinTotal } from "@/lib/wallets";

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
  if (whole.length > 12) return "text-[1.375rem] min-[380px]:text-[1.5rem] sm:text-[1.875rem]";
  if (whole.length > 9) return "text-[1.5rem] min-[380px]:text-[1.625rem] sm:text-[2rem]";
  return "text-[1.75rem] sm:text-[2.25rem]";
}

/** "₦1,234.56" → ["₦", "1,234", ".56"]: the whole naira carry the weight, the kobo recede. */
function amountParts(text: string): [string, string, string] {
  const match = /^(\D*)([\d,]+)(\.\d+)?$/.exec(text);
  return match ? [match[1], match[2], match[3] ?? ""] : ["", text, ""];
}

// The five quick actions under the balance card, in this order (DEC-061):
// Deposit | Send | Cash Out | Convert | Pay. Deposit and Send open choosers;
// receiving from a DeyPay user lives under Deposit, bank payments under Pay
// and Cash Out, so each destination has one entry point.
const actions = [
  { label: "Deposit", icon: ArrowDownToLine, chooser: DepositChooser },
  { label: "Send", icon: Send, chooser: SendChooser },
  { label: "Cash Out", icon: Banknote, href: "/app/cash-out" },
  { label: "Convert", icon: ArrowLeftRight, href: "/app/convert" },
  { label: "Pay", icon: Landmark, href: "/app/pay-anyone" },
] as const;

function ActionButton({ action }: { action: (typeof actions)[number] }) {
  const { label, icon: Icon } = action;
  const className = "group flex w-full min-w-0 flex-col items-center gap-2 rounded-panel py-1 outline-offset-4";
  const inner = (
    <>
      <span className="inline-flex size-[3.25rem] items-center justify-center rounded-full bg-surface text-ink-900 shadow-soft transition-[background-color,color,transform] duration-300 ease-out-expo group-hover:-translate-y-0.5 group-hover:text-brand-600 group-active:scale-95 min-[360px]:size-14">
        <Icon aria-hidden className="size-5" strokeWidth={1.9} />
      </span>
      <span className="text-xs font-medium text-ink-700 min-[360px]:text-[0.8125rem]">{label}</span>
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

function QuickActions() {
  return (
    <nav aria-label="Quick actions">
      <ul className="grid grid-cols-5 gap-1">
        {actions.map(action => (
          <li key={action.label} className="min-w-0">
            <ActionButton action={action} />
          </li>
        ))}
      </ul>
    </nav>
  );
}

export function WalletHome({
  wallets,
  setupNotice,
}: {
  wallets: Wallet[] | null;
  /** A short wallet-preparation message while addresses are being created. */
  setupNotice: string | null;
}) {
  const { profile } = useAccount();
  const [hidden, toggle] = useHiddenBalance();
  const list = wallets ?? [];
  const verify = profile.account_status === "contact_verified" || profile.account_status === "kyc_required";

  return (
    <div className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,1.08fr)_minmax(0,1fr)] lg:items-start lg:gap-8">
      <h1 className="sr-only">Wallet</h1>
      <div className="grid min-w-0 grid-cols-1 gap-5">
        <BalanceCard wallets={wallets} hidden={hidden} toggle={toggle} />
        <QuickActions />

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
              <span className="block text-sm font-semibold">Verify your identity</span>
              <span className="block text-sm text-brand-800/80">Needed to send, convert and cash out.</span>
            </span>
            <ChevronRight aria-hidden className="size-4 shrink-0 text-brand-500 transition-transform group-hover:translate-x-0.5" />
          </Link>
        )}
      </div>

      <div className="min-w-0">
        {list.length > 0 && (
          <section aria-labelledby="assets-title" className="rounded-feature bg-surface p-2 shadow-soft sm:p-3">
            <h2 id="assets-title" className="px-3 pb-1 pt-3 font-display text-base font-semibold text-ink-900 sm:px-4">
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
    </div>
  );
}

/**
 * The balance card: the spendable balance and a link to every transaction.
 * Deposit lives once, in the quick actions below it. The DeyPay mark sits
 * faintly behind the figures.
 */
function BalanceCard({ wallets, hidden, toggle }: { wallets: Wallet[] | null; hidden: boolean; toggle: () => void }) {
  const list = wallets ?? [];
  const total = stablecoinTotal(list, "available");
  const usd = total ? briefAmount(total) : null;
  const ngn = list.length > 0 ? splitEstimate(nairaEstimate(list, "available")) : null;
  const headline = ngn ?? (usd ? `$${usd}` : null);
  const [symbol, whole, fraction] = headline ? amountParts(headline) : ["", "—", ""];

  return (
    <section aria-label="Available balance" className="relative isolate overflow-hidden rounded-hero bg-ink-950 text-white shadow-pop">
      {/* One quiet light from the brand and the mark as a watermark, nothing more. */}
      <div aria-hidden className="absolute -right-24 -top-32 -z-10 size-80 rounded-full bg-brand-600/35 blur-[100px]" />
      <Image
        src={BRAND.mark.src}
        width={BRAND.mark.width}
        height={BRAND.mark.height}
        alt=""
        aria-hidden
        unoptimized
        draggable={false}
        data-balance-watermark
        className="pointer-events-none absolute -bottom-10 right-[-2rem] -z-10 h-44 w-auto select-none opacity-[0.16] sm:h-52"
      />
      <div className="px-5 pb-5 pt-4 sm:px-7 sm:pb-6 sm:pt-5">
        <div className="flex items-center justify-between gap-2">
          <span className="flex min-w-0 items-center gap-0.5 text-[0.8125rem] font-medium tracking-wide text-ink-300">
            {/* the smallest phones get the short word rather than a cut-off one */}
            <span className="truncate min-[360px]:hidden">Balance</span>
            <span className="hidden truncate min-[360px]:inline">Available balance</span>
            <EstimateInfo />
            <button
              type="button"
              onClick={toggle}
              aria-pressed={hidden}
              aria-label={hidden ? "Show balance" : "Hide balance"}
              className="inline-flex size-8 shrink-0 items-center justify-center rounded-full text-ink-300 transition-colors hover:bg-white/10 hover:text-white"
            >
              {hidden ? <EyeOff aria-hidden className="size-4" /> : <Eye aria-hidden className="size-4" />}
            </button>
          </span>
          <Link
            href="/app/activity"
            className="mr-[-0.5rem] inline-flex shrink-0 items-center gap-0.5 rounded-full py-1.5 pl-3 pr-2 text-[0.8125rem] font-medium text-ink-200 transition-colors hover:bg-white/10 hover:text-white"
          >
            Transactions <ChevronRight aria-hidden className="size-4" />
          </Link>
        </div>

        {wallets === null ? (
          <p className="mt-4 text-sm text-ink-300">Your balance isn&apos;t available right now. Please try again shortly.</p>
        ) : (
          <p className="mt-4 min-w-0 font-display font-semibold leading-none tracking-tight tabular-nums">
            {hidden ? (
              <span className="text-[1.75rem] sm:text-[2.25rem]">{HIDDEN}</span>
            ) : (
              <>
                <span className="sr-only">{ngn ? `≈ ${ngn}` : headline ?? "Unavailable"}</span>
                <span aria-hidden className="flex min-w-0 flex-wrap items-baseline">
                  {ngn && <span className="mr-1 self-start pt-0.5 text-sm font-medium text-ink-400">≈</span>}
                  <span className="mr-0.5 text-lg font-medium text-ink-300 sm:text-xl">{symbol}</span>
                  <span className={cn("min-w-0 break-all", amountSize(whole))}>{whole}</span>
                  <span className="text-lg text-ink-400 sm:text-xl">{fraction}</span>
                </span>
              </>
            )}
          </p>
        )}

        <div className="mt-5 flex min-h-7 items-end">
          <p className="min-w-0 text-[0.8125rem] tabular-nums text-ink-300">
            {wallets === null ? null : hidden ? (
              "Balance hidden"
            ) : ngn && usd ? (
              <span className="rounded-full bg-white/[0.07] px-2.5 py-1 font-medium text-ink-200">{`$${usd} USD`}</span>
            ) : ngn === null && usd ? (
              "Naira estimate unavailable"
            ) : null}
          </p>
        </div>
      </div>
    </section>
  );
}

/** An asset opens its actions in place: there is no separate screen repeating its balance. */
function AssetRow({ wallet, hidden }: { wallet: Wallet; hidden: boolean }) {
  const amount = wallet.balance ? briefAmount(wallet.balance.available) : null;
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
      unavailable: wallet.capabilities.send ? (wallet.balance ? undefined : "No balance yet") : "Not available right now",
    },
    {
      href: `/app/withdraw?asset=${asset}`,
      title: "To Crypto Wallet",
      text: "Send to an external wallet",
      icon: WalletIcon,
      unavailable: wallet.capabilities.withdraw ? undefined : "Not available right now",
    },
    {
      href: `/app/convert?asset=${asset}`,
      title: "Convert",
      text: "Swap USDC and USDT",
      icon: ArrowLeftRight,
      unavailable: wallet.capabilities.convert ? undefined : "Not available right now",
    },
    {
      href: `/app/cash-out?asset=${asset}`,
      title: "Cash Out",
      text: "Receive naira in your bank account",
      icon: Banknote,
      unavailable: wallet.capabilities.cash_out ? undefined : "Not available right now",
    },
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
          <TokenIcon asset={wallet.asset} className="size-9" />
          <span className="min-w-0 flex-1">
            <span className="block text-sm font-semibold text-ink-900">{wallet.asset}</span>
            <span className="block truncate text-sm text-ink-500">{wallet.asset_name}</span>
          </span>
          <span className="flex min-w-0 flex-col items-end">
            <span className="text-sm font-semibold tabular-nums text-ink-950">{hidden ? "••••" : amount ? `$${amount}` : "Unavailable"}</span>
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
