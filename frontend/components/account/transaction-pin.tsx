"use client";

import { KeyRound, LockKeyhole, Mail, X } from "lucide-react";
import Link from "next/link";
import { Dialog } from "radix-ui";
import * as React from "react";
import { Section } from "@/components/account/page-header";
import { CodeInput, PinInput } from "@/components/account/pin-input";
import { AppLoader } from "@/components/brand/app-loader";
import { Button } from "@/components/ui/button";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { Notice } from "@/components/ui/notice";
import { describeFailure, request, type ApiFailure, type ApiResult } from "@/lib/api";
import type { TransactionPinStatus, WithdrawalProof } from "@/lib/contracts";
import { acceptablePin, PIN_LENGTH, pinFailure } from "@/lib/pin";

const PIN_PATH = "/api/v1/auth/transaction-pin";
/** Where the transaction PIN is managed: its own screen under Profile (DEC-057). */
export const PIN_SETTINGS = "/app/profile/transaction-pin";

type Asked = { challenge: string; resolve: (result: ApiResult<WithdrawalProof>) => void };
type Stage = "enter" | "create" | "repeat" | "locked";

const cancelled: ApiFailure = { ok: false, status: 0, code: "CANCELLED" };

/**
 * Confirms a payment with the transaction PIN (DEC-055). `confirm` opens a
 * PIN prompt and resolves with the single-use proof, with the failure the
 * flow already handles, or with code CANCELLED when the person closes it.
 * Someone without a PIN creates one right here and continues.
 */
export function usePinConfirmation() {
  const [asked, setAsked] = React.useState<Asked | null>(null);
  const confirm = React.useCallback(
    (challenge: string) => new Promise<ApiResult<WithdrawalProof>>(resolve => setAsked({ challenge, resolve })),
    [],
  );
  const finish = React.useCallback(
    (result: ApiResult<WithdrawalProof>) => {
      asked?.resolve(result);
      setAsked(null);
    },
    [asked],
  );
  const dialog = asked ? <PinPrompt key={asked.challenge} challenge={asked.challenge} onDone={finish} /> : null;
  return { confirm, dialog };
}

function PinPrompt({ challenge, onDone }: { challenge: string; onDone: (result: ApiResult<WithdrawalProof>) => void }) {
  const sendBlocking = useBlockingRequest();
  const [stage, setStage] = React.useState<Stage>("enter");
  const [pin, setPin] = React.useState("");
  const [first, setFirst] = React.useState("");
  const [error, setError] = React.useState<string | null>(null);
  const [lockedText, setLockedText] = React.useState<string | null>(null);
  const [pending, setPending] = React.useState(false);
  const input = React.useRef<HTMLInputElement>(null);

  React.useEffect(() => input.current?.focus(), [stage]);

  async function submit(value: string) {
    setPending(true);
    setError(null);
    const result = await sendBlocking<WithdrawalProof>(`/api/v1/withdrawals/authorizations/${challenge}/confirm`, {
      method: "POST",
      json: { confirm: true, pin: value },
    });
    setPending(false);
    if (result.ok) return onDone(result);
    setPin("");
    switch (result.code) {
      case "TRANSACTION_PIN_NOT_SET":
        setStage("create");
        return;
      case "TRANSACTION_PIN_LOCKED":
        setLockedText(pinFailure(result));
        setStage("locked");
        return;
      case "TRANSACTION_PIN_INCORRECT":
      case "TRANSACTION_PIN_REQUIRED":
      case "TRANSACTION_PIN_CHANGED":
        setError(pinFailure(result) ?? "Enter your PIN.");
        input.current?.focus();
        return;
    }
    // Anything else (an expired quote, a network failure) is the flow's to explain.
    onDone(result);
  }

  async function create(value: string) {
    if (value !== first) {
      setError("The PINs don't match. Try again.");
      setFirst("");
      setPin("");
      setStage("create");
      return;
    }
    setPending(true);
    setError(null);
    const created = await sendBlocking(PIN_PATH, { method: "POST", json: { pin: value } });
    setPending(false);
    if (!created.ok && created.code !== "TRANSACTION_PIN_EXISTS") {
      setError(pinFailure(created) ?? describeFailure(created, "Creating your PIN"));
      setFirst("");
      setPin("");
      setStage("create");
      return;
    }
    setStage("enter");
    await submit(value);
  }

  function entered(value: string) {
    if (pending) return;
    if (stage === "enter") return void submit(value);
    if (stage === "create") {
      if (!acceptablePin(value)) {
        setError("Avoid repeats and sequences like 1111 or 1234.");
        setPin("");
        return;
      }
      setError(null);
      setFirst(value);
      setPin("");
      setStage("repeat");
      return;
    }
    if (stage === "repeat") void create(value);
  }

  const title = stage === "create" ? "Create your PIN" : stage === "repeat" ? "Repeat your PIN" : stage === "locked" ? "PIN paused" : "Enter your PIN";
  const hint =
    stage === "create"
      ? "You'll use these 4 digits to confirm payments."
      : stage === "repeat"
        ? "Enter the same 4 digits again."
        : stage === "locked"
          ? lockedText
          : "Confirm this payment with your transaction PIN.";

  return (
    <Dialog.Root open onOpenChange={open => !open && !pending && onDone(cancelled)}>
      <Dialog.Portal>
        <Dialog.Overlay className="fixed inset-0 z-50 bg-ink-950/40 backdrop-blur-[2px] data-[state=open]:animate-fade" />
        <Dialog.Content
          onOpenAutoFocus={event => event.preventDefault()}
          className="fixed inset-x-0 bottom-0 z-50 rounded-t-[1.75rem] bg-surface px-5 pb-[max(1.5rem,env(safe-area-inset-bottom))] pt-3 shadow-pop data-[state=open]:animate-rise sm:inset-x-auto sm:bottom-auto sm:left-1/2 sm:top-1/2 sm:w-full sm:max-w-sm sm:-translate-x-1/2 sm:-translate-y-1/2 sm:rounded-feature sm:p-6"
        >
          <span aria-hidden className="mx-auto mb-3 block h-1 w-10 rounded-full bg-paper-3 sm:hidden" />
          <div className="flex items-start justify-between gap-3">
            <span className="inline-flex size-10 items-center justify-center rounded-full bg-brand-50 text-brand-600">
              <LockKeyhole aria-hidden className="size-5" />
            </span>
            <Dialog.Close
              aria-label="Cancel"
              disabled={pending}
              className="-mr-2 inline-flex size-9 items-center justify-center rounded-full text-ink-500 transition-colors hover:bg-paper hover:text-ink-900"
            >
              <X aria-hidden className="size-4" />
            </Dialog.Close>
          </div>
          <Dialog.Title className="mt-3 font-display text-lg font-semibold text-ink-950">{title}</Dialog.Title>
          <Dialog.Description className="mt-1 text-sm text-ink-500">{hint}</Dialog.Description>
          {stage === "locked" ? (
            <div className="mt-5 grid grid-cols-1 gap-2">
              <Button asChild variant="ink">
                <Link href={PIN_SETTINGS}>Reset PIN</Link>
              </Button>
              <Button type="button" variant="quiet" onClick={() => onDone(cancelled)}>
                Not now
              </Button>
            </div>
          ) : (
            <form
              className="mt-5"
              onSubmit={event => {
                event.preventDefault();
                if (pin.length === PIN_LENGTH) entered(pin);
              }}
            >
              <PinInput
                ref={input}
                label={stage === "create" ? "New PIN" : stage === "repeat" ? "Repeat PIN" : "PIN"}
                value={pin}
                onChange={value => {
                  setPin(value);
                  if (error) setError(null);
                }}
                onComplete={entered}
                invalid={Boolean(error)}
                disabled={pending}
              />
              <p aria-live="polite" className="mt-3 min-h-5 text-sm font-medium text-danger">
                {pending ? null : error}
              </p>
              {stage === "enter" && (
                <Link href={PIN_SETTINGS} className="mt-1 inline-block text-sm font-semibold text-brand-600 hover:text-brand-700">
                  Forgot PIN?
                </Link>
              )}
            </form>
          )}
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}

type Load = { state: "loading" } | { state: "error"; text: string } | { state: "ready"; status: TransactionPinStatus };
type Mode = "idle" | "change" | "reset";

/** Security › Transaction PIN: create, change, or replace a forgotten PIN with an emailed code. */
export function TransactionPinSettings() {
  const [load, setLoad] = React.useState<Load>({ state: "loading" });
  const [mode, setMode] = React.useState<Mode>("idle");
  const [notice, setNotice] = React.useState<string | null>(null);

  const refresh = React.useCallback(async () => {
    const result = await request<TransactionPinStatus>(PIN_PATH);
    if (result.ok) setLoad({ state: "ready", status: result.data });
    else if (result.status !== 401) setLoad({ state: "error", text: describeFailure(result, "Transaction PIN") });
  }, []);
  React.useEffect(() => void refresh(), [refresh]);

  const done = (text: string) => {
    setMode("idle");
    setNotice(text);
    void refresh();
  };

  return (
    <div id="transaction-pin" className="scroll-mt-24">
      <Section title="Transaction PIN" description="Needed to confirm every payment.">
        {load.state === "loading" ? (
          <AppLoader placement="inline" label="Loading your PIN settings" />
        ) : load.state === "error" ? (
          <Notice tone="error">{load.text}</Notice>
        ) : !load.status.configured ? (
          <CreatePin onDone={() => done("PIN created.")} />
        ) : mode === "change" ? (
          <ChangePin onDone={() => done("PIN changed.")} onCancel={() => setMode("idle")} onForgot={() => setMode("reset")} />
        ) : mode === "reset" ? (
          <ResetPin onDone={() => done("PIN reset.")} onCancel={() => setMode("idle")} />
        ) : (
          <div className="grid grid-cols-1 gap-4">
            <p className="flex items-center gap-2 text-sm font-medium text-ink-800">
              <KeyRound aria-hidden className="size-4 text-positive" /> PIN is set
              {load.status.locked_until && <span className="font-normal text-caution">· paused for now</span>}
            </p>
            <div className="flex flex-wrap gap-2">
              <Button type="button" variant="ink" onClick={() => {
                  setNotice(null);
                  setMode("change");
                }}>
                Change PIN
              </Button>
              <Button type="button" variant="quiet" onClick={() => {
                  setNotice(null);
                  setMode("reset");
                }}>
                Forgot PIN?
              </Button>
            </div>
          </div>
        )}
        {notice && mode === "idle" && (
          <Notice tone="success" className="mt-4">
            {notice}
          </Notice>
        )}
      </Section>
    </div>
  );
}

/** Two entries of a new PIN; `onPin` receives it once both match and it is acceptable. */
function NewPin({ onPin, pending, label = "New PIN" }: { onPin: (pin: string) => void; pending: boolean; label?: string }) {
  const [pin, setPin] = React.useState("");
  const [repeat, setRepeat] = React.useState("");
  const [error, setError] = React.useState<string | null>(null);
  const repeatInput = React.useRef<HTMLInputElement>(null);
  const ready = pin.length === PIN_LENGTH && repeat.length === PIN_LENGTH && !pending;

  function check(value = repeat) {
    if (!acceptablePin(pin)) return setError("Avoid repeats and sequences like 1111 or 1234.");
    if (value !== pin) return setError("The PINs don't match.");
    setError(null);
    onPin(pin);
  }

  return (
    <div className="grid max-w-xs grid-cols-1 gap-4">
      <div className="grid grid-cols-1 gap-2">
        <span className="text-sm font-medium text-ink-800">{label}</span>
        <PinInput label={label} value={pin} onChange={setPin} onComplete={() => repeatInput.current?.focus()} disabled={pending} />
      </div>
      <div className="grid grid-cols-1 gap-2">
        <span className="text-sm font-medium text-ink-800">Repeat PIN</span>
        <PinInput ref={repeatInput} label="Repeat PIN" value={repeat} onChange={setRepeat} onComplete={check} invalid={Boolean(error)} disabled={pending} />
      </div>
      {error && <p className="text-sm font-medium text-danger">{error}</p>}
      <div>
        <Button type="button" variant="ink" loading={pending} disabled={!ready} onClick={() => check()}>
          Save PIN
        </Button>
      </div>
    </div>
  );
}

function CreatePin({ onDone }: { onDone: () => void }) {
  const sendBlocking = useBlockingRequest();
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  async function save(pin: string) {
    setPending(true);
    setError(null);
    const result = await sendBlocking(PIN_PATH, { method: "POST", json: { pin } });
    setPending(false);
    if (result.ok) return onDone();
    setError(pinFailure(result) ?? describeFailure(result, "Creating your PIN"));
  }
  return (
    <div className="grid grid-cols-1 gap-4">
      <NewPin onPin={save} pending={pending} label="Choose a 4-digit PIN" />
      {error && <Notice tone="error">{error}</Notice>}
    </div>
  );
}

function ChangePin({ onDone, onCancel, onForgot }: { onDone: () => void; onCancel: () => void; onForgot: () => void }) {
  const sendBlocking = useBlockingRequest();
  const [current, setCurrent] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  async function save(pin: string) {
    setPending(true);
    setError(null);
    const result = await sendBlocking(PIN_PATH, { method: "POST", json: { current_pin: current, pin } });
    setPending(false);
    if (result.ok) return onDone();
    if (result.code === "TRANSACTION_PIN_INCORRECT") setCurrent("");
    setError(pinFailure(result) ?? describeFailure(result, "Changing your PIN"));
  }
  return (
    <div className="grid grid-cols-1 gap-4">
      <div className="grid max-w-xs grid-cols-1 gap-2">
        <span className="text-sm font-medium text-ink-800">Current PIN</span>
        <PinInput label="Current PIN" value={current} onChange={setCurrent} disabled={pending} autoFocus />
      </div>
      {current.length === PIN_LENGTH && <NewPin onPin={save} pending={pending} />}
      {error && <Notice tone="error">{error}</Notice>}
      <div className="flex flex-wrap gap-x-4 gap-y-2 text-sm font-semibold">
        <button type="button" className="text-brand-600 hover:text-brand-700" onClick={onForgot}>
          Forgot PIN?
        </button>
        <button type="button" className="text-ink-500 hover:text-ink-800" onClick={onCancel}>
          Cancel
        </button>
      </div>
    </div>
  );
}

/** POST …/reset emails a 6-digit code; POST …/reset/confirm sets the new PIN with it. */
function ResetPin({ onDone, onCancel }: { onDone: () => void; onCancel: () => void }) {
  const sendBlocking = useBlockingRequest();
  const [sent, setSent] = React.useState(false);
  const [code, setCode] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  async function send() {
    setPending(true);
    setError(null);
    const result = await sendBlocking(`${PIN_PATH}/reset`, { method: "POST", json: {} });
    setPending(false);
    if (result.ok || result.status === 429) {
      // A code sent moments ago is still valid; keep going with it.
      setSent(true);
      if (!result.ok) setError("A code was sent recently. Check your email.");
      return;
    }
    setError(pinFailure(result) ?? describeFailure(result, "PIN reset"));
  }

  async function save(pin: string) {
    setPending(true);
    setError(null);
    const result = await sendBlocking(`${PIN_PATH}/reset/confirm`, { method: "POST", json: { code, pin } });
    setPending(false);
    if (result.ok) return onDone();
    if (result.code === "TRANSACTION_PIN_CODE_INCORRECT" || result.code === "TRANSACTION_PIN_CODE_EXPIRED") setCode("");
    setError(pinFailure(result) ?? describeFailure(result, "PIN reset"));
  }

  return (
    <div className="grid grid-cols-1 gap-4">
      {!sent ? (
        <>
          <p className="text-sm text-ink-600">We&apos;ll email you a 6-digit code.</p>
          <div className="flex flex-wrap gap-2">
            <Button type="button" variant="ink" loading={pending} onClick={send}>
              <Mail aria-hidden /> Email me a code
            </Button>
            <Button type="button" variant="quiet" disabled={pending} onClick={onCancel}>
              Cancel
            </Button>
          </div>
        </>
      ) : (
        <>
          <div className="grid max-w-sm grid-cols-1 gap-2">
            <span className="text-sm font-medium text-ink-800">Code from your email</span>
            <CodeInput label="Code from your email" value={code} onChange={setCode} disabled={pending} autoFocus />
          </div>
          {code.length === 6 && <NewPin onPin={save} pending={pending} />}
          <div className="flex flex-wrap gap-x-4 gap-y-2 text-sm font-semibold">
            <button type="button" className="text-brand-600 hover:text-brand-700 disabled:opacity-60" disabled={pending} onClick={send}>
              Send a new code
            </button>
            <button type="button" className="text-ink-500 hover:text-ink-800" onClick={onCancel}>
              Cancel
            </button>
          </div>
        </>
      )}
      {error && <Notice tone="error">{error}</Notice>}
    </div>
  );
}
