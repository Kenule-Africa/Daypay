import { ChevronLeft } from "lucide-react";
import { cookies } from "next/headers";
import Link from "next/link";
import { BrandLogo } from "@/components/brand/logo";
import { AuthSlideshow } from "./auth-slideshow";
import { INTRO_COOKIE } from "@/lib/intro";
import { IntroGate } from "./mobile-intro";

/**
 * Shared frame for sign-in, sign-up, verification and recovery. On desktop it fills the
 * viewport: the story panel on the left, the form on the right; only the form column scrolls,
 * and only when it must (short windows, zoom, long errors). `intro` asks for the first-visit
 * phone introduction; pages pass it only for plain /login and /register visits.
 */
export async function AuthShell({ children, intro }: { children: React.ReactNode; intro?: "login" | "register" }) {
  const showIntro = intro !== undefined && !(await cookies()).has(INTRO_COOKIE);
  const content = (
    <div className="flex min-h-dvh flex-col bg-surface px-5 pb-8 pt-[max(1.25rem,env(safe-area-inset-top))] sm:px-8 lg:h-full lg:min-h-0 lg:overflow-y-auto lg:bg-transparent lg:px-12 lg:py-8 xl:px-16">
      <header className="flex items-center justify-between">
        <Link href="/" aria-label="DeyPay home" className="inline-flex rounded-lg">
          <BrandLogo className="h-7 lg:h-8" label="" />
        </Link>
        <Link
          href="/"
          className="inline-flex h-10 items-center gap-1 rounded-full pl-2 pr-3 text-sm font-medium text-ink-500 transition-colors hover:bg-paper hover:text-ink-900"
        >
          <ChevronLeft aria-hidden className="size-[1.1rem]" />
          <span className="max-sm:sr-only">Back to home</span>
          <span className="sm:hidden">Home</span>
        </Link>
      </header>
      <main id="main" className="mx-auto flex w-full max-w-[25rem] flex-1 flex-col justify-center py-8 sm:max-w-form sm:py-10 lg:py-8">
        {children}
      </main>
    </div>
  );
  return (
    <div className="min-h-dvh bg-surface lg:grid lg:h-dvh lg:grid-cols-[minmax(0,1.02fr)_minmax(0,1fr)] lg:gap-3 lg:overflow-hidden lg:p-3">
      <AuthSlideshow />
      {showIntro ? <IntroGate page={intro}>{content}</IntroGate> : content}
    </div>
  );
}
