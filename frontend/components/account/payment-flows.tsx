"use client";

import { ArrowLeft, Check, ChevronRight, Plus, RefreshCw, Send, TriangleAlert } from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import * as React from "react";
import {
  AmountBox,
  LiveQuotePanel,
  QuoteCountdown,
  useLiveQuote,
  type LiveQuote,
  type LiveQuoteOptions,
  type LiveQuoteSides,
} from "@/components/account/live-quote";
import { AddAccount, SearchAccounts } from "@/components/account/bank-accounts";
import { usePinConfirmation } from "@/components/account/transaction-pin";
import { BankLogo } from "@/components/ui/bank-logo";
import { Button } from "@/components/ui/button";
import { STILL_CONFIRMING, useBlockingRequest } from "@/components/ui/loading-overlay";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { NetworkIcon, TokenIcon } from "@/components/ui/token-icon";
import type { ApiFailure } from "@/lib/api";
import type { Beneficiary, PaymentKind, PaymentLeg, PaymentOrder, PaymentQuote, WalletDetail, WalletNetwork } from "@/lib/contracts";
import { compareDecimal, CONFIRM_MARGIN_SECONDS, quotableAmount, termsChanged, trimAmount, type QuoteSide } from "@/lib/live-quote";
import {
  bandText,
  beneficiaryLabel,
  eligibleBeneficiaries,
  feeRate,
  matchesBeneficiary,
  orderHref,
  otherStablecoin,
  paymentEndpoints,
  paymentFailure,
  RESTART_CODES,
  submissionUncertain,
} from "@/lib/payments";
import { newIdempotencyKey } from "@/lib/transfers";
import { cn } from "@/lib/utils";
import { displayAmount } from "@/lib/wallets";

const failure = (result: ApiFailure) => paymentFailure(result.code, result.status);

export function Money({ value, currency, className }: { value: string | null; currency: string | null; className?: string }) {
  return (
    <span className={cn("tabular-nums", className)}>
      {(value && displayAmount(value)) ?? "—"}{" "}
      {currency && <span className="text-[0.8em] font-medium text-ink-500">{currency}</span>}
    </span>
  );
}

/** Networks of a wallet that can take part in a payment: a verified custodial address exists. */
function readyNetworks(wallet: WalletDetail | undefined): WalletNetwork[] {
  return wallet?.networks.filter(n => n.deposit.address_status === "active") ?? [];
}

const isZero = (value: string | null | undefined) => !value || !/[1-9]/.test(value);

// ---------------------------------------------------------------------------
// Quoted terms
// ---------------------------------------------------------------------------

function Row({ label, children, wide, testId }: { label: string; children: React.ReactNode; wide?: boolean; testId?: string }) {
  return (
    <div className={cn("min-w-0", wide && "sm:col-span-2")}>
      <dt className="text-ink-500">{label}</dt>
      <dd className="mt-0.5 font-medium text-ink-900" data-testid={testId}>
        {children}
      </dd>
    </div>
  );
}

function legText(leg: PaymentLeg) {
  return <Money value={leg.amount} currency={leg.currency} />;
}

/** The exact quoted terms; every value comes from the server's immutable quote. */
export function QuoteTerms({ quote }: { quote: PaymentQuote }) {
  const { terms } = quote;
  const kind = quote.operation_type;
  // DEC-058: the fee is already inside the amounts above; an estimate says so.
  const fee =
    terms.fee.rate_bps > 0 && terms.fee.amount ? (
      <span className="block">
        <span>
          {terms.fee.estimated ? "About " : ""}
          <Money value={terms.fee.amount} currency={terms.fee.currency} /> ({feeRate(terms.fee.rate_bps)})
        </span>
        <span className="mt-0.5 block text-xs font-normal text-ink-500" data-testid="quote-fee-note">
          {terms.fee.included === false ? "Added to the total" : "Included in the amounts above"}
          {terms.fee.estimated ? ". Confirmed by our partner before anything moves." : ""}
        </span>
      </span>
    ) : (
      "None"
    );
  return (
    <dl className="mt-5 grid grid-cols-1 gap-3 rounded-panel bg-paper p-4 text-sm sm:grid-cols-2">
      <Row label={kind === "onramp" ? "You pay by bank transfer" : "You send"}>{legText(terms.source)}</Row>
      <Row label={kind === "conversion" || kind === "onramp" ? "You receive" : "Recipient gets"} testId="quote-receive">
        {legText(terms.destination)}
      </Row>
      {terms.beneficiary && (
        <Row label="To bank account" wide testId="quote-recipient">
          <span className="mt-1 flex items-center gap-3">
            <BankLogo code={terms.beneficiary.bank_code} name={terms.beneficiary.bank_name} className="size-9" />
            <span className="min-w-0">
              <span className="block truncate">{terms.beneficiary.account_name}</span>
              <span className="block truncate text-ink-500">
                {terms.beneficiary.bank_name} {terms.beneficiary.account_number_masked}
              </span>
            </span>
          </span>
        </Row>
      )}
      <Row label="Rate">
        <span className="tabular-nums">{terms.rate}</span>
      </Row>
      <Row label="DeyPay fee" testId="quote-fee">
        {fee}
      </Row>
      {!isZero(terms.provider_fee) && (
        <Row label="Conversion partner fee">
          <Money value={terms.provider_fee} currency={terms.source.currency} />
        </Row>
      )}
      {bandText(terms.provider_limits) && (
        <Row label="Partner limits" testId="quote-limits">
          {bandText(terms.provider_limits)}
        </Row>
      )}
      {terms.settlement_estimate && (
        <Row label="Partner's usual settlement time" testId="quote-settlement">
          {terms.settlement_estimate}
        </Row>
      )}
      {kind !== "onramp" && (
        <>
          <Row label="Network cost (at most)">
            <Money value={terms.execution_cost} currency={terms.source.currency} />
          </Row>
          <Row label="Most taken from your balance" testId="quote-total">
            <span className="font-semibold text-ink-950">
              <Money value={terms.total_debit} currency={terms.source.currency} />
            </span>
          </Row>
        </>
      )}
    </dl>
  );
}

// ---------------------------------------------------------------------------
// Review, confirmation and submission (shared by every flow)
// ---------------------------------------------------------------------------

type Review = { quote: PaymentQuote; key: string; token: string | null; uncertain: boolean; changed: boolean };

function newReview(quote: PaymentQuote, previous?: PaymentQuote): Review {
  return {
    quote,
    key: newIdempotencyKey(),
    token: null,
    uncertain: false,
    changed: previous ? termsChanged(previous, quote) : false,
  };
}

/**
 * The review step. It shows exactly the quote being confirmed; when that
 * quote expires the customer refreshes it, and new terms must be accepted
 * again before anything is submitted. A quote that expires while the PIN is
 * being entered is refused by the server and refreshed here (DEC-057).
 */
function ReviewCard({
  kind,
  live,
  review,
  setReview,
  onEdit,
}: {
  kind: PaymentKind;
  live: LiveQuote;
  review: Review;
  setReview: (review: Review) => void;
  onEdit: () => void;
}) {
  const sendBlocking = useBlockingRequest();
  const router = useRouter();
  const [pending, setPending] = React.useState(false);
  const [refreshing, setRefreshing] = React.useState(false);
  const pin = usePinConfirmation();
  const [error, setError] = React.useState<string | null>(null);
  const current = live.quote?.quote_id === review.quote.quote_id;
  const left = review.token ? null : current ? live.left : 0;
  const expired = !review.token && (left === 0 || !current);

  async function refresh(reason?: string) {
    setRefreshing(true);
    setError(null);
    const next = await live.refresh();
    setRefreshing(false);
    if (next) {
      setReview(newReview(next, review.quote));
      if (reason) setError(reason);
    } else {
      setError(live.problem ?? "We couldn't refresh the rate. Try again.");
    }
  }

  async function submit() {
    setError(null);
    let token = review.token;
    if (!token && (left ?? 0) <= CONFIRM_MARGIN_SECONDS) {
      await refresh("The rate expired. Check the new amounts, then confirm.");
      return;
    }
    setPending(true);
    if (!token && review.quote.challenge_id) {
      const confirmed = await pin.confirm(review.quote.challenge_id);
      if (!confirmed.ok) {
        setPending(false);
        if (confirmed.code === "CANCELLED") return;
        if (confirmed.code === "QUOTE_EXPIRED" || confirmed.code === "AUTHORIZATION_INVALID") {
          await refresh("The rate expired while you were confirming. Check the new amounts and confirm again.");
          return;
        }
        setError(failure(confirmed));
        return;
      }
      token = confirmed.data.authorization_token;
      setReview({ ...review, token, changed: false });
    }
    const body = token ? { quote_id: review.quote.quote_id, authorization_token: token } : { quote_id: review.quote.quote_id };
    const result = await sendBlocking<PaymentOrder>(paymentEndpoints[kind].submit, {
      method: "POST",
      headers: { "Idempotency-Key": review.key },
      json: body,
    }, { abortOnTimeout: false, keep: outcome => outcome.ok, onTimeout: () => setError(STILL_CONFIRMING) });
    if (result.ok) {
      router.push(orderHref(kind, result.data.id));
      return;
    }
    setPending(false);
    if (submissionUncertain(result.status, result.code)) {
      // Never resubmitted on its own: only the customer retries, with the same key.
      setReview({ ...review, token, uncertain: true });
      setError(
        "We couldn't confirm whether this payment was accepted. Retry: the same request can't create a second payment. You can also check your activity.",
      );
      return;
    }
    if (RESTART_CODES.has(result.code)) {
      await refresh("The rate expired. Check the new amounts, then confirm.");
      return;
    }
    setError(failure(result));
  }

  const debit = kind !== "onramp";
  const busy = pending || refreshing;
  return (
    <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6" aria-labelledby="review-title">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <h2 id="review-title" className="font-display text-lg font-semibold text-ink-950">
          Check and confirm
        </h2>
        {pin.dialog}
        {!review.token && <QuoteCountdown left={left} expired={expired} />}
      </div>
      {review.changed && (
        <Notice tone="warning" className="mt-4" title="The rate has changed">
          Check the new amounts below before you confirm.
        </Notice>
      )}
      <QuoteTerms quote={review.quote} />
      {debit && (
        <p className="mt-4 text-sm leading-relaxed text-ink-600">
          You&apos;re charged the actual network cost, never more than the amount shown.
        </p>
      )}
      {(kind === "offramp" || kind === "bank_payment") && (
        <div role="note" className="mt-4 flex gap-2.5 rounded-[0.9rem] bg-caution-soft px-3.5 py-3 text-sm leading-relaxed text-caution">
          <TriangleAlert aria-hidden className="mt-0.5 size-4 shrink-0" />
          <span>Check the account name. Bank payments can&apos;t be reversed once they&apos;re sent.</span>
        </div>
      )}
      {error && (
        <Notice tone={error.startsWith("The rate") ? "warning" : "error"} className="mt-4">
          {error}
          {review.uncertain && (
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
        {expired && !review.uncertain ? (
          <Button type="button" onClick={() => void refresh()} disabled={busy} className="w-full sm:w-auto">
            {refreshing ? <Spinner /> : <RefreshCw aria-hidden />} Refresh rate
          </Button>
        ) : (
          <Button type="button" onClick={submit} disabled={busy} className="w-full sm:w-auto">
            <Send aria-hidden />
            {review.uncertain
              ? "Retry payment"
              : review.changed
                ? "Accept and confirm"
                : kind === "onramp"
                  ? "Get payment details"
                  : "Confirm payment"}
          </Button>
        )}
        <Button type="button" variant="quiet" className="w-full sm:w-auto" disabled={busy || review.uncertain} onClick={onEdit}>
          <ArrowLeft aria-hidden /> Edit
        </Button>
      </div>
    </section>
  );
}

// ---------------------------------------------------------------------------
// Pickers
// ---------------------------------------------------------------------------

function AssetPicker({
  assets,
  value,
  onChange,
  disabled,
  label,
}: {
  assets: string[];
  value: string;
  onChange: (asset: string) => void;
  disabled?: boolean;
  label: string;
}) {
  const id = React.useId();
  return (
    <div className="min-w-0">
      <h2 id={id} className="text-sm font-semibold text-ink-700">
        {label}
      </h2>
      <div role="radiogroup" aria-labelledby={id} className="mt-2.5 grid grid-cols-2 gap-1 rounded-panel bg-paper-2 p-1">
        {assets.map(asset => (
          <button
            key={asset}
            type="button"
            role="radio"
            aria-checked={asset === value}
            disabled={disabled}
            onClick={() => onChange(asset)}
            className={cn(
              "flex h-11 min-w-0 items-center justify-center gap-2 rounded-control text-sm font-semibold transition-colors",
              asset === value ? "bg-surface text-ink-950 shadow-soft" : "text-ink-600 hover:text-ink-900",
            )}
          >
            <TokenIcon asset={asset} className="size-5" />
            {asset}
          </button>
        ))}
      </div>
    </div>
  );
}

function NetworkPicker({
  networks,
  value,
  onChange,
  disabled,
}: {
  networks: WalletNetwork[];
  value: string | undefined;
  onChange: (network: string) => void;
  disabled?: boolean;
}) {
  const id = React.useId();
  return (
    <div className="min-w-0">
      <h2 id={id} className="text-sm font-semibold text-ink-700">
        Network
      </h2>
      {networks.length === 0 ? (
        <p className="mt-2.5 text-sm leading-relaxed text-ink-600">Set up this stablecoin&apos;s wallet first.</p>
      ) : (
        <div role="radiogroup" aria-labelledby={id} className="mt-2.5 grid grid-cols-2 gap-1 rounded-panel bg-paper-2 p-1">
          {networks.map(n => {
            const current = n.network === value;
            return (
              <button
                key={n.network}
                type="button"
                role="radio"
                aria-checked={current}
                disabled={disabled}
                onClick={() => onChange(n.network)}
                className={cn(
                  "flex h-11 min-w-0 items-center justify-center gap-2 rounded-control px-2 text-sm font-semibold transition-colors",
                  current ? "bg-surface text-ink-950 shadow-soft" : "text-ink-600 hover:text-ink-900",
                )}
              >
                <NetworkIcon network={n.network} className="size-4" />
                <span className="truncate">{n.name}</span>
              </button>
            );
          })}
        </div>
      )}
    </div>
  );
}

/** Selected stablecoin and network, defaulting to the first ready network. */
function useRoute(wallets: WalletDetail[], initialAsset?: string) {
  const assets = wallets.map(w => w.asset);
  const [asset, setAsset] = React.useState(
    () => (initialAsset && assets.includes(initialAsset) ? initialAsset : wallets.find(w => readyNetworks(w).length)?.asset) ?? assets[0],
  );
  const wallet = wallets.find(w => w.asset === asset);
  const networks = readyNetworks(wallet);
  const [networkCode, setNetworkCode] = React.useState(() => networks[0]?.network);
  const network = networks.find(n => n.network === networkCode) ?? networks[0];
  return {
    assets,
    asset,
    wallet,
    networks,
    network,
    chooseAsset(next: string) {
      setAsset(next);
      setNetworkCode(readyNetworks(wallets.find(w => w.asset === next))[0]?.network);
    },
    chooseNetwork: setNetworkCode,
  };
}

/**
 * Entry and review for one flow. `grid-cols-1` (minmax(0, 1fr)) on every
 * grid keeps long bank names and amounts inside the screen: an implicit
 * `auto` column grows to its widest content and pushes the page sideways.
 */
function FlowCard({ children, label }: { children: React.ReactNode; label: string }) {
  return (
    <section aria-label={label} className="grid min-w-0 grid-cols-1 content-start gap-5 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
      {children}
    </section>
  );
}

function FlowLayout({ picker, children }: { picker: React.ReactNode; children: React.ReactNode }) {
  return (
    <div className="grid grid-cols-1 gap-4 lg:grid-cols-[minmax(0,19rem)_minmax(0,1fr)] lg:gap-6">
      <FlowCard label="Stablecoin and network">{picker}</FlowCard>
      <FlowCard label="Amount">{children}</FlowCard>
    </div>
  );
}

function ContinueButton({ live, label, blocked }: { live: LiveQuote; label: string; blocked?: boolean }) {
  return (
    <Button type="submit" disabled={!live.usable || blocked} className="w-full">
      {label} <ChevronRight aria-hidden />
    </Button>
  );
}

/** The quote flow shared by every conversion: live entry, then review. */
function useQuoteFlow(options: Omit<LiveQuoteOptions, "autoRefresh">) {
  const [review, setReview] = React.useState<Review | null>(null);
  const live = useLiveQuote({ ...options, autoRefresh: review === null });
  return {
    live,
    review,
    setReview,
    start(event: React.FormEvent) {
      event.preventDefault();
      if (live.usable && live.quote) setReview(newReview(live.quote));
    },
  };
}

// ---------------------------------------------------------------------------
// Convert (USDC ↔ USDT, no DeyPay fee)
// ---------------------------------------------------------------------------

export function ConvertFlow({ wallets, initialAsset }: { wallets: WalletDetail[]; initialAsset?: string }) {
  const route = useRoute(wallets, initialAsset);
  const to = otherStablecoin(route.asset);
  const decimals = precision(route.network);
  const sides: LiveQuoteSides = {
    source: { currency: route.asset, decimals, label: "You convert" },
    destination: { currency: to, decimals, label: "You receive" },
  };
  const available = route.wallet?.balance?.available ?? null;
  const flow = useQuoteFlow({
    kind: "conversion",
    sides,
    routeKey: `${route.asset}:${route.network?.network}`,
    body: (side, amount) =>
      route.network
        ? {
            source_asset: route.asset,
            destination_asset: to,
            network: route.network.network,
            [side === "source" ? "source_amount" : "destination_amount"]: amount,
          }
        : null,
    check: (side, amount) => balanceCheck(side, amount, available),
  });

  if (flow.review) {
    return <ReviewCard kind="conversion" live={flow.live} review={flow.review} setReview={flow.setReview} onEdit={() => flow.setReview(null)} />;
  }
  const short = overBalance(flow.live.quote, available);
  return (
    <form onSubmit={flow.start} noValidate>
      <FlowLayout
        picker={
          <>
            <AssetPicker label="Convert from" assets={route.assets} value={route.asset} onChange={route.chooseAsset} />
            <NetworkPicker networks={route.networks} value={route.network?.network} onChange={route.chooseNetwork} />
          </>
        }
      >
        {!route.network ? (
          <Notice tone="info" title={`${route.asset} isn't ready yet`} live={false}>
            Set up your {route.asset} wallet first. Conversions use it on the same network.
          </Notice>
        ) : (
          <>
            <LiveQuotePanel
              live={flow.live}
              sides={sides}
              hint={available ? `Available ${displayAmount(available) ?? "—"} ${route.asset}` : undefined}
            />
            {short && <Notice tone="error">This is more than your available balance, including costs.</Notice>}
            <ContinueButton live={flow.live} label="Review conversion" blocked={short} />
          </>
        )}
      </FlowLayout>
    </form>
  );
}

// ---------------------------------------------------------------------------
// Add Money (NGN bank transfer → stablecoin, credited through deposits)
// ---------------------------------------------------------------------------

export function AddMoneyFlow({ wallets, initialAsset }: { wallets: WalletDetail[]; initialAsset?: string }) {
  const route = useRoute(wallets, initialAsset);
  const sides: LiveQuoteSides = {
    source: { currency: "NGN", decimals: 2, label: "You pay" },
    destination: { currency: route.asset, decimals: precision(route.network), label: "You receive" },
  };
  const flow = useQuoteFlow({
    kind: "onramp",
    sides,
    routeKey: `${route.asset}:${route.network?.network}`,
    body: (side, amount) =>
      route.network
        ? {
            source_currency: "NGN",
            destination_asset: route.asset,
            network: route.network.network,
            [side === "source" ? "source_amount" : "destination_amount"]: amount,
          }
        : null,
  });

  if (flow.review) {
    return <ReviewCard kind="onramp" live={flow.live} review={flow.review} setReview={flow.setReview} onEdit={() => flow.setReview(null)} />;
  }
  return (
    <form onSubmit={flow.start} noValidate>
      <FlowLayout
        picker={
          <>
            <AssetPicker label="Receive" assets={route.assets} value={route.asset} onChange={route.chooseAsset} />
            <NetworkPicker networks={route.networks} value={route.network?.network} onChange={route.chooseNetwork} />
          </>
        }
      >
        {!route.network ? (
          <Notice tone="info" title={`${route.asset} isn't ready to receive yet`} live={false}>
            Set up your {route.asset} wallet first. Added money arrives there.
          </Notice>
        ) : (
          <>
            <LiveQuotePanel live={flow.live} sides={sides} hint={`Arrives in your ${route.asset} wallet on ${route.network.name}`} />
            <ContinueButton live={flow.live} label="Continue" />
            <p className="text-xs leading-relaxed text-ink-500">
              Nothing leaves your balance. You&apos;ll get bank details to pay after you continue.
            </p>
          </>
        )}
      </FlowLayout>
    </form>
  );
}

// ---------------------------------------------------------------------------
// Cash Out and Pay Anyone (stablecoin → NGN bank account)
// ---------------------------------------------------------------------------

export function BankPayoutFlow(props: {
  kind: "offramp" | "bank_payment";
  wallets: WalletDetail[];
  beneficiaries: Beneficiary[];
  initialAsset?: string;
}) {
  return props.kind === "bank_payment" ? <PayAnyoneFlow {...props} /> : <CashOutFlow {...props} />;
}

function payoutSides(kind: "offramp" | "bank_payment", asset: string, network: WalletNetwork | undefined): LiveQuoteSides {
  return {
    source: { currency: asset, decimals: precision(network), label: "You send" },
    destination: { currency: "NGN", decimals: 2, label: kind === "offramp" ? "You receive" : "They receive" },
  };
}

function payoutBody(
  kind: "offramp" | "bank_payment",
  asset: string,
  network: WalletNetwork,
  beneficiary: string,
  side: QuoteSide,
  amount: string,
): Record<string, string> {
  return {
    [kind === "offramp" ? "source_asset" : "funding_asset"]: asset,
    network: network.network,
    beneficiary_id: beneficiary,
    destination_currency: "NGN",
    [side === "source" ? "source_amount" : "receive_amount"]: amount,
  };
}

/** One saved or just-verified bank account in a payee list. */
function PayeeOption({ item, current, onChoose }: { item: Beneficiary; current: boolean; onChoose: () => void }) {
  return (
    <button
      type="button"
      role="radio"
      aria-checked={current}
      aria-label={`${beneficiaryLabel(item)}, ${item.account_name}`}
      onClick={onChoose}
      className={cn(
        "flex w-full min-w-0 items-center gap-3 rounded-panel px-3 py-2.5 text-left transition-colors",
        current ? "bg-brand-50" : "bg-paper hover:bg-paper-2",
      )}
      data-testid="payee"
    >
      <BankLogo code={item.bank_code} name={item.bank_name} className="size-9 shrink-0" />
      <span className="min-w-0 flex-1">
        <span className="block truncate font-medium text-ink-900">{item.account_name}</span>
        <span className="flex min-w-0 gap-1.5 text-sm text-ink-500">
          {/* `saved: false` is the server's record that this account was verified for one payment only. */}
          <span className="truncate">{item.saved === false ? "This payment only" : item.display_label?.trim() || item.bank_name}</span>
          <span className="shrink-0 tabular-nums">{item.account_number_masked.replace(/^\*+/, "••")}</span>
        </span>
      </span>
      <span className={cn("flex size-5 shrink-0 items-center justify-center", !current && "invisible")}>
        <Check aria-hidden className="size-4 text-brand-600" />
      </span>
    </button>
  );
}

function PayeeList({
  accounts,
  beneficiary,
  query,
  onQuery,
  onChoose,
  labelledBy,
}: {
  accounts: Beneficiary[];
  beneficiary: string;
  query: string;
  onQuery: (value: string) => void;
  onChoose: (id: string) => void;
  labelledBy: string;
}) {
  const shown = accounts.filter(item => item.id === beneficiary || matchesBeneficiary(item, query));
  const others = shown.filter(item => item.id !== beneficiary).length;
  return (
    <>
      {accounts.length > 4 && (
        <div className="mt-2.5">
          <SearchAccounts value={query} onChange={onQuery} />
        </div>
      )}
      <div role="radiogroup" aria-labelledby={labelledBy} className="mt-2.5 grid grid-cols-1 gap-1.5">
        {shown.map(item => (
          <PayeeOption key={item.id} item={item} current={item.id === beneficiary} onChoose={() => onChoose(item.id)} />
        ))}
      </div>
      {others === 0 && query.trim() && (
        <p className="mt-2 text-sm text-ink-600" role="status">
          No {beneficiary ? "other " : ""}saved account matches “{query.trim()}”.
        </p>
      )}
    </>
  );
}

// Cash Out: the customer's own verified account, then the amount.
function CashOutFlow({
  wallets,
  beneficiaries,
  initialAsset,
}: {
  wallets: WalletDetail[];
  beneficiaries: Beneficiary[];
  initialAsset?: string;
}) {
  const kind = "offramp" as const;
  const route = useRoute(wallets, initialAsset);
  const accounts = eligibleBeneficiaries(beneficiaries, kind);
  const [beneficiary, setBeneficiary] = React.useState(accounts[0]?.id ?? "");
  const [query, setQuery] = React.useState("");
  const addHref = "/app/beneficiaries?next=/app/cash-out";
  const available = route.wallet?.balance?.available ?? null;
  const sides = payoutSides(kind, route.asset, route.network);
  const flow = useQuoteFlow({
    kind,
    sides,
    routeKey: `${route.asset}:${route.network?.network}:${beneficiary}`,
    body: (side, amount) => (route.network && beneficiary ? payoutBody(kind, route.asset, route.network, beneficiary, side, amount) : null),
    check: (side, amount) => balanceCheck(side, amount, available),
  });

  if (flow.review) {
    return <ReviewCard kind={kind} live={flow.live} review={flow.review} setReview={flow.setReview} onEdit={() => flow.setReview(null)} />;
  }
  const short = overBalance(flow.live.quote, available);
  const picker = (
    <>
      <AssetPicker label="Pay from" assets={route.assets} value={route.asset} onChange={route.chooseAsset} />
      <NetworkPicker networks={route.networks} value={route.network?.network} onChange={route.chooseNetwork} />
    </>
  );

  if (!route.network) {
    return (
      <FlowLayout picker={picker}>
        <Notice tone="info" title={`${route.asset} isn't ready yet`} live={false}>
          Set up your {route.asset} wallet first. Payments are made from it.
        </Notice>
      </FlowLayout>
    );
  }
  if (accounts.length === 0) {
    return (
      <FlowLayout picker={picker}>
        <Notice tone="info" title="Add your bank account first" live={false}>
          Cash out goes to a verified account in your own name.{" "}
          <Link href={addHref} className="font-medium underline">
            Add a bank account
          </Link>
        </Notice>
      </FlowLayout>
    );
  }

  return (
    <FlowLayout picker={picker}>
      <div className="min-w-0">
        <h2 id="payee-title" className="text-sm font-semibold text-ink-700">
          Your bank account
        </h2>
        <PayeeList accounts={accounts} beneficiary={beneficiary} query={query} onQuery={setQuery} onChoose={setBeneficiary} labelledBy="payee-title" />
        <Link href={addHref} className="mt-2 inline-flex w-fit items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline">
          <Plus aria-hidden className="size-4" /> Add another bank account
        </Link>
      </div>
      {beneficiary && (
        <form onSubmit={flow.start} noValidate className="grid grid-cols-1 gap-5">
          <LiveQuotePanel
            live={flow.live}
            sides={sides}
            hint={available ? `Available ${displayAmount(available) ?? "—"} ${route.asset}` : undefined}
          />
          {short && <Notice tone="error">This is more than your available balance, including costs.</Notice>}
          <ContinueButton live={flow.live} label="Review payment" blocked={short} />
        </form>
      )}
    </FlowLayout>
  );
}

type PayStep = "amount" | "recipient" | "quote";

/**
 * Pay Anyone: the amount first (naira by default), then a saved or new
 * recipient whose name the bank confirms, and only then an executable quote.
 * The amount is kept while the recipient is chosen or changed. A new
 * recipient is kept for next time only when the customer asks; otherwise
 * the server records it as verified for payment and never lists it as saved.
 */
function PayAnyoneFlow({
  wallets,
  beneficiaries,
  initialAsset,
}: {
  wallets: WalletDetail[];
  beneficiaries: Beneficiary[];
  initialAsset?: string;
}) {
  const kind = "bank_payment" as const;
  const route = useRoute(wallets, initialAsset);
  // Accounts verified during this visit (saved or for this payment only).
  const [added, setAdded] = React.useState<Beneficiary[]>([]);
  const saved = eligibleBeneficiaries(beneficiaries, kind);
  const accounts = [...added.filter(item => !saved.some(x => x.id === item.id)), ...saved];
  const [step, setStep] = React.useState<PayStep>("amount");
  const [beneficiary, setBeneficiary] = React.useState("");
  const [query, setQuery] = React.useState("");
  const [adding, setAdding] = React.useState(false);
  const [denomination, setDenomination] = React.useState<QuoteSide>("destination");
  const available = route.wallet?.balance?.available ?? null;
  const sides = payoutSides(kind, route.asset, route.network);
  const flow = useQuoteFlow({
    kind,
    sides,
    initialSide: denomination,
    routeKey: `${route.asset}:${route.network?.network}:${beneficiary}:${step}`,
    // No quote is requested before the recipient is confirmed.
    body: (side, amount) =>
      step === "quote" && route.network && beneficiary ? payoutBody(kind, route.asset, route.network, beneficiary, side, amount) : null,
    check: (side, amount) => balanceCheck(side, amount, available),
  });
  const chosen = accounts.find(item => item.id === beneficiary);

  if (flow.review) {
    return <ReviewCard kind={kind} live={flow.live} review={flow.review} setReview={flow.setReview} onEdit={() => flow.setReview(null)} />;
  }
  const picker = (
    <>
      <AssetPicker label="Pay from" assets={route.assets} value={route.asset} onChange={route.chooseAsset} />
      <NetworkPicker networks={route.networks} value={route.network?.network} onChange={route.chooseNetwork} />
    </>
  );
  if (!route.network) {
    return (
      <FlowLayout picker={picker}>
        <Notice tone="info" title={`${route.asset} isn't ready yet`} live={false}>
          Set up your {route.asset} wallet first. Payments are made from it.
        </Notice>
      </FlowLayout>
    );
  }

  const side = flow.live.edited;
  const entered = quotableAmount(flow.live.values[side], sides[side].decimals);
  const amountProblem = flow.live.status === "error" && !flow.live.failure ? flow.live.problem : null;
  const balanceHint = available ? `Available ${displayAmount(available) ?? "—"} ${route.asset}` : undefined;

  function choose(id: string) {
    setBeneficiary(id);
    setQuery("");
    setAdding(false);
    setStep("quote");
  }

  if (step === "amount") {
    return (
      <FlowLayout picker={picker}>
        <form
          noValidate
          className="grid grid-cols-1 gap-5"
          onSubmit={event => {
            event.preventDefault();
            if (entered && !amountProblem) setStep(chosen ? "quote" : "recipient");
          }}
        >
          <div role="radiogroup" aria-label="Enter the amount in" className="grid grid-cols-2 gap-1 rounded-panel bg-paper-2 p-1">
            {(["destination", "source"] as const).map(option => (
              <button
                key={option}
                type="button"
                role="radio"
                aria-checked={denomination === option}
                onClick={() => {
                  if (denomination === option) return;
                  setDenomination(option);
                  flow.live.edit(option, "");
                }}
                className={cn(
                  "min-h-10 rounded-control text-sm font-semibold transition-colors",
                  denomination === option ? "bg-surface text-ink-950 shadow-soft" : "text-ink-600 hover:text-ink-900",
                )}
              >
                {option === "destination" ? "Naira (NGN)" : route.asset}
              </button>
            ))}
          </div>
          <AmountBox
            label={sides[denomination].label}
            side={denomination}
            live={flow.live}
            currency={sides[denomination].currency}
            computing={false}
            readOnlyHint={balanceHint}
          />
          {amountProblem && <Notice tone="error">{amountProblem}</Notice>}
          <p className="text-sm leading-relaxed text-ink-500">You&apos;ll see the exact rate and costs after you choose who to pay.</p>
          <Button type="submit" disabled={!entered || !!amountProblem} className="w-full">
            Choose recipient <ChevronRight aria-hidden />
          </Button>
        </form>
      </FlowLayout>
    );
  }

  const amountSummary = (
    <div className="flex min-w-0 items-center justify-between gap-3 rounded-panel bg-paper px-4 py-3">
      <span className="min-w-0">
        <span className="block text-xs font-medium text-ink-500">{sides[side].label}</span>
        <Money value={flow.live.values[side]} currency={sides[side].currency} className="font-semibold text-ink-950" />
      </span>
      <Button type="button" size="sm" variant="ghost" onClick={() => setStep("amount")}>
        Change
      </Button>
    </div>
  );

  if (step === "recipient") {
    const newRecipient = (
      <div className="rounded-panel bg-paper p-4 sm:p-5" data-testid="new-recipient">
        <h3 className="text-sm font-semibold text-ink-800">New recipient</h3>
        <p className="mt-1 text-sm leading-relaxed text-ink-500">We confirm the account name with the bank before you can pay.</p>
        <div className="mt-4">
          <AddAccount
            openFirst={accounts.length > 0}
            offerSave
            onCancel={accounts.length ? () => setAdding(false) : undefined}
            onSaved={item => {
              setAdded(list => [item, ...list.filter(x => x.id !== item.id)]);
              choose(item.id);
            }}
          />
        </div>
      </div>
    );
    return (
      <FlowLayout picker={picker}>
        {amountSummary}
        <div className="min-w-0">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <h2 id="payee-title" className="text-sm font-semibold text-ink-700">
              Pay to
            </h2>
            {accounts.length > 0 && !adding && (
              <Button type="button" size="sm" variant="soft" onClick={() => setAdding(true)}>
                <Plus aria-hidden /> New recipient
              </Button>
            )}
          </div>
          {adding || accounts.length === 0 ? (
            <div className="mt-2.5">{newRecipient}</div>
          ) : (
            <PayeeList accounts={accounts} beneficiary={beneficiary} query={query} onQuery={setQuery} onChoose={choose} labelledBy="payee-title" />
          )}
        </div>
      </FlowLayout>
    );
  }

  const short = overBalance(flow.live.quote, available);
  return (
    <FlowLayout picker={picker}>
      {chosen && (
        <div className="min-w-0">
          <div className="flex items-center justify-between gap-2">
            <h2 id="payee-title" className="text-sm font-semibold text-ink-700">
              Pay to
            </h2>
            <Button type="button" size="sm" variant="ghost" onClick={() => setStep("recipient")}>
              Change
            </Button>
          </div>
          <div role="radiogroup" aria-labelledby="payee-title" className="mt-2.5 grid grid-cols-1">
            <PayeeOption item={chosen} current onChoose={() => setStep("recipient")} />
          </div>
        </div>
      )}
      <form onSubmit={flow.start} noValidate className="grid grid-cols-1 gap-5">
        <LiveQuotePanel live={flow.live} sides={sides} primary={denomination} hint={balanceHint} />
        {short && <Notice tone="error">This is more than your available balance, including costs.</Notice>}
        <ContinueButton live={flow.live} label="Review payment" blocked={short} />
      </form>
    </FlowLayout>
  );
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/** Decimal places a stablecoin amount may have; the server checks again. */
function precision(network: WalletNetwork | undefined): number {
  const value = network?.token_decimals;
  return typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= 6 ? value : 6;
}

/** Stops a request that certainly exceeds the balance; the server checks again. */
function balanceCheck(side: QuoteSide, amount: string, available: string | null): string | null {
  if (side !== "source" || !available) return null;
  return compareDecimal(amount, trimAmount(available)) > 0 ? "This is more than your available balance." : null;
}

/** A quote whose total debit exceeds the balance can't be continued. */
function overBalance(quote: PaymentQuote | null, available: string | null): boolean {
  if (!quote || !available || quote.operation_type === "onramp") return false;
  return compareDecimal(trimAmount(quote.terms.total_debit), trimAmount(available)) > 0;
}
