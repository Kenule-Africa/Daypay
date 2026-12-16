"use client";

import { ArrowLeft, CircleCheck, Send } from "lucide-react";
import Link from "next/link";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { STILL_CONFIRMING, useBlockingRequest } from "@/components/ui/loading-overlay";
import { usePinConfirmation } from "@/components/account/transaction-pin";
import { Field, Input } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { request, type ApiFailure } from "@/lib/api";
import type { InternalTransferQuote, PublicPaymentRequest, Withdrawal } from "@/lib/contracts";
import { paymentRequestFailure } from "@/lib/experience";
import { newIdempotencyKey, validAmount } from "@/lib/transfers";
import { displayAmount } from "@/lib/wallets";
import { countdown, secondsLeft, withdrawalFailure, withdrawalStage } from "@/lib/withdrawals";

type Step =
  | { name: "start" }
  | { name: "review"; quote: InternalTransferQuote; key: string; token: string | null; uncertain: boolean }
  | { name: "done"; transfer: Withdrawal };

const REQUEST_CODES = [
  "PAYMENT_REQUEST_UNAVAILABLE",
  "PAYMENT_REQUEST_IN_PROGRESS",
  "SELF_TRANSFER_NOT_PERMITTED",
  "RATE_LIMITED",
];

function failure(result: ApiFailure): string {
  return REQUEST_CODES.includes(result.code)
    ? paymentRequestFailure(result.code, result.status)
    : withdrawalFailure(result.code, result.status);
}

/**
 * Pays a request with an ordinary DeyPay transfer: the server quotes a
 * transfer to the requester (eligibility, limits and fees unchanged), the
 * payer reviews and confirms it, and it is sent once under one
 * Idempotency-Key. Nothing happens until the payer presses each button.
 */
export function PayRequest({ token, paymentRequest }: { token: string; paymentRequest: PublicPaymentRequest }) {
  const sendBlocking = useBlockingRequest();
  const [step, setStep] = React.useState<Step>({ name: "start" });
  const [amount, setAmount] = React.useState("");
  const [amountError, setAmountError] = React.useState<string | undefined>();
  const [pending, setPending] = React.useState(false);
  const pin = usePinConfirmation();
  const [error, setError] = React.useState<string | null>(null);
  const [now, setNow] = React.useState(() => Date.now());

  React.useEffect(() => {
    if (step.name !== "review") return;
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [step.name]);

  async function quote(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    const value = amount.trim();
    if (!paymentRequest.amount && !validAmount(value)) {
      setAmountError(paymentRequestFailure("INVALID_AMOUNT"));
      return;
    }
    setAmountError(undefined);
    setPending(true);
    const result = await request<InternalTransferQuote>("/api/v1/payment-links/quotes", {
      method: "POST",
      json: paymentRequest.amount ? { token } : { token, amount: value },
    });
    setPending(false);
    if (!result.ok) {
      setError(failure(result));
      return;
    }
    setNow(Date.now());
    setStep({ name: "review", quote: result.data, key: newIdempotencyKey(), token: null, uncertain: false });
  }

  async function send() {
    if (step.name !== "review") return;
    setError(null);
    setPending(true);
    let authorization = step.token;
    if (!authorization) {
      const confirmed = await pin.confirm(step.quote.challenge_id);
      if (!confirmed.ok) {
        setPending(false);
        if (confirmed.code === "CANCELLED") return;
        if (confirmed.code === "AUTHORIZATION_INVALID") setStep({ name: "start" });
        setError(failure(confirmed));
        return;
      }
      authorization = confirmed.data.authorization_token;
      setStep({ ...step, token: authorization });
    }
    const result = await sendBlocking<Withdrawal>("/api/v1/withdrawals", {
      method: "POST",
      headers: { "Idempotency-Key": step.key },
      json: { quote_id: step.quote.quote_id, authorization_token: authorization },
    }, { abortOnTimeout: false, onTimeout: () => setError(STILL_CONFIRMING) });
    setPending(false);
    if (result.ok) {
      setStep({ name: "done", transfer: result.data });
      return;
    }
    const uncertain = result.status === 0 || result.status >= 500;
    if (uncertain) {
      setStep({ ...step, token: authorization, uncertain: true });
    } else if (["AUTHORIZATION_INVALID", "IDEMPOTENCY_CONFLICT", "QUOTE_EXPIRED"].includes(result.code)) {
      setStep({ name: "start" });
    }
    setError(uncertain ? "The result is unknown. Retry this payment or check your activity." : failure(result));
  }

  if (step.name === "done") {
    const { transfer } = step;
    return (
      <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        <span className="inline-flex size-12 items-center justify-center rounded-feature bg-positive-soft text-positive">
          <CircleCheck aria-hidden className="size-6" />
        </span>
        <h2 className="mt-5 font-display text-lg font-semibold text-ink-950">
          {`${displayAmount(transfer.amount) ?? transfer.amount} ${transfer.asset} to @${transfer.recipient_username} · ${withdrawalStage[transfer.stage].label}`}
        </h2>
        <p className="mt-2 text-sm leading-relaxed text-ink-600">
          {`Reference ${transfer.reference}. The request shows as paid once ${transfer.network_name} has finalised the transfer.`}
        </p>
        <Link
          href={`/app/withdrawals/${transfer.id}`}
          className="mt-6 inline-flex text-sm font-medium text-brand-600 hover:underline"
        >
          Track this payment
        </Link>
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
          {`Sent on ${terms.network_name} from your DeyPay wallet to theirs. It can't be reversed once sent.`}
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
            {step.uncertain ? "Retry payment" : "Confirm and pay"}
          </Button>
          <Button
            type="button"
            variant="quiet"
            disabled={pending || step.uncertain}
            onClick={() => {
              setError(null);
              setStep({ name: "start" });
            }}
          >
            <ArrowLeft aria-hidden /> {expired ? "Get a new quote" : "Back"}
          </Button>
        </div>
      </section>
    );
  }

  return (
    <form onSubmit={quote} className="grid grid-cols-1 gap-4 rounded-feature bg-surface p-5 shadow-soft sm:p-6" noValidate>
      {!paymentRequest.amount && (
        <Field label={`Amount in ${paymentRequest.asset}`} error={amountError}>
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
      )}
      <p className="text-sm leading-relaxed text-ink-500">
        You&apos;ll see the network, fees and total before anything is sent. Your usual limits and checks apply.
      </p>
      {error && <Notice tone="error">{error}</Notice>}
      <Button type="submit" loading={pending} className="w-full sm:w-fit">
        <Send aria-hidden /> Review payment
      </Button>
    </form>
  );
}
