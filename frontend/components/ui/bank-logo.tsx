"use client";

import { Landmark } from "lucide-react";
import Image from "next/image";
import * as React from "react";
import { bankLogoSrc, DEFAULT_BANK_LOGO } from "@/lib/bank-logos";
import { cn } from "@/lib/utils";

/**
 * An institution's logo by country, provider institution code and the name
 * the provider gave it, in a fixed square so nothing shifts while it loads.
 * Missing, mismatched or failing logos fall back to the default bank icon;
 * the container is never empty or broken. Decoration only: a logo is never
 * evidence that an institution or account is verified.
 */
export function BankLogo({
  code,
  name,
  announce = false,
  country = "ng",
  className,
}: {
  code: string | null | undefined;
  /** The provider's institution name for this code. */
  name: string | null | undefined;
  /** Announce the logo as "<name> logo" where the name isn't already shown beside it. */
  announce?: boolean;
  country?: string;
  className?: string;
}) {
  const src = bankLogoSrc(country, code, name);
  const [failed, setFailed] = React.useState<string[]>([]);
  const shown = failed.includes(src) ? DEFAULT_BANK_LOGO : src;
  const fallback = shown === DEFAULT_BANK_LOGO;
  // Even the default icon failing leaves a drawn icon, never a broken image.
  const drawn = failed.includes(DEFAULT_BANK_LOGO) && fallback;
  return (
    <span
      className={cn(
        "inline-flex size-10 shrink-0 items-center justify-center overflow-hidden rounded-[30%] ring-1 ring-ink-900/8",
        fallback ? "bg-paper-2" : "bg-white",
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
          alt={announce && name ? `${name} logo` : ""}
          aria-hidden={announce && name ? undefined : true}
          unoptimized
          className={cn("object-contain", fallback ? "size-[55%]" : "size-full p-[6%]")}
          onError={() => setFailed(list => (list.includes(shown) ? list : [...list, shown]))}
        />
      )}
    </span>
  );
}
