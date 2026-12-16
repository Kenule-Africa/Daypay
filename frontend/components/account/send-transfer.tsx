"use client";

import { ArrowLeft, CircleCheck, Search, Send } from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { STILL_CONFIRMING, useBlockingRequest } from "@/components/ui/loading-overlay";
import { usePinConfirmation } from "@/components/account/transaction-pin";
import { Field, Input } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { request, type ApiFailure } from "@/lib/api";
import type { InternalTransferQuote, Recipient, Wallet, Withdrawal } from "@/lib/contracts";
import { counterpartyName, newIdempotencyKey, normalizeHandle, transferFailure, validAmount } from "@/lib/transfers";
import { displayAmount } from "@/lib/wallets";
import { countdown, secondsLeft, withdrawalFailure, withdrawalStage } from "@/lib/withdrawals";

type Step =
  | { name: "compose" }
  | { name: "review"; quote: InternalTransferQuote; key: string; token: string | null; uncertain: boolean }
  | { name: "done"; transfer: Withdrawal };

/** Lookup refusals use the transfer wording; quote and send refusals the custodial-send wording. */
const lookupFailure = (result: ApiFailure) => transferFailure(result.code, result.reason, result.status);
const sendFailure = (result: ApiFailure) => withdrawalFailure(result.code, result.status);

/**
 * Pay a DeyPay user (FRS §16.4). The money moves on chain from your custodial
 * wallet to theirs: find the recipient by exact username, enter the amount,
 * review the route and actual fees the server quoted for this session,
 * confirm, then send once. A retry after an uncertain outcome reuses the same
 * confirmation and Idempotency-Key, so the transfer can never happen twice.
 */
export function SendTransfer({
  wallets,
  initialAsset,
  initialUsername,
}: {
  wallets: Wallet[];
  initialAsset?: string;
  /** From a scanned DeyPay QR code: prefilled only; the customer still looks up, reviews and confirms. */
  initialUsername?: string;
}) {
  const sendBlocking = useBlockingRequest();
  const router = useRouter();
  const [step, setStep] = React.useState<Step>({ name: "compose" });
  const [username, setUsername] = React.useState(initialUsername ?? "");
  const [recipient, setRecipient] = React.useState<Recipient | null>(null);
  const [asset, setAsset] = React.useState(initialAsset ?? wallets[0]?.asset);
  const [amount, setAmount] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const pin = usePinConfirmation();
  const [error, setError] = React.useState<string | null>(null);
  const [fieldError, setFieldError] = React.useState<{ username?: string; amount?: string }>({});
  const [now, setNow] = React.useState(() => Date.now());
  const wallet = wallets.find(w => w.asset === asset);

  React.useEffect(() => {
    if (step.name !== "review") return;
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [step.name]);

  async function find() {
    const handle = normalizeHandle(username);
    setRecipient(null);
    setError(null);
    if (!handle) {
      setFieldError({ username: "Usernames are 3–30 letters, numbers, dots or underscores." });
      return;
    }
    setFieldError({});
    setPending(true);
    const result = await request<Recipient>(`/api/v1/recipients/resolve?username=${encodeURIComponent(handle)}`);
    setPending(false);
    if (!result.ok) {
      setFieldError({ username: lookupFailure(result) });
      return;
    }
    if (!result.data.can_receive) {
      setFieldError({ username: transferFailure("RECIPIENT_UNAVAILABLE") });
      return;
    }
    setRecipient(result.data);
  }

  async function review(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    const problems: typeof fieldError = {};
    if (!validAmount(amount)) problems.amount = transferFailure("INVALID_AMOUNT");
    setFieldError(problems);
    if (!recipient || Object.keys(problems).length > 0) return;
    setPending(true);
    const result = await request<InternalTransferQuote>("/api/v1/transfers/internal/quotes", {
      method: "POST",
      json: { recipient_id: recipient.recipient_id, asset, amount: amount.trim() },
    });
    setPending(false);
    if (!result.ok) {
      setError(sendFailure(result));
      return;
    }
    setNow(Date.now());
    setStep({ name: "review", quote: result.data, key: newIdempotencyKey(), token: null, uncertain: false });
  }

  async function send() {
    if (step.name !== "review") return;
    setError(null);
    setPending(true);
    let token = step.token;
    if (!token) {
      const confirmed = await pin.confirm(step.quote.challenge_id);
      if (!confirmed.ok) {
        setPending(false);
        if (confirmed.code === "CANCELLED") return;
        if (confirmed.code === "AUTHORIZATION_INVALID") setStep({ name: "compose" });
        setError(sendFailure(confirmed));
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
      setStep({ name: "done", transfer: result.data });
      router.refresh();
      return;
    }
    const uncertain = result.status === 0 || result.status >= 500;
    if (uncertain) {
      setStep({ ...step, token, uncertain: true });
    } else if (["AUTHORIZATION_INVALID", "IDEMPOTENCY_CONFLICT", "QUOTE_EXPIRED"].includes(result.code)) {
      setStep({ name: "compose" });
    }
    setError(uncertain ? "The result is unknown. Retry this payment or check your activity." : sendFailure(result));
  }

  if (step.name === "done") {
    const { transfer } = step;
    const stage = withdrawalStage[transfer.stage];
    return (
      <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        <span className="inline-flex size-12 items-center justify-center rounded-feature bg-positive-soft text-positive">
          <CircleCheck aria-hidden className="size-6" />
        </span>
        <h2 className="mt-5 font-display text-lg font-semibold text-ink-950">
          {displayAmount(transfer.amount)} {transfer.asset} to @{transfer.recipient_username} · {stage.label}
        </h2>
        <p className="mt-2 text-sm text-ink-600">
          Reference <span className="font-mono text-ink-900">{transfer.reference}</span>. It completes once{" "}
          {transfer.network_name} has finalised the transfer; the recipient sees it as soon as the network delivers
          it.
        </p>
        <div className="mt-6 flex flex-wrap gap-3">
          <Link href={`/app/withdrawals/${transfer.id}`} className="text-sm font-medium text-brand-600 hover:underline">
            Track transfer
          </Link>
          <Link href="/app/activity" className="text-sm font-medium text-ink-600 hover:underline">
            All activity
          </Link>
        </div>
      </section>
    );
  }

  if (step.name === "review") {
    const { terms } = step.quote;
    const left = secondsLeft(step.quote.expires_at, now);
    const expired = left === 0 && !step.token;
    const row = (label: string, value: string, strong = false) => (
      <div>
        <dt className="text-ink-500">{label}</dt>
        <dd className={`mt-0.5 tabular-nums text-ink-900 ${strong ? "font-semibold" : "font-medium"}`}>{value}</dd>
      </div>
    );
    return (
      <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        <h2 className="font-display text-lg font-semibold text-ink-950">Check and confirm</h2>
        {pin.dialog}
        <dl className="mt-5 grid gap-3 rounded-panel bg-paper p-4 text-sm sm:grid-cols-2">
          {row("To", `@${terms.recipient_username}`)}
          {row("Network", terms.network_name)}
          {row("They receive", `${displayAmount(terms.receive)} ${terms.asset}`)}
          {row("Network fee", `${displayAmount(terms.network_fee)} ${terms.asset}`)}
          {row("DeyPay fee", `${displayAmount(terms.service_fee)} ${terms.asset}`)}
          {row("Total from your balance", `${displayAmount(terms.total)} ${terms.asset}`, true)}
        </dl>
        <p className="mt-4 text-sm text-ink-500">
          Sent on {terms.network_name} from your DeyPay wallet to theirs. It can&apos;t be reversed once sent.
          {left !== null && !step.token && (expired ? " This quote has expired." : ` Quote valid for ${countdown(left)}.`)}
        </p>
        {error && (
          <Notice tone="error" className="mt-4">
            {error}
          </Notice>
        )}
        <div className="mt-6 flex flex-wrap gap-3">
          <Button type="button" onClick={send} disabled={pending || expired}>
            <Send aria-hidden />
            {step.uncertain ? "Retry payment" : "Confirm and send"}
          </Button>
          <Button
            type="button"
            variant="quiet"
            disabled={pending || step.uncertain}
            onClick={() => {
              setError(null);
              setStep({ name: "compose" });
            }}
          >
            <ArrowLeft aria-hidden /> {expired ? "Get a new quote" : "Edit"}
          </Button>
        </div>
      </section>
    );
  }

  return (
    <form onSubmit={review} noValidate className="grid grid-cols-1 gap-5 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
      <Field
        label="Recipient's DeyPay username"
        error={fieldError.username}
        status={
          recipient && (
            <span className="font-medium text-positive">
              {counterpartyName({ username: recipient.username, display_name: recipient.display_name })}
            </span>
          )
        }
      >
        {({ id, describedBy, invalid }) => (
          <div className="flex gap-2">
            <Input
              id={id}
              aria-describedby={describedBy}
              invalid={invalid}
              autoComplete="off"
              autoCapitalize="none"
              spellCheck={false}
              placeholder="@username"
              disabled={pending}
              value={username}
              onChange={event => {
                setUsername(event.target.value);
                setRecipient(null);
              }}
            />
            <Button type="button" variant="quiet" onClick={find} disabled={pending}>
              <Search aria-hidden /> Find
            </Button>
          </div>
        )}
      </Field>
      <Field
        label="Asset"
        hint={
          wallet?.balance ? `Available: ${displayAmount(wallet.balance.available) ?? "—"} ${wallet.asset}` : undefined
        }
      >
        {({ id, describedBy }) => (
          <select
            id={id}
            aria-describedby={describedBy}
            value={asset}
            disabled={pending}
            onChange={event => setAsset(event.target.value)}
            className="h-12 w-full rounded-control bg-surface px-4 text-sm text-ink-900 shadow-[inset_0_0_0_1px_rgb(18_16_25/0.09)]"
          >
            {wallets.map(w => (
              <option key={w.id} value={w.asset}>
                {w.asset}
              </option>
            ))}
          </select>
        )}
      </Field>
      <Field
        label="Amount"
        error={fieldError.amount}
        hint="We choose the network with the lowest fee that your balance covers and show the fees before you confirm."
      >
        {({ id, describedBy, invalid }) => (
          <Input
            id={id}
            aria-describedby={describedBy}
            invalid={invalid}
            inputMode="decimal"
            autoComplete="off"
            placeholder="0.00"
            value={amount}
            disabled={pending}
            onChange={event => setAmount(event.target.value)}
          />
        )}
      </Field>
      {error && <Notice tone="error">{error}</Notice>}
      <div>
        <Button type="submit" disabled={pending || !recipient}>
          {pending ? <Spinner /> : null}
          Review transfer
        </Button>
      </div>
    </form>
  );
}
