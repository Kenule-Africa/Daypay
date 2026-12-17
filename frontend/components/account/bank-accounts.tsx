"use client";

import { BadgeCheck, Check, ChevronDown, Landmark, Pencil, Plus, Search, Trash2, X } from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { Dialog } from "radix-ui";
import * as React from "react";
import { AppLoader } from "@/components/brand/app-loader";
import { Button } from "@/components/ui/button";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { BankLogo } from "@/components/ui/bank-logo";
import { Field, Input, inputClass } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { PasteButton, usePasteDigits } from "@/components/account/paste-digits";
import { Spinner } from "@/components/ui/spinner";
import { request, type ApiFailure } from "@/lib/api";
import type { Bank, Beneficiary, VerifiedAccount } from "@/lib/contracts";
import { accountLookupKey, beneficiaryLabel, matchesBeneficiary, paymentFailure, validAccountNumber } from "@/lib/payments";
import { cn } from "@/lib/utils";

const failure = (result: ApiFailure) => paymentFailure(result.code, result.status);
const MAX_LABEL = 64;
const SHOWN_BANKS = 60;

/**
 * The bank field: a button showing the chosen bank, opening a searchable list in a sheet. Picking a
 * bank closes the list at once and moves on to the account number. The provider's directory
 * decides what is listed.
 */
function BankPicker({
  banks,
  value,
  onChange,
  invalid,
  openFirst,
  onPicked,
}: {
  banks: Bank[];
  value: string;
  onChange: (code: string) => void;
  /** Called once the list has closed after a pick, so focus can move on. */
  onPicked?: () => void;
  invalid: boolean;
  /** Open the list straight away, when the customer has just asked to add an account. */
  openFirst: boolean;
}) {
  const [open, setOpen] = React.useState(openFirst && !value);
  const [filter, setFilter] = React.useState("");
  const term = filter.trim().toLowerCase();
  const matches = term ? banks.filter(bank => bank.name.toLowerCase().includes(term)) : banks;
  const shown = matches.slice(0, SHOWN_BANKS);
  const chosen = banks.find(bank => bank.code === value);
  const id = React.useId();
  const picked = React.useRef(false);
  return (
    <Dialog.Root
      open={open}
      onOpenChange={next => {
        setOpen(next);
        if (!next) setFilter("");
      }}
    >
      <div className="flex flex-col gap-2">
        <span id={`${id}-label`} className="text-sm font-medium text-ink-800">
          Bank
        </span>
        <Dialog.Trigger asChild>
          <button
            type="button"
            aria-labelledby={`${id}-label ${id}-value`}
            aria-describedby={invalid ? `${id}-error` : undefined}
            className={cn(inputClass, "flex items-center gap-3 px-3 text-left", invalid && "shadow-[inset_0_0_0_2px_var(--color-danger)]")}
          >
            {chosen ? (
              <BankLogo code={chosen.code} name={chosen.name} className="size-8" />
            ) : (
              <span className="inline-flex size-8 shrink-0 items-center justify-center rounded-[30%] bg-paper-2 text-ink-500">
                <Landmark aria-hidden className="size-4" />
              </span>
            )}
            <span id={`${id}-value`} className={cn("min-w-0 flex-1 truncate", chosen ? "font-medium text-ink-950" : "text-ink-400")}>
              {chosen ? chosen.name : "Choose your bank"}
            </span>
            <ChevronDown aria-hidden className="size-4 shrink-0 text-ink-400" />
          </button>
        </Dialog.Trigger>
        {invalid && (
          <p id={`${id}-error`} className="animate-fade text-sm font-medium text-danger">
            Choose the bank.
          </p>
        )}
      </div>
      <Dialog.Portal>
        <Dialog.Overlay className="fixed inset-0 z-50 bg-ink-950/40 backdrop-blur-[2px] data-[state=open]:animate-fade" />
        <Dialog.Content
          onCloseAutoFocus={event => {
            if (!picked.current) return;
            picked.current = false;
            event.preventDefault();
            onPicked?.();
          }}
          className="fixed inset-x-0 bottom-0 z-50 flex max-h-[85dvh] flex-col rounded-t-[1.75rem] bg-surface px-3 pb-[max(1rem,env(safe-area-inset-bottom))] pt-3 shadow-pop data-[state=open]:animate-rise sm:inset-x-auto sm:bottom-auto sm:left-1/2 sm:top-1/2 sm:max-h-[min(36rem,85dvh)] sm:w-full sm:max-w-md sm:-translate-x-1/2 sm:-translate-y-1/2 sm:rounded-feature sm:p-4">
          <span aria-hidden className="mx-auto mb-3 block h-1 w-10 shrink-0 rounded-full bg-paper-3 sm:hidden" />
          <div className="flex items-center justify-between gap-3 px-1 pb-3">
            <Dialog.Title className="font-display text-lg font-semibold text-ink-950">Choose your bank</Dialog.Title>
            <Dialog.Close
              aria-label="Close"
              className="inline-flex size-9 shrink-0 items-center justify-center rounded-full text-ink-500 transition-colors hover:bg-paper hover:text-ink-900"
            >
              <X aria-hidden className="size-4" />
            </Dialog.Close>
          </div>
          <Dialog.Description className="sr-only">Search the list, then pick your bank.</Dialog.Description>
          <div className="relative shrink-0 px-1">
            <Search aria-hidden className="pointer-events-none absolute left-4 top-1/2 size-4 -translate-y-1/2 text-ink-400" />
            <Input
              aria-label="Search banks"
              autoComplete="off"
              placeholder="Search banks"
              value={filter}
              onChange={e => setFilter(e.target.value)}
              className="pl-10"
            />
          </div>
          <div role="radiogroup" aria-label="Banks" className="mt-2 grid min-h-0 flex-1 content-start gap-0.5 overflow-y-auto overscroll-contain p-1">
            {shown.length === 0 ? (
              <p className="p-3 text-sm text-ink-500">No bank matches “{filter.trim()}”.</p>
            ) : (
              shown.map(bank => (
                <button
                  key={bank.code}
                  type="button"
                  role="radio"
                  aria-checked={bank.code === value}
                  onClick={() => {
                    onChange(bank.code);
                    picked.current = true;
                    setOpen(false);
                    setFilter("");
                  }}
                  className={cn(
                    "flex min-h-12 items-center gap-3 rounded-control px-2.5 py-1.5 text-left text-sm transition-colors",
                    bank.code === value ? "bg-brand-50 font-semibold text-ink-950" : "text-ink-800 hover:bg-paper",
                  )}
                >
                  <BankLogo code={bank.code} name={bank.name} className="size-8" />
                  <span className="min-w-0 flex-1 truncate">{bank.name}</span>
                  {bank.code === value && <Check aria-hidden className="size-4 shrink-0 text-brand-600" />}
                </button>
              ))
            )}
            {matches.length > shown.length && (
              <p className="px-3 py-2 text-xs text-ink-500">Keep typing to narrow {matches.length} banks.</p>
            )}
          </div>
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}

type Lookup =
  | { state: "idle" }
  | { state: "checking"; key: string }
  | { state: "verified"; key: string; account: VerifiedAccount }
  | { state: "failed"; key: string; message: string };

/**
 * Verify a Nigerian bank account with DeyPay's payment partner, then save it.
 * The lookup runs by itself once a bank and a 10-digit number are entered; a
 * change to either starts a new lookup and discards any answer still on its
 * way. Only the verified holder name is shown, and it can't be edited. Lookups
 * are limited per customer to prevent account enumeration, so a number already
 * verified in this form is never looked up twice.
 */
export function AddAccount({
  onSaved,
  onCancel,
  openFirst,
  offerSave = false,
}: {
  /** `keep` is false when the customer chose not to save the account (offered on Pay only). */
  onSaved: (item: Beneficiary, keep: boolean) => void;
  onCancel?: () => void;
  openFirst: boolean;
  /** Pay offers to use a verified account once, without keeping it in the saved list. */
  offerSave?: boolean;
}) {
  const sendBlocking = useBlockingRequest();
  const [banks, setBanks] = React.useState<Bank[] | null>(null);
  const [banksError, setBanksError] = React.useState<string | null>(null);
  const [bankCode, setBankCode] = React.useState("");
  const [number, setNumber] = React.useState("");
  // A copied account number fills the field: on paste, via Paste, or on return to the app.
  const pasteNumber = usePasteDigits(10, number, setNumber);
  const [lookup, setLookup] = React.useState<Lookup>({ state: "idle" });
  const [attempt, setAttempt] = React.useState(0);
  const [holder, setHolder] = React.useState<"individual" | "business">("individual");
  const [label, setLabel] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [touched, setTouched] = React.useState(false);
  const [keep, setKeep] = React.useState(true);
  const verified = React.useRef(new Map<string, VerifiedAccount>());
  const numberInput = React.useRef<HTMLInputElement>(null);

  const loadBanks = React.useCallback(async () => {
    setBanksError(null);
    const result = await request<Bank[]>("/api/v1/banks?country=NG");
    if (result.ok && Array.isArray(result.data)) setBanks(result.data);
    else setBanksError(result.ok ? paymentFailure("UNKNOWN", 500) : failure(result));
  }, []);

  React.useEffect(() => {
    void loadBanks();
  }, [loadBanks]);

  const key = accountLookupKey(bankCode, number);
  React.useEffect(() => {
    if (!key) {
      setLookup({ state: "idle" });
      return;
    }
    const known = verified.current.get(key);
    if (known) {
      setLookup({ state: "verified", key, account: known });
      return;
    }
    const controller = new AbortController();
    setLookup({ state: "checking", key });
    const [code, account] = key.split(":");
    request<VerifiedAccount>("/api/v1/banks/resolve-account", {
      method: "POST",
      json: { bank_code: code, account_number: account },
      signal: controller.signal,
    })
      .then(result => {
        if (controller.signal.aborted) return;
        if (result.ok) {
          verified.current.set(key, result.data);
          setLookup({ state: "verified", key, account: result.data });
        } else {
          setLookup({ state: "failed", key, message: failure(result) });
        }
      })
      .catch(() => undefined);
    return () => controller.abort();
  }, [key, attempt]);

  const account = lookup.state === "verified" && lookup.key === key ? lookup.account : null;

  async function save(event: React.FormEvent) {
    event.preventDefault();
    setTouched(true);
    if (!account) return;
    setError(null);
    setPending(true);
    const trimmed = label.trim();
    const result = await sendBlocking<Beneficiary>("/api/v1/beneficiaries", {
      method: "POST",
      json: {
        type: "bank",
        lookup_id: account.lookup_id,
        holder_type: holder,
        ...(trimmed ? { display_label: trimmed } : {}),
        // The server records the choice: an account not kept is never listed as saved.
        ...(offerSave ? { save: keep } : {}),
      },
    });
    setPending(false);
    if (!result.ok) return setError(failure(result));
    onSaved(result.data, result.data.saved !== false);
  }

  return (
    <form onSubmit={save} noValidate className="grid grid-cols-1 gap-5">
      {banksError ? (
        <Notice tone="error">
          {banksError}{" "}
          <button type="button" className="font-medium underline" onClick={() => void loadBanks()}>
            Try again
          </button>
        </Notice>
      ) : !banks ? (
        <AppLoader placement="inline" label="Loading banks" />
      ) : (
        <BankPicker
          banks={banks}
          value={bankCode}
          onChange={setBankCode}
          onPicked={() => numberInput.current?.focus()}
          invalid={touched && !bankCode}
          openFirst={openFirst}
        />
      )}
      <Field
        label="Account number"
        error={touched && bankCode && !validAccountNumber(number) ? "Enter the 10-digit account number." : undefined}
      >
        {({ id, describedBy, invalid }) => (
          <div className="relative">
            <Input
              ref={numberInput}
              id={id}
              aria-describedby={describedBy}
              invalid={invalid}
              inputMode="numeric"
              placeholder="10 digits"
              className="pr-24 tabular-nums tracking-wide"
              autoComplete="off"
              value={number}
              onPaste={pasteNumber}
              onChange={e => setNumber(e.target.value.replace(/\D/g, "").slice(0, 10))}
            />
            {!number && (
              <span className="absolute inset-y-0 right-2 flex items-center">
                <PasteButton length={10} onDigits={setNumber} />
              </span>
            )}
          </div>
        )}
      </Field>
      <div aria-live="polite" className="empty:hidden">
        {lookup.state === "checking" && lookup.key === key && (
          <p className="flex items-center gap-2 rounded-panel bg-paper p-4 text-sm text-ink-600" data-testid="lookup-checking">
            <Spinner /> Confirming the account name with the bank…
          </p>
        )}
        {account && (
          <div key={lookup.state === "verified" ? lookup.key : "known"} className="flex animate-rise items-center gap-3 rounded-panel bg-positive-soft p-3.5 text-positive">
            <BankLogo code={account.bank_code} name={account.bank_name} />
            <div className="min-w-0 flex-1">
              <p className="break-words font-semibold leading-snug" data-testid="verified-name">
                {account.account_name}
              </p>
              <p className="flex min-w-0 gap-1.5 text-sm">
                <span className="truncate">{account.bank_name}</span>
                <span className="shrink-0 tabular-nums">{account.account_number_masked}</span>
              </p>
            </div>
            <BadgeCheck aria-label="Verified" className="size-5 shrink-0" />
          </div>
        )}
        {lookup.state === "failed" && lookup.key === key && (
          <Notice tone="error">
            {lookup.message}{" "}
            <button type="button" className="font-medium underline" onClick={() => setAttempt(n => n + 1)}>
              Check again
            </button>
          </Notice>
        )}
      </div>
      {account && (
        <>
          <div role="radiogroup" aria-label="Account holder" className="grid grid-cols-2 gap-1 rounded-panel bg-paper-2 p-1">
            {(["individual", "business"] as const).map(kind => (
              <button
                key={kind}
                type="button"
                role="radio"
                aria-checked={holder === kind}
                onClick={() => setHolder(kind)}
                className={cn(
                  "min-h-10 rounded-control text-sm font-semibold transition-colors",
                  holder === kind ? "bg-surface text-ink-950 shadow-soft" : "text-ink-600 hover:text-ink-900",
                )}
              >
                {kind === "individual" ? "Person" : "Business"}
              </button>
            ))}
          </div>
          <Field label="Label (optional)" hint="Only you see this, for example “Rent” or “Mum”.">
            {({ id, describedBy }) => (
              <Input id={id} aria-describedby={describedBy} maxLength={MAX_LABEL} value={label} onChange={e => setLabel(e.target.value)} />
            )}
          </Field>
          {offerSave && (
            <label className="flex min-h-11 cursor-pointer items-center gap-3 rounded-panel bg-paper px-3.5 py-2.5 text-sm text-ink-800">
              <input
                type="checkbox"
                checked={keep}
                onChange={e => setKeep(e.target.checked)}
                className="size-4 shrink-0 accent-[var(--color-brand-600)]"
              />
              Save to my bank accounts for next time
            </label>
          )}
        </>
      )}
      {error && <Notice tone="error">{error}</Notice>}
      <div className="flex flex-col gap-3 sm:flex-row">
        <Button type="submit" disabled={pending || !account} className="w-full sm:w-auto">
          {offerSave ? "Use this account" : "Save bank account"}
        </Button>
        {onCancel && (
          <Button type="button" variant="quiet" onClick={onCancel} disabled={pending} className="w-full sm:w-auto">
            Cancel
          </Button>
        )}
      </div>
    </form>
  );
}

function AccountRow({ item, onChanged, onRemoved, added }: { item: Beneficiary; onChanged: (item: Beneficiary) => void; onRemoved: () => void; added: boolean }) {
  const sendBlocking = useBlockingRequest();
  const [editing, setEditing] = React.useState(false);
  const [removing, setRemoving] = React.useState(false);
  const [label, setLabel] = React.useState(item.display_label ?? "");
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  async function rename(event: React.FormEvent) {
    event.preventDefault();
    setPending(true);
    setError(null);
    const trimmed = label.trim();
    const result = await sendBlocking<Beneficiary>(`/api/v1/beneficiaries/${item.id}`, {
      method: "PATCH",
      json: { display_label: trimmed || null },
    });
    setPending(false);
    if (!result.ok) return setError(failure(result));
    onChanged(result.data);
    setEditing(false);
  }

  async function remove() {
    setPending(true);
    setError(null);
    const result = await sendBlocking(`/api/v1/beneficiaries/${item.id}`, { method: "DELETE" });
    setPending(false);
    if (!result.ok) return setError(failure(result));
    onRemoved();
  }

  return (
    <li
      ref={element => {
        if (added && element) element.scrollIntoView({ block: "nearest", behavior: "smooth" });
      }}
      className={cn("grid grid-cols-1 gap-3 rounded-panel p-3 transition-colors duration-700 sm:p-4", added && "animate-rise bg-positive-soft/60")}
    >
      <div className="flex items-start gap-3">
        <BankLogo code={item.bank_code} name={item.bank_name} />
        <div className="min-w-0 flex-1">
          <p className="truncate font-medium text-ink-900">{beneficiaryLabel(item)}</p>
          {beneficiaryLabel(item) !== item.account_name && <p className="truncate text-sm text-ink-600">{item.account_name}</p>}
          <p className="flex min-w-0 gap-1.5 text-sm text-ink-500">
            <span className="truncate">{item.bank_name}</span>
            <span className="shrink-0 tabular-nums">{item.account_number_masked}</span>
          </p>
          <p className="mt-1 flex flex-wrap gap-1.5 text-xs">
            <span className="rounded-full bg-paper-2 px-2 py-0.5 font-semibold text-ink-600">
              {item.relationship === "self" ? "Your account" : "Someone else"}
            </span>
            {added && <span className="rounded-full bg-positive-soft px-2 py-0.5 font-semibold text-positive">Added</span>}
            {!item.verification_current && (
              <span className="rounded-full bg-caution-soft px-2 py-0.5 font-semibold text-caution">Verify again to pay</span>
            )}
          </p>
        </div>
        {!editing && !removing && (
          <div className="flex shrink-0 gap-1">
            <Button type="button" size="icon" variant="ghost" aria-label={`Rename ${beneficiaryLabel(item)}`} onClick={() => setEditing(true)}>
              <Pencil aria-hidden />
            </Button>
            <Button type="button" size="icon" variant="ghost" aria-label={`Remove ${beneficiaryLabel(item)}`} onClick={() => setRemoving(true)}>
              <Trash2 aria-hidden />
            </Button>
          </div>
        )}
      </div>
      {editing && (
        <form onSubmit={rename} className="grid grid-cols-1 gap-3 sm:grid-cols-[1fr_auto_auto] sm:items-end">
          <Field label="Label">
            {({ id }) => <Input id={id} maxLength={MAX_LABEL} value={label} onChange={e => setLabel(e.target.value)} />}
          </Field>
          <Button type="submit" disabled={pending}>
            Save
          </Button>
          <Button type="button" variant="quiet" onClick={() => setEditing(false)} disabled={pending}>
            Cancel
          </Button>
        </form>
      )}
      {removing && (
        <div className="flex flex-col gap-2 sm:flex-row">
          <Button type="button" variant="danger" onClick={remove} disabled={pending} className="w-full sm:w-auto">
            Yes, remove
          </Button>
          <Button type="button" variant="quiet" onClick={() => setRemoving(false)} disabled={pending} className="w-full sm:w-auto">
            Keep it
          </Button>
        </div>
      )}
      {error && <Notice tone="error">{error}</Notice>}
    </li>
  );
}

/** Filters saved accounts by label, holder name, bank or last digits. */
export function SearchAccounts({ value, onChange }: { value: string; onChange: (value: string) => void }) {
  return (
    <div className="relative">
      <Search aria-hidden className="pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-ink-400" />
      <input
        type="search"
        aria-label="Search saved bank accounts"
        placeholder="Search by name, bank or last digits"
        autoComplete="off"
        value={value}
        onChange={e => onChange(e.target.value)}
        className={cn(inputClass, "pl-9")}
      />
    </div>
  );
}

export function BankAccounts({ initial, next }: { initial: Beneficiary[]; next?: string }) {
  const router = useRouter();
  const [items, setItems] = React.useState(initial);
  const [adding, setAdding] = React.useState(initial.length === 0);
  // Set when the customer asks to add an account, so the bank list opens straight away.
  const [asked, setAsked] = React.useState(false);
  const [added, setAdded] = React.useState<string | null>(null);
  const [query, setQuery] = React.useState("");
  const shown = items.filter(item => matchesBeneficiary(item, query));

  return (
    <div className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,1fr)_minmax(0,24rem)] lg:items-start">
      <section aria-labelledby="accounts-title" className="min-w-0 rounded-feature bg-surface p-2 shadow-soft sm:p-3">
        <div className="flex flex-wrap items-center justify-between gap-2 px-3 pb-1 pt-3 sm:px-4">
          <h2 id="accounts-title" className="font-display text-base font-semibold text-ink-900">
            Saved bank accounts
          </h2>
          {!adding && (
            <Button
              type="button"
              size="sm"
              variant="soft"
              onClick={() => {
                setAsked(true);
                setAdding(true);
              }}
            >
              <Plus aria-hidden /> Add
            </Button>
          )}
        </div>
        {items.length > 3 && (
          <div className="px-3 pt-2 sm:px-4">
            <SearchAccounts value={query} onChange={setQuery} />
          </div>
        )}
        {items.length === 0 ? (
          <p className="px-3 pb-4 pt-2 text-sm leading-relaxed text-ink-600 sm:px-4">
            No bank accounts yet. Add one to cash out or pay someone in naira.
          </p>
        ) : shown.length === 0 ? (
          <p className="px-3 pb-4 pt-3 text-sm text-ink-600 sm:px-4" role="status">
            No saved account matches “{query.trim()}”.
          </p>
        ) : (
          <ul className="grid grid-cols-1">
            {shown.map(item => (
              <AccountRow
                key={item.id}
                item={item}
                onChanged={changed => setItems(list => list.map(x => (x.id === changed.id ? changed : x)))}
                onRemoved={() => setItems(list => list.filter(x => x.id !== item.id))}
                added={item.id === added}
              />
            ))}
          </ul>
        )}
      </section>
      {adding && (
        <section aria-labelledby="add-title" className="min-w-0 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
          <h2 id="add-title" className="font-display text-base font-semibold text-ink-900">
            Add a bank account
          </h2>
          <p className="mt-1 text-sm leading-relaxed text-ink-500">
            We confirm the account holder&apos;s name with the bank before you can pay it.
          </p>
          <div className="mt-5">
            <AddAccount
              openFirst={asked}
              onCancel={items.length ? () => setAdding(false) : undefined}
              onSaved={item => {
                setItems(list => [item, ...list.filter(x => x.id !== item.id)]);
                setAdded(item.id);
                setAdding(false);
                if (next) router.push(next);
                else router.refresh();
              }}
            />
          </div>
        </section>
      )}
      {next && !adding && (
        <Link href={next} className="text-sm font-medium text-brand-600 hover:underline">
          Continue to payment
        </Link>
      )}
    </div>
  );
}
