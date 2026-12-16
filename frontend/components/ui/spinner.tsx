import { BRAND } from "@/components/brand/logo-assets";
import { cn } from "@/lib/utils";

/**
 * A small, localized loading mark: the DeyPay logo pulsing at text size, for
 * a control or section that is busy while the rest of the page stays usable.
 * There is no generic spinner anywhere in the app. Inside a button the mark
 * sits on a light tile so it stays legible on purple and dark buttons (the
 * logo is never recoloured).
 */
export function Spinner({ className, label }: { className?: string; label?: string }) {
  return (
    <span
      role={label ? "status" : undefined}
      className={cn(
        "inline-flex shrink-0 items-center justify-center in-data-[slot=button]:rounded-[0.3rem] in-data-[slot=button]:bg-paper in-data-[slot=button]:p-[0.18em]",
        className,
      )}
    >
      {/* eslint-disable-next-line @next/next/no-img-element -- a fixed, pre-sized local asset usable in server components */}
      <img
        src={BRAND.mark.src}
        width={BRAND.mark.width}
        height={BRAND.mark.height}
        alt=""
        aria-hidden
        draggable={false}
        data-brand-pulse=""
        className="h-[0.95em] w-auto select-none animate-mark-pulse will-change-transform"
      />
      {label && <span className="sr-only">{label}</span>}
    </span>
  );
}
