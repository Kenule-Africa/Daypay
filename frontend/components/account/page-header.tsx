import type * as React from "react";
import { ArrowLeft } from "lucide-react";
import Link from "next/link";

/**
 * One clear page title. `back` adds a link to the parent screen (for example Profile).
 * `eyebrow` is accepted for older call sites but not shown: it only repeated the title.
 */
export function PageHeader({
  title,
  description,
  back,
  action,
}: {
  title: string;
  /** A compact control beside the title, such as a settings link. */
  action?: React.ReactNode;
  description?: string;
  eyebrow?: string;
  back?: { href: string; label: string };
}) {
  return (
    <header className="mb-6 lg:mb-8">
      {back && (
        <Link
          href={back.href}
          className="-ml-1 mb-3 inline-flex h-9 items-center gap-1.5 rounded-full pl-1 pr-3 text-sm font-medium text-ink-500 transition-colors hover:text-ink-900"
        >
          <ArrowLeft aria-hidden className="size-4" /> {back.label}
        </Link>
      )}
      <div className="flex items-center justify-between gap-3">
        <h1 className="font-display text-[1.75rem] font-semibold leading-tight tracking-tight text-ink-950 sm:text-4xl">{title}</h1>
        {action}
      </div>
      {description && <p className="mt-2 max-w-2xl text-[0.9375rem] leading-relaxed text-ink-500 sm:text-base">{description}</p>}
    </header>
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
