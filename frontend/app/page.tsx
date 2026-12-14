import type { Metadata } from "next";
import { cookies } from "next/headers";
import DeyPayFooter from "@/components/site/DeyPayFooter";
import DeyPayHeader from "@/components/site/DeyPayHeader";
import DeyPayMotion from "@/components/site/DeyPayMotion";
import Ecosystem from "@/components/site/Ecosystem";
import Faq from "@/components/site/Faq";
import GetStarted from "@/components/site/GetStarted";
import GiftCards from "@/components/site/GiftCards";
import Global from "@/components/site/Global";
import Hero from "@/components/site/Hero";
import Journey from "@/components/site/Journey";
import Predictions from "@/components/site/Predictions";
import Trust from "@/components/site/Trust";
import UseCases from "@/components/site/UseCases";
import s from "@/components/site/deypay.module.css";
import { siteFonts } from "@/components/site/fonts";
import { SESSION_COOKIE } from "@/lib/server/session";

const title = "DeyPay | DeyPay in Naira. Hold Dollars.";
const description =
  "DeyPay, from Kenule Africa: USDC and USDT wallets, transfers by @username and naira payments to Nigerian banks. Create your account.";

export const metadata: Metadata = {
  title: { absolute: title },
  description,
  alternates: { canonical: "/" },
  openGraph: {
    title,
    description,
    siteName: "DeyPay",
    type: "website",
  },
  twitter: { card: "summary", title, description },
};

export default async function Home() {
  // Only selects which call to action to show; /app validates the session itself.
  const signedIn = (await cookies()).has(SESSION_COOKIE);
  return (
    <div className={`${s.page} ${siteFonts}`}>
      <DeyPayMotion />
      <a
        href="#main"
        className="sr-only focus:not-sr-only focus:fixed focus:top-3 focus:left-3 focus:z-[60] focus:rounded-full focus:bg-(--dp-ink) focus:px-5 focus:py-3 focus:text-[14px] focus:text-white"
      >
        Skip to content
      </a>
      <DeyPayHeader signedIn={signedIn} />
      <main id="main">
        <Hero signedIn={signedIn} />
        <Ecosystem />
        <UseCases />
        <Global />
        <Predictions />
        <GiftCards />
        <Journey />
        <Trust />
        <Faq />
        <GetStarted signedIn={signedIn} />
      </main>
      <DeyPayFooter />
    </div>
  );
}
