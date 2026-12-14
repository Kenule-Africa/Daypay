import type { CSSProperties } from "react";
import { ArrowDown, ArrowRight, ChartLine } from "lucide-react";
import Link from "next/link";
import { hero, heroScreen } from "@/components/site/data/deypay";
import { markets } from "@/components/site/data/deypay-markets";
import DeyPayLogo from "./DeyPayLogo";
import { GiftCardArt } from "./GiftCardArt";
import Phone from "./phone/Phone";
import { Flag, TokenIcon } from "./ui";
import s from "./deypay.module.css";

const delay = (ms: number) => ({ "--dp-delay": `${ms}ms` }) as CSSProperties;
const heroMarket = markets[0];

export default function Hero({ signedIn = false }: { signedIn?: boolean }) {
  return (
    <section id="top" aria-labelledby="hero-title" className="relative overflow-hidden">
      <div
        aria-hidden="true"
        className="pointer-events-none absolute inset-0 opacity-60"
        style={{
          backgroundImage:
            "linear-gradient(to right, var(--dp-line) 1px, transparent 1px), linear-gradient(to bottom, var(--dp-line) 1px, transparent 1px)",
          backgroundSize: "72px 72px",
          maskImage: "radial-gradient(ellipse 45% 70% at 75% 40%, black, transparent 75%)",
          WebkitMaskImage: "radial-gradient(ellipse 45% 70% at 75% 40%, black, transparent 75%)",
        }}
      />
      <div className="relative mx-auto grid max-w-[76rem] items-center gap-14 px-5 pt-10 pb-20 sm:px-8 sm:pt-16 lg:grid-cols-[minmax(0,1.1fr)_minmax(0,0.9fr)] lg:gap-10 lg:pt-20 lg:pb-28">
        <div className="max-w-[40rem]">
          <div className={`${s.rise} flex flex-wrap items-center gap-x-4 gap-y-3`} style={delay(0)}>
            <DeyPayLogo className="hidden w-[176px] sm:block" priority />
            <span className="inline-flex items-center gap-2 rounded-full border border-(--dp-line) bg-white px-3 py-1 text-[12px] font-medium whitespace-nowrap text-(--dp-ink-600)">
              <span aria-hidden="true" className="size-1.5 rounded-full bg-(--dp-plum)" />
              {hero.eyebrow}
            </span>
          </div>

          <h1
            id="hero-title"
            className={`${s.rise} mt-8 text-[2.35rem] leading-[1.02] font-semibold tracking-[-0.045em] text-(--dp-ink) min-[380px]:text-[2.6rem] sm:text-[3.6rem] lg:text-[3.9rem]`}
            style={delay(90)}
          >
            <span className="block">
              DeyPay in <span className={`${s.serif} text-(--dp-plum)`}>Naira.</span>
            </span>
            <span className="block">Hold Dollars.</span>
            <span className="block text-(--dp-ink-400)">
              Earn from Your <span className={`${s.serif} text-(--dp-plum-500)`}>Opinions.</span>
            </span>
          </h1>
          <p className={`${s.rise} mt-4`} style={delay(140)}>
            <span className="inline-flex items-center gap-2 rounded-full bg-(--dp-plum-50) px-3 py-1 text-[12px] font-semibold text-(--dp-plum)">
              <ChartLine aria-hidden="true" className="size-3.5" />
              Prediction markets: coming soon
            </span>
          </p>

          <p className={`${s.rise} mt-6 max-w-[32rem] text-[1.08rem] leading-relaxed text-(--dp-ink-500) sm:text-[1.2rem]`} style={delay(180)}>
            {hero.lead}
          </p>

          <div className={`${s.rise} mt-9 flex flex-col gap-3 sm:flex-row`} style={delay(260)}>
            <Link
              href={signedIn ? "/app" : "/register"}
              className={`${s.btn} inline-flex h-[52px] items-center justify-center gap-2 rounded-full bg-(--dp-plum) px-7 text-[15px] font-semibold whitespace-nowrap text-white shadow-[0_14px_30px_-14px_rgba(91,26,123,0.8)] hover:bg-(--dp-plum-700)`}
            >
              {signedIn ? "Open DeyPay" : "Get started"}
              <ArrowRight aria-hidden="true" className="size-4" />
            </Link>
            <a
              href="#product"
              className={`${s.btn} inline-flex h-[52px] items-center justify-center gap-2 rounded-full border border-(--dp-line-strong) bg-white px-7 text-[15px] font-semibold whitespace-nowrap text-(--dp-ink) hover:border-(--dp-ink-300)`}
            >
              Explore DeyPay
              <ArrowDown aria-hidden="true" className="size-4" />
            </a>
          </div>

          {/* Proof strip: assets, reach, markets. Pictures, not paragraphs. */}
          <ul className={`${s.rise} mt-12 grid grid-cols-3 gap-3 border-t border-(--dp-line) pt-6`} style={delay(340)}>
            <li>
              <span className="flex -space-x-1.5">
                <TokenIcon asset="USDC" size={26} className="ring-2 ring-white" />
                <TokenIcon asset="USDT" size={26} className="ring-2 ring-white" />
              </span>
              <span className="mt-2.5 block text-[13px] font-medium text-(--dp-ink-600)">Dollar wallets</span>
            </li>
            <li>
              <span className="flex -space-x-1">
                {["ng", "gh", "ke", "za", "sn"].map((iso) => (
                  <Flag key={iso} iso={iso} size={24} className="ring-2 ring-white" />
                ))}
              </span>
              <span className="mt-2.5 block text-[13px] font-medium text-(--dp-ink-600)">21 countries</span>
              <span className="block text-[11.5px] text-(--dp-ink-400)">Coming soon</span>
            </li>
            <li>
              <span className="flex h-[26px] items-center gap-1.5 text-(--dp-plum)">
                <ChartLine aria-hidden="true" className="size-5" strokeWidth={2} />
                <span className={`${s.tabular} text-[15px] font-semibold`}>{heroMarket.yes}%</span>
              </span>
              <span className="mt-2.5 block text-[13px] font-medium text-(--dp-ink-600)">African markets</span>
              <span className="block text-[11.5px] text-(--dp-ink-400)">Coming soon</span>
            </li>
          </ul>
        </div>

        <div className="relative mx-auto flex w-full max-w-[420px] flex-col items-center lg:max-w-none">
          <div className={`${s.phoneRise} relative`}>
            <div aria-hidden="true" className={s.halo} />
            {/* Supporting artefacts behind the phone, desktop only. */}
            <div aria-hidden="true" className="absolute top-[360px] -left-[120px] hidden -rotate-[9deg] xl:block">
              <GiftCardArt kind="shopping" value="$50" width={200} />
            </div>
            <Phone screen={heroScreen} screenKey="hero" className={`${s.deviceHover} relative`} />
            <div
              aria-hidden="true"
              className="absolute top-[92px] -right-[150px] z-10 hidden w-[210px] rotate-[4deg] rounded-[18px] bg-white p-3.5 shadow-[0_24px_50px_-28px_rgba(33,12,45,0.45)] ring-1 ring-(--dp-line) xl:block"
            >
              <span className="flex items-center gap-2 text-[11.5px] font-medium text-(--dp-ink-500)">
                <Flag iso="ng" size={16} /> Economy
              </span>
              <span className="mt-1.5 block text-[12.5px] leading-snug font-semibold text-(--dp-ink)">{heroMarket.short}</span>
              <span className="mt-2 flex items-center gap-2">
                <span className="flex h-1.5 flex-1 overflow-hidden rounded-full bg-(--dp-line)">
                  <span className="h-full bg-(--dp-plum)" style={{ width: `${heroMarket.yes}%` }} />
                </span>
                <span className={`${s.tabular} text-[12px] font-semibold text-(--dp-plum)`}>{heroMarket.yes}%</span>
              </span>
            </div>
          </div>
        </div>
      </div>
    </section>
  );
}
