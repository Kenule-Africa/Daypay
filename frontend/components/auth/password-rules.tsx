import { Check, Circle } from "lucide-react";
import { cn } from "@/lib/utils";
import { PASSWORD_MAX, passwordLength, passwordRules } from "@/lib/validation";

/**
 * Live checklist for the enrollment policy enforced by registration and reset.
 * Every requirement starts neutral and turns green with a check once met; it
 * updates on each keystroke, deletion, paste or password-manager fill.
 */
export function PasswordRules({ password, id }: { password: string; id?: string }) {
  const rules = passwordRules(password);
  const met = rules.filter(rule => rule.met).length;
  const length = passwordLength(password);
  return (
    <div id={id} className="grid gap-2 text-[0.8125rem]">
      <ul aria-label="Password requirements" className="grid grid-cols-1 gap-x-4 gap-y-1.5 min-[400px]:grid-cols-2">
        {rules.map(rule => (
          <li
            key={rule.id}
            data-rule={rule.id}
            data-met={rule.met}
            className={cn("flex items-center gap-2 transition-colors duration-300", rule.met ? "text-positive" : "text-ink-500")}
          >
            {rule.met ? (
              <Check aria-hidden strokeWidth={3} className="size-3.5 shrink-0 animate-fade" />
            ) : (
              <Circle aria-hidden className="size-3 shrink-0 text-ink-300" />
            )}
            <span>
              {rule.label}
              <span className="sr-only">{rule.met ? " (met)" : " (not yet met)"}</span>
            </span>
          </li>
        ))}
      </ul>
      {length > PASSWORD_MAX && (
        <p data-testid="password-too-long" className="font-medium text-danger">
          Your password is {length} characters. Use no more than {PASSWORD_MAX}.
        </p>
      )}
      <p aria-live="polite" className="sr-only">
        {password ? `${met} of ${rules.length} password requirements met.` : ""}
      </p>
    </div>
  );
}
