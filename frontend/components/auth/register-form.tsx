"use client";

import { ArrowLeft, ArrowRight, AtSign, Check, CircleAlert, Mail, MailCheck, Phone } from "lucide-react";
import Link from "next/link";
import * as React from "react";
import { AuthHeading } from "@/components/auth/auth-heading";
import { NewPasswordFields } from "@/components/auth/new-password-fields";
import { ResendVerification } from "@/components/auth/resend-verification";
import { useUsernameAvailability, type Availability } from "@/components/auth/use-username-availability";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, Input, inputClass } from "@/components/ui/field";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { describeFailure } from "@/lib/api";
import type { LegalDocument } from "@/lib/contracts";
import type { Country } from "@/lib/countries";
import { cn } from "@/lib/utils";
import {
  newPasswordReady,
  normalizePhone,
  passwordAccepted,
  usernameHandle,
  validEmail,
  validName,
  validPhone,
} from "@/lib/validation";

type Legal = { terms: LegalDocument; privacy: LegalDocument };

type Form = {
  first_name: string;
  last_name: string;
  country_code: string;
  email: string;
  phone: string;
  username: string;
  password: string;
  /** Checked in the browser only; never sent. */
  password_confirmation: string;
};

type Errors = Partial<Record<keyof Form, string>>;

const steps = ["About you", "Contact", "Security"] as const;

const stepFields: (keyof Form)[][] = [
  ["first_name", "last_name", "country_code"],
  ["email", "phone"],
  ["username", "password", "password_confirmation"],
];

function validate(form: Form, fields: (keyof Form)[]): Errors {
  const errors: Errors = {};
  for (const field of fields) {
    switch (field) {
      case "first_name":
        if (!validName(form.first_name)) errors.first_name = "Enter your first name as it appears on your ID.";
        break;
      case "last_name":
        if (!validName(form.last_name)) errors.last_name = "Enter your last name as it appears on your ID.";
        break;
      case "country_code":
        if (!/^[A-Z]{2}$/.test(form.country_code)) errors.country_code = "Choose your country of residence.";
        break;
      case "email":
        if (!validEmail(form.email)) errors.email = "Enter a valid email address.";
        break;
      case "phone":
        if (!validPhone(form.phone)) errors.phone = "Enter your number with its country code, for example +234 801 234 5678.";
        break;
      case "username":
        if (!usernameHandle(form.username))
          errors.username = "Use 3–30 letters, numbers, underscores or dots. It can't start or end with a dot.";
        break;
      case "password":
        if (!passwordAccepted(form.password)) errors.password = "Your password doesn't meet every requirement yet.";
        break;
      case "password_confirmation":
        if (form.password_confirmation !== form.password) errors.password_confirmation = "The passwords don't match.";
        break;
    }
  }
  return errors;
}

export function RegisterForm({ countries, legal }: { countries: Country[]; legal: Legal | null }) {
  const [step, setStep] = React.useState(0);
  const [form, setForm] = React.useState<Form>({
    first_name: "",
    last_name: "",
    country_code: "NG",
    email: "",
    phone: "",
    username: "",
    password: "",
    password_confirmation: "",
  });
  const [errors, setErrors] = React.useState<Errors>({});
  const [failure, setFailure] = React.useState<string | null>(null);
  const [pending, setPending] = React.useState(false);
  const [sentTo, setSentTo] = React.useState<string | null>(null);
  const headingRef = React.useRef<HTMLHeadingElement>(null);
  const availability = useUsernameAvailability(form.username);
  const sendBlocking = useBlockingRequest();

  const set = <K extends keyof Form>(key: K, value: Form[K]) => {
    setForm(current => ({ ...current, [key]: value }));
    setErrors(current => ({ ...current, [key]: undefined }));
  };

  // Move focus to the new step's heading when the step changes, not on first load.
  const firstRender = React.useRef(true);
  React.useEffect(() => {
    if (firstRender.current) {
      firstRender.current = false;
      return;
    }
    headingRef.current?.focus();
  }, [step]);

  if (!legal) {
    return (
      <>
        <AuthHeading title="Create your account" />
        <Notice tone="warning" className="mt-7" title="Registration is temporarily unavailable">
          We couldn&apos;t load the current Terms and Conditions and Privacy Notice, which you need before signing
          up. Please try again shortly.
        </Notice>
      </>
    );
  }

  if (sentTo) return <RegistrationSent email={sentTo} onRestart={() => setSentTo(null)} />;

  function next(event: React.FormEvent) {
    event.preventDefault();
    const found = validate(form, stepFields[step]);
    setErrors(found);
    if (Object.keys(found).length > 0) return;
    if (step < steps.length - 1) {
      setStep(step + 1);
      return;
    }
    void submit();
  }

  async function submit() {
    if (!legal) return;
    setPending(true);
    setFailure(null);
    const email = form.email.trim();
    const result = await sendBlocking("/api/v1/auth/register", {
      method: "POST",
      session: "omit",
      json: {
        first_name: form.first_name.trim(),
        last_name: form.last_name.trim(),
        country_code: form.country_code,
        email,
        phone: normalizePhone(form.phone),
        username: usernameHandle(form.username) ?? form.username,
        password: form.password,
        // The agreement notice beside Create account names both documents (with links to these
        // exact versions); pressing it is the affirmative act. These are sent only from that
        // submission, never pre-set or inferred elsewhere.
        terms_version: legal.terms.version,
        privacy_version: legal.privacy.version,
        accept_terms: true,
        acknowledge_privacy_notice: true,
      },
    });
    setPending(false);
    if (result.ok) {
      setForm(current => ({ ...current, password: "", password_confirmation: "" }));
      setSentTo(email);
      return;
    }
    if (result.status === 422 || result.status === 400) {
      setFailure(
        "We couldn't accept these details. Check each step, and choose a different password if this one is commonly used or appears in a known data breach. If the legal documents were just updated, refresh the page.",
      );
    } else {
      setFailure(describeFailure(result, "Registration"));
    }
  }

  return (
    <>
      <AuthHeading title="Create your account" description="It takes about a minute. You'll confirm your email next." />
      <ol aria-label="Registration progress" className="mt-8 grid grid-cols-3 gap-2">
        {steps.map((label, index) => (
          <li key={label} aria-current={index === step ? "step" : undefined}>
            <span
              className={cn(
                "block h-1 rounded-full transition-colors duration-500 ease-out-expo",
                index <= step ? "bg-brand-500" : "bg-paper-3",
              )}
            />
            <span className={cn("mt-2 block text-xs font-medium", index === step ? "text-ink-900" : "text-ink-400")}>
              {index < step ? <Check aria-hidden className="mr-1 inline size-3 text-brand-500" /> : null}
              {label}
            </span>
          </li>
        ))}
      </ol>

      <form noValidate onSubmit={next} className="mt-8">
        <h2 ref={headingRef} tabIndex={-1} className="font-display text-xl font-semibold text-ink-900 outline-none">
          {["Tell us about yourself", "How we'll reach you", "Secure your account"][step]}
        </h2>
        <div key={step} className="mt-5 grid animate-rise gap-5">
          {step === 0 && (
            <>
              <div className="grid gap-5 sm:grid-cols-2">
                <Field label="First name" error={errors.first_name}>
                  {({ id, describedBy, invalid }) => (
                    <Input
                      id={id}
                      autoComplete="given-name"
                      value={form.first_name}
                      onChange={event => set("first_name", event.target.value)}
                      aria-describedby={describedBy}
                      invalid={invalid}
                    />
                  )}
                </Field>
                <Field label="Last name" error={errors.last_name}>
                  {({ id, describedBy, invalid }) => (
                    <Input
                      id={id}
                      autoComplete="family-name"
                      value={form.last_name}
                      onChange={event => set("last_name", event.target.value)}
                      aria-describedby={describedBy}
                      invalid={invalid}
                    />
                  )}
                </Field>
              </div>
              <Field
                label="Country of residence"
                error={errors.country_code}
                hint="Use your legal name, as it appears on your ID."
              >
                {({ id, describedBy, invalid }) => (
                  <select
                    id={id}
                    autoComplete="country"
                    value={form.country_code}
                    onChange={event => set("country_code", event.target.value)}
                    aria-describedby={describedBy}
                    aria-invalid={invalid || undefined}
                    className={cn(inputClass, "appearance-none bg-[length:1rem] bg-[right_1rem_center] bg-no-repeat pr-10")}
                    style={{
                      backgroundImage:
                        "url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%23625d6c' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='m6 9 6 6 6-6'/%3E%3C/svg%3E\")",
                    }}
                  >
                    {countries.map(country => (
                      <option key={country.code} value={country.code}>
                        {country.name}
                      </option>
                    ))}
                  </select>
                )}
              </Field>
            </>
          )}

          {step === 1 && (
            <>
              <Field label="Email address" error={errors.email} hint="We'll send a link to confirm it's yours.">
                {({ id, describedBy, invalid }) => (
                  <Input
                    id={id}
                    type="email"
                    inputMode="email"
                    autoComplete="email"
                    autoCapitalize="none"
                    spellCheck={false}
                    placeholder="you@example.com"
                    leading={<Mail />}
                    value={form.email}
                    onChange={event => set("email", event.target.value)}
                    aria-describedby={describedBy}
                    invalid={invalid}
                  />
                )}
              </Field>
              <Field
                label="Mobile number"
                error={errors.phone}
                hint="Include your country code."
              >
                {({ id, describedBy, invalid }) => (
                  <Input
                    id={id}
                    type="tel"
                    inputMode="tel"
                    autoComplete="tel"
                    placeholder="+234 801 234 5678"
                    leading={<Phone />}
                    value={form.phone}
                    onChange={event => set("phone", event.target.value)}
                    aria-describedby={describedBy}
                    invalid={invalid}
                  />
                )}
              </Field>
            </>
          )}

          {step === 2 && (
            <>
              <Field
                label="Username"
                error={errors.username}
                status={<AvailabilityStatus state={availability} />}
                hint="People pay you on DeyPay with this."
              >
                {({ id, describedBy, invalid }) => (
                  <Input
                    id={id}
                    autoComplete="username"
                    autoCapitalize="none"
                    spellCheck={false}
                    maxLength={31}
                    leading={<AtSign />}
                    value={form.username}
                    onChange={event => set("username", event.target.value.trim())}
                    aria-describedby={describedBy}
                    invalid={invalid}
                  />
                )}
              </Field>
              <NewPasswordFields
                password={form.password}
                confirmation={form.password_confirmation}
                onPasswordChange={value => set("password", value)}
                onConfirmationChange={value => set("password_confirmation", value)}
                error={errors.password}
                disabled={pending}
              />
            </>
          )}
        </div>

        {failure && (
          <Notice tone="error" className="mt-6">
            {failure}
          </Notice>
        )}

        {step === steps.length - 1 && (
          <div className="mt-7 grid gap-2">
            {(legal.terms.status === "sandbox_draft" || legal.privacy.status === "sandbox_draft") && (
              <Badge tone="caution" className="w-fit">
                Sandbox draft documents
              </Badge>
            )}
            <p className="text-[0.8125rem] leading-relaxed text-ink-500">
              By creating an account, you agree to our <LegalLink document={legal.terms}>Terms and Conditions</LegalLink> and
              acknowledge our <LegalLink document={legal.privacy}>Privacy Notice</LegalLink>.
            </p>
          </div>
        )}

        <div className="mt-6 flex items-center gap-3">
          {step > 0 && (
            <Button type="button" variant="quiet" size="lg" onClick={() => setStep(step - 1)} disabled={pending}>
              <ArrowLeft aria-hidden /> Back
            </Button>
          )}
          <Button
            type="submit"
            size="lg"
            disabled={pending || (step === steps.length - 1 && !newPasswordReady(form.password, form.password_confirmation))}
            className="flex-1"
          >
            {step < steps.length - 1 ? (
              <>
                Continue <ArrowRight aria-hidden />
              </>
            ) : (
              "Create account"
            )}
          </Button>
        </div>
      </form>
      <p className="mt-8 text-center text-sm text-ink-500">
        Already have an account?{" "}
        <Link href="/login" className="rounded-md font-medium text-brand-600 hover:text-brand-700">
          Sign in
        </Link>
      </p>
    </>
  );
}

function LegalLink({ document, children }: { document: LegalDocument; children: React.ReactNode }) {
  return (
    <Link
      href={`/legal/${encodeURIComponent(document.document_id)}/${encodeURIComponent(document.version)}`}
      target="_blank"
      className="font-medium text-ink-800 underline decoration-ink-300 underline-offset-2 transition-colors hover:text-brand-600 hover:decoration-brand-300"
    >
      {children}
      <span className="sr-only"> (opens in a new tab)</span>
    </Link>
  );
}

function AvailabilityStatus({ state }: { state: Availability }) {
  switch (state) {
    case "checking":
      return (
        <span className="flex items-center gap-2 text-ink-500">
          <Spinner /> Checking availability…
        </span>
      );
    case "available":
      return (
        <span className="flex items-center gap-1.5 font-medium text-positive">
          <Check aria-hidden className="size-4" /> Available right now
        </span>
      );
    case "taken":
      return (
        <span className="flex items-center gap-1.5 font-medium text-danger">
          <CircleAlert aria-hidden className="size-4" /> Not available. Try another username.
        </span>
      );
    case "limited":
      return <span className="text-ink-500">Too many checks. We&apos;ll confirm when you create your account.</span>;
    case "error":
      return <span className="text-ink-500">We couldn&apos;t check this username right now.</span>;
    default:
      return null;
  }
}

function RegistrationSent({ email, onRestart }: { email: string; onRestart: () => void }) {
  return (
    <div className="animate-rise">
      <span className="inline-flex size-14 items-center justify-center rounded-feature bg-brand-50 text-brand-600">
        <MailCheck aria-hidden className="size-7" />
      </span>
      <h1 tabIndex={-1} className="mt-7 font-display text-2xl font-semibold leading-tight tracking-tight text-ink-950 sm:text-[1.75rem]">
        Check your inbox
      </h1>
      <p className="mt-3 text-[1.0625rem] leading-relaxed text-ink-600">
        If these details can be used for a new account, we&apos;ve sent a verification link to{" "}
        <span className="font-semibold text-ink-900">{email}</span>. Open it on this device to confirm your email,
        then sign in.
      </p>
      <p className="mt-3 text-sm leading-relaxed text-ink-500">
        For your security we show this message in every case, so it doesn&apos;t reveal whether an account already
        exists. The link expires, so use it soon.
      </p>
      <div className="mt-8 grid gap-3">
        <Button asChild size="lg">
          <Link href="/login">Go to sign in</Link>
        </Button>
        <ResendVerification email={email} />
        <Button variant="ghost" onClick={onRestart}>
          Use a different email
        </Button>
      </div>
    </div>
  );
}
