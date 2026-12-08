"use client";

import * as React from "react";
import { PasswordRules } from "@/components/auth/password-rules";
import { Field, PasswordInput } from "@/components/ui/field";

type Props = {
  password: string;
  confirmation: string;
  onPasswordChange: (value: string) => void;
  onConfirmationChange: (value: string) => void;
  /** A message for the password itself, such as a server rejection. */
  error?: string | null;
  disabled?: boolean;
  label?: string;
  confirmLabel?: string;
};

/**
 * New password and confirmation, shared by registration and password reset.
 * The requirements checklist stays visible beneath the password at all times,
 * and a mismatched confirmation is reported as soon as it is typed. Values are
 * passed through exactly: never trimmed, transformed or truncated, so pasting
 * and password managers work and the backend checks what the customer chose.
 */
export function NewPasswordFields({
  password,
  confirmation,
  onPasswordChange,
  onConfirmationChange,
  error,
  disabled,
  label = "Password",
  confirmLabel = "Confirm password",
}: Props) {
  const rulesId = React.useId();
  // Reported from the first character that cannot lead to a match.
  const mismatch =
    confirmation.length > 0 &&
    confirmation !== password &&
    (!password.startsWith(confirmation) || confirmation.length >= password.length)
      ? "The passwords don't match."
      : null;
  return (
    <>
      <div className="grid gap-2.5">
        <Field label={label} error={error}>
          {({ id, describedBy, invalid }) => (
            <PasswordInput
              id={id}
              name="new-password"
              autoComplete="new-password"
              value={password}
              onChange={event => onPasswordChange(event.target.value)}
              aria-describedby={[describedBy, rulesId].filter(Boolean).join(" ")}
              invalid={invalid}
              disabled={disabled}
            />
          )}
        </Field>
        <PasswordRules id={rulesId} password={password} />
      </div>
      <Field label={confirmLabel} error={mismatch}>
        {({ id, describedBy, invalid }) => (
          <PasswordInput
            id={id}
            name="confirm-password"
            autoComplete="new-password"
            value={confirmation}
            onChange={event => onConfirmationChange(event.target.value)}
            aria-describedby={describedBy}
            invalid={invalid}
            disabled={disabled}
          />
        )}
      </Field>
    </>
  );
}
