import Image from "next/image";
import { cn } from "@/lib/utils";
import { BRAND } from "./logo-assets";

/**
 * The DeyPay loading indicator: the official mark (public/brand/deypay-mark.png)
 * gently growing and shrinking. Its width follows `className`; the height keeps
 * the logo's own proportions. Decorative: the caller announces the state.
 * With reduced motion the global rule holds it still.
 */
export function BrandPulse({ className, priority = false }: { className?: string; priority?: boolean }) {
  return (
    <Image
      src={BRAND.mark.src}
      width={BRAND.mark.width}
      height={BRAND.mark.height}
      alt=""
      aria-hidden
      unoptimized
      priority={priority}
      draggable={false}
      data-brand-pulse=""
      className={cn("h-auto w-14 shrink-0 select-none animate-mark-pulse will-change-transform", className)}
    />
  );
}
