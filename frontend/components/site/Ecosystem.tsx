import type { CSSProperties, ReactNode } from "react";
import { ArrowDownLeft, ArrowLeftRight, ArrowUpRight, AtSign, BadgeCheck, Landmark } from "lucide-react";
import { markets } from "@/components/site/data/deypay-markets";
import { GiftCardArt } from "./GiftCardArt";
import { Flag, SectionHead, SoonTag, TokenIcon } from "./ui";
import s from "./deypay.module.css";

const delay = (ms: number) => ({ "--dp-delay": `${ms}ms` }) as CSSProperties;

/**
 * The product at a glance. Each live capability gets one quiet visual that shows what it does;
 * capabilities still on the way are grouped separately and labelled. No amounts or balances are
 * shown here, so nothing reads as a real account.
 */
export default function Ecosystem() {
  return (
    <section id="product" aria-labelledby="product-title" className="scroll-mt-20 border-t border-(--dp-line)">
      <div className="mx-auto max-w-[76rem] px-5 py-20 sm:px-8 lg:py-28">
        <SectionHead
          id="product-title"
          eyebrow="One app"
          title="Everything money does,"
          accent="in one place."
          lead="Hold digital dollars, pay people and banks, and see every move."
        />

        <ul className="mt-12 grid gap-3 sm:grid-cols-2 sm:gap-4 lg:mt-16 lg:grid-cols-6">
          <Tile
            className="sm:col-span-2 lg:col-span-4"
            href="#use-cases"
            title="Dollar wallets"
            line="USDC and USDT, side by side. Receive from anywhere."
            index={0}
            wide
          >
            <WalletsArt />
          </Tile>
          <Tile className="lg:col-span-2" href="#use-cases" title="Pay by @username" line="Instant between DeyPay users." index={1}>
            <UsernameArt />
          </Tile>
          <Tile className="lg:col-span-2" href="#use-cases" title="Pay Anyone" line="Naira to any Nigerian bank account." index={2}>
            <BankArt />
          </Tile>
          <Tile className="lg:col-span-2" href="#journey" title="Convert" line="Between USDC and USDT, with a clear quote." index={3}>
            <ConvertArt />
          </Tile>
          <Tile className="sm:col-span-2 lg:col-span-2" href="#journey" title="One history" line="Every move, with a receipt." index={4}>
            <HistoryArt />
          </Tile>
        </ul>

        <div className="mt-14 lg:mt-20" data-dp-reveal>
          <div className="flex items-center gap-3">
            <h3 className="text-[15px] font-semibold tracking-[-0.01em] text-(--dp-ink)">On the way</h3>
            <span aria-hidden="true" className="h-px flex-1 bg-(--dp-line)" />
          </div>
          <ul className="mt-5 grid gap-3 sm:grid-cols-3 sm:gap-4">
            <Upcoming href="#global" title="Send across Africa" line="21 countries, 17 currencies">
              <span className="flex -space-x-1.5">
                {["ng", "gh", "ke", "za", "sn"].map((iso) => (
                  <Flag key={iso} iso={iso} size={22} className="ring-2 ring-white" />
                ))}
              </span>
            </Upcoming>
            <Upcoming href="#markets" title="African markets" line="Follow real African outcomes">
              <MarketArt />
            </Upcoming>
            <Upcoming href="#gift-cards" title="Gift cards" line="Buy or sell, settled in USDT">
              <span className="-my-2 -rotate-6">
                <GiftCardArt kind="shopping" width={78} />
              </span>
            </Upcoming>
          </ul>
        </div>
      </div>
    </section>
  );
}

function Tile({
  href,
  title,
  line,
  index,
  wide = false,
  className = "",
  children,
}: {
  href: string;
  title: string;
  line: string;
  index: number;
  wide?: boolean;
  className?: string;
  children: ReactNode;
}) {
  return (
    <li className={className} data-dp-reveal style={delay((index % 3) * 70)}>
      <a
        href={href}
        className={`${s.lift} group relative flex h-full flex-col overflow-hidden rounded-[24px] bg-(--dp-paper) p-5 sm:p-6 ${
          wide ? "lg:flex-row lg:items-center lg:gap-10 lg:p-8" : ""
        }`}
      >
        <div
          aria-hidden="true"
          className={`flex h-[148px] items-center justify-center ${wide ? "lg:order-2 lg:h-[188px] lg:flex-1" : ""}`}
        >
          {children}
        </div>
        <div className={`mt-5 ${wide ? "lg:order-1 lg:mt-0 lg:max-w-[16rem]" : ""}`}>
          <span className="flex items-center justify-between gap-3">
            <span className={`block font-semibold tracking-[-0.015em] text-(--dp-ink) ${wide ? "text-[19px] lg:text-[24px]" : "text-[17px]"}`}>
              {title}
            </span>
            <ArrowUpRight
              aria-hidden="true"
              className="size-4 shrink-0 text-(--dp-ink-300) transition-[transform,color] duration-300 group-hover:translate-x-0.5 group-hover:-translate-y-0.5 group-hover:text-(--dp-plum) group-focus-visible:text-(--dp-plum)"
            />
          </span>
          <span className="mt-1.5 block text-[14px] leading-snug text-(--dp-ink-500)">{line}</span>
        </div>
      </a>
    </li>
  );
}

function Upcoming({ href, title, line, children }: { href: string; title: string; line: string; children: ReactNode }) {
  return (
    <li>
      <a
        href={href}
        className={`${s.lift} group flex h-full items-center gap-4 rounded-[20px] bg-white p-4 shadow-[0_1px_2px_rgba(20,15,25,0.04),0_10px_30px_-22px_rgba(33,12,45,0.35)] ring-1 ring-(--dp-line) sm:p-5`}
      >
        <span aria-hidden="true" className="flex h-12 w-[92px] shrink-0 items-center justify-center">
          {children}
        </span>
        <span className="min-w-0 flex-1">
          <span className="block text-[15px] font-semibold text-(--dp-ink)">{title}</span>
          <span className="mt-0.5 block text-[13px] text-(--dp-ink-500)">{line}</span>
          <SoonTag className="mt-2" />
        </span>
      </a>
    </li>
  );
}

/* ------------------------------------------------------------------ */
/* Tile visuals: small compositions, no figures.                       */
/* ------------------------------------------------------------------ */

function WalletsArt() {
  return (
    <span className="relative flex h-full w-full max-w-[25rem] items-center justify-center">
      {(["USDT", "USDC"] as const).map((asset, index) => (
        <span
          key={asset}
          className="absolute flex h-[104px] w-[min(15rem,78%)] flex-col justify-between rounded-[18px] p-4 text-white shadow-[0_18px_40px_-22px_rgba(33,12,45,0.55)] lg:h-[124px]"
          style={{
            background:
              asset === "USDC"
                ? "linear-gradient(140deg, var(--dp-plum-500) 0%, var(--dp-plum-800) 100%)"
                : "linear-gradient(140deg, #2d2734 0%, var(--dp-ink) 100%)",
            transform: index === 0 ? "translate(10%, -38px) rotate(4deg)" : "translate(-6%, 22px) rotate(-3deg)",
          }}
        >
          <span className="flex items-center justify-between">
            <span className="flex items-center gap-2 text-[13px] font-semibold">
              <TokenIcon asset={asset} size={24} className="ring-2 ring-white/20" />
              {asset}
            </span>
            <span className="text-[11px] font-medium text-white/60">{asset === "USDC" ? "USD Coin" : "Tether USD"}</span>
          </span>
          <span className="flex items-end justify-between">
            <span className="grid gap-1.5">
              <span className="block h-2 w-20 rounded-full bg-white/35" />
              <span className="block h-1.5 w-12 rounded-full bg-white/20" />
            </span>
            <span className="flex items-center gap-1 rounded-full bg-white/12 px-2 py-1 text-[10.5px] font-medium text-white/85">
              <ArrowDownLeft className="size-3" /> Receive
            </span>
          </span>
        </span>
      ))}
    </span>
  );
}

function UsernameArt() {
  return (
    <span className="flex w-full max-w-[15rem] flex-col gap-2.5">
      <span className="flex items-center gap-3 rounded-[16px] bg-white p-3 shadow-[0_10px_30px_-22px_rgba(33,12,45,0.45)]">
        <span className="flex size-9 items-center justify-center rounded-full bg-(--dp-plum-100) text-[12px] font-semibold text-(--dp-plum)">AO</span>
        <span className="min-w-0 flex-1">
          <span className="block text-[13px] font-semibold text-(--dp-ink)">Amaka Okoro</span>
          <span className="flex items-center gap-0.5 text-[12px] text-(--dp-ink-500)">
            <AtSign className="size-3" />
            amaka
          </span>
        </span>
        <BadgeCheck className="size-4 text-(--dp-plum)" />
      </span>
      <span className="ml-auto flex items-center gap-1.5 rounded-full bg-(--dp-ink) px-3 py-1.5 text-[11.5px] font-medium text-white">
        Name shown before you pay
      </span>
    </span>
  );
}

function BankArt() {
  return (
    <span className="flex w-full max-w-[15rem] flex-col gap-2.5">
      <span className="flex items-center gap-3 rounded-[16px] bg-white p-3 shadow-[0_10px_30px_-22px_rgba(33,12,45,0.45)]">
        <span className="flex size-9 items-center justify-center rounded-full bg-(--dp-paper) text-(--dp-ink-600)">
          <Landmark className="size-4" />
        </span>
        <span className="min-w-0 flex-1">
          <span className="block text-[13px] font-semibold text-(--dp-ink)">Chinedu Eze</span>
          <span className={`${s.tabular} block text-[12px] text-(--dp-ink-500)`}>0123 •••• 89</span>
        </span>
        <span className="flex items-center gap-1 text-[11px] font-semibold text-(--dp-positive)">
          <BadgeCheck className="size-3.5" /> Verified
        </span>
      </span>
      <span className="flex items-center gap-2 self-start rounded-full bg-white px-2.5 py-1.5 text-[11.5px] font-medium text-(--dp-ink-600) shadow-[0_6px_20px_-16px_rgba(33,12,45,0.5)]">
        <Flag iso="ng" size={16} /> Paid in naira
      </span>
    </span>
  );
}

function ConvertArt() {
  return (
    <span className="flex items-center gap-3">
      <span className="flex flex-col items-center gap-2 rounded-[18px] bg-white px-5 py-4 shadow-[0_10px_30px_-22px_rgba(33,12,45,0.45)]">
        <TokenIcon asset="USDC" size={36} />
        <span className="text-[12px] font-semibold text-(--dp-ink)">USDC</span>
      </span>
      <span className="flex size-10 items-center justify-center rounded-full bg-(--dp-plum) text-white shadow-[0_10px_24px_-12px_rgba(91,26,123,0.8)] transition-transform duration-500 group-hover:rotate-180">
        <ArrowLeftRight className="size-4" />
      </span>
      <span className="flex flex-col items-center gap-2 rounded-[18px] bg-white px-5 py-4 shadow-[0_10px_30px_-22px_rgba(33,12,45,0.45)]">
        <TokenIcon asset="USDT" size={36} />
        <span className="text-[12px] font-semibold text-(--dp-ink)">USDT</span>
      </span>
    </span>
  );
}

function HistoryArt() {
  const rows = [
    { icon: ArrowDownLeft, tone: "bg-(--dp-positive-soft) text-(--dp-positive)", width: "w-20" },
    { icon: Landmark, tone: "bg-(--dp-paper) text-(--dp-ink-600)", width: "w-24" },
    { icon: AtSign, tone: "bg-(--dp-plum-50) text-(--dp-plum)", width: "w-16" },
  ];
  return (
    <span className="flex w-full max-w-[15rem] flex-col gap-1.5 rounded-[18px] bg-white p-3 shadow-[0_10px_30px_-22px_rgba(33,12,45,0.45)]">
      {rows.map(({ icon: Icon, tone, width }, index) => (
        <span key={index} className="flex items-center gap-3 rounded-[12px] px-1 py-1.5">
          <span className={`flex size-8 items-center justify-center rounded-full ${tone}`}>
            <Icon className="size-3.5" />
          </span>
          <span className="grid flex-1 gap-1.5">
            <span className={`block h-2 rounded-full bg-(--dp-ink-300)/60 ${width}`} />
            <span className="block h-1.5 w-12 rounded-full bg-(--dp-line-strong)" />
          </span>
          <span className="block h-2 w-10 rounded-full bg-(--dp-line-strong)" />
        </span>
      ))}
    </span>
  );
}

function MarketArt() {
  const market = markets[0];
  return (
    <span className="flex w-full flex-col gap-1.5">
      <span className="flex h-1.5 overflow-hidden rounded-full bg-(--dp-line)">
        <span className="h-full bg-(--dp-plum)" style={{ width: `${market.yes}%` }} />
      </span>
      <span className="flex justify-between text-[10.5px] font-semibold">
        <span className="text-(--dp-plum)">YES</span>
        <span className="text-(--dp-ink-400)">NO</span>
      </span>
    </span>
  );
}
