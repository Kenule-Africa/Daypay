import Image from "next/image";
import type { ReactNode } from "react";
import { assetArtwork, currencyArtwork, networkArtwork, networkMark, tokenMark } from "@/lib/assets";
import { cn } from "@/lib/utils";

// One set of rules for every token, currency and network mark (DEC-057):
// the official artwork at its own proportions, no added white disc, border
// or wrapper. A neutral symbol mark stands in only when no artwork exists.

/** A verified asset logo, a currency's flag, or a neutral symbol mark. */
export function TokenIcon({ asset, className }: { asset: string; className?: string }) {
  const art = assetArtwork(asset);
  if (art) {
    return (
      <Image
        src={art.src}
        alt=""
        width={32}
        height={32}
        decoding="async"
        unoptimized
        className={cn("size-8 shrink-0 object-contain", className)}
      />
    );
  }
  const flag = currencyArtwork(asset);
  if (flag) {
    return (
      <Image
        src={flag.src}
        alt=""
        width={32}
        height={32}
        decoding="async"
        unoptimized
        className={cn("size-8 shrink-0 rounded-full object-cover", className)}
      />
    );
  }
  return (
    <span
      aria-hidden
      className={cn(
        "inline-flex size-8 shrink-0 items-center justify-center rounded-full bg-paper-2 text-[0.625rem] font-semibold text-ink-700",
        className,
      )}
    >
      {tokenMark(asset)}
    </span>
  );
}

/** An asset logo with its network mark in the corner, cut out of the logo. */
export function TokenOnNetwork({ asset, network, className }: { asset: string; network: string; className?: string }) {
  return (
    <span className={cn("relative inline-flex size-8 shrink-0", className)}>
      <TokenIcon asset={asset} className="size-full" />
      <NetworkIcon
        network={network}
        className="absolute -bottom-0.5 -right-0.5 size-[44%] rounded-full bg-surface text-[0.4rem] ring-2 ring-surface"
      />
    </span>
  );
}

/** A verified network logo, or a neutral label when no logo is available. */
export function NetworkIcon({ network, className }: { network: string; className?: string }) {
  const art = networkArtwork(network);
  if (art) {
    return (
      <Image
        src={art.src}
        alt=""
        width={20}
        height={20}
        decoding="async"
        unoptimized
        className={cn("size-5 shrink-0 object-contain", className)}
      />
    );
  }
  return (
    <span
      aria-hidden
      className={cn(
        "inline-flex size-5 shrink-0 items-center justify-center rounded-full bg-paper-2 text-[0.4rem] font-semibold text-ink-700",
        className,
      )}
    >
      {networkMark(network)}
    </span>
  );
}

/**
 * Two marks overlapping, for a movement between two assets, currencies or
 * institutions (USDC → GTBank, USDC → USDT, NGN → USDC). The first sits
 * in front, the second behind and to the right; both stay recognizable at every size.
 */
export function OverlapIcons({
  first,
  second,
  className,
  label,
}: {
  first: ReactNode;
  second: ReactNode;
  className?: string;
  label?: string;
}) {
  return (
    <span
      className={cn("relative inline-flex size-10 shrink-0", className)}
      role={label ? "img" : undefined}
      aria-label={label}
      aria-hidden={label ? undefined : true}
    >
      <span className="absolute bottom-0 right-0 inline-flex size-[68%] items-center justify-center overflow-hidden rounded-full bg-surface [&>*]:size-full">
        {second}
      </span>
      <span className="absolute left-0 top-0 inline-flex size-[68%] items-center justify-center overflow-hidden rounded-full bg-surface ring-2 ring-surface [&>*]:size-full">
        {first}
      </span>
    </span>
  );
}
