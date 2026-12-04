import { assetArtwork, ICON_CREDIT, networkArtwork } from "@/lib/assets";
import { cn } from "@/lib/utils";

/** A stablecoin's logo, or its symbol when DEYPAY has no verified artwork for it. */
export function TokenIcon({ asset, className }: { asset: string; className?: string }) {
  const art = assetArtwork(asset);
  if (!art) {
    return (
      <span
        aria-hidden
        className={cn(
          "inline-flex size-9 shrink-0 items-center justify-center rounded-full bg-paper-2 text-[0.625rem] font-semibold text-ink-700",
          className,
        )}
      >
        {asset.slice(0, 4)}
      </span>
    );
  }
  return (
    // eslint-disable-next-line @next/next/no-img-element -- a small static logo served from /public; no optimisation needed
    <img
      src={art.src}
      alt=""
      width={36}
      height={36}
      decoding="async"
      className={cn("size-9 shrink-0 rounded-full bg-white object-contain", className)}
    />
  );
}

/** A token logo with its network's logo in the corner, e.g. USDC on Solana. */
export function TokenOnNetwork({ asset, network, className }: { asset: string; network: string; className?: string }) {
  const art = networkArtwork(network);
  return (
    <span className={cn("relative inline-flex shrink-0", className)}>
      <TokenIcon asset={asset} className="size-full" />
      {art && (
        // eslint-disable-next-line @next/next/no-img-element -- a small static logo served from /public
        <img
          src={art.src}
          alt=""
          width={16}
          height={16}
          decoding="async"
          className="absolute -bottom-0.5 -right-0.5 size-[42%] rounded-full bg-white object-contain ring-2 ring-surface"
        />
      )}
    </span>
  );
}

/** A network's logo, or nothing when there is no verified artwork for it. */
export function NetworkIcon({ network, className }: { network: string; className?: string }) {
  const art = networkArtwork(network);
  if (!art) return null;
  return (
    // eslint-disable-next-line @next/next/no-img-element -- a small static logo served from /public
    <img
      src={art.src}
      alt=""
      width={20}
      height={20}
      decoding="async"
      className={cn("size-5 shrink-0 rounded-full bg-white object-contain", className)}
    />
  );
}

/** Attribution for the token artwork, shown wherever the logos appear. */
export function IconCredit({ className }: { className?: string }) {
  return <p className={cn("text-[0.6875rem] text-ink-400", className)}>{ICON_CREDIT}</p>;
}
