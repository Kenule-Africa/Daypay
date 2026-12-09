"use client";

import { ArrowLeft, Check, Clock, Plus, RefreshCw, Send, TriangleAlert } from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { BankLogo } from "@/components/ui/bank-logo";
import { Field, Input } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { NetworkIcon, TokenIcon } from "@/components/ui/token-icon";
import { request, type ApiFailure } from "@/lib/api";
import type {
  Beneficiary,
  PaymentKind,
  PaymentLeg,
  PaymentOrder,
  PaymentQuote,
  WalletDetail,
  WalletNetwork,
  WithdrawalProof,
} from "@/lib/contracts";
import {
  beneficiaryLabel,
  eligibleBeneficiaries,
  feeRate,
  orderHref,
  otherStablecoin,
  paymentEndpoints,
  paymentFailure,
  RESTART_CODES,
  submissionUncertain,
  validNaira,
} from "@/lib/payments";
import { newIdempotencyKey, validAmount } from "@/lib/transfers";
import { cn } from "@/lib/utils";
import { displayAmount } from "@/lib/wallets";
import { countdown, secondsLeft } from "@/lib/withdrawals";

const failure = (result: ApiFailure) => paymentFailure(result.code, result.status);

export function Money({ value, currency, className }: { value: string | null; currency: string | null; className?: string }) {
  return (
    <span className={cn("tabular-nums", className)}>
      {(value && displayAmount(value)) ?? "—"}{" "}
      {currency && <span className="text-[0.8em] font-medium text-ink-500">{currency}</span>}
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

/** Networks of a wallet that can take part in a payment: a verified custodial address exists. */
function readyNetworks(wallet: WalletDetail | undefined): WalletNetwork[] {
  return wallet?.networks.filter(n => n.deposit.address_status === "active") ?? [];
}

const isZero = (value: string | null | undefined) => !value || !/[1-9]/.test(value);

// ---------------------------------------------------------------------------
// Review, confirmation and submission (shared by every flow)
// ---------------------------------------------------------------------------

type Review = { quote: PaymentQuote; key: string; token: string | null; uncertain: boolean };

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
  const fee =
    terms.fee.rate_bps > 0 && terms.fee.amount ? (
      <>
        <Money value={terms.fee.amount} currency={terms.fee.currency} /> ({feeRate(terms.fee.rate_bps)})
      </>
    ) : (
      "None"
    );
  return (
    <dl className="mt-5 grid gap-3 rounded-panel bg-paper p-4 text-sm sm:grid-cols-2">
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
      <Row label="DEYPAY fee" testId="quote-fee">
        {fee}
      </Row>
      {!isZero(terms.provider_fee) && (
        <Row label="Conversion partner fee">
          <Money value={terms.provider_fee} currency={terms.source.currency} />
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

function ReviewCard({
  kind,
  review,
  setReview,
  onEdit,
  requote,
}: {
  kind: PaymentKind;
  review: Review;
  setReview: (review: Review | null) => void;
  onEdit: () => void;
  requote: () => void;
}) {
  const router = useRouter();
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const left = useCountdown(review.token ? null : review.quote.expires_at);
  const expired = left === 0 && !review.token;

  async function submit() {
    setError(null);
    setPending(true);
    let token = review.token;
    if (!token && review.quote.challenge_id) {
      const confirmed = await request<WithdrawalProof>(
        `/api/v1/withdrawals/authorizations/${review.quote.challenge_id}/confirm`,
        { method: "POST", json: { confirm: true } },
      );
      if (!confirmed.ok) {
        setPending(false);
        if (RESTART_CODES.has(confirmed.code)) setReview(null);
        setError(failure(confirmed));
        return;
      }
      token = confirmed.data.authorization_token;
      setReview({ ...review, token });
    }
    const body = token ? { quote_id: review.quote.quote_id, authorization_token: token } : { quote_id: review.quote.quote_id };
    const result = await request<PaymentOrder>(paymentEndpoints[kind].submit, {
      method: "POST",
      headers: { "Idempotency-Key": review.key },
      json: body,
    });
    if (result.ok) {
      router.push(orderHref(kind, result.data.id));
      return;
    }
    setPending(false);
    if (submissionUncertain(result.status, result.code)) {
      setReview({ ...review, token, uncertain: true });
      setError(
        "We couldn't confirm whether this payment was accepted. Retry: the same request can't create a second payment. You can also check your activity.",
      );
      return;
    }
    if (RESTART_CODES.has(result.code)) setReview(null);
    setError(failure(result));
  }

  const debit = kind !== "onramp";
  return (
    <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-8" aria-labelledby="review-title">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <h2 id="review-title" className="font-display text-xl font-semibold text-ink-950">
          Check and confirm
        </h2>
        {!review.token && left !== null && (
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
      <QuoteTerms quote={review.quote} />
      {debit && (
        <p className="mt-4 text-sm leading-relaxed text-ink-600">
          You&apos;re charged the actual network cost, never more than the amount shown. Anything unused stays in your
          balance.
        </p>
      )}
      {(kind === "offramp" || kind === "bank_payment") && (
        <div
          role="note"
          className="mt-4 flex gap-2.5 rounded-[0.9rem] bg-caution-soft px-3.5 py-3 text-sm leading-relaxed text-caution"
        >
          <TriangleAlert aria-hidden className="mt-0.5 size-4 shrink-0" />
          <span>Check the account name. Bank payments can&apos;t be reversed once they&apos;re sent.</span>
        </div>
      )}
      {error && (
        <Notice tone="error" className="mt-4">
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
        {expired ? (
          <Button type="button" onClick={requote} disabled={pending} className="w-full sm:w-auto">
            <RefreshCw aria-hidden /> Get a new quote
          </Button>
        ) : (
          <Button type="button" onClick={submit} disabled={pending} className="w-full sm:w-auto">
            {pending ? <Spinner /> : <Send aria-hidden />}
            {review.uncertain ? "Retry payment" : kind === "onramp" ? "Get payment details" : "Confirm payment"}
          </Button>
        )}
        <Button
          type="button"
          variant="quiet"
          className="w-full sm:w-auto"
          disabled={pending || review.uncertain}
          onClick={onEdit}
        >
          <ArrowLeft aria-hidden /> Edit
        </Button>
      </div>
    </section>
  );
}

/** Quote → review → confirm → submit. `body` builds the quote request or returns field problems. */
function useQuote(kind: PaymentKind) {
  const [review, setReview] = React.useState<Review | null>(null);
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const last = React.useRef<Record<string, string> | null>(null);

  async function quote(body: Record<string, string>) {
    last.current = body;
    setError(null);
    setPending(true);
    const result = await request<PaymentQuote>(paymentEndpoints[kind].quote, { method: "POST", json: body });
    setPending(false);
    if (!result.ok) {
      setReview(null);
      setError(failure(result));
      return;
    }
    setReview({ quote: result.data, key: newIdempotencyKey(), token: null, uncertain: false });
  }

  return {
    review,
    setReview,
    pending,
    error,
    setError,
    quote,
    requote: () => (last.current ? quote(last.current) : undefined),
  };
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
    <div>
      <h2 id={id} className="text-sm font-semibold text-ink-700">
        {label}
      </h2>
      <div role="radiogroup" aria-labelledby={id} className="mt-3 grid grid-cols-2 gap-1 rounded-panel bg-paper-2 p-1">
        {assets.map(asset => (
          <button
            key={asset}
            type="button"
            role="radio"
            aria-checked={asset === value}
            disabled={disabled}
            onClick={() => onChange(asset)}
            className={cn(
              "flex h-11 items-center justify-center gap-2 rounded-control text-[0.9375rem] font-semibold transition-colors",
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
    <div>
      <h2 id={id} className="text-sm font-semibold text-ink-700">
        Network
      </h2>
      {networks.length === 0 ? (
        <p className="mt-3 text-[0.9375rem] leading-relaxed text-ink-600">
          Request a deposit address for this stablecoin first; payments use the same wallet.
        </p>
      ) : (
        <div role="radiogroup" aria-labelledby={id} className="mt-3 grid gap-1.5">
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
                  "flex min-h-12 items-center justify-between gap-3 rounded-panel px-3.5 py-2.5 text-left transition-colors",
                  current ? "bg-brand-50" : "hover:bg-paper",
                )}
              >
                <span className="flex min-w-0 items-center gap-2.5">
                  <NetworkIcon network={n.network} />
                  <span className="truncate font-medium text-ink-900">{n.name}</span>
                </span>
                {current && <Check aria-hidden className="size-4 shrink-0 text-brand-600" />}
              </button>
            );
          })}
        </div>
      )}
    </div>
  );
}

function AmountSide({
  options,
  value,
  onChange,
  disabled,
}: {
  options: { value: string; label: string }[];
  value: string;
  onChange: (value: string) => void;
  disabled?: boolean;
}) {
  return (
    <div role="radiogroup" aria-label="Amount entered as" className="grid grid-cols-2 gap-1 rounded-panel bg-paper-2 p-1">
      {options.map(option => (
        <button
          key={option.value}
          type="button"
          role="radio"
          aria-checked={option.value === value}
          disabled={disabled}
          onClick={() => onChange(option.value)}
          className={cn(
            "flex min-h-10 items-center justify-center rounded-control px-2 text-sm font-semibold transition-colors",
            option.value === value ? "bg-surface text-ink-950 shadow-soft" : "text-ink-600 hover:text-ink-900",
          )}
        >
          {option.label}
        </button>
      ))}
    </div>
  );
}

function AmountField({
  label,
  unit,
  value,
  onChange,
  error,
  hint,
  disabled,
}: {
  label: string;
  unit: string;
  value: string;
  onChange: (value: string) => void;
  error?: string;
  hint?: string;
  disabled?: boolean;
}) {
  return (
    <Field label={label} error={error} hint={hint}>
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
            value={value}
            disabled={disabled}
            onChange={event => onChange(event.target.value)}
          />
          <span className="pointer-events-none absolute inset-y-0 right-4 flex items-center text-sm font-medium text-ink-500">
            {unit}
          </span>
        </div>
      )}
    </Field>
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

function FlowLayout({ picker, children, onSubmit }: { picker: React.ReactNode; children: React.ReactNode; onSubmit: (e: React.FormEvent) => void }) {
  return (
    <form onSubmit={onSubmit} noValidate className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,19rem)_minmax(0,1fr)] lg:gap-6">
      <section aria-label="Stablecoin and network" className="grid min-w-0 content-start gap-6 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        {picker}
      </section>
      <section aria-label="Payment details" className="grid min-w-0 content-start gap-5 rounded-feature bg-surface p-5 shadow-soft sm:p-7">
        {children}
      </section>
    </form>
  );
}

// ---------------------------------------------------------------------------
// Convert (USDC ↔ USDT, no DEYPAY fee)
// ---------------------------------------------------------------------------

export function ConvertFlow({ wallets, initialAsset }: { wallets: WalletDetail[]; initialAsset?: string }) {
  const route = useRoute(wallets, initialAsset);
  const flow = useQuote("conversion");
  const [side, setSide] = React.useState("source");
  const [amount, setAmount] = React.useState("");
  const [problem, setProblem] = React.useState<string>();
  const to = otherStablecoin(route.asset);

  if (flow.review) {
    return (
      <ReviewCard kind="conversion" review={flow.review} setReview={flow.setReview} onEdit={() => flow.setReview(null)} requote={flow.requote} />
    );
  }
  function submit(event: React.FormEvent) {
    event.preventDefault();
    if (!route.network) return;
    if (!validAmount(amount)) return setProblem(paymentFailure("INVALID_AMOUNT"));
    setProblem(undefined);
    void flow.quote({
      source_asset: route.asset,
      destination_asset: to,
      network: route.network.network,
      [side === "source" ? "source_amount" : "destination_amount"]: amount.trim(),
    });
  }
  const available = route.wallet?.balance?.available;
  return (
    <FlowLayout
      onSubmit={submit}
      picker={
        <>
          <AssetPicker label="Convert from" assets={route.assets} value={route.asset} onChange={route.chooseAsset} disabled={flow.pending} />
          <NetworkPicker networks={route.networks} value={route.network?.network} onChange={route.chooseNetwork} disabled={flow.pending} />
        </>
      }
    >
      {!route.network ? (
        <Notice tone="info" title={`${route.asset} isn't ready for conversion yet`} live={false}>
          Request a deposit address for {route.asset} first. Conversions use your existing wallet on the same network.
        </Notice>
      ) : (
        <>
          <p className="text-[0.9375rem] leading-relaxed text-ink-600">
            {`Convert ${route.asset} to ${to} on ${route.network.name}. DEYPAY charges no conversion fee; you see the exact rate and network cost before you confirm.`}
          </p>
          <AmountSide
            value={side}
            onChange={setSide}
            disabled={flow.pending}
            options={[
              { value: "source", label: `Send ${route.asset}` },
              { value: "destination", label: `Receive ${to}` },
            ]}
          />
          <AmountField
            label={side === "source" ? `Amount of ${route.asset} to convert` : `Amount of ${to} to receive`}
            unit={side === "source" ? route.asset : to}
            value={amount}
            onChange={setAmount}
            error={problem}
            hint={available ? `Available: ${displayAmount(available) ?? "—"} ${route.asset}` : undefined}
            disabled={flow.pending}
          />
          {flow.error && <Notice tone="error">{flow.error}</Notice>}
          <div>
            <Button type="submit" disabled={flow.pending} className="w-full sm:w-auto">
              {flow.pending ? <Spinner /> : null} Review conversion
            </Button>
          </div>
        </>
      )}
    </FlowLayout>
  );
}

// ---------------------------------------------------------------------------
// Add Money (NGN bank transfer → stablecoin, credited through deposits)
// ---------------------------------------------------------------------------

export function AddMoneyFlow({ wallets, initialAsset }: { wallets: WalletDetail[]; initialAsset?: string }) {
  const route = useRoute(wallets, initialAsset);
  const flow = useQuote("onramp");
  const [side, setSide] = React.useState("source");
  const [amount, setAmount] = React.useState("");
  const [problem, setProblem] = React.useState<string>();

  if (flow.review) {
    return <ReviewCard kind="onramp" review={flow.review} setReview={flow.setReview} onEdit={() => flow.setReview(null)} requote={flow.requote} />;
  }
  function submit(event: React.FormEvent) {
    event.preventDefault();
    if (!route.network) return;
    const valid = side === "source" ? validNaira(amount) : validAmount(amount);
    if (!valid) return setProblem(paymentFailure("INVALID_AMOUNT"));
    setProblem(undefined);
    void flow.quote({
      source_currency: "NGN",
      destination_asset: route.asset,
      network: route.network.network,
      [side === "source" ? "source_amount" : "destination_amount"]: amount.trim(),
    });
  }
  return (
    <FlowLayout
      onSubmit={submit}
      picker={
        <>
          <AssetPicker label="Receive" assets={route.assets} value={route.asset} onChange={route.chooseAsset} disabled={flow.pending} />
          <NetworkPicker networks={route.networks} value={route.network?.network} onChange={route.chooseNetwork} disabled={flow.pending} />
        </>
      }
    >
      {!route.network ? (
        <Notice tone="info" title={`${route.asset} isn't ready to receive yet`} live={false}>
          Request a deposit address for {route.asset} first. Added money arrives at that address.
        </Notice>
      ) : (
        <>
          <p className="text-[0.9375rem] leading-relaxed text-ink-600">
            {`Pay in naira by bank transfer and receive ${route.asset} on ${route.network.name} in your DEYPAY wallet. Nothing leaves your balance.`}
          </p>
          <AmountSide
            value={side}
            onChange={setSide}
            disabled={flow.pending}
            options={[
              { value: "source", label: "Pay NGN" },
              { value: "destination", label: `Receive ${route.asset}` },
            ]}
          />
          <AmountField
            label={side === "source" ? "Amount to pay" : `Amount of ${route.asset} to receive`}
            unit={side === "source" ? "NGN" : route.asset}
            value={amount}
            onChange={setAmount}
            error={problem}
            disabled={flow.pending}
          />
          {flow.error && <Notice tone="error">{flow.error}</Notice>}
          <div>
            <Button type="submit" disabled={flow.pending} className="w-full sm:w-auto">
              {flow.pending ? <Spinner /> : null} Get a quote
            </Button>
          </div>
        </>
      )}
    </FlowLayout>
  );
}

// ---------------------------------------------------------------------------
// Cash Out and Pay Anyone (stablecoin → NGN bank account)
// ---------------------------------------------------------------------------

export function BankPayoutFlow({
  kind,
  wallets,
  beneficiaries,
  initialAsset,
}: {
  kind: "offramp" | "bank_payment";
  wallets: WalletDetail[];
  beneficiaries: Beneficiary[];
  initialAsset?: string;
}) {
  const route = useRoute(wallets, initialAsset);
  const flow = useQuote(kind);
  const accounts = eligibleBeneficiaries(beneficiaries, kind);
  const [beneficiary, setBeneficiary] = React.useState(accounts[0]?.id ?? "");
  const [side, setSide] = React.useState("source");
  const [amount, setAmount] = React.useState("");
  const [problem, setProblem] = React.useState<string>();
  const addHref = `/app/beneficiaries?next=${kind === "offramp" ? "/app/cash-out" : "/app/pay-anyone"}`;

  if (flow.review) {
    return <ReviewCard kind={kind} review={flow.review} setReview={flow.setReview} onEdit={() => flow.setReview(null)} requote={flow.requote} />;
  }
  function submit(event: React.FormEvent) {
    event.preventDefault();
    if (!route.network || !beneficiary) return;
    const valid = side === "source" ? validAmount(amount) : validNaira(amount);
    if (!valid) return setProblem(paymentFailure("INVALID_AMOUNT"));
    setProblem(undefined);
    void flow.quote({
      [kind === "offramp" ? "source_asset" : "funding_asset"]: route.asset,
      network: route.network.network,
      beneficiary_id: beneficiary,
      destination_currency: "NGN",
      [side === "source" ? "source_amount" : "receive_amount"]: amount.trim(),
    });
  }
  const available = route.wallet?.balance?.available;
  return (
    <FlowLayout
      onSubmit={submit}
      picker={
        <>
          <AssetPicker label="Pay from" assets={route.assets} value={route.asset} onChange={route.chooseAsset} disabled={flow.pending} />
          <NetworkPicker networks={route.networks} value={route.network?.network} onChange={route.chooseNetwork} disabled={flow.pending} />
        </>
      }
    >
      {accounts.length === 0 ? (
        <Notice tone="info" title={kind === "offramp" ? "Add your bank account first" : "Add a bank account first"} live={false}>
          {kind === "offramp"
            ? "Cash out goes to a verified Nigerian bank account in your own name. "
            : "Pay Anyone sends naira to a verified Nigerian bank account. "}
          <Link href={addHref} className="font-medium underline">
            Add a bank account
          </Link>
        </Notice>
      ) : !route.network ? (
        <Notice tone="info" title={`${route.asset} isn't ready yet`} live={false}>
          Request a deposit address for {route.asset} first. Payments are made from that wallet.
        </Notice>
      ) : (
        <>
          <div>
            <h2 id="payee-title" className="text-sm font-semibold text-ink-700">
              {kind === "offramp" ? "Your bank account" : "Pay to"}
            </h2>
            <div role="radiogroup" aria-labelledby="payee-title" className="mt-3 grid gap-1.5">
              {accounts.map(item => {
                const current = item.id === beneficiary;
                return (
                  <button
                    key={item.id}
                    type="button"
                    role="radio"
                    aria-checked={current}
                    aria-label={`${beneficiaryLabel(item)}, ${item.account_name}`}
                    disabled={flow.pending}
                    onClick={() => setBeneficiary(item.id)}
                    className={cn(
                      "flex min-h-14 items-center gap-3 rounded-panel px-3 py-2 text-left transition-colors",
                      current ? "bg-brand-50" : "bg-paper hover:bg-paper-2",
                    )}
                  >
                    <BankLogo code={item.bank_code} name={item.bank_name} className="size-9" />
                    <span className="min-w-0 flex-1">
                      <span className="block truncate font-medium text-ink-900">{item.account_name}</span>
                      <span className="block truncate text-sm text-ink-500">{beneficiaryLabel(item)}</span>
                    </span>
                    {current && <Check aria-hidden className="size-4 shrink-0 text-brand-600" />}
                  </button>
                );
              })}
            </div>
          </div>
          <Link href={addHref} className="inline-flex w-fit items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline">
            <Plus aria-hidden className="size-4" /> Add another bank account
          </Link>
          <AmountSide
            value={side}
            onChange={setSide}
            disabled={flow.pending}
            options={[
              { value: "source", label: `Send ${route.asset}` },
              { value: "destination", label: "Receive NGN" },
            ]}
          />
          <AmountField
            label={side === "source" ? `Amount of ${route.asset} to send` : "Amount the account receives"}
            unit={side === "source" ? route.asset : "NGN"}
            value={amount}
            onChange={setAmount}
            error={problem}
            hint={available ? `Available: ${displayAmount(available) ?? "—"} ${route.asset}` : undefined}
            disabled={flow.pending}
          />
          {flow.error && <Notice tone="error">{flow.error}</Notice>}
          <div>
            <Button type="submit" disabled={flow.pending} className="w-full sm:w-auto">
              {flow.pending ? <Spinner /> : null} Review payment
            </Button>
          </div>
        </>
      )}
    </FlowLayout>
  );
}
