// Browser client for the administrative API (Batch 5). The admin session
// lives only in the HttpOnly, SameSite=Strict `__Host-deypay_admin` cookie;
// nothing here reads or stores it. The operator is always derived by the
// backend from that session, never sent by this client.
//
// A 428 STEP_UP_REQUIRED answer means the action needs an authenticator code
// from the last five minutes: the registered step-up handler asks for one,
// confirms it, and the request is retried once.

export type AdminFailure = {
  ok: false;
  status: number;
  code: string;
  message: string;
};
export type AdminSuccess<T> = { ok: true; status: number; data: T };
export type AdminResult<T> = AdminSuccess<T> | AdminFailure;

type Options = {
  method?: "GET" | "POST" | "DELETE";
  json?: unknown;
  signal?: AbortSignal;
  /** Authentication steps manage the session themselves. */
  auth?: boolean;
};

type StepUpHandler = () => Promise<boolean>;
let stepUp: StepUpHandler | null = null;

/** The console shell registers the dialog that collects a step-up code. */
export function registerStepUp(handler: StepUpHandler | null) {
  stepUp = handler;
}

let leaving = false;
export function leaveConsole(reason: "expired" | "signed_out") {
  if (leaving || typeof window === "undefined") return;
  leaving = true;
  window.location.replace(`/admin/sign-in${reason === "expired" ? "?reason=expired" : ""}`);
}

const MESSAGES: Record<string, string> = {
  NETWORK_ERROR: "The administrative service could not be reached. Check your connection and try again.",
  SERVICE_UNAVAILABLE: "The administrative service is temporarily unavailable.",
  ADMIN_FORBIDDEN: "Your roles do not permit this action.",
  STEP_UP_REQUIRED: "Confirm with your authenticator to continue.",
  RATE_LIMITED: "Too many attempts. Wait a few minutes and try again.",
  INVALID_REQUEST: "Some of the information is not valid.",
};

export async function adminRequest<T = unknown>(path: string, options: Options = {}): Promise<AdminResult<T>> {
  const send = () =>
    fetch(path, {
      method: options.method ?? "GET",
      credentials: "same-origin",
      cache: "no-store",
      redirect: "error",
      referrerPolicy: "same-origin",
      headers: {
        Accept: "application/json",
        ...(options.json !== undefined ? { "Content-Type": "application/json" } : {}),
      },
      body: options.json !== undefined ? JSON.stringify(options.json) : undefined,
      signal: options.signal,
    });

  let response: Response;
  try {
    response = await send();
    if (response.status === 428 && !options.auth && stepUp && (await stepUp())) {
      response = await send();
    }
  } catch (error) {
    if (error instanceof DOMException && error.name === "AbortError") throw error;
    return { ok: false, status: 0, code: "NETWORK_ERROR", message: MESSAGES.NETWORK_ERROR };
  }
  if (response.status === 401 && !options.auth) {
    leaveConsole("expired");
  }
  let body: unknown = null;
  if (response.status !== 204) {
    try {
      body = await response.json();
    } catch {
      body = null;
    }
  }
  if (response.ok) return { ok: true, status: response.status, data: body as T };
  const error = (body as { error?: { code?: string; message?: string } } | null)?.error;
  const code = error?.code ?? (response.status >= 500 ? "SERVICE_UNAVAILABLE" : "UNKNOWN");
  return {
    ok: false,
    status: response.status,
    code,
    message: MESSAGES[code] ?? error?.message ?? "The request could not be completed.",
  };
}

/** Builds `/api/v1/admin{path}?…`, omitting empty filters. */
export function adminPath(path: string, query: Record<string, string | number | undefined | null> = {}) {
  const params = new URLSearchParams();
  for (const [key, value] of Object.entries(query)) {
    if (value !== undefined && value !== null && String(value).trim() !== "") params.set(key, String(value));
  }
  const suffix = params.toString();
  return `/api/v1/admin${path}${suffix ? `?${suffix}` : ""}`;
}

export type AdminMe = {
  id: string;
  display_name: string;
  email: string;
  status: string;
  session_id: string;
  step_up: boolean;
  session_expires_at: string;
  session_absolute_expires_at: string;
  roles: string[];
  permissions: string[];
  recovery_codes_remaining: number;
};

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const isUuid = (value: string | undefined | null): value is string => !!value && UUID.test(value);
