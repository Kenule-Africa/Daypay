import { ChevronLeft } from "lucide-react";
import { cookies } from "next/headers";
import Link from "next/link";
import { BrandLogo } from "@/components/brand/logo";
import { AuthSlideshow } from "./auth-slideshow";
import { INTRO_COOKIE } from "@/lib/intro";
import { IntroGate } from "./mobile-intro";

/**
 * Shared frame for sign-in, sign-up, verification and recovery.
 * - Phones: a white, app-like screen; the form starts near the top (it never
 *   re-centres when the keyboard opens) with comfortable side spacing.
 * - Desktop: a two-column composition, the form column on the left at a fixed
 *   reading width and an understated DeyPay panel on the right. Only the form
 *   column scrolls, and only when it must (short windows, zoom, long errors).
 * `intro` asks for the first-visit phone introduction; pages pass it only for
 * plain /login and /register visits.
 */
export async function AuthShell({ children, intro }: { children: React.ReactNode; intro?: "login" | "register" }) {
  const showIntro = intro !== undefined && !(await cookies()).has(INTRO_COOKIE);
  const content = (
    <div className="flex min-h-dvh flex-col bg-surface px-5 pb-[max(2rem,env(safe-area-inset-bottom))] pt-[max(1rem,env(safe-area-inset-top))] min-[400px]:px-6 sm:px-10 lg:h-full lg:min-h-0 lg:overflow-y-auto lg:px-14 lg:py-8 xl:px-20">
      <header className="flex h-12 items-center justify-between">
        <Link href="/" aria-label="DeyPay home" className="inline-flex rounded-lg">
          <BrandLogo className="h-6 sm:h-7" label="" />
        </Link>
        <Link
          href="/"
          className="-mr-2 inline-flex h-10 items-center gap-1 rounded-full pl-2 pr-3 text-sm font-medium text-ink-500 transition-colors hover:bg-paper hover:text-ink-900"
        >
          <ChevronLeft aria-hidden className="size-[1.1rem]" />
          <span className="max-sm:sr-only">Back to home</span>
          <span className="sm:hidden">Home</span>
        </Link>
      </header>
      <main
        id="main"
        className="mx-auto flex w-full max-w-[24rem] flex-1 flex-col pt-9 min-[400px]:pt-12 sm:max-w-[25rem] sm:justify-center sm:py-12 lg:py-10"
      >
        {children}
      </main>
      <p className="mx-auto hidden w-full max-w-[25rem] text-xs text-ink-400 lg:block">DeyPay is a product of Kenule Africa.</p>
    </div>
  );
  return (
    <div className="min-h-dvh bg-surface lg:grid lg:h-dvh lg:grid-cols-[minmax(0,1fr)_minmax(0,0.95fr)] lg:overflow-hidden">
      {showIntro ? <IntroGate page={intro}>{content}</IntroGate> : content}
      <AuthSlideshow />
    </div>
  );
}
