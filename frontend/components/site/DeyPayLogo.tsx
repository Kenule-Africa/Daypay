import Image from "next/image";
import { BRAND } from "@/components/brand/logo-assets";

/**
 * The official DeyPay logo (public/brand/deypay-logo.png, built from public/logo2.png by
 * scripts/brand-assets.mjs). Set the width with className; the height follows.
 */
export default function DeyPayLogo({ className = "", priority = false }: { className?: string; priority?: boolean }) {
  return (
    <Image
      src={BRAND.full.src}
      alt="DeyPay"
      width={BRAND.full.width}
      height={BRAND.full.height}
      priority={priority}
      unoptimized
      draggable={false}
      className={`block h-auto select-none ${className}`}
    />
  );
}
