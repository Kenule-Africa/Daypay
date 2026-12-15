import type * as React from "react";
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
}: {
  title: string;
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
        className="sticky top-0 z-30 -mx-4 mb-4 bg-paper/88 px-3 pt-[env(safe-area-inset-top)] backdrop-blur-xl sm:-mx-6 sm:px-5 lg:-mx-10 lg:mb-6 lg:px-9 print:static print:mx-0 print:bg-transparent print:px-0"
      >
        <div className="flex h-14 items-center gap-1.5 lg:h-16">
          <span className="print:hidden">
            <BackButton fallback={back?.href ?? "/app"} />
          </span>
          <h1 className="min-w-0 flex-1 truncate font-display text-[1.0625rem] font-semibold tracking-tight text-ink-950 lg:text-xl">
            {title}
          </h1>
          {action && <div className="flex shrink-0 items-center print:hidden">{action}</div>}
        </div>
      </header>
      <KycReminder />
      {description && <p className="-mt-1 mb-5 max-w-2xl text-[0.9375rem] leading-relaxed text-ink-500 lg:mb-7">{description}</p>}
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
    <section className={`rounded-feature bg-surface p-5 shadow-soft sm:p-7 ${className ?? ""}`}>
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0">
          <h2 className="font-display text-lg font-semibold text-ink-900">{title}</h2>
          {description && <p className="mt-1 text-[0.9375rem] leading-relaxed text-ink-500">{description}</p>}
        </div>
        {action}
      </div>
      <div className="mt-5">{children}</div>
    </section>
  );
}
