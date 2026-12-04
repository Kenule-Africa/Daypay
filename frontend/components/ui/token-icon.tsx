import Image from "next/image";
import { assetArtwork, ICON_CREDIT, networkArtwork, networkMark, tokenMark } from "@/lib/assets";
import { cn } from "@/lib/utils";

/** A verified asset logo, or a neutral symbol mark when no logo is available. */
export function TokenIcon({ asset, className }: { asset: string; className?: string }) {
  const art = assetArtwork(asset);
  if (art) {
    return (
      <Image
        src={art.src}
        alt=""
        width={36}
        height={36}
        decoding="async"
        className={cn("size-9 shrink-0 rounded-full bg-white object-contain", className)}
      />
    );
  }
  return (
    <span
      aria-hidden
      className={cn(
        "inline-flex size-9 shrink-0 items-center justify-center rounded-full bg-paper-2 text-[0.625rem] font-semibold text-ink-700",
        className,
      )}
    >
      {tokenMark(asset)}
    </span>
  );
}

/** An asset logo with its network mark in the corner. */
export function TokenOnNetwork({ asset, network, className }: { asset: string; network: string; className?: string }) {
  return (
    <span className={cn("relative inline-flex shrink-0", className)}>
      <TokenIcon asset={asset} className="size-full" />
      <NetworkIcon
        network={network}
        className="absolute -bottom-0.5 -right-0.5 size-[42%] rounded-full bg-surface text-[0.4rem] ring-2 ring-surface"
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
        className={cn("size-5 shrink-0 rounded-full bg-white object-contain", className)}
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

/** Visible attribution for the CoinGecko artwork. */
export function IconCredit({ className }: { className?: string }) {
  return (
    <p className={cn("text-[0.6875rem] text-ink-400", className)}>
      <a
        href="https://www.coingecko.com"
        target="_blank"
        rel="noopener noreferrer"
        className="underline underline-offset-2 hover:text-ink-600"
      >
        {ICON_CREDIT}
      </a>
    </p>
  );
}
