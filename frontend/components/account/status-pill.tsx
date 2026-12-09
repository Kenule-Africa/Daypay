import { cn } from "@/lib/utils";
import type { Tone } from "@/lib/wallets";

const toneClass: Record<Tone, string> = {
  positive: "bg-positive-soft text-positive",
  caution: "bg-caution-soft text-caution",
  danger: "bg-danger-soft text-danger",
  neutral: "bg-paper-2 text-ink-600",
};

/** A status label in its tone; the words carry the meaning, colour only reinforces it. */
export function StatusPill({ label, tone, className }: { label: string; tone: Tone; className?: string }) {
  return (
    <span
      className={cn(
        "inline-flex w-fit shrink-0 items-center whitespace-nowrap rounded-full px-2.5 py-1 text-xs font-semibold",
        toneClass[tone],
        className,
      )}
    >
      {label}
    </span>
  );
}
