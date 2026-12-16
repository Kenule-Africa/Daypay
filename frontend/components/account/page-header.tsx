import { History } from "lucide-react";
import Link from "next/link";
import type * as React from "react";
import { HeaderUtilities } from "@/components/account/account-shell";
import { BackButton } from "@/components/account/back-button";
import { KycReminder } from "@/components/account/kyc-prompts";

/**
 * The app header of every screen except the wallet home: a back control and the screen's title,
 * left-aligned beside it, at one height on every device. It is the screen's only heading bar and
 * only back control. `back.href` is the parent screen, used after a reload or a direct visit.
 * `eyebrow` and `back.label` are accepted for older call sites but not shown.
 */
export function PageHeader({
  title,
  description,
  back,
  action,
  history,
  utilities = true,
}: {
  title: string;
  /** The transaction history this screen's activity appears in, e.g. "/app/activity?kind=cash_out". */
  history?: string;
  /** Notifications and support at the right; off on confirmation screens. */
  utilities?: boolean;
  /** A compact control at the right of the header, such as a settings link. */
  action?: React.ReactNode;
  description?: string;
  eyebrow?: string;
  back?: { href: string; label?: string };
}) {
  return (
    <>
      <header
        data-app-header
        className="sticky top-0 z-30 -mx-4 mb-4 bg-paper/88 px-3 pt-[env(safe-area-inset-top)] backdrop-blur-xl sm:-mx-6 sm:px-5 lg:-mx-8 lg:mb-5 lg:px-7 print:static print:mx-0 print:bg-transparent print:px-0"
      >
        <div className="flex h-14 items-center gap-1.5 lg:h-16">
          <span className="print:hidden">
            <BackButton fallback={back?.href ?? "/app"} />
          </span>
          <h1 className="min-w-0 flex-1 truncate font-display text-[1.0625rem] font-semibold tracking-tight text-ink-950 lg:text-xl">
            {title}
          </h1>
          <div className="flex shrink-0 items-center print:hidden">
            {action}
            {history && (
              <Link
                href={history}
                aria-label="History"
                className="inline-flex size-10 items-center justify-center rounded-full text-ink-700 transition-colors hover:bg-paper-2"
              >
                <History aria-hidden className="size-5" />
              </Link>
            )}
            {utilities && <HeaderUtilities className={history || action ? "max-[359px]:[&>a:last-child]:hidden" : undefined} />}
          </div>
        </div>
      </header>
      <KycReminder />
      {description && <p className="-mt-1 mb-5 max-w-2xl text-sm leading-relaxed text-ink-500 lg:mb-7">{description}</p>}
    </>
  );
}

/** A titled group of settings; tonal surface, no outline. */
export function Section({
  title,
  description,
  action,
  children,
  className,
}: {
  title: string;
  description?: React.ReactNode;
  action?: React.ReactNode;
  children: React.ReactNode;
  className?: string;
}) {
  return (
    <section className={`rounded-feature bg-surface p-5 shadow-soft sm:p-6 ${className ?? ""}`}>
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0">
          <h2 className="font-display text-base font-semibold text-ink-900">{title}</h2>
          {description && <p className="mt-1 text-sm leading-relaxed text-ink-500">{description}</p>}
        </div>
        {action}
      </div>
      <div className="mt-5">{children}</div>
    </section>
  );
}
