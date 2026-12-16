"use client";

import { Check, Copy, HandCoins, Share2, XCircle } from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { Field, Input } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import type { PaymentRequest } from "@/lib/contracts";
import { paymentLinkUrl, paymentRequestFailure } from "@/lib/experience";
import { validAmount } from "@/lib/transfers";
import { cn } from "@/lib/utils";

const EXPIRY = [
  { hours: 24, label: "1 day" },
  { hours: 72, label: "3 days" },
  { hours: 168, label: "7 days" },
  { hours: 720, label: "30 days" },
];

/** POST /api/v1/payment-links: asset, optional amount and note, expiry. */
export function NewPaymentRequest({ assets }: { assets: ("USDC" | "USDT")[] }) {
  const sendBlocking = useBlockingRequest();
  const router = useRouter();
  const [asset, setAsset] = React.useState(assets[0] ?? "USDC");
  const [amount, setAmount] = React.useState("");
  const [description, setDescription] = React.useState("");
  const [hours, setHours] = React.useState(168);
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [amountError, setAmountError] = React.useState<string | undefined>();

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    const value = amount.trim();
    if (value && !validAmount(value)) {
      setAmountError(paymentRequestFailure("INVALID_AMOUNT"));
      return;
    }
    setAmountError(undefined);
    setPending(true);
    const result = await sendBlocking<PaymentRequest>("/api/v1/payment-links", {
      method: "POST",
      json: {
        asset,
        amount: value || null,
        description: description.trim() || null,
        expires_in_hours: hours,
      },
    });
    setPending(false);
    if (!result.ok) {
      setError(paymentRequestFailure(result.code, result.status));
      return;
    }
    router.push(`/app/requests/${result.data.id}`);
  }

  return (
    <form onSubmit={submit} className="grid max-w-xl gap-5 rounded-feature bg-surface p-5 shadow-soft sm:p-6" noValidate>
      <fieldset className="grid grid-cols-1 gap-2">
        <legend className="mb-1 text-sm font-medium text-ink-800">Stablecoin</legend>
        <div className="flex gap-2">
          {(["USDC", "USDT"] as const).map(option => (
            <label
              key={option}
              className={cn(
                "flex h-11 flex-1 cursor-pointer items-center justify-center rounded-control text-sm font-semibold transition-colors has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-brand-500",
                asset === option ? "bg-brand-50 text-brand-700" : "bg-paper text-ink-700 hover:bg-paper-2",
                !assets.includes(option) && "cursor-not-allowed opacity-50",
              )}
            >
              <input
                type="radio"
                name="asset"
                value={option}
                checked={asset === option}
                disabled={!assets.includes(option)}
                onChange={() => setAsset(option)}
                className="sr-only"
              />
              {option}
            </label>
          ))}
        </div>
      </fieldset>
      <Field label="Amount (optional)" error={amountError} hint="Leave empty to let the payer choose the amount.">
        {({ id, describedBy, invalid }) => (
          <Input
            id={id}
            aria-describedby={describedBy}
            invalid={invalid}
            inputMode="decimal"
            autoComplete="off"
            value={amount}
            onChange={event => setAmount(event.target.value)}
            placeholder="0.00"
          />
        )}
      </Field>
      <Field label="What's it for? (optional)" hint="Shown to anyone with the link. Up to 140 characters.">
        {({ id, describedBy }) => (
          <Input
            id={id}
            aria-describedby={describedBy}
            value={description}
            maxLength={140}
            onChange={event => setDescription(event.target.value)}
          />
        )}
      </Field>
      <fieldset className="grid grid-cols-1 gap-2">
        <legend className="mb-1 text-sm font-medium text-ink-800">Expires after</legend>
        <div className="grid grid-cols-2 gap-2 sm:grid-cols-4">
          {EXPIRY.map(option => (
            <label
              key={option.hours}
              className={cn(
                "flex h-11 cursor-pointer items-center justify-center rounded-control text-sm font-medium transition-colors has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-brand-500",
                hours === option.hours ? "bg-brand-50 text-brand-700" : "bg-paper text-ink-700 hover:bg-paper-2",
              )}
            >
              <input
                type="radio"
                name="expiry"
                checked={hours === option.hours}
                onChange={() => setHours(option.hours)}
                className="sr-only"
              />
              {option.label}
            </label>
          ))}
        </div>
      </fieldset>
      <p className="text-sm leading-relaxed text-ink-500">
        A request is paid once, by a DeyPay customer, with an ordinary confirmed transfer. Payers see your username,
        the amount and your note. Fees and limits are those of any DeyPay transfer.
      </p>
      {error && <Notice tone="error">{error}</Notice>}
      <Button type="submit" loading={pending} className="w-full sm:w-fit">
        <HandCoins aria-hidden /> Create request
      </Button>
    </form>
  );
}

/** Copy and share the link; cancel an open request. */
export function PaymentRequestActions({ paymentRequest }: { paymentRequest: PaymentRequest }) {
  const sendBlocking = useBlockingRequest();
  const router = useRouter();
  const [url, setUrl] = React.useState<string | null>(null);
  const [copied, setCopied] = React.useState(false);
  const [pending, setPending] = React.useState(false);
  const [confirming, setConfirming] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => setUrl(paymentLinkUrl(window.location.origin, paymentRequest.path)), [paymentRequest.path]);

  async function copy() {
    if (!url) return;
    try {
      await navigator.clipboard.writeText(url);
      setCopied(true);
      setTimeout(() => setCopied(false), 2000);
    } catch {
      setError("Copy isn't available in this browser. Select the link and copy it.");
    }
  }

  async function share() {
    if (!url) return;
    const text = paymentRequest.amount
      ? `Pay me ${paymentRequest.amount} ${paymentRequest.asset} on DeyPay`
      : `Pay me in ${paymentRequest.asset} on DeyPay`;
    if (typeof navigator.share === "function") {
      try {
        await navigator.share({ title: "DeyPay payment request", text, url });
        return;
      } catch (shareError) {
        if (shareError instanceof DOMException && shareError.name === "AbortError") return;
      }
    }
    await copy();
  }

  async function cancel() {
    setPending(true);
    setError(null);
    const result = await sendBlocking<PaymentRequest>(`/api/v1/payment-links/${paymentRequest.id}/cancel`, { method: "POST" });
    setPending(false);
    setConfirming(false);
    if (!result.ok) {
      setError(paymentRequestFailure(result.code, result.status));
      return;
    }
    router.refresh();
  }

  const open = paymentRequest.status === "open";
  return (
    <div className="grid grid-cols-1 gap-4">
      {open && (
        <>
          <div className="flex min-w-0 items-center gap-2 rounded-control bg-paper px-3 py-2.5">
            <span className="min-w-0 flex-1 truncate font-mono text-[0.8125rem] text-ink-700" data-payment-link>
              {url ?? paymentRequest.path}
            </span>
            <button
              type="button"
              onClick={copy}
              aria-label={copied ? "Link copied" : "Copy link"}
              className="inline-flex size-9 shrink-0 items-center justify-center rounded-control text-ink-600 hover:bg-paper-2"
            >
              {copied ? <Check aria-hidden className="size-4 text-positive" /> : <Copy aria-hidden className="size-4" />}
            </button>
          </div>
          <div className="flex flex-wrap gap-2">
            <Button type="button" onClick={share}>
              <Share2 aria-hidden /> Share link
            </Button>
            {confirming ? (
              <>
                <Button type="button" variant="soft" onClick={() => setConfirming(false)}>
                  Keep it
                </Button>
                <Button type="button" variant="danger" loading={pending} onClick={cancel}>
                  Cancel request
                </Button>
              </>
            ) : (
              <Button type="button" variant="soft" onClick={() => setConfirming(true)}>
                <XCircle aria-hidden /> Cancel request
              </Button>
            )}
          </div>
        </>
      )}
      <span aria-live="polite" className="sr-only">
        {copied ? "Link copied to the clipboard" : ""}
      </span>
      {error && <Notice tone="error">{error}</Notice>}
      {paymentRequest.transaction_reference && (
        <Link href="/app/activity" className="w-fit text-sm font-medium text-brand-600 hover:underline">
          {`Paid by transfer ${paymentRequest.transaction_reference}`}
        </Link>
      )}
    </div>
  );
}
