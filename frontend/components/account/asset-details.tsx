"use client";

import { ArrowDownToLine, ArrowLeftRight, AtSign, Banknote, ChartLine, Eye, EyeOff, Info, Landmark, Send, Wallet as WalletIcon } from "lucide-react";
import Link from "next/link";
import type * as React from "react";
import { ActionSheet, OptionList, type SheetOption } from "@/components/account/action-sheet";
import { useHiddenBalance } from "@/components/account/use-hidden-balance";
import { TokenIcon } from "@/components/ui/token-icon";
import type { WalletDetail } from "@/lib/contracts";
import { displayAmount, nairaEstimate, restrictionText } from "@/lib/wallets";

const HIDDEN = "••••••";

/** Why an action can't start, from the wallet's capabilities (DEC-059). */
function blocked(allowed: boolean, needsBalance: boolean, wallet: WalletDetail): string | undefined {
  if (!allowed) return "Not available right now";
  if (needsBalance && !wallet.balance) return "No balance yet";
  return undefined;
}

/**
 * One asset (DEC-061): its exact balance, what is reserved, the networks it
 * arrives on, and every action with this asset already chosen. The balance is
 * one amount; it is never split per network.
 */
export function AssetDetails({ wallet, history }: { wallet: WalletDetail; history: React.ReactNode }) {
  const [hidden, toggle] = useHiddenBalance();
  const asset = encodeURIComponent(wallet.asset);
  const available = wallet.balance ? displayAmount(wallet.balance.available) : null;
  const reserved = wallet.balance ? displayAmount(wallet.balance.reserved) : null;
  const naira = nairaEstimate([wallet], "available");
  const hasReserved = !!reserved && /[1-9]/.test(reserved);
  const caps = wallet.capabilities;

  const deposit: SheetOption[] = [
    { href: `/app/deposits?asset=${asset}`, title: "External Wallet", text: `Receive ${wallet.asset} from a crypto wallet`, icon: WalletIcon, unavailable: caps.deposit ? undefined : "Not available yet" },
    { href: "/app/receive", title: "From a DeyPay User", text: "Share your username or QR code", icon: AtSign },
    { href: `/app/add-money?asset=${asset}`, title: "From Naira", text: "Add money by bank transfer", icon: Banknote, unavailable: blocked(caps.add_money, false, wallet) },
  ];
  const send: SheetOption[] = [
    { href: `/app/payments/send?asset=${asset}`, title: "To DeyPay", text: "Send to another DeyPay user", icon: AtSign, unavailable: blocked(caps.send, true, wallet) },
    { href: `/app/withdraw?asset=${asset}`, title: "To Crypto Wallet", text: `Send ${wallet.asset} to an external wallet`, icon: WalletIcon, unavailable: blocked(caps.withdraw, true, wallet) },
  ];
  const links = [
    { label: "Cash Out", icon: Banknote, href: `/app/cash-out?asset=${asset}`, unavailable: blocked(caps.cash_out, true, wallet) },
    { label: "Convert", icon: ArrowLeftRight, href: `/app/convert?asset=${asset}`, unavailable: blocked(caps.convert, true, wallet) },
    { label: "Pay", icon: Landmark, href: `/app/pay-anyone?asset=${asset}`, unavailable: blocked(caps.pay_anyone, true, wallet) },
  ];
  const round =
    "inline-flex size-[3.25rem] items-center justify-center rounded-full bg-surface text-ink-900 shadow-soft transition-[background-color,color,transform] duration-300 ease-out-expo group-hover:-translate-y-0.5 group-hover:text-brand-600 group-active:scale-95 min-[360px]:size-14";
  const cell = "group flex w-full min-w-0 flex-col items-center gap-2 rounded-panel py-1 outline-offset-4";
  const label = "text-xs font-medium text-ink-700 min-[360px]:text-[0.8125rem]";

  return (
    <div className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,1.08fr)_minmax(0,1fr)] lg:items-start lg:gap-8">
      <div className="grid min-w-0 grid-cols-1 gap-5">
        <section aria-label={`${wallet.asset} balance`} className="rounded-hero bg-surface p-5 shadow-soft sm:p-7">
          <div className="flex items-center gap-3">
            <TokenIcon asset={wallet.asset} className="size-11" />
            <div className="min-w-0 flex-1">
              <h1 className="truncate font-display text-lg font-semibold text-ink-950">{wallet.asset}</h1>
              <p className="truncate text-sm text-ink-500">{wallet.asset_name}</p>
            </div>
            <button
              type="button"
              onClick={toggle}
              aria-pressed={hidden}
              aria-label={hidden ? "Show balance" : "Hide balance"}
              className="inline-flex size-10 shrink-0 items-center justify-center rounded-full text-ink-500 transition-colors hover:bg-ink-900/5 hover:text-ink-900"
            >
              {hidden ? <EyeOff aria-hidden className="size-4" /> : <Eye aria-hidden className="size-4" />}
            </button>
          </div>
          <p className="mt-5 text-[0.8125rem] font-medium text-ink-500">Available</p>
          <p className="mt-1 break-all font-display text-[1.75rem] font-semibold leading-tight tracking-tight tabular-nums text-ink-950 sm:text-[2.25rem]">
            {hidden ? HIDDEN : available ? (
              <>
                {available} <span className="text-lg font-medium text-ink-500">{wallet.asset}</span>
              </>
            ) : (
              <span className="text-lg text-ink-500">Balance unavailable</span>
            )}
          </p>
          {!hidden && available && (
            <dl className="mt-3 grid grid-cols-1 gap-1 text-sm tabular-nums text-ink-600 min-[400px]:grid-cols-2">
              <div className="flex gap-1.5">
                <dt className="sr-only">US dollar value</dt>
                <dd>${available} USD</dd>
              </div>
              <div className="flex gap-1.5 min-[400px]:justify-end">
                <dt className="sr-only">Naira estimate</dt>
                <dd>{naira}</dd>
              </div>
            </dl>
          )}
          {!hidden && hasReserved && (
            <p className="mt-4 rounded-panel bg-paper px-3.5 py-2.5 text-sm text-ink-600">
              <span className="font-medium text-ink-800">{reserved} {wallet.asset}</span> reserved for transactions in progress
            </p>
          )}
          <div className="mt-5 border-t border-ink-900/5 pt-4">
            <p className="text-[0.8125rem] font-medium text-ink-500">Networks</p>
            {wallet.networks.length > 0 ? (
              <ul className="mt-2 flex flex-wrap gap-1.5">
                {wallet.networks.map(network => (
                  <li key={network.network} className="rounded-full bg-paper-2 px-3 py-1 text-xs font-medium text-ink-700">
                    {network.name}
                  </li>
                ))}
              </ul>
            ) : (
              <p className="mt-1 text-sm text-ink-500">No networks are available for this asset yet.</p>
            )}
            <p className="mt-2 text-xs leading-relaxed text-ink-500">One balance, whichever network your {wallet.asset} arrives on.</p>
          </div>
          {wallet.restrictions.length > 0 && (
            <ul className="mt-4 grid gap-1.5 rounded-panel bg-paper p-3">
              {wallet.restrictions.map(code => (
                <li key={code} className="flex items-start gap-2 text-sm leading-snug text-ink-600">
                  <Info aria-hidden className="mt-0.5 size-4 shrink-0 text-ink-400" />
                  {restrictionText[code]}
                </li>
              ))}
            </ul>
          )}
        </section>

        <nav aria-label={`${wallet.asset} actions`}>
          <ul className="grid grid-cols-5 gap-1">
            <li className="min-w-0">
              <ActionSheet trigger={<button type="button" className={cell}><span className={round}><ArrowDownToLine aria-hidden className="size-5" strokeWidth={1.9} /></span><span className={label}>Deposit</span></button>} title={`Deposit ${wallet.asset}`} description="Choose how the money comes in.">
                {close => <OptionList options={deposit} onPick={close} />}
              </ActionSheet>
            </li>
            <li className="min-w-0">
              <ActionSheet trigger={<button type="button" className={cell}><span className={round}><Send aria-hidden className="size-5" strokeWidth={1.9} /></span><span className={label}>Send</span></button>} title={`Send ${wallet.asset}`} description="Choose where the money goes.">
                {close => <OptionList options={send} onPick={close} />}
              </ActionSheet>
            </li>
            {links.map(({ label: text, icon: Icon, href, unavailable }) => (
              <li key={text} className="min-w-0">
                {unavailable ? (
                  <span aria-disabled="true" title={unavailable} className={`${cell} opacity-50`}>
                    <span className={round}><Icon aria-hidden className="size-5" strokeWidth={1.9} /></span>
                    <span className={label}>{text}</span>
                    <span className="sr-only">{unavailable}</span>
                  </span>
                ) : (
                  <Link href={href} className={cell}>
                    <span className={round}><Icon aria-hidden className="size-5" strokeWidth={1.9} /></span>
                    <span className={label}>{text}</span>
                  </Link>
                )}
              </li>
            ))}
          </ul>
        </nav>

        <section aria-labelledby="market-title" className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
          <div className="flex items-center gap-2">
            <ChartLine aria-hidden className="size-4 text-ink-400" />
            <h2 id="market-title" className="font-display text-base font-semibold text-ink-900">Market</h2>
          </div>
          <p className="mt-2 text-sm leading-relaxed text-ink-500">
            Price charts aren&apos;t available yet. DeyPay only shows market data from an approved source, and never an estimate
            in its place. Rates for converting and cashing out are always shown before you confirm.
          </p>
        </section>
      </div>

      <div className="min-w-0">{history}</div>
    </div>
  );
}
