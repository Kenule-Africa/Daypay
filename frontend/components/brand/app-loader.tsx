import Image from "next/image";
import { cn } from "@/lib/utils";

type Placement = "screen" | "area" | "inline";

/**
 * The DeyPay loading state: the mark alone, beating softly, never with text.
 * - screen: covers the viewport (app start, sign-in checks)
 * - area: fills the page content below the app's own navigation
 * - inline: a small mark inside a section that is still loading
 */
export function AppLoader({ placement = "screen", label = "Loading", className }: { placement?: Placement; label?: string; className?: string }) {
  return (
    <div
      role="status"
      aria-live="polite"
      className={cn(
        "flex items-center justify-center",
        placement === "screen" && "fixed inset-0 z-[70] bg-paper",
        placement === "area" && "min-h-[60dvh] w-full",
        placement === "inline" && "py-6",
        className,
      )}
    >
      <Image
        src="/brand/deypay-mark.png"
        alt=""
        width={208}
        height={160}
        priority={placement !== "inline"}
        className={cn("h-auto animate-heartbeat will-change-transform", placement === "inline" ? "w-8" : "w-14")}
      />
      <span className="sr-only">{label}</span>
    </div>
  );
}
