import { ArrowRight } from "lucide-react";
import Link from "next/link";
import DeyPayLogo from "./DeyPayLogo";
import s from "./deypay.module.css";

/** The closing call to action, in the showcase's original waitlist composition. */
export default function GetStarted({ signedIn = false }: { signedIn?: boolean }) {
  return (
    <section id="get-started" aria-labelledby="get-started-title" className="relative scroll-mt-16 overflow-hidden border-t border-(--dp-line) bg-white">
      <div className="relative mx-auto max-w-[40rem] px-5 py-20 text-center sm:px-8 lg:py-28">
        <div data-dp-reveal>
          <DeyPayLogo className="mx-auto w-[190px] sm:w-[230px]" />
          <h2
            id="get-started-title"
            className="mt-10 text-[2.4rem] leading-[1.02] font-semibold tracking-[-0.045em] text-(--dp-ink) sm:text-[3.6rem]"
          >
            Your dollars, <span className={`${s.serif} text-(--dp-plum)`}>ready</span> when you are.
          </h2>
          <p className="mx-auto mt-5 max-w-[32rem] text-[1.08rem] leading-relaxed text-(--dp-ink-500)">
            Dollars, naira and Africa, in one app.
          </p>
        </div>
        <div className="mt-10 flex flex-col justify-center gap-3 sm:flex-row" data-dp-reveal>
          {signedIn ? (
            <Link
              href="/app"
              className={`${s.btn} inline-flex h-[52px] items-center justify-center gap-2 rounded-full bg-(--dp-plum) px-7 text-[15px] font-semibold whitespace-nowrap text-white shadow-[0_14px_30px_-14px_rgba(91,26,123,0.8)] hover:bg-(--dp-plum-700)`}
            >
              Open DeyPay
              <ArrowRight aria-hidden="true" className="size-4" />
            </Link>
          ) : (
            <>
              <Link
                href="/register"
                className={`${s.btn} inline-flex h-[52px] items-center justify-center gap-2 rounded-full bg-(--dp-plum) px-7 text-[15px] font-semibold whitespace-nowrap text-white shadow-[0_14px_30px_-14px_rgba(91,26,123,0.8)] hover:bg-(--dp-plum-700)`}
              >
                Create account
                <ArrowRight aria-hidden="true" className="size-4" />
              </Link>
              <Link
                href="/login"
                className={`${s.btn} inline-flex h-[52px] items-center justify-center gap-2 rounded-full border border-(--dp-line-strong) bg-white px-7 text-[15px] font-semibold whitespace-nowrap text-(--dp-ink) hover:border-(--dp-ink-300)`}
              >
                Sign in
              </Link>
            </>
          )}
        </div>
      </div>
    </section>
  );
}
