import { networkMark, tokenMark } from "@/lib/assets";
import { cn } from "@/lib/utils";

/** A neutral text mark for an asset; no third-party artwork is used. */
export function TokenIcon({ asset, className }: { asset: string; className?: string }) {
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

/** An asset mark with a neutral network label in the corner. */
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

/** A neutral, original text mark for a network. */
export function NetworkIcon({ network, className }: { network: string; className?: string }) {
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
