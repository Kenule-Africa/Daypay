import { ServerCrash } from "lucide-react";

export function WalletsUnavailable() {
  return (
    <section className="rounded-feature bg-surface p-6 shadow-soft sm:p-8">
      <span className="inline-flex size-12 items-center justify-center rounded-feature bg-caution-soft text-caution">
        <ServerCrash aria-hidden className="size-6" />
      </span>
      <h2 className="mt-5 font-display text-xl font-semibold text-ink-950">We can&apos;t load your wallets right now</h2>
      <p className="mt-2 max-w-xl text-[0.9375rem] leading-relaxed text-ink-600">
        Your balances come from DeyPay&apos;s ledger, and it isn&apos;t responding. Nothing is shown rather than an out-of-date or
        estimated amount. Please try again in a moment.
      </p>
    </section>
  );
}
