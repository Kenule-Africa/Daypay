"use client";

import { Landmark } from "lucide-react";
import Image from "next/image";
import * as React from "react";
import { bankLogoSrc, DEFAULT_BANK_LOGO } from "@/lib/bank-logos";
import { cn } from "@/lib/utils";

/**
 * An institution's logo by country and provider institution code, in a fixed
 * square so nothing shifts while it loads. Missing or failing logos fall back
 * to the default bank icon; the container is never empty or broken.
 */
export function BankLogo({
  code,
  name,
  country = "ng",
  className,
}: {
  code: string | null | undefined;
  /** The provider's institution name; when given, the logo is announced as "<name> logo". */
  name?: string;
  country?: string;
  className?: string;
}) {
  const src = bankLogoSrc(country, code);
  const [failed, setFailed] = React.useState<string[]>([]);
  const shown = failed.includes(src) ? DEFAULT_BANK_LOGO : src;
  const fallback = shown === DEFAULT_BANK_LOGO;
  // Even the default icon failing leaves a drawn icon, never a broken image.
  const drawn = failed.includes(DEFAULT_BANK_LOGO) && fallback;
  return (
    <span
      className={cn(
        "inline-flex size-10 shrink-0 items-center justify-center overflow-hidden rounded-full bg-paper-2 ring-1 ring-ink-900/5",
        className,
      )}
      data-bank-logo={fallback ? "default" : code ?? ""}
    >
      {drawn ? (
        <Landmark aria-hidden data-bank-logo-drawn className="size-[55%] text-ink-500" />
      ) : (
      <Image
        key={shown}
        src={shown}
        width={64}
        height={64}
        alt={name ? `${name} logo` : ""}
        aria-hidden={name ? undefined : true}
        unoptimized
        className={cn("object-contain", fallback ? "size-[55%]" : "size-full p-[12%]")}
        onError={() => setFailed(list => (list.includes(shown) ? list : [...list, shown]))}
      />
      )}
    </span>
  );
}
