"use client";

import { ArrowDown, ArrowUp, Clock, RefreshCw } from "lucide-react";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { Spinner } from "@/components/ui/spinner";
import { TokenIcon } from "@/components/ui/token-icon";
import { request, type ApiFailure } from "@/lib/api";
import type { PaymentKind, PaymentQuote } from "@/lib/contracts";
import {
  ACTIVE_WINDOW_MS,
  AUTO_REFRESH_LIMIT,
  clock,
  groupDigits,
  MIN_QUOTE_GAP_MS,
  otherSide,
  QUOTE_DEBOUNCE_MS,
  quotableAmount,
  quoteDeadline,
  quoteProblem,
  requestKey,
  retryDelay,
  secondsUntil,
  trimAmount,
  typedAmount,
  type QuoteSide,
} from "@/lib/live-quote";
import { feeRate, paymentEndpoints, paymentFailure } from "@/lib/payments";
import { cn } from "@/lib/utils";

// One live quote for every conversion flow (DEC-057). The most recently
// edited field decides the direction; the other field is filled only from
// the server's quote. Typing is debounced, a newer request cancels an older
// one, an answer for an earlier request is ignored, an identical valid quote
// is reused, and the countdown never makes a request. An expired quote is
// refreshed only while the customer is active and the page is visible.

export type LiveQuoteSides = {
  /** The currency or asset of each field, e.g. NGN and USDC. */
  source: { currency: string; decimals: number; label: string };
  destination: { currency: string; decimals: number; label: string };
};

type Status = "idle" | "waiting" | "loading" | "ready" | "expired" | "error";

export type LiveQuote = {
  values: Record<QuoteSide, string>;
  edited: QuoteSide;
  status: Status;
  quote: PaymentQuote | null;
  /** Seconds left on the current quote, from the server's expiry. */
  left: number | null;
  problem: string | null;
  failure: ApiFailure | null;
  edit: (side: QuoteSide, raw: string) => void;
  /** Ask again now, with the same amount (after an error or expiry). */
  refresh: () => Promise<PaymentQuote | null>;
  /** True while the shown quote can be used. */
  usable: boolean;
};

export type LiveQuoteOptions = {
  kind: PaymentKind;
  sides: LiveQuoteSides;
  /** The quote request for an amount entered on `side`, or null while the route or payee isn't ready (the amount is kept). */
  body: (side: QuoteSide, amount: string) => Record<string, string> | null;
  /** Changes whenever the asset, network or payee changes: the quote is dropped. */
  routeKey: string;
  /** A customer-side check (minimum, balance) that stops a request, or null. */
  check?: (side: QuoteSide, amount: string) => string | null;
  /** While false (the customer is reviewing), an expired quote isn't refreshed by itself. */
  autoRefresh: boolean;
  /** The side the customer types in first (Pay defaults to the naira amount). */
  initialSide?: QuoteSide;
};

function legAmount(quote: PaymentQuote, side: QuoteSide): string {
  return trimAmount(side === "source" ? quote.terms.source.amount : quote.terms.destination.amount);
}

export function useLiveQuote({ kind, sides, body, routeKey, check, autoRefresh, initialSide }: LiveQuoteOptions): LiveQuote {
  const [values, setValues] = React.useState<Record<QuoteSide, string>>({ source: "", destination: "" });
  const [edited, setEdited] = React.useState<QuoteSide>(initialSide ?? "source");
  const [status, setStatus] = React.useState<Status>("idle");
  const [quote, setQuote] = React.useState<PaymentQuote | null>(null);
  const [deadline, setDeadline] = React.useState<number | null>(null);
  const [now, setNow] = React.useState(() => Date.now());
  const [problem, setProblem] = React.useState<string | null>(null);
  const [failure, setFailure] = React.useState<ApiFailure | null>(null);

  const sequence = React.useRef(0);
  const controller = React.useRef<AbortController | null>(null);
  const timer = React.useRef<number | undefined>(undefined);
  const lastSent = React.useRef(0);
  const lastKey = React.useRef<string | null>(null);
  const lastBody = React.useRef<{ side: QuoteSide; body: Record<string, string> } | null>(null);
  const lastActive = React.useRef(Date.now());
  const refreshes = React.useRef(0);
  const bodyRef = React.useRef(body);
  const checkRef = React.useRef(check);
  bodyRef.current = body;
  checkRef.current = check;

  const deadlineRef = React.useRef<number | null>(null);
  deadlineRef.current = deadline;

  const clearTimer = React.useCallback(() => {
    if (timer.current !== undefined) window.clearTimeout(timer.current);
    timer.current = undefined;
  }, []);

  const send = React.useCallback(
    async (side: QuoteSide, payload: Record<string, string>, attempt = 0): Promise<PaymentQuote | null> => {
      clearTimer();
      controller.current?.abort();
      const abort = new AbortController();
      controller.current = abort;
      const mine = ++sequence.current;
      lastSent.current = Date.now();
      lastBody.current = { side, body: payload };
      setStatus("loading");
      setProblem(null);
      setFailure(null);
      let result;
      try {
        result = await request<PaymentQuote>(paymentEndpoints[kind].quote, {
          method: "POST",
          json: payload,
          signal: abort.signal,
        });
      } catch {
        return null; // cancelled by a newer request or by leaving the page
      }
      if (mine !== sequence.current) return null; // an older answer
      if (result.ok) {
        const receivedAt = Date.now();
        lastKey.current = requestKey(kind, payload);
        setQuote(result.data);
        setDeadline(quoteDeadline(result.data, receivedAt));
        setNow(receivedAt);
        setValues(current => ({ ...current, [otherSide(side)]: legAmount(result.data, otherSide(side)) }));
        setStatus("ready");
        return result.data;
      }
      const wait = retryDelay(result.code, attempt, result.retryAfter);
      setQuote(null);
      setDeadline(null);
      lastKey.current = null;
      setFailure(result);
      setProblem(quoteMessage(result));
      if (wait !== null && document.visibilityState === "visible") {
        setStatus("waiting");
        timer.current = window.setTimeout(() => void send(side, payload, attempt + 1), wait);
      } else {
        setStatus("error");
      }
      return null;
    },
    [kind, clearTimer],
  );

  // The edited amount, debounced, becomes a request; the route invalidates.
  const typed = values[edited];
  React.useEffect(() => {
    clearTimer();
    const amount = quotableAmount(typed, sides[edited].decimals);
    if (!amount) {
      controller.current?.abort();
      sequence.current++;
      setQuote(null);
      setDeadline(null);
      lastKey.current = null;
      setStatus("idle");
      setProblem(null);
      setFailure(null);
      setValues(current => (current[otherSide(edited)] ? { ...current, [otherSide(edited)]: "" } : current));
      return;
    }
    const issue = checkRef.current?.(edited, amount) ?? null;
    if (issue) {
      controller.current?.abort();
      sequence.current++;
      setQuote(null);
      setDeadline(null);
      lastKey.current = null;
      setStatus("error");
      setFailure(null);
      setProblem(issue);
      return;
    }
    const payload = bodyRef.current(edited, amount);
    if (!payload) {
      // Not quotable yet (no route or no recipient): the amount is kept, and
      // no earlier quote stays on screen as if it applied.
      controller.current?.abort();
      sequence.current++;
      setQuote(null);
      setDeadline(null);
      lastKey.current = null;
      setStatus("idle");
      setProblem(null);
      setFailure(null);
      setValues(current => (current[otherSide(edited)] ? { ...current, [otherSide(edited)]: "" } : current));
      return;
    }
    // The same request as the quote on screen, still valid: keep it.
    if (lastKey.current === requestKey(kind, payload) && deadlineRef.current && deadlineRef.current - Date.now() > 5000) {
      return;
    }
    setStatus("waiting");
    const gap = Math.max(0, MIN_QUOTE_GAP_MS - (Date.now() - lastSent.current));
    timer.current = window.setTimeout(() => void send(edited, payload), Math.max(QUOTE_DEBOUNCE_MS, gap));
    return clearTimer;
    // eslint-disable-next-line react-hooks/exhaustive-deps -- `sides` decimals follow routeKey
  }, [typed, edited, routeKey, kind, send, clearTimer]);

  // The countdown: one render a second while a quote is shown, no requests.
  React.useEffect(() => {
    if (deadline === null) return;
    const tick = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(tick);
  }, [deadline]);

  const left = secondsUntil(deadline, now);

  // Expiry: mark it, then refresh only for an active customer on a visible page.
  React.useEffect(() => {
    if (status !== "ready" || left !== 0) return;
    setStatus("expired");
    const recent = Date.now() - lastActive.current < ACTIVE_WINDOW_MS;
    if (
      autoRefresh &&
      recent &&
      document.visibilityState === "visible" &&
      refreshes.current < AUTO_REFRESH_LIMIT &&
      lastBody.current
    ) {
      refreshes.current++;
      void send(lastBody.current.side, lastBody.current.body);
    }
  }, [status, left, autoRefresh, send]);

  // Activity and visibility: a return to the page recounts at once, and an
  // expired quote is asked for again once, never in the background.
  React.useEffect(() => {
    const active = () => {
      lastActive.current = Date.now();
    };
    const visible = () => {
      if (document.visibilityState !== "visible") return;
      setNow(Date.now());
    };
    window.addEventListener("pointerdown", active, { passive: true });
    window.addEventListener("keydown", active);
    document.addEventListener("visibilitychange", visible);
    return () => {
      window.removeEventListener("pointerdown", active);
      window.removeEventListener("keydown", active);
      document.removeEventListener("visibilitychange", visible);
    };
  }, []);

  // Leaving the page stops everything.
  const stopAll = React.useCallback(() => {
    clearTimer();
    controller.current?.abort();
    sequence.current++;
  }, [clearTimer]);
  React.useEffect(() => stopAll, [stopAll]);

  const edit = React.useCallback(
    (side: QuoteSide, raw: string) => {
      lastActive.current = Date.now();
      refreshes.current = 0;
      const next = typedAmount(raw, sides[side].decimals);
      setEdited(side);
      setValues(current => (current[side] === next && side === edited ? current : { ...current, [side]: next }));
    },
    [sides, edited],
  );

  const refresh = React.useCallback(async () => {
    lastActive.current = Date.now();
    refreshes.current = 0;
    const last = lastBody.current;
    if (!last) return null;
    return send(last.side, last.body);
  }, [send]);

  return {
    values,
    edited,
    status,
    quote,
    left,
    problem,
    failure,
    edit,
    refresh,
    usable: status === "ready" && quote !== null && (left ?? 0) > 0,
  };
}

/** Customer wording for a failed quote: specific, short, actionable. */
export function quoteMessage(result: ApiFailure): string {
  switch (quoteProblem(result.code)) {
    case "rate_limited":
      return "Lots of requests right now. We'll try again in a few seconds.";
    case "timeout":
      return "Our payment partner didn't send a rate in time.";
    case "network":
      return "We couldn't reach DeyPay. Check your connection.";
    case "unavailable":
      return "Our payment partner isn't available right now. Try again in a few minutes.";
    case "no_rate":
      return "Rates aren't available for this payment right now. We'll try again in a minute.";
    case "not_permitted":
      return "This service is paused right now. Your balance is safe.";
    case "declined":
      return "This amount can't be priced right now. Try a different amount.";
    case "band":
      if (result.limitUsd) {
        return result.code === "BELOW_PROVIDER_MINIMUM"
          ? `The minimum for this payment is $${result.limitUsd}. Try a larger amount.`
          : `The maximum for this payment is $${result.limitUsd}. Try a smaller amount.`;
      }
      return paymentFailure(result.code, result.status);
    default:
      return paymentFailure(result.code, result.status);
  }
}

export function AmountBox({
  label,
  side,
  live,
  currency,
  computing,
  disabled,
  readOnlyHint,
}: {
  label: string;
  side: QuoteSide;
  live: LiveQuote;
  currency: string;
  computing: boolean;
  disabled?: boolean;
  readOnlyHint?: string;
}) {
  const id = React.useId();
  const value = live.values[side];
  const shown = live.edited === side ? value : value ? groupDigits(value) : "";
  return (
    <div
      className={cn(
        "rounded-panel bg-paper px-4 pb-3.5 pt-3 transition-[box-shadow] duration-200 focus-within:shadow-[inset_0_0_0_2px_var(--color-brand-500)]",
      )}
    >
      <div className="flex items-center justify-between gap-3">
        <label htmlFor={id} className="text-xs font-medium text-ink-500">
          {label}
        </label>
        {computing && (
          <span className="inline-flex items-center gap-1.5 text-xs text-ink-500" aria-hidden>
            <Spinner /> Updating
          </span>
        )}
      </div>
      <div className="mt-1 flex min-w-0 items-center gap-3">
        <input
          id={id}
          inputMode="decimal"
          autoComplete="off"
          enterKeyHint="done"
          placeholder="0"
          aria-describedby={readOnlyHint ? `${id}-hint` : undefined}
          value={shown}
          disabled={disabled}
          onChange={event => live.edit(side, event.target.value)}
          className={cn(
            "min-w-0 flex-1 bg-transparent text-[1.625rem] font-semibold leading-tight tracking-tight text-ink-950 tabular-nums outline-none placeholder:text-ink-300 disabled:text-ink-500",
            computing && "text-ink-400",
          )}
          data-testid={`quote-${side}`}
        />
        <span className="inline-flex shrink-0 items-center gap-2 rounded-full bg-surface py-1.5 pl-1.5 pr-3 text-sm font-semibold text-ink-900">
          <TokenIcon asset={currency} className="size-6" />
          {currency}
        </span>
      </div>
      {readOnlyHint && (
        <p id={`${id}-hint`} className="mt-1 text-xs text-ink-500">
          {readOnlyHint}
        </p>
      )}
    </div>
  );
}

/** The compact countdown: "Rate expires in 00:24". */
export function QuoteCountdown({ left, expired }: { left: number | null; expired: boolean }) {
  if (left === null && !expired) return null;
  const urgent = !expired && left !== null && left <= 15;
  return (
    <span
      className={cn(
        "inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-xs font-semibold tabular-nums",
        expired ? "bg-danger-soft text-danger" : urgent ? "bg-caution-soft text-caution" : "bg-paper-2 text-ink-600",
      )}
      role="timer"
      aria-live={expired || urgent ? "polite" : "off"}
      data-testid="quote-countdown"
    >
      <Clock aria-hidden className="size-3.5" />
      {expired || left === 0 ? "Rate expired" : `Rate expires in ${clock(left ?? 0)}`}
    </span>
  );
}

/** The two-field live quote with its rate, fee and countdown. */
export function LiveQuotePanel({
  live,
  sides,
  hint,
  disabled,
  primary = "source",
}: {
  live: LiveQuote;
  sides: LiveQuoteSides;
  hint?: string;
  disabled?: boolean;
  /** Which amount comes first: Pay puts the naira the recipient gets on top. */
  primary?: QuoteSide;
}) {
  const busy = live.status === "loading" || live.status === "waiting";
  const other = otherSide(live.edited);
  const quote = live.quote;
  const expired = live.status === "expired" || (quote !== null && live.left === 0);
  return (
    <div className="grid grid-cols-1 gap-3">
      <div className="relative grid grid-cols-1 gap-1.5">
        {(primary === "destination" ? (["destination", "source"] as const) : (["source", "destination"] as const)).map(
          (side, index) => (
            <React.Fragment key={side}>
              {index === 1 && (
                <span
                  aria-hidden
                  className="absolute left-1/2 top-1/2 z-10 inline-flex size-8 -translate-x-1/2 -translate-y-1/2 items-center justify-center rounded-full bg-surface text-ink-500 shadow-soft"
                >
                  {primary === "destination" ? <ArrowUp className="size-4" /> : <ArrowDown className="size-4" />}
                </span>
              )}
              <AmountBox
                label={sides[side].label}
                side={side}
                live={live}
                currency={sides[side].currency}
                computing={busy && other === side && !!live.values[live.edited]}
                disabled={disabled}
                readOnlyHint={side === "destination" ? hint : undefined}
              />
            </React.Fragment>
          ),
        )}
      </div>
      <div className="flex min-h-7 flex-wrap items-center justify-between gap-x-3 gap-y-2 text-sm" aria-live="polite">
        {quote && !busy ? (
          <>
            <span className="min-w-0 text-ink-600">
              <span className="tabular-nums">
                1 {rateBase(quote)} = {groupDigits(trimAmount(quote.terms.rate))} {rateQuote(quote)}
              </span>
              {quote.terms.fee.rate_bps > 0 && quote.terms.fee.amount ? (
                <span className="text-ink-500">
                  {" "}
                  · Fee {trimAmount(quote.terms.fee.amount)} {quote.terms.fee.currency} ({feeRate(quote.terms.fee.rate_bps)})
                </span>
              ) : (
                <span className="text-ink-500"> · No DeyPay fee</span>
              )}
            </span>
            <QuoteCountdown left={live.left} expired={expired} />
          </>
        ) : busy && live.values[live.edited] ? (
          <span className="text-ink-500">Getting the latest rate…</span>
        ) : null}
      </div>
      {live.problem && (
        <div
          role={live.status === "error" ? "alert" : "status"}
          className={cn(
            "flex flex-wrap items-center justify-between gap-2 rounded-[0.9rem] px-3.5 py-2.5 text-sm",
            live.status === "waiting" ? "bg-paper-2 text-ink-700" : "bg-danger-soft text-danger",
          )}
        >
          <span className="min-w-0">{live.problem}</span>
          {live.status === "error" && live.failure && (
            <Button type="button" size="sm" variant="ghost" onClick={() => void live.refresh()} className="-my-1 text-current">
              <RefreshCw aria-hidden /> Try again
            </Button>
          )}
        </div>
      )}
      {expired && live.status === "expired" && (
        <div className="flex flex-wrap items-center justify-between gap-2 rounded-[0.9rem] bg-paper-2 px-3.5 py-2.5 text-sm text-ink-700">
          <span>This rate has expired.</span>
          <Button type="button" size="sm" variant="ghost" onClick={() => void live.refresh()} className="-my-1">
            <RefreshCw aria-hidden /> Refresh rate
          </Button>
        </div>
      )}
    </div>
  );
}

/** The asset the rate is quoted per: one stablecoin. */
function rateBase(quote: PaymentQuote): string {
  const { source, destination } = quote.terms;
  return source.currency === "NGN" ? destination.currency : source.currency;
}

function rateQuote(quote: PaymentQuote): string {
  const { source, destination } = quote.terms;
  return source.currency === "NGN" ? source.currency : destination.currency;
}
