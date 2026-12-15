import Image from "next/image";

/** Full-screen loading state: the DeyPay mark alone, beating softly. */
export function AppLoader() {
  return (
    <div role="status" aria-live="polite" className="fixed inset-0 z-50 flex items-center justify-center bg-paper">
      <Image
        src="/brand/deypay-mark.png"
        alt=""
        width={208}
        height={160}
        priority
        className="h-auto w-16 animate-heartbeat will-change-transform motion-reduce:animate-none"
      />
      <span className="sr-only">Loading</span>
    </div>
  );
}
