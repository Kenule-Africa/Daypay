"use client";

import { ArrowLeft, Check, CircleCheck, Clock, RefreshCw, Send, TriangleAlert } from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { STILL_CONFIRMING, useBlockingRequest } from "@/components/ui/loading-overlay";
import { usePinConfirmation } from "@/components/account/transaction-pin";
import { Field, Input } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { NetworkIcon, TokenIcon, TokenOnNetwork } from "@/components/ui/token-icon";
import { request, type ApiFailure } from "@/lib/api";
import type { Withdrawal, WithdrawalQuote, WalletDetail, WalletNetwork } from "@/lib/contracts";
import { newIdempotencyKey, validAmount } from "@/lib/transfers";
import { cn } from "@/lib/utils";
import { displayAmount } from "@/lib/wallets";
import { addressHint, addressLooksValid, countdown, secondsLeft, withdrawalStage, withdrawalFailure } from "@/lib/withdrawals";

type Step =
  | { name: "compose" }
  | { name: "review"; quote: WithdrawalQuote; key: string; token: string | null; uncertain: boolean }
  | { name: "done"; withdrawal: Withdrawal };

type Problems = { recipient?: string; amount?: string };

const failure = (result: ApiFailure) => withdrawalFailure(result.code, result.status);

/** Codes after which the reviewed quote can no longer be used. */
const RESTART = new Set(["AUTHORIZATION_INVALID", "QUOTE_EXPIRED", "IDEMPOTENCY_CONFLICT"]);

function usable(network: WalletNetwork): boolean {
  return network.withdrawal.available;
}

function Amount({ value, asset, className }: { value: string; asset: string; className?: string }) {
  return (
    <span className={cn("tabular-nums", className)}>
      {displayAmount(value) ?? "—"} <span className="text-[0.8em] font-medium text-ink-500">{asset}</span>
    </span>
  );
}

function useCountdown(expiresAt: string | null): number | null {
  const [now, setNow] = React.useState(() => Date.now());
  React.useEffect(() => {
    if (!expiresAt) return;
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [expiresAt]);
  return expiresAt ? secondsLeft(expiresAt, now) : null;
}

/**
 * Withdraw a stablecoin to an external address (FRS §15): choose the
 * stablecoin and network, enter the address and amount, review the exact
 * quote (fees, total and expiry) the server bound to this session, confirm,
 * then submit once. A retry after an uncertain outcome reuses the same
 * confirmation and Idempotency-Key, so the withdrawal can never be created
 * twice; the server reserves the funds before anything is sent.
 */
export function WithdrawFlow({ wallets, initialAsset }: { wallets: WalletDetail[]; initialAsset?: string }) {
  const sendBlocking = useBlockingRequest();
  const first =
    wallets.find(w => w.asset === initialAsset) ?? wallets.find(w => w.networks.some(usable)) ?? wallets[0];
  const [walletId, setWalletId] = React.useState(first?.id);
  const wallet = wallets.find(w => w.id === walletId) ?? first;
  const [networkCode, setNetworkCode] = React.useState(() => wallet?.networks.find(usable)?.network);
  const network = wallet?.networks.find(n => n.network === networkCode && usable(n)) ?? null;
  const [recipient, setRecipient] = React.useState("");
  const [amount, setAmount] = React.useState("");
  const router = useRouter();
  const [step, setStep] = React.useState<Step>({ name: "compose" });
  const [pending, setPending] = React.useState(false);
  const pin = usePinConfirmation();
  const [error, setError] = React.useState<string | null>(null);
  const [problems, setProblems] = React.useState<Problems>({});
  const left = useCountdown(step.name === "review" ? step.quote.expires_at : null);
  const expired = step.name === "review" && left === 0 && !step.token;

  function chooseWallet(id: string) {
    const next = wallets.find(w => w.id === id);
    setWalletId(id);
    setNetworkCode(next?.networks.find(usable)?.network);
    setError(null);
    setProblems({});
  }

  async function quote(event?: React.FormEvent) {
    event?.preventDefault();
    setError(null);
    if (!wallet || !network) return;
    const found: Problems = {};
    if (!addressLooksValid(network.chain_family, recipient)) {
      found.recipient = `Enter a valid ${network.name} address. ${addressHint(network.chain_family, network.name)}`;
    }
    if (!validAmount(amount)) found.amount = withdrawalFailure("INVALID_AMOUNT");
    setProblems(found);
    if (Object.keys(found).length > 0) return;
    setPending(true);
    const result = await request<WithdrawalQuote>("/api/v1/withdrawals/quotes", {
      method: "POST",
      json: {
        asset: wallet.asset,
        network: network.network,
        destination_address: recipient.trim(),
        amount: amount.trim(),
      },
    });
    setPending(false);
    if (!result.ok) {
      if (result.code === "INVALID_ADDRESS" || result.code === "INTERNAL_ADDRESS") {
        setProblems({ recipient: failure(result) });
      } else if (["INVALID_AMOUNT", "BELOW_MINIMUM", "LIMIT_EXCEEDED", "INSUFFICIENT_FUNDS"].includes(result.code)) {
        setProblems({ amount: failure(result) });
      } else {
        setError(failure(result));
      }
      setStep({ name: "compose" });
      return;
    }
    setStep({ name: "review", quote: result.data, key: newIdempotencyKey(), token: null, uncertain: false });
  }

  async function submit() {
    if (step.name !== "review") return;
    setError(null);
    setPending(true);
    let token = step.token;
    if (!token) {
      const confirmed = await pin.confirm(step.quote.challenge_id);
      if (!confirmed.ok) {
        setPending(false);
        if (confirmed.code === "CANCELLED") return;
        if (RESTART.has(confirmed.code)) setStep({ name: "compose" });
        setError(failure(confirmed));
        return;
      }
      token = confirmed.data.authorization_token;
      setStep({ ...step, token });
    }
    const result = await sendBlocking<Withdrawal>("/api/v1/withdrawals", {
      method: "POST",
      headers: { "Idempotency-Key": step.key },
      json: { quote_id: step.quote.quote_id, authorization_token: token },
    }, { abortOnTimeout: false, onTimeout: () => setError(STILL_CONFIRMING) });
    setPending(false);
    if (result.ok) {
      setStep({ name: "done", withdrawal: result.data });
      router.refresh();
      return;
    }
    // Nothing definite came back: the same key and token make a retry safe.
    const uncertain = result.status === 0 || (result.status >= 500 && result.code !== "WITHDRAWALS_NOT_CONFIGURED");
    if (uncertain) {
      setStep({ ...step, token, uncertain: true });
      setError(
        "We couldn't confirm whether your withdrawal was accepted. Retry: the same request can't create a second withdrawal. You can also check your activity.",
      );
      return;
    }
    if (RESTART.has(result.code)) setStep({ name: "compose" });
    setError(failure(result));
  }

  if (step.name === "done") {
    const { withdrawal } = step;
    return (
      <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        <span className="inline-flex size-12 items-center justify-center rounded-feature bg-positive-soft text-positive">
          <CircleCheck aria-hidden className="size-6" />
        </span>
        <h2 className="mt-5 font-display text-lg font-semibold text-ink-950">Withdrawal accepted</h2>
        <p className="mt-2 max-w-xl text-sm leading-relaxed text-ink-600">
          {displayAmount(withdrawal.amount)} {withdrawal.asset} on {withdrawal.network_name}. {withdrawalStage[withdrawal.stage].detail}
        </p>
        <p className="mt-2 text-sm text-ink-500">
          Reference <span className="font-mono text-ink-900">{withdrawal.reference}</span>
        </p>
        <div className="mt-6 flex flex-wrap gap-3">
          <Button asChild>
            <Link href={`/app/withdrawals/${withdrawal.id}`}>Track withdrawal</Link>
          </Button>
          <Button asChild variant="quiet">
            <Link href="/app/activity">All activity</Link>
          </Button>
        </div>
      </section>
    );
  }

  if (step.name === "review") {
    const { terms } = step.quote;
    return (
      <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6" aria-labelledby="review-title">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <h2 id="review-title" className="font-display text-lg font-semibold text-ink-950">
            Check and confirm
          </h2>
          {pin.dialog}
          {!step.token && left !== null && (
            <span
              className={cn(
                "inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-xs font-semibold tabular-nums",
                left > 30 ? "bg-paper-2 text-ink-600" : "bg-caution-soft text-caution",
              )}
              aria-live={left <= 30 ? "polite" : "off"}
            >
              <Clock aria-hidden className="size-3.5" />
              {left > 0 ? `Quote valid for ${countdown(left)}` : "Quote expired"}
            </span>
          )}
        </div>
        <div className="mt-5 flex items-center gap-3">
          <TokenOnNetwork asset={terms.asset} network={terms.network} className="size-11" />
          <div className="min-w-0">
            <p className="font-display text-xl font-semibold text-ink-950">
              <Amount value={terms.amount} asset={terms.asset} />
            </p>
            <p className="text-sm text-ink-500">{`${terms.asset} on ${terms.network_name}`}</p>
          </div>
        </div>
        <dl className="mt-5 grid gap-3 rounded-panel bg-paper p-4 text-sm sm:grid-cols-2">
          <div className="min-w-0 sm:col-span-2">
            <dt className="text-ink-500">To address</dt>
            <dd className="mt-0.5 break-all font-mono text-[0.8125rem] font-medium text-ink-900" data-testid="quote-recipient">
              {terms.destination_address}
            </dd>
          </div>
          <div>
            <dt className="text-ink-500">Network fee</dt>
            <dd className="mt-0.5 font-medium text-ink-900">
              <Amount value={terms.network_fee} asset={terms.asset} />
            </dd>
          </div>
          <div>
            <dt className="text-ink-500">DeyPay fee</dt>
            <dd className="mt-0.5 font-medium text-ink-900">
              <Amount value={terms.service_fee} asset={terms.asset} />
            </dd>
          </div>
          <div>
            <dt className="text-ink-500">Total from your balance</dt>
            <dd className="mt-0.5 font-semibold text-ink-950" data-testid="quote-total">
              <Amount value={terms.total} asset={terms.asset} />
            </dd>
          </div>
          <div>
            <dt className="text-ink-500">Recipient gets</dt>
            <dd className="mt-0.5 font-medium text-ink-900">
              <Amount value={terms.receive} asset={terms.asset} />
            </dd>
          </div>
          <div className="sm:col-span-2">
            <dt className="text-ink-500">Available now</dt>
            <dd className="mt-0.5 text-ink-700">
              <Amount value={terms.available} asset={terms.asset} />
            </dd>
          </div>
        </dl>
        <div
          role="note"
          className="mt-4 flex gap-2.5 rounded-[0.9rem] bg-caution-soft px-3.5 py-3 text-sm leading-relaxed text-caution"
        >
          <TriangleAlert aria-hidden className="mt-0.5 size-4 shrink-0" />
          <span>
            {`Check the address. Blockchain transfers can't be reversed, and ${terms.asset} sent to a wrong address or a wallet that doesn't support ${terms.network_name} may be lost.`}
          </span>
        </div>
        {error && (
          <Notice tone="error" className="mt-4">
            {error}
            {step.uncertain && (
              <>
                {" "}
                <Link href="/app/activity" className="font-medium underline">
                  View activity
                </Link>
              </>
            )}
          </Notice>
        )}
        <div className="mt-6 flex flex-col gap-3 sm:flex-row sm:flex-wrap">
          {expired ? (
            <Button type="button" onClick={() => quote()} disabled={pending} className="w-full sm:w-auto">
              {pending ? <Spinner /> : <RefreshCw aria-hidden />} Get a new quote
            </Button>
          ) : (
            <Button type="button" onClick={submit} disabled={pending} className="w-full sm:w-auto">
              <Send aria-hidden />
              {step.uncertain ? "Retry withdrawal" : "Confirm withdrawal"}
            </Button>
          )}
          <Button
            type="button"
            variant="quiet"
            className="w-full sm:w-auto"
            disabled={pending || step.uncertain}
            onClick={() => {
              setError(null);
              setStep({ name: "compose" });
            }}
          >
            <ArrowLeft aria-hidden /> Edit
          </Button>
        </div>
        <p className="mt-4 text-xs leading-relaxed text-ink-500">
          Once accepted, the total comes out of your available balance. You can cancel until DeyPay sends it.
        </p>
      </section>
    );
  }

  if (!wallet) return null;
  const available = wallet.balance?.available;
  return (
    <form onSubmit={quote} noValidate className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,19rem)_minmax(0,1fr)] lg:gap-6">
      <section aria-labelledby="from-title" className="min-w-0 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        <h2 id="from-title" className="text-sm font-semibold text-ink-700">
          Stablecoin
        </h2>
        <div role="radiogroup" aria-labelledby="from-title" className="mt-3 grid grid-cols-2 gap-1 rounded-panel bg-paper-2 p-1">
          {wallets.map(w => {
            const current = w.id === wallet.id;
            return (
              <button
                key={w.id}
                type="button"
                role="radio"
                aria-checked={current}
                disabled={pending}
                onClick={() => chooseWallet(w.id)}
                className={cn(
                  "flex h-11 items-center justify-center gap-2 rounded-control text-sm font-semibold transition-colors",
                  current ? "bg-surface text-ink-950 shadow-soft" : "text-ink-600 hover:text-ink-900",
                )}
              >
                <TokenIcon asset={w.asset} className="size-5" />
                {w.asset}
              </button>
            );
          })}
        </div>
        <h2 id="network-title" className="mt-6 text-sm font-semibold text-ink-700">
          Network
        </h2>
        {wallet.networks.length === 0 ? (
          <p className="mt-3 text-sm leading-relaxed text-ink-600">
            {`No network is available for ${wallet.asset} yet.`}
          </p>
        ) : (
          <div role="radiogroup" aria-labelledby="network-title" className="mt-3 grid gap-1.5">
            {wallet.networks.map(n => {
              const open = usable(n);
              const current = open && n.network === network?.network;
              return (
                <button
                  key={n.network}
                  type="button"
                  role="radio"
                  aria-checked={current}
                  disabled={!open || pending}
                  onClick={() => {
                    setNetworkCode(n.network);
                    setProblems({});
                  }}
                  className={cn(
                    "flex min-h-12 items-center justify-between gap-3 rounded-panel px-3.5 py-2.5 text-left transition-colors",
                    current ? "bg-brand-50" : open ? "hover:bg-paper" : "cursor-not-allowed",
                  )}
                >
                  <span className="flex min-w-0 items-center gap-2.5">
                    <NetworkIcon network={n.network} className={open ? undefined : "opacity-50"} />
                    <span className="min-w-0">
                      <span className={cn("block truncate font-medium", open ? "text-ink-900" : "text-ink-500")}>
                        {n.name}
                      </span>
                      <span className="block text-xs text-ink-500">{open ? "Available" : "Not available yet"}</span>
                    </span>
                  </span>
                  {current && <Check aria-hidden className="size-4 shrink-0 text-brand-600" />}
                </button>
              );
            })}
          </div>
        )}
      </section>

      <section aria-label="Withdrawal details" className="grid min-w-0 content-start gap-5 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        {!network ? (
          <Notice tone="info" title={`${wallet.asset} withdrawals aren't open yet`} live={false}>
            Withdrawals open per network once DeyPay has completed its approvals. Your balance stays safe in the
            meantime.
          </Notice>
        ) : (
          <>
            <Field
              label={`Recipient's ${network.name} address`}
              error={problems.recipient}
              hint={addressHint(network.chain_family, network.name)}
            >
              {({ id, describedBy, invalid }) => (
                <Input
                  id={id}
                  aria-describedby={describedBy}
                  invalid={invalid}
                  autoComplete="off"
                  autoCapitalize="none"
                  autoCorrect="off"
                  spellCheck={false}
                  placeholder={network.chain_family === "evm" ? "0x…" : "Address"}
                  className="font-mono text-sm"
                  value={recipient}
                  disabled={pending}
                  onChange={event => setRecipient(event.target.value)}
                />
              )}
            </Field>
            <Field
              label="Amount to send"
              error={problems.amount}
              hint={
                available
                  ? `Available: ${displayAmount(available) ?? "—"} ${wallet.asset}. Fees are added on top and shown before you confirm.`
                  : undefined
              }
            >
              {({ id, describedBy, invalid }) => (
                <div className="relative">
                  <Input
                    id={id}
                    aria-describedby={describedBy}
                    invalid={invalid}
                    inputMode="decimal"
                    autoComplete="off"
                    placeholder="0.00"
                    className="pr-16"
                    value={amount}
                    disabled={pending}
                    onChange={event => setAmount(event.target.value)}
                  />
                  <span className="pointer-events-none absolute inset-y-0 right-4 flex items-center text-sm font-medium text-ink-500">
                    {wallet.asset}
                  </span>
                </div>
              )}
            </Field>
            <p className="text-sm leading-relaxed text-ink-600">
              {`Send only to a ${network.name} address that accepts ${wallet.asset}. The recipient receives exactly the amount you enter.`}
            </p>
            {error && <Notice tone="error">{error}</Notice>}
            <div>
              <Button type="submit" disabled={pending} className="w-full sm:w-auto">
                {pending ? <Spinner /> : null}
                Review withdrawal
              </Button>
            </div>
          </>
        )}
      </section>
    </form>
  );
}

/** Cancels a withdrawal that hasn't been sent yet; the page then shows the released funds. */
export function CancelWithdrawal({ id }: { id: string }) {
  const sendBlocking = useBlockingRequest();
  const router = useRouter();
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [asking, setAsking] = React.useState(false);

  async function cancel() {
    setPending(true);
    setError(null);
    const result = await sendBlocking<Withdrawal>(`/api/v1/withdrawals/${id}/cancel`, { method: "POST", json: {} });
    setPending(false);
    if (!result.ok) {
      setError(failure(result));
      setAsking(false);
      return;
    }
    router.refresh();
  }

  return (
    <div className="grid grid-cols-1 gap-3">
      {asking ? (
        <div className="flex flex-col gap-2 sm:flex-row">
          <Button type="button" variant="danger" onClick={cancel} disabled={pending} className="w-full sm:w-auto">
            Yes, cancel withdrawal
          </Button>
          <Button type="button" variant="quiet" onClick={() => setAsking(false)} disabled={pending} className="w-full sm:w-auto">
            Keep it
          </Button>
        </div>
      ) : (
        <div>
          <Button type="button" variant="quiet" onClick={() => setAsking(true)} className="w-full sm:w-auto">
            Cancel withdrawal
          </Button>
        </div>
      )}
      {error && <Notice tone="error">{error}</Notice>}
    </div>
  );
}
