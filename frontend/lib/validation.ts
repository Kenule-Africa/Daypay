// Client-side checks mirroring the backend rules, so customers see field-level
// feedback before submitting. The backend remains authoritative: registration
// answers every invalid value with a single generic 422.
// Sources: deypay-application registration.rs (valid_email, validate),
// usernames.rs (handle), passwords.rs (PasswordPolicy::ENROLLMENT),
// profile.rs (profile_name, MAX_NAME_CHARS).

export const USERNAME_MIN = 3;
export const USERNAME_MAX = 30;
export const NAME_MAX = 100;
export const IMAGE_MAX_BYTES = 5 * 1024 * 1024;
export const IMAGE_TYPES = ["image/jpeg", "image/png", "image/webp"];

const EMAIL_LOCAL = /^[\p{L}\p{N}.!#$%&'*+\-/=?^_`{|}~]+$/u;
const EMAIL_LABEL = /^[\p{L}\p{N}-]+$/u;

export function validEmail(input: string): boolean {
  const email = input.trim();
  const at = email.indexOf("@");
  if (at < 0) return false;
  const local = email.slice(0, at);
  const domain = email.slice(at + 1);
  return (
    email.length <= 254 &&
    local.length > 0 &&
    local.length <= 64 &&
    !local.startsWith(".") &&
    !local.endsWith(".") &&
    !local.includes("..") &&
    EMAIL_LOCAL.test(local) &&
    domain.split(".").every(
      label =>
        label.length > 0 &&
        label.length <= 63 &&
        !label.startsWith("-") &&
        !label.endsWith("-") &&
        EMAIL_LABEL.test(label),
    )
  );
}

/** Removes spacing and punctuation people commonly type in phone numbers. */
export function normalizePhone(input: string): string {
  return input.replace(/[\s().-]/g, "");
}

/** E.164: a plus sign, then 2–15 digits, not starting with zero. */
export function validPhone(input: string): boolean {
  return /^\+[1-9]\d{1,14}$/.test(normalizePhone(input));
}

/** Returns the handle without its optional `@` when it has the approved format. */
export function usernameHandle(input: string): string | null {
  const handle = input.startsWith("@") ? input.slice(1) : input;
  const valid =
    /^[A-Za-z0-9_.]+$/.test(handle) &&
    handle.length >= USERNAME_MIN &&
    handle.length <= USERNAME_MAX &&
    !handle.startsWith(".") &&
    !handle.endsWith(".") &&
    !handle.includes("..");
  return valid ? handle : null;
}

export const PASSWORD_MIN = 8;
export const PASSWORD_MAX = 128;

export type PasswordRule = { id: "length" | "upper" | "lower" | "digit" | "special"; label: string; met: boolean };

/**
 * Characters as the backend counts them: Unicode scalar values, so an emoji or
 * an accented letter is one character. The password is never trimmed.
 */
export function passwordLength(password: string): number {
  return [...password].length;
}

/**
 * The owner-approved enrollment policy enforced by registration and password
 * reset (passwords.rs, PasswordPolicy::ENROLLMENT). Letters and digits are
 * ASCII, as on the backend; a special character is any Unicode punctuation or
 * symbol. Meeting these rules is a format check only: the backend also refuses
 * passwords found in its compromised-password screening.
 */
export function passwordRules(password: string): PasswordRule[] {
  const length = passwordLength(password);
  return [
    { id: "length", label: `${PASSWORD_MIN}–${PASSWORD_MAX} characters`, met: length >= PASSWORD_MIN && length <= PASSWORD_MAX },
    { id: "upper", label: "An uppercase letter (A–Z)", met: /[A-Z]/.test(password) },
    { id: "lower", label: "A lowercase letter (a–z)", met: /[a-z]/.test(password) },
    { id: "digit", label: "A number (0–9)", met: /[0-9]/.test(password) },
    { id: "special", label: "A special character, such as ! ? @ #", met: /[\p{P}\p{S}]/u.test(password) },
  ];
}

export function passwordAccepted(password: string): boolean {
  return passwordRules(password).every(rule => rule.met);
}

/** A new password that meets the policy and matches its confirmation exactly. */
export function newPasswordReady(password: string, confirmation: string): boolean {
  return passwordAccepted(password) && password === confirmation;
}

/** Trimmed, 1–100 characters, ordinary spaces only, no control or invisible characters. */
export function validName(input: string): boolean {
  const name = input.trim();
  return (
    name.length > 0 &&
    [...name].length <= NAME_MAX &&
    ![...name].some(c => c !== " " && /[\p{White_Space}\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(c))
  );
}

/**
 * Only internal account paths, and a payment link's page, are accepted as
 * post-sign-in destinations.
 */
export function safeNextPath(input: string | null | undefined): string {
  if (!input) return "/app";
  return /^\/app(\/[a-z-]+)?$/.test(input) || /^\/pay\/[A-Za-z0-9_-]{43}$/.test(input) ? input : "/app";
}
