import Image from "next/image";
import Link from "next/link";
import { cn } from "@/lib/utils";
import { BRAND } from "./logo-assets";

// The official DeyPay logo files (public/logo1.png, the mark, and
// public/logo2.png, the full logo) are served through trimmed, down-scaled
// derivatives in public/brand built by scripts/brand-assets.mjs. The artwork,
// colours and proportions are never changed: the logo is dark purple on a
// transparent background, so on dark surfaces it sits on a light tile instead
// of being recoloured.
export { BRAND } from "./logo-assets";

type Surface = "light" | "dark";

const tile = "inline-flex items-center rounded-[0.7rem] bg-paper shadow-soft";

/** The DeyPay mark alone, for tight spaces. Height follows `className` (default 2rem). */
export function LogoMark({ className, surface = "light", label }: { className?: string; surface?: Surface; label?: string }) {
  const image = (
    <Image
      src={BRAND.mark.src}
      width={BRAND.mark.width}
      height={BRAND.mark.height}
      alt={label ?? ""}
      aria-hidden={label ? undefined : true}
      unoptimized
      priority
      className={cn("h-8 w-auto shrink-0 select-none", className)}
      draggable={false}
    />
  );
  return surface === "dark" ? <span className={cn(tile, "p-1.5")}>{image}</span> : image;
}

/** The full DeyPay logo (mark and name). Height follows `className` (default 1.75rem). */
export function BrandLogo({ className, surface = "light", label = "DeyPay" }: { className?: string; surface?: Surface; label?: string }) {
  const image = (
    <Image
      src={BRAND.full.src}
      width={BRAND.full.width}
      height={BRAND.full.height}
      alt={label}
      unoptimized
      priority
      className={cn("h-7 w-auto shrink-0 select-none", className)}
      draggable={false}
    />
  );
  return surface === "dark" ? <span className={cn(tile, "px-3 py-2")}>{image}</span> : image;
}

/** The full logo linking home (or `href`). */
export function Logo({
  href = "/",
  className,
  size,
  surface = "light",
  label = "DeyPay home",
}: {
  href?: string;
  className?: string;
  /** Classes for the image height, e.g. "h-6". */
  size?: string;
  surface?: Surface;
  label?: string;
}) {
  return (
    <Link href={href} aria-label={label} className={cn("inline-flex shrink-0 items-center rounded-lg", className)}>
      <BrandLogo surface={surface} className={size} label="" />
    </Link>
  );
}
