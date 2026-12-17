// Server-side session checks for protected and authentication routes. The
// customer's own HttpOnly cookie is forwarded to the general API, which validates
// it against PostgreSQL through the session guard. Nothing is cached: each
// request re-validates, so a revoked or expired session never renders private data.
import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { cache } from "react";
import type {
  ActivityCursor,
  ActivityItem,
  AppNotification,
  NotificationPreferences,
  PaymentRequest,
  PublicPaymentRequest,
  SupportCase,
  Beneficiary,
  CustodyStatus,
  Deposit,
  PaymentKind,
  PaymentOrder,
  Preferences,
  Profile,
  ServiceNotice,
  Transaction,
  Wallet,
  WalletDetail,
  WalletSetup,
  Withdrawal,
} from "../contracts";
import { isDepositId } from "../deposits";
import { isPaymentToken } from "../experience";
import { orderApiPath } from "../payments";
import { isTransactionId } from "../transfers";
import { isWalletId } from "../wallets";
import { activityCursorQuery, isWithdrawalId } from "../withdrawals";

export const SESSION_COOKIE = "__Host-deypay_session";

export function apiBase(): string {
  return process.env.API_BASE_URL ?? "http://127.0.0.1:8000";
}

export type CustomerState =
  | { state: "signed_out" }
  | { state: "expired" }
  | { state: "unavailable" }
  | { state: "ok"; profile: Profile };

/** The single session cookie, or null when absent, duplicated or malformed. */
async function sessionCookie(): Promise<string | null | "invalid"> {
  const jar = await cookies();
  const values = jar.getAll(SESSION_COOKIE);
  if (values.length === 0) return null;
  if (values.length > 1) return "invalid";
  const value = values[0].value;
  return /^[A-Za-z0-9_-]{16,512}$/.test(value) ? value : "invalid";
}

async function customerFetch(path: string, token: string): Promise<Response> {
  return fetch(new URL(path, apiBase()), {
    headers: { accept: "application/json", cookie: `${SESSION_COOKIE}=${token}` },
    cache: "no-store",
    redirect: "error",
    signal: AbortSignal.timeout(5000),
  });
}

/** One profile lookup per server request, shared by layouts and pages. */
export const loadCustomer = cache(async (): Promise<CustomerState> => {
  const token = await sessionCookie();
  if (token === null) return { state: "signed_out" };
  if (token === "invalid") return { state: "expired" };
  try {
    const response = await customerFetch("/api/v1/me", token);
    if (response.status === 401) return { state: "expired" };
    if (!response.ok) return { state: "unavailable" };
    const body = (await response.json()) as { data?: Profile };
    return body.data?.id ? { state: "ok", profile: body.data } : { state: "unavailable" };
  } catch {
    return { state: "unavailable" };
  }
});

/** Protected pages: returns the signed-in profile or leaves for sign-in. */
export async function requireCustomer(next = "/app"): Promise<Profile> {
  const customer = await loadCustomer();
  switch (customer.state) {
    case "ok":
      return customer.profile;
    case "signed_out":
      redirect(`/login?next=${encodeURIComponent(next)}`);
    case "expired":
      redirect(`/login?reason=expired&next=${encodeURIComponent(next)}`);
    default:
      throw new Error("Account service unavailable");
  }
}

/** Preferences for the signed-in customer, or null when they cannot be read now. */
export async function loadPreferences(): Promise<Preferences | null> {
  const token = await sessionCookie();
  if (!token || token === "invalid") return null;
  try {
    const response = await customerFetch("/api/v1/me/preferences", token);
    if (!response.ok) return null;
    const body = (await response.json()) as { data?: Preferences };
    return body.data ?? null;
  } catch {
    return null;
  }
}

export type WalletsState = { state: "ok"; wallets: Wallet[] } | { state: "unavailable" };
export type WalletState = { state: "ok"; wallet: WalletDetail } | { state: "not_found" } | { state: "unavailable" };

/** Reads one customer API path. 401 means the session ended since the layout checked it. */
async function customerRead(path: string): Promise<{ status: number; body: unknown } | "expired" | null> {
  const token = await sessionCookie();
  if (!token || token === "invalid") return "expired";
  try {
    const response = await customerFetch(path, token);
    if (response.status === 401) return "expired";
    return { status: response.status, body: response.ok ? await response.json() : null };
  } catch {
    return null;
  }
}

/**
 * The unread notification count for the account navigation, or null when it
 * cannot be read. It never redirects: the account layout has already checked
 * the session.
 */
export async function loadUnreadCount(): Promise<number | null> {
  const result = await customerRead("/api/v1/notifications/summary");
  if (result === "expired" || result?.status !== 200) return null;
  const unread = (result.body as { data?: { unread?: unknown } }).data?.unread;
  return typeof unread === "number" && Number.isInteger(unread) && unread >= 0 ? unread : null;
}

function leaveExpired(next: string): never {
  redirect(`/login?reason=expired&next=${encodeURIComponent(next)}`);
}

/**
 * The signed-in customer's wallets with their ledger balances. An unavailable
 * API is reported as such; no balance is ever substituted.
 */
export async function loadWallets(): Promise<WalletsState> {
  const result = await customerRead("/api/v1/wallets");
  if (result === "expired") leaveExpired("/app");
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: unknown }).data;
  return Array.isArray(data) ? { state: "ok", wallets: data as Wallet[] } : { state: "unavailable" };
}

/** One of the customer's wallets with its supported networks. */
export async function loadWallet(id: string): Promise<WalletState> {
  if (!isWalletId(id)) return { state: "not_found" };
  const next = `/app/wallets/${id}`;
  const result = await customerRead(`/api/v1/wallets/${id.toLowerCase()}`);
  if (result === "expired") leaveExpired(next);
  if (result?.status === 404) return { state: "not_found" };
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: WalletDetail }).data;
  return data?.id && Array.isArray(data.networks) ? { state: "ok", wallet: data } : { state: "unavailable" };
}

export type TransactionsState =
  | { state: "ok"; transactions: Transaction[]; next: string | null }
  | { state: "unavailable" };
export type TransactionState = { state: "ok"; transaction: Transaction } | { state: "not_found" } | { state: "unavailable" };

/**
 * One page of the customer's payments, newest first. Both participants of an
 * internal transfer see it under the same transaction and reference.
 */
export async function loadTransactions(cursor?: string): Promise<TransactionsState> {
  const after = cursor && isTransactionId(cursor) ? `&cursor=${cursor.toLowerCase()}` : "";
  const result = await customerRead(`/api/v1/transactions?limit=20${after}`);
  if (result === "expired") leaveExpired("/app/payments");
  if (result?.status !== 200) return { state: "unavailable" };
  const body = result.body as { data?: unknown; meta?: { next_cursor?: unknown } };
  if (!Array.isArray(body.data)) return { state: "unavailable" };
  const next = typeof body.meta?.next_cursor === "string" ? body.meta.next_cursor : null;
  return { state: "ok", transactions: body.data as Transaction[], next };
}

/** One transaction the customer took part in. */
export async function loadTransaction(id: string): Promise<TransactionState> {
  if (!isTransactionId(id)) return { state: "not_found" };
  const result = await customerRead(`/api/v1/transactions/${id.toLowerCase()}`);
  if (result === "expired") leaveExpired(`/app/payments/${id}`);
  if (result?.status === 404) return { state: "not_found" };
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: Transaction }).data;
  return data?.id ? { state: "ok", transaction: data } : { state: "unavailable" };
}

export type DepositsState = { state: "ok"; deposits: Deposit[]; next: string | null } | { state: "unavailable" };
export type DepositState = { state: "ok"; deposit: Deposit } | { state: "not_found" } | { state: "unavailable" };

/**
 * One page of the customer's deposits, newest first, including pending and
 * held ones. None of them is part of a balance until it is credited.
 */
export async function loadDeposits(cursor?: string): Promise<DepositsState> {
  const after = cursor && isDepositId(cursor) ? `&cursor=${cursor.toLowerCase()}` : "";
  const result = await customerRead(`/api/v1/deposits?limit=20${after}`);
  if (result === "expired") leaveExpired("/app/deposits");
  if (result?.status !== 200) return { state: "unavailable" };
  const body = result.body as { data?: unknown; meta?: { next_cursor?: unknown } };
  if (!Array.isArray(body.data)) return { state: "unavailable" };
  const next = typeof body.meta?.next_cursor === "string" ? body.meta.next_cursor : null;
  return { state: "ok", deposits: body.data as Deposit[], next };
}

/** One of the customer's deposits. */
export async function loadDeposit(id: string): Promise<DepositState> {
  if (!isDepositId(id)) return { state: "not_found" };
  const result = await customerRead(`/api/v1/deposits/${id.toLowerCase()}`);
  if (result === "expired") leaveExpired(`/app/deposits/${id}`);
  if (result?.status === 404) return { state: "not_found" };
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: Deposit }).data;
  return data?.id ? { state: "ok", deposit: data } : { state: "unavailable" };
}

export type WithdrawalState = { state: "ok"; withdrawal: Withdrawal } | { state: "not_found" } | { state: "unavailable" };

/** One of the customer's withdrawals. */
export async function loadWithdrawal(id: string): Promise<WithdrawalState> {
  if (!isWithdrawalId(id)) return { state: "not_found" };
  const result = await customerRead(`/api/v1/withdrawals/${id.toLowerCase()}`);
  if (result === "expired") leaveExpired(`/app/withdrawals/${id}`);
  if (result?.status === 404) return { state: "not_found" };
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: Withdrawal }).data;
  return data?.id ? { state: "ok", withdrawal: data } : { state: "unavailable" };
}

/**
 * Whether each custodial balance has been synchronized recently and
 * whether a shortfall holds it for review. Never a balance; an unreadable
 * answer is reported as unavailable, not as synchronized.
 */
export async function loadCustodyStatus(): Promise<{ state: "ok"; items: CustodyStatus[] } | { state: "unavailable" }> {
  const result = await customerRead("/api/v1/wallets/custody-status");
  if (result === "expired") leaveExpired("/app/payments/send");
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: CustodyStatus[] }).data;
  return Array.isArray(data) ? { state: "ok", items: data } : { state: "unavailable" };
}

/**
 * Wallets with their networks, for choosing where to withdraw from. Any wallet
 * that cannot be read makes the whole choice unavailable rather than partial.
 */
export async function loadWalletDetails(): Promise<{ state: "ok"; wallets: WalletDetail[] } | { state: "unavailable" }> {
  const wallets = await loadWallets();
  if (wallets.state !== "ok") return { state: "unavailable" };
  const details = await Promise.all(wallets.wallets.map(wallet => loadWallet(wallet.id)));
  const loaded: WalletDetail[] = [];
  for (const detail of details) {
    if (detail.state !== "ok") return { state: "unavailable" };
    loaded.push(detail.wallet);
  }
  return { state: "ok", wallets: loaded };
}

export type PaymentOrderState = { state: "ok"; order: PaymentOrder } | { state: "not_found" } | { state: "unavailable" };

/** One of the customer's NGN payments or conversions, read from the detail route of its kind. */
export async function loadPaymentOrder(kind: string, id: string): Promise<PaymentOrderState> {
  const path = orderApiPath(kind, id);
  if (!path) return { state: "not_found" };
  const result = await customerRead(path);
  if (result === "expired") leaveExpired(`/app/orders/${kind}/${id}`);
  if (result?.status === 404) return { state: "not_found" };
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: PaymentOrder }).data;
  return data?.id && data.type === (kind as PaymentKind) ? { state: "ok", order: data } : { state: "unavailable" };
}

export type BeneficiariesState = { state: "ok"; items: Beneficiary[] } | { state: "unavailable" };

/** The customer's saved, verified bank accounts. */
export async function loadBeneficiaries(next = "/app/beneficiaries"): Promise<BeneficiariesState> {
  const result = await customerRead("/api/v1/beneficiaries");
  if (result === "expired") leaveExpired(next);
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: Beneficiary[] }).data;
  return Array.isArray(data) ? { state: "ok", items: data } : { state: "unavailable" };
}

export type ActivityState =
  | { state: "ok"; items: ActivityItem[]; next: ActivityCursor | null }
  | { state: "unavailable" };

/**
 * One page of the customer's deposits, withdrawals and internal transfers,
 * newest first. A malformed cursor starts again from the newest entry.
 */
export async function loadActivity(
  before?: string,
  beforeId?: string,
  limit = 20,
  /** The API filter query from activityFilterQuery. */
  filters = "",
): Promise<ActivityState> {
  const cursor = activityCursorQuery(before, beforeId);
  const result = await customerRead(
    `/api/v1/activity?limit=${limit}${cursor ? `&${cursor}` : ""}${filters ? `&${filters}` : ""}`,
  );
  if (result === "expired") leaveExpired("/app/activity");
  if (result?.status !== 200) return { state: "unavailable" };
  const body = result.body as { data?: unknown; meta?: { next?: { before?: unknown; before_id?: unknown } | null } };
  if (!Array.isArray(body.data)) return { state: "unavailable" };
  const next = body.meta?.next;
  return {
    state: "ok",
    items: body.data as ActivityItem[],
    next:
      next && typeof next.before === "string" && typeof next.before_id === "string"
        ? { before: next.before, before_id: next.before_id }
        : null,
  };
}

export type WalletSetupState = { state: "ok"; setup: WalletSetup } | { state: "unavailable" };

/**
 * The customer's automatic wallet setup progress. The API creates missing
 * wallet profiles on read; addresses come only from the custody signer.
 */
export async function loadWalletSetup(next = "/app/setup"): Promise<WalletSetupState> {
  const result = await customerRead("/api/v1/wallets/setup");
  if (result === "expired") leaveExpired(next);
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: WalletSetup }).data;
  return data && typeof data.stage === "string" ? { state: "ok", setup: data } : { state: "unavailable" };
}

// ---------------------------------------------------------------------------
// Batch 4: notifications, payment requests and support
// ---------------------------------------------------------------------------

export type ListState<T> =
  | { state: "ok"; items: T[]; next: ActivityCursor | null; unread?: number }
  | { state: "unavailable" };

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

async function loadList<T>(path: string, next: string): Promise<ListState<T>> {
  const result = await customerRead(path);
  if (result === "expired") leaveExpired(next);
  if (result?.status !== 200) return { state: "unavailable" };
  const body = result.body as {
    data?: unknown;
    meta?: { next?: { before?: unknown; before_id?: unknown } | null; unread?: unknown };
  };
  if (!Array.isArray(body.data)) return { state: "unavailable" };
  const cursor = body.meta?.next;
  return {
    state: "ok",
    items: body.data as T[],
    next:
      cursor && typeof cursor.before === "string" && typeof cursor.before_id === "string"
        ? { before: cursor.before, before_id: cursor.before_id }
        : null,
    unread: typeof body.meta?.unread === "number" ? body.meta.unread : undefined,
  };
}

function pageQuery(before?: string, beforeId?: string): string {
  const cursor = activityCursorQuery(before, beforeId);
  return cursor ? `&${cursor}` : "";
}

export function loadNotifications(before?: string, beforeId?: string, unreadOnly = false) {
  return loadList<AppNotification>(
    `/api/v1/notifications?limit=20${pageQuery(before, beforeId)}${unreadOnly ? "&unread=true" : ""}`,
    "/app/notifications",
  );
}

export function loadPaymentRequests(before?: string, beforeId?: string) {
  return loadList<PaymentRequest>(`/api/v1/payment-links?limit=20${pageQuery(before, beforeId)}`, "/app/requests");
}

export function loadSupportCases(before?: string, beforeId?: string) {
  return loadList<SupportCase>(`/api/v1/support/tickets?limit=20${pageQuery(before, beforeId)}`, "/app/support");
}

/**
 * Operators' notices in force (DEC-059). Informational only: when they cannot
 * be read none are shown, and every initiation is still checked by the API.
 */
export async function loadServiceNotices(): Promise<ServiceNotice[]> {
  const result = await customerRead("/api/v1/service-notices");
  if (result === "expired" || result?.status !== 200) return [];
  const data = (result.body as { data?: unknown }).data;
  return Array.isArray(data) ? (data as ServiceNotice[]) : [];
}

export type ItemState<T> = { state: "ok"; item: T } | { state: "not_found" } | { state: "unavailable" };

async function loadItem<T>(path: string, next: string): Promise<ItemState<T>> {
  const result = await customerRead(path);
  if (result === "expired") leaveExpired(next);
  if (result?.status === 404) return { state: "not_found" };
  if (result?.status !== 200) return { state: "unavailable" };
  const data = (result.body as { data?: T }).data;
  return data ? { state: "ok", item: data } : { state: "unavailable" };
}

export async function loadPaymentRequest(id: string): Promise<ItemState<PaymentRequest>> {
  if (!UUID.test(id)) return { state: "not_found" };
  return loadItem<PaymentRequest>(`/api/v1/payment-links/${id}`, `/app/requests/${id}`);
}

export async function loadSupportCase(id: string): Promise<ItemState<SupportCase>> {
  if (!UUID.test(id)) return { state: "not_found" };
  return loadItem<SupportCase>(`/api/v1/support/tickets/${id}`, `/app/support/${id}`);
}

export async function loadNotificationPreferences(): Promise<NotificationPreferences | null> {
  const result = await customerRead("/api/v1/me/notification-preferences");
  if (result === "expired") leaveExpired("/app/preferences");
  if (result?.status !== 200) return null;
  return (result.body as { data?: NotificationPreferences }).data ?? null;
}

/**
 * The public view of a payment link. Sent without the session cookie: the
 * page is the same for everyone holding the link.
 */
export async function loadPublicPaymentRequest(token: string): Promise<ItemState<PublicPaymentRequest>> {
  if (!isPaymentToken(token)) return { state: "not_found" };
  try {
    const response = await fetch(new URL(`/api/v1/public/payment-links/${token}`, apiBase()), {
      headers: { accept: "application/json" },
      cache: "no-store",
      redirect: "error",
      signal: AbortSignal.timeout(5000),
    });
    if (response.status === 404) return { state: "not_found" };
    if (!response.ok) return { state: "unavailable" };
    const data = ((await response.json()) as { data?: PublicPaymentRequest }).data;
    return data ? { state: "ok", item: data } : { state: "unavailable" };
  } catch {
    return { state: "unavailable" };
  }
}

/** Whether a session cookie is present (the public pay page offers sign-in otherwise). */
export async function hasSession(): Promise<boolean> {
  const token = await sessionCookie();
  return typeof token === "string" && token !== "invalid";
}
