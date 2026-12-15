// Identity verification (API §17, Didit). The browser never talks to Didit's
// API: Core queues the request, the KYC worker creates the hosted session and
// Core returns its link. Coming back from Didit is not a result; only the
// decision DeyPay fetches from Didit changes the account.
import { request, type ApiResult } from "./api";
import { safeNextPath } from "./validation";

export type KycState =
  | "unavailable"
  | "not_started"
  | "in_progress"
  | "submitted"
  | "pending_review"
  | "revoked"
  | "suspended"
  | "corrections"
  | "additional_review"
  | "approved"
  | "unsuccessful"
  | "expired";

export type KycStatus = {
  kyc_case_id: string | null;
  status: KycState;
  financial_access_enabled: boolean;
  /** Didit's hosted page, only while it can still be used. */
  session_url: string | null;
  session_expires_at: string | null;
  manual?: { eligible: boolean; document_types: string[]; reason: string | null };
  can_start: boolean;
  updated_at: string | null;
};

export const KYC_PATH = "/app/verification";

// A payment link the customer was paying before verifying. Kept for this
// browser session only, and only if it is a safe in-app return path.
const RETURN_KEY = "deypay:kyc-return";

export function rememberKycReturn(path: string) {
  try {
    if (safeNextPath(path) === path) window.sessionStorage.setItem(RETURN_KEY, path);
  } catch {
    // Storage unavailable: the customer can open the link again.
  }
}

export function kycReturnPath(): string | null {
  try {
    const path = window.sessionStorage.getItem(RETURN_KEY);
    return path && path !== "/app" && safeNextPath(path) === path ? path : null;
  } catch {
    return null;
  }
}

export function kycStatus(): Promise<ApiResult<KycStatus>> {
  return request<KycStatus>("/api/v1/kyc/status");
}

export function startKyc(): Promise<ApiResult<KycStatus>> {
  return request<KycStatus>("/api/v1/kyc/start", { method: "POST" });
}

export function returnedFromKyc(): Promise<ApiResult<KycStatus>> {
  return request<KycStatus>("/api/v1/kyc/submit", { method: "POST" });
}

/** Only an HTTPS page may be opened; anything else is refused. */
export function safeSessionUrl(value: string | null): string | null {
  if (!value) return null;
  try {
    const url = new URL(value);
    return url.protocol === "https:" && !url.username && !url.password ? url.toString() : null;
  } catch {
    return null;
  }
}

export const kycCopy: Record<KycState, { label: string; tone: "positive" | "caution" | "danger" | "neutral"; text: string }> = {
  unavailable: {
    label: "Not available yet",
    tone: "neutral",
    text: "Identity verification isn't open yet. We'll let you know when you can verify.",
  },
  not_started: {
    label: "Not started",
    tone: "caution",
    text: "Verify your identity to send, convert or withdraw your funds.",
  },
  in_progress: {
    label: "In progress",
    tone: "caution",
    text: "Your verification has started. Continue where you left off.",
  },
  submitted: {
    label: "Submitted",
    tone: "neutral",
    text: "Thanks. We're waiting for the result of your verification. This usually takes a few minutes.",
  },
  pending_review: {
    label: "Pending review",
    tone: "neutral",
    text: "Your verification is being reviewed. We'll notify you when it's complete. You don't need to do anything now.",
  },
  revoked: { label: "Verification revoked", tone: "danger", text: "Spending is paused. Review the reason below or contact support." },
  suspended: { label: "Account restricted", tone: "danger", text: "Contact support for help with your account restriction." },
  corrections: { label: "Corrections requested", tone: "caution", text: "Review the reason below and submit updated details and photos." },
  additional_review: {
    label: "Additional review",
    tone: "neutral",
    text: "We're taking a closer look at your verification. We'll notify you when it's complete, or contact you if we need anything.",
  },
  approved: {
    label: "Verified",
    tone: "positive",
    text: "You're good to go! Your identity is verified, so you can send, convert and cash out within your limits.",
  },
  unsuccessful: {
    label: "Unsuccessful",
    tone: "danger",
    text: "We couldn't verify your identity. You can try again with a valid, unexpired ID document in good light. Money already in your account is not affected.",
  },
  expired: {
    label: "Expired",
    tone: "caution",
    text: "Your last verification session ended before it was finished. You can start a new one.",
  },
};

/**
 * A reviewer's manual-verification reason code in plain words. Codes are the
 * console's fixed lists; anything unknown gets a neutral sentence, never the raw code.
 */
export function manualReasonText(code: string | null | undefined): string | null {
  if (!code) return null;
  const known: Record<string, string> = {
    UNREADABLE_DOCUMENT: "We couldn't read your document. Please upload a clear, well-lit photo of the whole page.",
    SELFIE_REQUIRED: "We need a clear selfie that matches your document.",
    DETAILS_INCOMPLETE: "Some details were missing. Please check them against your document and submit again.",
    DOCUMENT_EXPIRED: "Your document has expired. Please use one that is still valid.",
    DOCUMENT_INVALID: "We couldn't accept this document. Please use an accepted, unaltered ID document.",
    IDENTITY_UNVERIFIED: "We couldn't confirm your identity from this submission.",
    COMPLIANCE_REVIEW: "Your verification needs a further compliance review. We'll contact you if we need anything.",
  };
  return known[code.toUpperCase()] ?? "Your submission needs attention. Please review it and try again, or contact support.";
}

/** States that need nothing from the customer right now. */
export function kycWaiting(state: KycState): boolean {
  return state === "submitted" || state === "pending_review" || state === "additional_review";
}
