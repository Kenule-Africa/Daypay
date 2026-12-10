import { qrModules, qrPath } from "@/lib/deposits";
import { cn } from "@/lib/utils";

/**
 * A QR code of exactly `value`. `kind` labels it so a DeyPay code is never
 * mistaken for a blockchain address: internal codes carry the DeyPay badge
 * and caption, and only the deposit page shows address codes.
 */
export function QrCode({
  value,
  label,
  caption,
  internal = true,
  className,
}: {
  value: string;
  label: string;
  caption: string;
  internal?: boolean;
  className?: string;
}) {
  const modules = qrModules(value);
  const size = modules.length;
  return (
    <figure className={cn("flex flex-col items-center gap-2", className)}>
      <div className="relative rounded-panel bg-white p-2 shadow-soft">
        <svg
          role="img"
          aria-label={label}
          viewBox={`0 0 ${size} ${size}`}
          shapeRendering="crispEdges"
          className="size-52 sm:size-56"
          data-qr-value={value}
          data-qr-kind={internal ? "deypay" : "address"}
        >
          <rect width={size} height={size} className="fill-white" />
          <path d={qrPath(modules)} className="fill-ink-950" />
        </svg>
        {internal && (
          <span className="absolute -top-2 left-1/2 -translate-x-1/2 rounded-full bg-brand-600 px-2.5 py-0.5 text-[0.6875rem] font-semibold uppercase tracking-[0.08em] text-white shadow-soft">
            DeyPay
          </span>
        )}
      </div>
      <figcaption className="max-w-60 text-center text-xs leading-relaxed text-ink-500">{caption}</figcaption>
    </figure>
  );
}
