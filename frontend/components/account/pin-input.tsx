"use client";

import * as React from "react";
import { PasteButton, usePasteDigits } from "@/components/account/paste-digits";
import { PIN_LENGTH, RESET_CODE_LENGTH } from "@/lib/pin";
import { cn } from "@/lib/utils";

type DigitsProps = {
  id?: string;
  label: string;
  value: string;
  onChange: (value: string) => void;
  /** Called once the last digit is entered. */
  onComplete?: (value: string) => void;
  invalid?: boolean;
  disabled?: boolean;
  autoFocus?: boolean;
  describedBy?: string;
};

/**
 * One real input (numeric keyboard, paste, autofill) drawn as separate boxes.
 * PIN digits show as dots; code digits are shown.
 */
const Digits = React.forwardRef<
  HTMLInputElement,
  DigitsProps & { length: number; secret: boolean; autoComplete: string; onPaste?: React.ClipboardEventHandler<HTMLInputElement> }
>(function Digits({ id, label, value, onChange, onComplete, invalid, disabled, autoFocus, describedBy, length, secret, autoComplete, onPaste }, ref) {
  const [focused, setFocused] = React.useState(false);
  return (
    <div className={cn("relative flex gap-2.5", disabled && "opacity-60")}>
      {Array.from({ length }, (_, index) => {
        const filled = index < value.length;
        const current = focused && (index === value.length || (index === length - 1 && value.length === length));
        return (
          <span
            key={index}
            aria-hidden
            className={cn(
              "flex h-12 min-w-0 flex-1 items-center justify-center rounded-control bg-surface text-lg font-semibold tabular-nums text-ink-950 shadow-[inset_0_0_0_1px_rgb(18_16_25/0.12)] transition-shadow",
              current && "shadow-[inset_0_0_0_2px_var(--color-brand-500)]",
              invalid && "shadow-[inset_0_0_0_2px_var(--color-danger)]",
              length === PIN_LENGTH && "max-w-14",
            )}
          >
            {filled ? secret ? <span className="size-2.5 rounded-full bg-ink-900" /> : value[index] : null}
          </span>
        );
      })}
      <input
        ref={ref}
        id={id}
        aria-label={label}
        aria-describedby={describedBy}
        aria-invalid={invalid || undefined}
        type={secret ? "password" : "text"}
        inputMode="numeric"
        pattern="[0-9]*"
        autoComplete={autoComplete}
        autoFocus={autoFocus}
        disabled={disabled}
        maxLength={length}
        value={value}
        onFocus={() => setFocused(true)}
        onBlur={() => setFocused(false)}
        onPaste={onPaste}
        onChange={event => {
          const next = event.target.value.replace(/\D/g, "").slice(0, length);
          onChange(next);
          if (next.length === length && next !== value) onComplete?.(next);
        }}
        className="absolute inset-0 size-full cursor-text opacity-0"
      />
    </div>
  );
});

/** A 4-digit transaction PIN, never autofilled. */
export const PinInput = React.forwardRef<HTMLInputElement, DigitsProps>(function PinInput(props, ref) {
  return <Digits ref={ref} {...props} length={PIN_LENGTH} secret autoComplete="off" />;
});

/** A 6-digit emailed code: phone keyboard suggestions, paste and a copied code fill it. */
export function CodeInput(props: DigitsProps) {
  const { value, onChange, onComplete, disabled } = props;
  const fill = React.useCallback(
    (digits: string) => {
      onChange(digits);
      onComplete?.(digits);
    },
    [onChange, onComplete],
  );
  const paste = usePasteDigits(RESET_CODE_LENGTH, value, fill, !disabled);
  return (
    <div className="grid grid-cols-1 gap-2">
      <Digits {...props} length={RESET_CODE_LENGTH} secret={false} autoComplete="one-time-code" onPaste={paste} />
      {!value && !disabled && (
        <div>
          <PasteButton length={RESET_CODE_LENGTH} onDigits={fill} label="Paste code" />
        </div>
      )}
    </div>
  );
}
