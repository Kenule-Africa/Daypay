// Transaction PIN (DEC-055). The verifier is the authority; these checks only
// spare a round trip and mirror its rules.
import type { ApiFailure } from "./api";

export const PIN_LENGTH = 4;
export const RESET_CODE_LENGTH = 6;

/** Four digits that are not all the same and not a run such as 1234 or 9876. */
export function acceptablePin(pin: string): boolean {
  if (!/^\d{4}$/.test(pin)) return false;
  const steps = [1, 2, 3].map(i => pin.charCodeAt(i) - pin.charCodeAt(i - 1));
  return !(steps.every(step => step === steps[0]) && Math.abs(steps[0]) <= 1);
}

/** "2:45 PM" in the person's own time, for a paused PIN. */
export function pauseEnds(lockedUntil: string | undefined | null): string | null {
  if (!lockedUntil) return null;
  const at = new Date(lockedUntil);
  if (Number.isNaN(at.getTime())) return null;
  return at.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
}

/** Short wording for the PIN outcomes every PIN form shares. */
export function pinFailure(failure: ApiFailure): string | null {
  switch (failure.code) {
    case "TRANSACTION_PIN_INCORRECT": {
      const left = failure.attemptsRemaining;
      return left === 1 ? "Incorrect PIN. 1 try left." : left ? `Incorrect PIN. ${left} tries left.` : "Incorrect PIN.";
    }
    case "TRANSACTION_PIN_LOCKED": {
      const ends = pauseEnds(failure.lockedUntil);
      return ends ? `Too many tries. PIN paused until ${ends}.` : "Too many tries. Your PIN is paused for now.";
    }
    case "TRANSACTION_PIN_CHANGED":
      return "Your PIN just changed. Try again.";
    case "TRANSACTION_PIN_CODE_INCORRECT":
      return "That code isn't right.";
    case "TRANSACTION_PIN_CODE_EXPIRED":
      return "This code has expired. Send a new one.";
    case "TRANSACTION_PIN_EXISTS":
      return "You already have a PIN.";
    case "TRANSACTION_PIN_NOT_SET":
      return "Create a PIN first.";
  }
  if (failure.reason === "pin_too_simple") return "Avoid repeats and sequences like 1111 or 1234.";
  if (failure.reason === "pin_unchanged") return "Choose a different PIN.";
  if (failure.reason === "code_invalid") return "Enter the 6-digit code.";
  return null;
}
