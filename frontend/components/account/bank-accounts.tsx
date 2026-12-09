"use client";

import { BadgeCheck, Landmark, Pencil, Plus, Trash2 } from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { Field, Input, inputClass } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { request, type ApiFailure } from "@/lib/api";
import type { Bank, Beneficiary, VerifiedAccount } from "@/lib/contracts";
import { beneficiaryLabel, paymentFailure, validAccountNumber } from "@/lib/payments";
import { cn } from "@/lib/utils";

const failure = (result: ApiFailure) => paymentFailure(result.code, result.status);
const MAX_LABEL = 64;

/**
 * Verify a Nigerian bank account with DEYPAY's payment partner, then save it.
 * Only the verified holder name and a masked number are ever shown; lookups
 * are limited per customer to prevent account enumeration.
 */
function AddAccount({ onSaved, onCancel }: { onSaved: (item: Beneficiary) => void; onCancel?: () => void }) {
  const [banks, setBanks] = React.useState<Bank[] | null>(null);
  const [banksError, setBanksError] = React.useState<string | null>(null);
  const [filter, setFilter] = React.useState("");
  const [bankCode, setBankCode] = React.useState("");
  const [number, setNumber] = React.useState("");
  const [account, setAccount] = React.useState<VerifiedAccount | null>(null);
  const [holder, setHolder] = React.useState<"individual" | "business">("individual");
  const [label, setLabel] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [problem, setProblem] = React.useState<string>();

  const loadBanks = React.useCallback(async () => {
    setBanksError(null);
    const result = await request<Bank[]>("/api/v1/banks?country=NG");
    if (result.ok && Array.isArray(result.data)) setBanks(result.data);
    else setBanksError(result.ok ? paymentFailure("UNKNOWN", 500) : failure(result));
  }, []);

  React.useEffect(() => {
    void loadBanks();
  }, [loadBanks]);

  const shown = React.useMemo(() => {
    const term = filter.trim().toLowerCase();
    return (banks ?? []).filter(bank => !term || bank.name.toLowerCase().includes(term));
  }, [banks, filter]);

  async function verify(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    if (!bankCode) return setProblem("Choose the bank.");
    if (!validAccountNumber(number)) return setProblem("Enter the 10-digit account number.");
    setProblem(undefined);
    setPending(true);
    const result = await request<VerifiedAccount>("/api/v1/banks/resolve-account", {
      method: "POST",
      json: { bank_code: bankCode, account_number: number.trim() },
    });
    setPending(false);
    if (!result.ok) return setError(failure(result));
    setAccount(result.data);
  }

  async function save() {
    if (!account) return;
    setError(null);
    setPending(true);
    const trimmed = label.trim();
    const result = await request<Beneficiary>("/api/v1/beneficiaries", {
      method: "POST",
      json: { type: "bank", lookup_id: account.lookup_id, holder_type: holder, ...(trimmed ? { display_label: trimmed } : {}) },
    });
    setPending(false);
    if (!result.ok) return setError(failure(result));
    onSaved(result.data);
  }

  if (account) {
    return (
      <div className="grid gap-5">
        <div className="flex items-start gap-3 rounded-panel bg-positive-soft p-4 text-positive">
          <BadgeCheck aria-hidden className="mt-0.5 size-5 shrink-0" />
          <div className="min-w-0">
            <p className="font-semibold" data-testid="verified-name">
              {account.account_name}
            </p>
            <p className="text-sm">
              {account.bank_name} {account.account_number_masked}
            </p>
          </div>
        </div>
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
        {error && <Notice tone="error">{error}</Notice>}
        <div className="flex flex-col gap-3 sm:flex-row">
          <Button type="button" onClick={save} disabled={pending} className="w-full sm:w-auto">
            {pending ? <Spinner /> : null} Save bank account
          </Button>
          <Button type="button" variant="quiet" onClick={() => setAccount(null)} disabled={pending} className="w-full sm:w-auto">
            Not this account
          </Button>
        </div>
      </div>
    );
  }

  return (
    <form onSubmit={verify} noValidate className="grid gap-5">
      {banksError ? (
        <Notice tone="error">
          {banksError}{" "}
          <button type="button" className="font-medium underline" onClick={() => void loadBanks()}>
            Try again
          </button>
        </Notice>
      ) : !banks ? (
        <p className="flex items-center gap-2 text-sm text-ink-600">
          <Spinner /> Loading banks…
        </p>
      ) : (
        <>
          <Field label="Find your bank">
            {({ id }) => <Input id={id} value={filter} placeholder="Search banks" onChange={e => setFilter(e.target.value)} />}
          </Field>
          <Field label="Bank" error={!bankCode ? problem : undefined}>
            {({ id, describedBy, invalid }) => (
              <select
                id={id}
                aria-describedby={describedBy}
                aria-invalid={invalid}
                className={cn(inputClass, "appearance-none")}
                value={bankCode}
                onChange={e => setBankCode(e.target.value)}
              >
                <option value="">Choose a bank</option>
                {shown.map(bank => (
                  <option key={bank.code} value={bank.code}>
                    {bank.name}
                  </option>
                ))}
              </select>
            )}
          </Field>
        </>
      )}
      <Field label="Account number" error={bankCode ? problem : undefined}>
        {({ id, describedBy, invalid }) => (
          <Input
            id={id}
            aria-describedby={describedBy}
            invalid={invalid}
            inputMode="numeric"
            autoComplete="off"
            maxLength={10}
            value={number}
            onChange={e => setNumber(e.target.value.replace(/\D/g, ""))}
          />
        )}
      </Field>
      {error && <Notice tone="error">{error}</Notice>}
      <div className="flex flex-col gap-3 sm:flex-row">
        <Button type="submit" disabled={pending || !banks} className="w-full sm:w-auto">
          {pending ? <Spinner /> : null} Verify account
        </Button>
        {onCancel && (
          <Button type="button" variant="quiet" onClick={onCancel} className="w-full sm:w-auto">
            Cancel
          </Button>
        )}
      </div>
    </form>
  );
}

function AccountRow({ item, onChanged, onRemoved }: { item: Beneficiary; onChanged: (item: Beneficiary) => void; onRemoved: () => void }) {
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
    const result = await request<Beneficiary>(`/api/v1/beneficiaries/${item.id}`, {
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
    const result = await request(`/api/v1/beneficiaries/${item.id}`, { method: "DELETE" });
    setPending(false);
    if (!result.ok) return setError(failure(result));
    onRemoved();
  }

  return (
    <li className="grid gap-3 rounded-panel p-3 sm:p-4">
      <div className="flex items-start gap-3">
        <span className="inline-flex size-10 shrink-0 items-center justify-center rounded-full bg-paper-2 text-ink-700">
          <Landmark aria-hidden className="size-5" />
        </span>
        <div className="min-w-0 flex-1">
          <p className="truncate font-medium text-ink-900">{beneficiaryLabel(item)}</p>
          <p className="truncate text-sm text-ink-500">
            {item.account_name} · {item.bank_name} {item.account_number_masked}
          </p>
          <p className="mt-1 flex flex-wrap gap-1.5 text-xs">
            <span className="rounded-full bg-paper-2 px-2 py-0.5 font-semibold text-ink-600">
              {item.relationship === "self" ? "Your account" : "Someone else"}
            </span>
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
        <form onSubmit={rename} className="grid gap-3 sm:grid-cols-[1fr_auto_auto] sm:items-end">
          <Field label="Label">
            {({ id }) => <Input id={id} maxLength={MAX_LABEL} value={label} onChange={e => setLabel(e.target.value)} />}
          </Field>
          <Button type="submit" disabled={pending}>
            {pending ? <Spinner /> : null} Save
          </Button>
          <Button type="button" variant="quiet" onClick={() => setEditing(false)} disabled={pending}>
            Cancel
          </Button>
        </form>
      )}
      {removing && (
        <div className="flex flex-col gap-2 sm:flex-row">
          <Button type="button" variant="danger" onClick={remove} disabled={pending} className="w-full sm:w-auto">
            {pending ? <Spinner /> : null} Yes, remove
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

export function BankAccounts({ initial, next }: { initial: Beneficiary[]; next?: string }) {
  const router = useRouter();
  const [items, setItems] = React.useState(initial);
  const [adding, setAdding] = React.useState(initial.length === 0);

  return (
    <div className="grid gap-5 lg:grid-cols-[minmax(0,1fr)_minmax(0,24rem)] lg:items-start">
      <section aria-labelledby="accounts-title" className="min-w-0 rounded-feature bg-surface p-2 shadow-soft sm:p-3">
        <div className="flex flex-wrap items-center justify-between gap-2 px-3 pb-1 pt-3 sm:px-4">
          <h2 id="accounts-title" className="font-display text-lg font-semibold text-ink-900">
            Saved bank accounts
          </h2>
          {!adding && (
            <Button type="button" size="sm" variant="soft" onClick={() => setAdding(true)}>
              <Plus aria-hidden /> Add
            </Button>
          )}
        </div>
        {items.length === 0 ? (
          <p className="px-3 pb-4 pt-2 text-[0.9375rem] leading-relaxed text-ink-600 sm:px-4">
            No bank accounts yet. Add one to cash out or pay someone in naira.
          </p>
        ) : (
          <ul className="grid">
            {items.map(item => (
              <AccountRow
                key={item.id}
                item={item}
                onChanged={changed => setItems(list => list.map(x => (x.id === changed.id ? changed : x)))}
                onRemoved={() => setItems(list => list.filter(x => x.id !== item.id))}
              />
            ))}
          </ul>
        )}
      </section>
      {adding && (
        <section aria-labelledby="add-title" className="min-w-0 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
          <h2 id="add-title" className="font-display text-lg font-semibold text-ink-900">
            Add a bank account
          </h2>
          <p className="mt-1 text-sm leading-relaxed text-ink-500">
            We confirm the account holder&apos;s name with the bank before you can pay it.
          </p>
          <div className="mt-5">
            <AddAccount
              onCancel={items.length ? () => setAdding(false) : undefined}
              onSaved={item => {
                setItems(list => [item, ...list.filter(x => x.id !== item.id)]);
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
