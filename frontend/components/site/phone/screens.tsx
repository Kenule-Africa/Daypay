import type { CSSProperties, ReactNode } from "react";
import {
  ArrowDownLeft,
  ArrowDownToLine,
  ArrowLeftRight,
  ArrowUpRight,
  AtSign,
  BadgeCheck,
  BatteryFull,
  Bell,
  Check,
  ChevronLeft,
  ChevronRight,
  CircleCheck,
  Copy,
  Delete,
  Eye,
  Gift,
  Globe,
  History,
  House,
  IdCard,
  Landmark,
  Lock,
  MailCheck,
  Plus,
  QrCode,
  ScanFace,
  Search,
  Send,
  Share2,
  Signal,
  Timer,
  TriangleAlert,
  UserRound,
  Wallet,
  Wifi,
} from "lucide-react";
import type { ActivityItem, ActivityKind, Asset, Row, Screen } from "@/components/site/data/deypay";
import { giftCards } from "@/components/site/data/deypay";
import { corridors } from "@/components/site/data/deypay-currencies";
import { markets } from "@/components/site/data/deypay-markets";
import { GiftCardArt } from "../GiftCardArt";
import { ProbabilityChart } from "../ProbabilityChart";
import { AppMark, Flag, TokenIcon } from "../ui";
import s from "../deypay.module.css";

/* ------------------------------------------------------------------ */
/* Summaries for assistive technology: the phone is one labelled image */
/* ------------------------------------------------------------------ */

export function describeScreen(screen: Screen): string {
  switch (screen.kind) {
    case "home":
      return `DeyPay home screen showing a total balance of ₦${screen.total}, with USDC ${screen.usdc} and USDT ${screen.usdt}${
        screen.toast ? `, and a notification: ${screen.toast.title}, ${screen.toast.detail}` : ""
      }.`;
    case "signup":
      return "DeyPay sign-up screen with name, email, phone and password fields.";
    case "verifyEmail":
      return "DeyPay screen confirming the email address has been verified.";
    case "identity":
      return "DeyPay identity verification screen showing personal details, ID document and selfie check approved.";
    case "walletsReady":
      return "DeyPay screen showing new USDC and USDT wallets ready to use.";
    case "payments":
      return "DeyPay payments screen with three options: pay a DeyPay user, pay a bank account, or send to an external wallet.";
    case "receive":
      return `DeyPay receive screen with ${screen.asset} selected.`;
    case "receiveAddress":
      return `DeyPay receive screen showing a ${screen.asset} address and QR code, with a warning to send only ${screen.asset} on the network shown.`;
    case "addMoney":
      return `DeyPay add money screen: pay ${screen.pay}, fee ${screen.fee}, rate ${screen.rate}, receive ${screen.receive}.`;
    case "funding":
      return `DeyPay funding instructions: send exactly ${screen.amount} using reference ${screen.reference}.`;
    case "findUser":
      return `DeyPay send screen: the username @${screen.username} is resolved to ${screen.name}.`;
    case "bankDetails":
      return `DeyPay bank payment screen: account ${screen.account} is resolved to ${screen.name}.`;
    case "amount":
      return `DeyPay amount screen: ${screen.title}, ${screen.unit === "₦" ? `₦${screen.value}` : `${screen.value} ${screen.unit}`}, ${screen.secondary}.`;
    case "review":
      return `DeyPay ${screen.title.toLowerCase()} screen${screen.recipient ? ` for ${screen.recipient.name}` : ""}: ${screen.rows
        .map((row) => `${row.label} ${row.value}`)
        .join(", ")}.`;
    case "success":
      return `DeyPay confirmation: ${screen.title}, ${screen.amount}, ${screen.detail}, reference ${screen.reference}.`;
    case "sendAbroad":
      return "DeyPay send abroad screen listing African countries to send money to, with flags and currencies.";
    case "track":
      return `DeyPay transfer tracking: ${screen.amount} to ${screen.name}, ${screen.receive}, delivered.`;
    case "markets":
      return "DeyPay markets screen listing African prediction markets with YES probabilities.";
    case "market": {
      const market = markets.find((m) => m.id === screen.id);
      return `DeyPay market screen: ${market?.question} YES ${market?.yes}%, NO ${100 - (market?.yes ?? 0)}%.`;
    }
    case "giftCards":
      return "DeyPay gift cards screen with card categories to buy or sell.";
    case "giftCardSell":
      return `DeyPay sell gift card screen: ${screen.value} card, you receive ${screen.receive}.`;
    case "activity":
      return `DeyPay activity screen listing ${screen.groups
        .flatMap((group) => group.items)
        .map((item) => `${item.title} ${item.amount}`)
        .join(", ")}.`;
  }
}

/* ------------------------------------------------------------------ */
/* Primitives                                                          */
/* ------------------------------------------------------------------ */

const stagger = (i: number) => ({ "data-stagger": "", style: { "--i": i } as CSSProperties });

function StatusBar() {
  return (
    <div className="relative z-20 flex h-[46px] shrink-0 items-end justify-between px-[26px] pb-[7px] text-(--dp-ink)">
      <span className="text-[12.5px] font-semibold tracking-tight">9:41</span>
      <span className="flex items-center gap-[5px]">
        <Signal className="size-[13px]" strokeWidth={2.4} />
        <Wifi className="size-[13px]" strokeWidth={2.4} />
        <BatteryFull className="size-[17px]" strokeWidth={1.8} />
      </span>
    </div>
  );
}

function HomeIndicator({ onTabs = false }: { onTabs?: boolean }) {
  return (
    <div className={`flex h-[18px] shrink-0 items-start justify-center ${onTabs ? "bg-white" : ""}`}>
      <span className="mt-[4px] h-[4px] w-[100px] rounded-full bg-(--dp-ink)" />
    </div>
  );
}

type Tab = "home" | "wallet" | "payments" | "activity" | "profile";

function TabBar({ active }: { active: Tab }) {
  const tabs: { id: Tab; label: string; Icon: typeof House }[] = [
    { id: "home", label: "Home", Icon: House },
    { id: "wallet", label: "Wallet", Icon: Wallet },
    { id: "payments", label: "Payments", Icon: ArrowLeftRight },
    { id: "activity", label: "Activity", Icon: History },
    { id: "profile", label: "Profile", Icon: UserRound },
  ];
  return (
    <div className="mt-auto shrink-0 border-t border-(--dp-line) bg-white">
      <div className="grid grid-cols-5 px-[8px] pt-[8px] pb-[2px]">
        {tabs.map(({ id, label, Icon }) => (
          <span
            key={id}
            className={`flex flex-col items-center gap-[3px] text-[9.5px] font-medium ${
              id === active ? "text-(--dp-plum)" : "text-(--dp-ink-400)"
            }`}
          >
            <Icon className="size-[18px]" strokeWidth={id === active ? 2.2 : 1.8} />
            {label}
          </span>
        ))}
      </div>
      <HomeIndicator onTabs />
    </div>
  );
}

function FlowHeader({ title }: { title: string }) {
  return (
    <div className="flex h-[44px] shrink-0 items-center justify-between px-[16px]">
      <span className="flex size-[30px] items-center justify-center rounded-full bg-white text-(--dp-ink) shadow-[0_1px_2px_rgba(20,15,25,0.08)]">
        <ChevronLeft className="size-[16px]" strokeWidth={2.2} />
      </span>
      <span className="text-[13.5px] font-semibold tracking-tight text-(--dp-ink)">{title}</span>
      <span className="size-[30px]" />
    </div>
  );
}

function Primary({ children, i = 6 }: { children: ReactNode; i?: number }) {
  return (
    <div className="mt-auto shrink-0 px-[16px] pt-[10px] pb-[6px]" {...stagger(i)}>
      <span className="flex h-[44px] items-center justify-center rounded-[14px] bg-(--dp-plum) text-[13px] font-semibold text-white shadow-[0_8px_18px_-10px_rgba(91,26,123,0.8)]">
        {children}
      </span>
    </div>
  );
}

function Token({ asset, size = 30 }: { asset: Asset; size?: number }) {
  return <TokenIcon asset={asset} size={size} />;
}

function Initials({ text, size = 34 }: { text: string; size?: number }) {
  return (
    <span
      className="flex shrink-0 items-center justify-center rounded-full bg-(--dp-plum-100) font-semibold text-(--dp-plum)"
      style={{ width: size, height: size, fontSize: size * 0.36 }}
    >
      {text}
    </span>
  );
}

const activityIcons: Record<ActivityKind, typeof House> = {
  deposit: ArrowDownToLine,
  received: ArrowDownLeft,
  sent: ArrowUpRight,
  bank: Landmark,
  added: Plus,
  converted: ArrowLeftRight,
  abroad: Globe,
  giftcard: Gift,
};

function ActivityRow({ item, i }: { item: ActivityItem; i: number }) {
  const Icon = activityIcons[item.kind];
  return (
    <div className="flex items-center gap-[10px] py-[8px]" {...stagger(i)}>
      <span
        className={`flex size-[32px] shrink-0 items-center justify-center rounded-full ${
          item.credit ? "bg-(--dp-positive-soft) text-(--dp-positive)" : "bg-(--dp-paper) text-(--dp-ink-600)"
        }`}
      >
        <Icon className="size-[15px]" strokeWidth={2} />
      </span>
      <span className="min-w-0 flex-1">
        <span className="block truncate text-[12px] font-semibold text-(--dp-ink)">{item.title}</span>
        <span className="block truncate text-[10.5px] text-(--dp-ink-500)">{item.meta}</span>
      </span>
      <span
        className={`${s.tabular} shrink-0 text-[11.5px] font-semibold ${
          item.credit ? "text-(--dp-positive)" : "text-(--dp-ink)"
        }`}
      >
        {item.amount}
      </span>
    </div>
  );
}

function Rows({ rows, start = 3 }: { rows: Row[]; start?: number }) {
  return (
    <dl className="rounded-[16px] bg-white px-[14px] py-[4px]">
      {rows.map((row, index) => (
        <div
          key={row.label}
          className={`flex items-baseline justify-between gap-3 py-[9px] ${
            index > 0 ? "border-t border-(--dp-line)" : ""
          }`}
          {...stagger(start + index)}
        >
          <dt className="text-[11px] text-(--dp-ink-500)">{row.label}</dt>
          <dd
            className={`${s.tabular} text-right ${
              row.strong ? "text-[13px] font-bold text-(--dp-ink)" : "text-[11.5px] font-semibold text-(--dp-ink-700)"
            }`}
          >
            {row.value}
          </dd>
        </div>
      ))}
    </dl>
  );
}

/** A deterministic, decorative QR-like pattern. It encodes nothing. */
function PseudoQr({ seed }: { seed: string }) {
  const n = 25;
  let state = [...seed].reduce((acc, char) => (acc * 31 + char.charCodeAt(0)) >>> 0, 7);
  const next = () => {
    state = (state * 1664525 + 1013904223) >>> 0;
    return state / 4294967296;
  };
  const finder = (x: number, y: number) => {
    const inBox = (ox: number, oy: number) => x >= ox && x < ox + 7 && y >= oy && y < oy + 7;
    for (const [ox, oy] of [
      [0, 0],
      [n - 7, 0],
      [0, n - 7],
    ]) {
      if (inBox(ox, oy)) {
        const dx = x - ox;
        const dy = y - oy;
        const ring = dx === 0 || dx === 6 || dy === 0 || dy === 6;
        const core = dx >= 2 && dx <= 4 && dy >= 2 && dy <= 4;
        return ring || core ? 1 : 0;
      }
      if (x >= ox - 1 && x <= ox + 7 && y >= oy - 1 && y <= oy + 7) return 0;
    }
    return -1;
  };
  let d = "";
  for (let y = 0; y < n; y++) {
    for (let x = 0; x < n; x++) {
      const f = finder(x, y);
      const on = f === -1 ? next() > 0.52 : f === 1;
      if (on) d += `M${x} ${y}h1v1h-1z`;
    }
  }
  return (
    <svg viewBox={`-1 -1 ${n + 2} ${n + 2}`} className="size-full" shapeRendering="crispEdges">
      <path d={d} fill="var(--dp-ink)" />
    </svg>
  );
}

/* ------------------------------------------------------------------ */
/* Screens                                                             */
/* ------------------------------------------------------------------ */

function HomeScreen({ screen }: { screen: Extract<Screen, { kind: "home" }> }) {
  const actions = [
    { id: "deposit", label: "Deposit", Icon: ArrowDownToLine },
    { id: "send", label: "Send", Icon: Send },
    { id: "receive", label: "Receive", Icon: QrCode },
    { id: "convert", label: "Convert", Icon: ArrowLeftRight },
    { id: "pay", label: "Pay", Icon: Landmark },
  ] as const;
  return (
    <>
      {screen.toast && (
        <div className={`${s.toast} absolute inset-x-[10px] top-[44px] z-20`}>
          <div className="flex items-center gap-[10px] rounded-[18px] bg-white/95 p-[10px] shadow-[0_12px_30px_-12px_rgba(20,15,25,0.35)] ring-1 ring-black/5 backdrop-blur">
            <AppMark size={30} tone="tint" />
            <span className="min-w-0">
              <span className="block text-[11.5px] font-semibold text-(--dp-ink)">{screen.toast.title}</span>
              <span className="block truncate text-[10.5px] text-(--dp-ink-500)">{screen.toast.detail}</span>
            </span>
          </div>
        </div>
      )}
      <div className="flex shrink-0 items-center gap-[10px] px-[18px] pt-[4px] pb-[10px]" {...stagger(0)}>
        <AppMark size={32} />
        <span className="flex-1">
          <span className="block text-[10.5px] text-(--dp-ink-500)">Good morning</span>
          <span className="block text-[13px] font-semibold text-(--dp-ink)">Amaka</span>
        </span>
        <span className="flex size-[32px] items-center justify-center rounded-full bg-white text-(--dp-ink-600)">
          <Bell className="size-[15px]" strokeWidth={2} />
        </span>
        <Initials text="AO" size={32} />
      </div>

      <div className="px-[14px]" {...stagger(1)}>
        <div className="relative overflow-hidden rounded-[22px] bg-(--dp-plum-900) px-[16px] pt-[14px] pb-[16px] text-white">
          <div
            aria-hidden="true"
            className="absolute -top-16 -right-10 size-40 rounded-full"
            style={{ background: "radial-gradient(closest-side, rgba(122,53,163,0.75), rgba(122,53,163,0))" }}
          />
          <p className="relative flex items-center gap-[6px] text-[10.5px] text-white/70">
            Total balance <Eye className="size-[12px]" />
          </p>
          <p className={`${s.tabular} relative mt-[4px] text-[26px] leading-none font-semibold tracking-[-0.03em]`}>
            <span className="text-white/60">₦</span>
            {screen.total}
          </p>
          <div className="relative mt-[14px] grid grid-cols-2 gap-[8px]">
            {(["USDC", "USDT"] as const).map((asset) => (
              <span key={asset} className="flex items-center gap-[7px] rounded-[12px] bg-white/[0.08] px-[8px] py-[7px]">
                <Token asset={asset} size={20} />
                <span className="min-w-0">
                  <span className="block text-[9px] text-white/60">{asset}</span>
                  <span className={`${s.tabular} block text-[11.5px] font-semibold`}>
                    ${asset === "USDC" ? screen.usdc : screen.usdt}
                  </span>
                </span>
              </span>
            ))}
          </div>
        </div>
      </div>

      <div className="grid grid-cols-5 gap-[4px] px-[14px] pt-[14px]" {...stagger(2)}>
        {actions.map(({ id, label, Icon }) => (
          <span key={id} className="flex flex-col items-center gap-[5px]">
            <span
              className={`flex size-[40px] items-center justify-center rounded-full ${
                screen.focus === id ? `${s.tap} bg-(--dp-plum) text-white` : "bg-white text-(--dp-ink)"
              }`}
            >
              <Icon className="size-[16px]" strokeWidth={2} />
            </span>
            <span className="text-[9.5px] font-medium text-(--dp-ink-600)">{label}</span>
          </span>
        ))}
      </div>

      <div className="mt-[14px] flex-1 overflow-hidden rounded-t-[20px] bg-white px-[16px] pt-[12px]">
        <div className="flex items-center justify-between" {...stagger(3)}>
          <span className="text-[12px] font-semibold text-(--dp-ink)">Recent activity</span>
          <span className="text-[10.5px] font-medium text-(--dp-plum)">See all</span>
        </div>
        <div className="mt-[2px]">
          {screen.activity.map((item, index) => (
            <ActivityRow key={item.title + item.amount} item={item} i={4 + index} />
          ))}
        </div>
      </div>
      <TabBar active="home" />
    </>
  );
}

function SignupScreen() {
  const fields = [
    ["First name", "Amaka"],
    ["Last name", "Okoro"],
    ["Email", "amaka@example.com"],
    ["Phone number", "+234 803 555 0142"],
  ];
  return (
    <>
      <div className="px-[20px] pt-[4px]" {...stagger(0)}>
        <AppMark size={30} className="mb-[10px]" />
        <p className="text-[20px] leading-tight font-semibold tracking-[-0.02em] text-(--dp-ink)">Create your account</p>
        <p className="mt-[4px] text-[11px] text-(--dp-ink-500)">It takes a few minutes.</p>
      </div>
      <div className="mt-[14px] grid grid-cols-2 gap-[8px] px-[16px]">
        {fields.map(([label, value], index) => (
          <label
            key={label}
            className={`rounded-[12px] bg-white px-[11px] py-[8px] ${index > 1 ? "col-span-2" : ""}`}
            {...stagger(1 + index)}
          >
            <span className="block text-[9.5px] text-(--dp-ink-500)">{label}</span>
            <span className="block truncate text-[12px] font-medium text-(--dp-ink)">{value}</span>
          </label>
        ))}
        <span
          className="col-span-2 flex items-center justify-between rounded-[12px] bg-white px-[11px] py-[8px] ring-2 ring-(--dp-plum)"
          {...stagger(5)}
        >
          <span>
            <span className="block text-[9.5px] text-(--dp-ink-500)">Password</span>
            <span className="block text-[13px] leading-[18px] tracking-[2px] text-(--dp-ink)">••••••••••••</span>
          </span>
          <Eye className="size-[14px] text-(--dp-ink-400)" />
        </span>
      </div>
      <div className="mt-[12px] flex items-start gap-[8px] px-[18px]" {...stagger(6)}>
        <span className="mt-[1px] flex size-[16px] shrink-0 items-center justify-center rounded-[5px] bg-(--dp-plum) text-white">
          <Check className="size-[11px]" strokeWidth={3} />
        </span>
        <span className="text-[10.5px] leading-snug text-(--dp-ink-600)">
          I accept the Terms of Service and Privacy Notice
        </span>
      </div>
      <div className="mx-[16px] mt-[14px] flex gap-[8px] rounded-[14px] bg-(--dp-plum-50) p-[11px]" {...stagger(7)}>
        <MailCheck className="mt-[1px] size-[13px] shrink-0 text-(--dp-plum)" strokeWidth={2.2} />
        <span className="text-[10.5px] leading-snug text-(--dp-ink-600)">
          Next, we&apos;ll send a link to confirm your email.
        </span>
      </div>
      <Primary i={8}>Create account</Primary>
      <p className="shrink-0 pb-[4px] text-center text-[10.5px] text-(--dp-ink-500)">
        Already have an account? <span className="font-semibold text-(--dp-plum)">Sign in</span>
      </p>
      <HomeIndicator />
    </>
  );
}

function VerifyEmailScreen() {
  return (
    <>
      <FlowHeader title="Verify email" />
      <div className="flex flex-1 flex-col items-center px-[24px] pt-[30px] text-center">
        <span
          className="flex size-[72px] items-center justify-center rounded-full bg-(--dp-plum-100) text-(--dp-plum)"
          {...stagger(0)}
        >
          <MailCheck className="size-[30px]" strokeWidth={1.8} />
        </span>
        <p className="mt-[18px] text-[19px] font-semibold tracking-[-0.02em] text-(--dp-ink)" {...stagger(1)}>
          Email confirmed
        </p>
        <p className="mt-[6px] text-[11.5px] leading-relaxed text-(--dp-ink-500)" {...stagger(2)}>
          amaka@example.com is verified. You can now sign in to DeyPay.
        </p>
        <div className="mt-[22px] w-full rounded-[16px] bg-white p-[12px] text-left" {...stagger(3)}>
          {[
            ["Account created", true],
            ["Email confirmed", true],
            ["Identity verification", false],
          ].map(([label, done], index) => (
            <div key={String(label)} className={`flex items-center gap-[10px] py-[6px] ${index ? "border-t border-(--dp-line)" : ""}`}>
              <span
                className={`flex size-[20px] items-center justify-center rounded-full ${
                  done ? "bg-(--dp-positive) text-white" : "border-[1.5px] border-dashed border-(--dp-ink-300)"
                }`}
              >
                {done ? <Check className="size-[12px]" strokeWidth={3} /> : null}
              </span>
              <span className={`text-[11.5px] ${done ? "font-medium text-(--dp-ink)" : "text-(--dp-ink-500)"}`}>{label}</span>
            </div>
          ))}
        </div>
      </div>
      <Primary>Sign in</Primary>
      <HomeIndicator />
    </>
  );
}

function IdentityScreen() {
  const checks = [
    { label: "Personal details", Icon: UserRound },
    { label: "ID document", Icon: IdCard },
    { label: "Selfie check", Icon: ScanFace },
  ];
  return (
    <>
      <FlowHeader title="Verify identity" />
      <div className="px-[18px] pt-[6px]" {...stagger(0)}>
        <span className="inline-flex items-center gap-[5px] rounded-full bg-(--dp-positive-soft) px-[9px] py-[4px] text-[10.5px] font-semibold text-(--dp-positive)">
          <BadgeCheck className="size-[12px]" strokeWidth={2.4} /> Approved
        </span>
        <p className="mt-[10px] text-[19px] leading-tight font-semibold tracking-[-0.02em] text-(--dp-ink)">
          You&apos;re verified
        </p>
        <p className="mt-[5px] text-[11.5px] leading-relaxed text-(--dp-ink-500)">
          Money features are unlocked for your account.
        </p>
      </div>
      <div className="mt-[16px] grid gap-[8px] px-[16px]">
        {checks.map(({ label, Icon }, index) => (
          <div key={label} className="flex items-center gap-[10px] rounded-[14px] bg-white p-[11px]" {...stagger(1 + index)}>
            <span className="flex size-[32px] items-center justify-center rounded-[10px] bg-(--dp-paper) text-(--dp-ink-600)">
              <Icon className="size-[16px]" strokeWidth={1.9} />
            </span>
            <span className="flex-1 text-[12px] font-medium text-(--dp-ink)">{label}</span>
            <CircleCheck className="size-[17px] text-(--dp-positive)" strokeWidth={2.2} />
          </div>
        ))}
      </div>
      <div className="mx-[16px] mt-[12px] flex gap-[8px] rounded-[14px] bg-(--dp-plum-50) p-[11px]" {...stagger(4)}>
        <Lock className="mt-[1px] size-[13px] shrink-0 text-(--dp-plum)" strokeWidth={2.2} />
        <span className="text-[10.5px] leading-snug text-(--dp-ink-600)">
          Verification happens once, before any money moves.
        </span>
      </div>
      <Primary>Continue</Primary>
      <HomeIndicator />
    </>
  );
}

function WalletsReadyScreen() {
  return (
    <>
      <div className="px-[20px] pt-[16px]" {...stagger(0)}>
        <p className="text-[10.5px] font-semibold tracking-[0.12em] text-(--dp-plum) uppercase">Wallet</p>
        <p className="mt-[6px] text-[20px] leading-tight font-semibold tracking-[-0.02em] text-(--dp-ink)">
          Your wallets are ready
        </p>
        <p className="mt-[5px] text-[11.5px] leading-relaxed text-(--dp-ink-500)">
          Created automatically after verification.
        </p>
      </div>
      <div className="mt-[16px] grid gap-[10px] px-[16px]">
        {(["USDC", "USDT"] as const).map((asset, index) => (
          <div key={asset} className="rounded-[18px] bg-white p-[14px]" {...stagger(1 + index)}>
            <div className="flex items-center gap-[10px]">
              <Token asset={asset} size={34} />
              <span className="flex-1">
                <span className="block text-[13px] font-semibold text-(--dp-ink)">{asset}</span>
                <span className="block text-[10.5px] text-(--dp-ink-500)">{asset === "USDC" ? "USD Coin" : "Tether USD"}</span>
              </span>
              <span className="rounded-full bg-(--dp-positive-soft) px-[8px] py-[3px] text-[10px] font-semibold text-(--dp-positive)">
                Ready
              </span>
            </div>
            <div className="mt-[12px] flex items-end justify-between border-t border-(--dp-line) pt-[10px]">
              <span className="text-[10.5px] text-(--dp-ink-500)">Available</span>
              <span className={`${s.tabular} text-[17px] font-semibold text-(--dp-ink)`}>0.00</span>
            </div>
          </div>
        ))}
      </div>
      <div className="grid grid-cols-2 gap-[8px] px-[16px] pt-[12px]" {...stagger(3)}>
        {[
          ["Add money", Plus],
          ["Receive", QrCode],
        ].map(([label, Icon]) => {
          const I = Icon as typeof Plus;
          return (
            <span key={String(label)} className="flex items-center justify-center gap-[6px] rounded-[12px] bg-(--dp-plum-100) py-[10px] text-[11.5px] font-semibold text-(--dp-plum)">
              <I className="size-[14px]" strokeWidth={2.2} /> {String(label)}
            </span>
          );
        })}
      </div>
      <TabBar active="wallet" />
    </>
  );
}

function PaymentsScreen({ focus }: { focus: "user" | "bank" | "abroad" }) {
  const options = [
    { id: "user", title: "Pay a DeyPay user", text: "By @username or QR code", Icon: AtSign },
    { id: "bank", title: "Pay a bank account", text: "Naira to any Nigerian bank", Icon: Landmark },
    { id: "abroad", title: "Send abroad", text: "21 countries across Africa", Icon: Globe },
    { id: "wallet", title: "External wallet", text: "USDC or USDT to an address", Icon: Wallet },
  ] as const;
  return (
    <>
      <div className="px-[20px] pt-[12px]" {...stagger(0)}>
        <p className="text-[21px] font-semibold tracking-[-0.02em] text-(--dp-ink)">Payments</p>
        <p className="mt-[3px] text-[11.5px] text-(--dp-ink-500)">Who are you paying?</p>
      </div>
      <div className="mt-[14px] grid gap-[7px] px-[16px]">
        {options.map(({ id, title, text, Icon }, index) => (
          <div
            key={id}
            className={`flex items-center gap-[11px] rounded-[16px] p-[11px] ${
              focus === id ? `${s.tap} bg-white ring-2 ring-(--dp-plum)` : "bg-white"
            }`}
            {...stagger(1 + index)}
          >
            <span
              className={`flex size-[36px] items-center justify-center rounded-full ${
                focus === id ? "bg-(--dp-plum) text-white" : "bg-(--dp-paper) text-(--dp-ink-600)"
              }`}
            >
              <Icon className="size-[16px]" strokeWidth={2} />
            </span>
            <span className="min-w-0 flex-1">
              <span className="block text-[12.5px] font-semibold text-(--dp-ink)">{title}</span>
              <span className="block text-[10.5px] text-(--dp-ink-500)">{text}</span>
            </span>
            <ChevronRight className="size-[15px] text-(--dp-ink-400)" />
          </div>
        ))}
      </div>
      <div className="px-[20px] pt-[14px]" {...stagger(5)}>
        <p className="text-[11px] font-semibold text-(--dp-ink-500)">Saved</p>
        <div className="mt-[8px] flex gap-[14px]">
          {[
            ["TA", "@tolu"],
            ["CE", "Chinedu"],
            ["NB", "Ngozi"],
          ].map(([initials, name]) => (
            <span key={name} className="flex flex-col items-center gap-[4px]">
              <Initials text={initials} size={36} />
              <span className="text-[9.5px] text-(--dp-ink-600)">{name}</span>
            </span>
          ))}
        </div>
      </div>
      <TabBar active="payments" />
    </>
  );
}

function AssetPicker({ asset }: { asset: Asset }) {
  return (
    <div className="grid grid-cols-2 gap-[4px] rounded-[14px] bg-(--dp-line) p-[4px]">
      {(["USDC", "USDT"] as const).map((item) => (
        <span
          key={item}
          className={`flex items-center justify-center gap-[6px] rounded-[10px] py-[8px] text-[12px] font-semibold ${
            item === asset ? "bg-white text-(--dp-ink) shadow-[0_1px_2px_rgba(20,15,25,0.1)]" : "text-(--dp-ink-500)"
          }`}
        >
          <Token asset={item} size={18} /> {item}
        </span>
      ))}
    </div>
  );
}

function ReceiveScreen({ asset }: { asset: Asset }) {
  return (
    <>
      <FlowHeader title="Receive" />
      <div className="px-[16px] pt-[8px]" {...stagger(0)}>
        <p className="px-[4px] text-[11px] font-semibold text-(--dp-ink-500)">What are you receiving?</p>
        <div className="mt-[8px]">
          <AssetPicker asset={asset} />
        </div>
      </div>
      <div className="mt-[14px] grid gap-[8px] px-[16px]">
        <div className="flex items-center gap-[10px] rounded-[14px] bg-white p-[12px]" {...stagger(1)}>
          <span className="flex size-[32px] items-center justify-center rounded-full bg-(--dp-plum-100) text-(--dp-plum)">
            <QrCode className="size-[15px]" strokeWidth={2} />
          </span>
          <span className="flex-1">
            <span className="block text-[12px] font-semibold text-(--dp-ink)">From a wallet or exchange</span>
            <span className="block text-[10.5px] text-(--dp-ink-500)">Get your {asset} address</span>
          </span>
          <ChevronRight className="size-[15px] text-(--dp-ink-400)" />
        </div>
        <div className="flex items-center gap-[10px] rounded-[14px] bg-white p-[12px]" {...stagger(2)}>
          <span className="flex size-[32px] items-center justify-center rounded-full bg-(--dp-paper) text-(--dp-ink-600)">
            <AtSign className="size-[15px]" strokeWidth={2} />
          </span>
          <span className="flex-1">
            <span className="block text-[12px] font-semibold text-(--dp-ink)">From a DeyPay user</span>
            <span className="block text-[10.5px] text-(--dp-ink-500)">Share @amaka</span>
          </span>
          <ChevronRight className="size-[15px] text-(--dp-ink-400)" />
        </div>
      </div>
      <p className="px-[20px] pt-[14px] text-[10.5px] leading-relaxed text-(--dp-ink-500)" {...stagger(3)}>
        Deposits become available once they are confirmed. You&apos;ll get a notification.
      </p>
      <Primary>Show my {asset} address</Primary>
      <HomeIndicator />
    </>
  );
}

function ReceiveAddressScreen({ asset }: { asset: Asset }) {
  return (
    <>
      <FlowHeader title={`Receive ${asset}`} />
      <div className="flex flex-col items-center px-[16px] pt-[4px]">
        <div className="w-full rounded-[20px] bg-white p-[16px]" {...stagger(0)}>
          <div className="mx-auto flex size-[150px] items-center justify-center rounded-[14px] bg-white ring-1 ring-(--dp-line)">
            <div className="relative size-[128px]">
              <PseudoQr seed={`deypay-${asset}`} />
              <span className="absolute top-1/2 left-1/2 flex size-[30px] -translate-x-1/2 -translate-y-1/2 items-center justify-center rounded-full bg-white">
                <Token asset={asset} size={24} />
              </span>
            </div>
          </div>
          <p className="mt-[12px] text-center text-[10px] font-medium text-(--dp-ink-500)">Your {asset} address</p>
          <p className={`${s.mono} mt-[2px] text-center text-[12px] font-medium text-(--dp-ink)`}>0x8f3a 9c27 … 41c2</p>
        </div>
        <div className="mt-[10px] grid w-full grid-cols-2 gap-[8px]" {...stagger(1)}>
          {[
            ["Copy", Copy],
            ["Share", Share2],
          ].map(([label, Icon]) => {
            const I = Icon as typeof Copy;
            return (
              <span key={String(label)} className="flex items-center justify-center gap-[6px] rounded-[12px] bg-white py-[10px] text-[11.5px] font-semibold text-(--dp-ink)">
                <I className="size-[14px]" strokeWidth={2} /> {String(label)}
              </span>
            );
          })}
        </div>
        <div className="mt-[10px] flex w-full gap-[8px] rounded-[14px] bg-(--dp-caution-soft) p-[11px]" {...stagger(2)}>
          <TriangleAlert className="mt-[1px] size-[13px] shrink-0 text-(--dp-caution)" strokeWidth={2.2} />
          <span className="text-[10.5px] leading-snug text-(--dp-caution)">
            Send only {asset} on the network shown in the app. Other assets or networks may be lost.
          </span>
        </div>
      </div>
      <div className="mt-auto" />
      <HomeIndicator />
    </>
  );
}

function AddMoneyScreen({ screen }: { screen: Extract<Screen, { kind: "addMoney" }> }) {
  return (
    <>
      <FlowHeader title="Add money" />
      <div className="px-[16px] pt-[6px]">
        <div className="rounded-[18px] bg-white p-[14px]" {...stagger(0)}>
          <p className="text-[10.5px] text-(--dp-ink-500)">You pay in naira</p>
          <p className={`${s.tabular} mt-[4px] text-[26px] leading-none font-semibold tracking-[-0.03em] text-(--dp-ink)`}>
            {screen.pay}
          </p>
        </div>
        <div className="relative z-10 -my-[9px] flex justify-center" {...stagger(1)}>
          <span className="flex size-[30px] items-center justify-center rounded-full border-[3px] border-(--dp-paper) bg-(--dp-plum) text-white">
            <ArrowDownLeft className="size-[14px] -rotate-45" strokeWidth={2.4} />
          </span>
        </div>
        <div className="rounded-[18px] bg-white p-[14px]" {...stagger(2)}>
          <div className="flex items-center justify-between">
            <p className="text-[10.5px] text-(--dp-ink-500)">You receive</p>
            <span className="flex items-center gap-[5px] rounded-full bg-(--dp-paper) py-[3px] pr-[8px] pl-[4px] text-[10.5px] font-semibold text-(--dp-ink)">
              <Token asset="USDT" size={16} /> USDT
            </span>
          </div>
          <p className={`${s.tabular} mt-[4px] text-[26px] leading-none font-semibold tracking-[-0.03em] text-(--dp-ink)`}>
            {screen.receive.replace(" USDT", "")}
          </p>
        </div>
      </div>
      <div className="px-[16px] pt-[10px]">
        <Rows
          rows={[
            { label: "Rate", value: screen.rate },
            { label: "Fee", value: screen.fee },
            { label: "You receive", value: screen.receive, strong: true },
          ]}
        />
      </div>
      <div className="flex items-center justify-center gap-[5px] pt-[10px] text-[10.5px] font-medium text-(--dp-plum)" {...stagger(6)}>
        <Timer className="size-[12px]" strokeWidth={2.2} /> Quote holds for 0:45
      </div>
      <Primary i={7}>Continue</Primary>
      <HomeIndicator />
    </>
  );
}

function FundingScreen({ screen }: { screen: Extract<Screen, { kind: "funding" }> }) {
  return (
    <>
      <FlowHeader title="Complete your payment" />
      <div className="px-[18px] pt-[6px]" {...stagger(0)}>
        <p className="text-[11.5px] leading-relaxed text-(--dp-ink-500)">
          Send exactly this amount from your bank, using the reference below.
        </p>
      </div>
      <div className="px-[16px] pt-[12px]">
        <div className="rounded-[18px] bg-white p-[14px] text-center" {...stagger(1)}>
          <p className="text-[10.5px] text-(--dp-ink-500)">Amount</p>
          <p className={`${s.tabular} mt-[3px] text-[24px] font-semibold tracking-[-0.03em] text-(--dp-ink)`}>{screen.amount}</p>
          <div className="mt-[12px] rounded-[12px] bg-(--dp-plum-50) py-[10px]">
            <p className="text-[10px] text-(--dp-ink-500)">Reference</p>
            <p className={`${s.mono} mt-[2px] flex items-center justify-center gap-[6px] text-[16px] font-semibold tracking-[0.12em] text-(--dp-plum)`}>
              {screen.reference} <Copy className="size-[13px]" strokeWidth={2.2} />
            </p>
          </div>
        </div>
      </div>
      <div className="px-[16px] pt-[10px]">
        <Rows
          start={2}
          rows={[
            { label: "Account", value: "90•• •••• 21" },
            { label: "Order expires", value: "in 29:41" },
            { label: "Status", value: "Waiting for payment" },
          ]}
        />
      </div>
      <p className="px-[20px] pt-[10px] text-[10px] leading-relaxed text-(--dp-ink-500)" {...stagger(5)}>
        USDT is credited once your payment is confirmed. A screenshot isn&apos;t needed.
      </p>
      <Primary>I&apos;ve sent the money</Primary>
      <HomeIndicator />
    </>
  );
}

function FindUserScreen({ screen }: { screen: Extract<Screen, { kind: "findUser" }> }) {
  return (
    <>
      <FlowHeader title="Pay a DeyPay user" />
      <div className="px-[16px] pt-[6px]" {...stagger(0)}>
        <div className="flex items-center gap-[8px] rounded-[14px] bg-white px-[12px] py-[11px] ring-2 ring-(--dp-plum)">
          <AtSign className="size-[15px] text-(--dp-plum)" strokeWidth={2.2} />
          <span className="text-[13px] font-medium text-(--dp-ink)">{screen.username}</span>
          <span className="h-[15px] w-[1.5px] bg-(--dp-plum)" />
        </div>
      </div>
      <div className="px-[16px] pt-[10px]" {...stagger(1)}>
        <div className="flex items-center gap-[11px] rounded-[16px] bg-white p-[13px]">
          <Initials text={screen.initials} size={40} />
          <span className="flex-1">
            <span className="flex items-center gap-[5px] text-[13px] font-semibold text-(--dp-ink)">
              {screen.name} <BadgeCheck className="size-[13px] text-(--dp-plum)" strokeWidth={2.2} />
            </span>
            <span className="block text-[10.5px] text-(--dp-ink-500)">@{screen.username} · DeyPay customer</span>
          </span>
        </div>
      </div>
      <div className="px-[20px] pt-[16px]" {...stagger(2)}>
        <p className="text-[11px] font-semibold text-(--dp-ink-500)">Or</p>
        <div className="mt-[8px] grid grid-cols-2 gap-[8px]">
          {[
            ["Scan QR", QrCode],
            ["Saved", UserRound],
          ].map(([label, Icon]) => {
            const I = Icon as typeof QrCode;
            return (
              <span key={String(label)} className="flex items-center justify-center gap-[6px] rounded-[12px] bg-white py-[10px] text-[11.5px] font-semibold text-(--dp-ink)">
                <I className="size-[14px]" strokeWidth={2} /> {String(label)}
              </span>
            );
          })}
        </div>
      </div>
      <Primary>Continue</Primary>
      <HomeIndicator />
    </>
  );
}

function BankDetailsScreen({ screen }: { screen: Extract<Screen, { kind: "bankDetails" }> }) {
  return (
    <>
      <FlowHeader title="Pay a bank account" />
      <div className="grid gap-[8px] px-[16px] pt-[6px]">
        <div className="flex items-center justify-between rounded-[14px] bg-white px-[12px] py-[9px]" {...stagger(0)}>
          <span>
            <span className="block text-[9.5px] text-(--dp-ink-500)">Bank</span>
            <span className="flex items-center gap-[6px] text-[12.5px] font-medium text-(--dp-ink)">
              <Landmark className="size-[13px] text-(--dp-ink-500)" strokeWidth={2} /> Recipient&apos;s bank
            </span>
          </span>
          <ChevronRight className="size-[15px] text-(--dp-ink-400)" />
        </div>
        <div className="rounded-[14px] bg-white px-[12px] py-[9px] ring-2 ring-(--dp-plum)" {...stagger(1)}>
          <span className="block text-[9.5px] text-(--dp-ink-500)">Account number</span>
          <span className={`${s.mono} block text-[13px] font-medium tracking-[0.06em] text-(--dp-ink)`}>{screen.account}</span>
        </div>
      </div>
      <div className="px-[16px] pt-[10px]" {...stagger(2)}>
        <div className="flex items-center gap-[10px] rounded-[14px] bg-(--dp-positive-soft) p-[12px]">
          <CircleCheck className="size-[18px] shrink-0 text-(--dp-positive)" strokeWidth={2.2} />
          <span>
            <span className="block text-[12.5px] font-semibold text-(--dp-ink)">{screen.name}</span>
            <span className="block text-[10.5px] text-(--dp-positive)">Name confirmed by the bank</span>
          </span>
        </div>
      </div>
      <p className="px-[20px] pt-[12px] text-[10.5px] leading-relaxed text-(--dp-ink-500)" {...stagger(3)}>
        Your recipient gets naira by bank transfer. They don&apos;t need DeyPay.
      </p>
      <div className="flex items-center gap-[8px] px-[20px] pt-[8px]" {...stagger(4)}>
        <span className="flex size-[16px] items-center justify-center rounded-[5px] bg-(--dp-plum) text-white">
          <Check className="size-[11px]" strokeWidth={3} />
        </span>
        <span className="text-[10.5px] text-(--dp-ink-600)">Save as beneficiary</span>
      </div>
      <Primary>Continue</Primary>
      <HomeIndicator />
    </>
  );
}

function AmountScreen({ screen }: { screen: Extract<Screen, { kind: "amount" }> }) {
  const keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", ".", "0", "⌫"];
  return (
    <>
      <FlowHeader title={screen.title} />
      <div className="flex flex-col items-center px-[16px] pt-[14px]">
        <span className="flex items-center gap-[5px] rounded-full bg-white py-[4px] pr-[10px] pl-[4px] text-[10.5px] font-semibold text-(--dp-ink)" {...stagger(0)}>
          <Token asset={screen.asset} size={18} /> Pay with {screen.asset}
        </span>
        <p className={`${s.tabular} mt-[16px] text-[38px] leading-none font-semibold tracking-[-0.04em] text-(--dp-ink)`} {...stagger(1)}>
          {screen.unit === "₦" ? (
            <>
              <span className="text-(--dp-ink-400)">₦</span>
              {screen.value}
            </>
          ) : (
            <>
              {screen.value}
              <span className="ml-[6px] text-[16px] tracking-normal text-(--dp-ink-400)">{screen.unit}</span>
            </>
          )}
        </p>
        <p className="mt-[8px] flex items-center gap-[6px] text-[11px] font-medium text-(--dp-plum)" {...stagger(2)}>
          {screen.flag && <Flag iso={screen.flag} size={16} />}
          {screen.secondary}
        </p>
        <p className="mt-[3px] text-[10px] text-(--dp-ink-500)" {...stagger(2)}>
          {screen.balance}
        </p>
      </div>
      <div className="mt-auto grid grid-cols-3 gap-y-[2px] px-[22px] pt-[8px]" aria-hidden="true" {...stagger(3)}>
        {keys.map((key) => (
          <span key={key} className="flex h-[34px] items-center justify-center text-[17px] font-medium text-(--dp-ink)">
            {key === "⌫" ? <Delete className="size-[17px]" strokeWidth={2} /> : key}
          </span>
        ))}
      </div>
      <div className="shrink-0 px-[16px] pt-[6px] pb-[6px]" {...stagger(4)}>
        <span className="flex h-[44px] items-center justify-center rounded-[14px] bg-(--dp-plum) text-[13px] font-semibold text-white">
          Review
        </span>
      </div>
      <HomeIndicator />
    </>
  );
}

function ReviewScreen({ screen }: { screen: Extract<Screen, { kind: "review" }> }) {
  return (
    <>
      <FlowHeader title={screen.title} />
      {screen.recipient && (
        <div className="flex flex-col items-center px-[16px] pt-[6px] pb-[12px] text-center" {...stagger(0)}>
          {screen.recipient.flag ? (
            <span className="relative">
              <Initials text={screen.recipient.name.split(" ").map((w) => w[0]).join("")} size={44} />
              <span className="absolute -right-[3px] -bottom-[2px] rounded-[4px] ring-2 ring-(--dp-paper)">
                <Flag iso={screen.recipient.flag} size={18} />
              </span>
            </span>
          ) : screen.recipient.bank ? (
            <span className="flex size-[44px] items-center justify-center rounded-full bg-(--dp-plum-100) text-(--dp-plum)">
              <Landmark className="size-[19px]" strokeWidth={1.9} />
            </span>
          ) : (
            <Initials text={screen.recipient.initials ?? ""} size={44} />
          )}
          <p className="mt-[8px] flex items-center gap-[5px] text-[14px] font-semibold text-(--dp-ink)">
            {screen.recipient.name}
            <BadgeCheck className="size-[13px] text-(--dp-positive)" strokeWidth={2.3} />
          </p>
          <p className="text-[10.5px] text-(--dp-ink-500)">{screen.recipient.detail}</p>
        </div>
      )}
      <div className="px-[16px]">
        <Rows rows={screen.rows} start={1} />
      </div>
      {screen.expiry && (
        <div className="flex items-center justify-center gap-[5px] pt-[10px] text-[10.5px] font-medium text-(--dp-plum)" {...stagger(6)}>
          <Timer className="size-[12px]" strokeWidth={2.2} /> {screen.expiry}
        </div>
      )}
      {screen.note && (
        <div className="mx-[16px] mt-[12px] flex gap-[8px] rounded-[14px] bg-(--dp-plum-50) p-[11px]" {...stagger(6)}>
          <AppMark size={16} tone="tint" />
          <span className="text-[10.5px] leading-snug text-(--dp-ink-600)">{screen.note}</span>
        </div>
      )}
      <Primary i={7}>
        <Lock className="mr-[6px] size-[13px]" strokeWidth={2.4} /> {screen.cta}
      </Primary>
      <HomeIndicator />
    </>
  );
}

function SuccessScreen({ screen }: { screen: Extract<Screen, { kind: "success" }> }) {
  return (
    <>
      <div className="flex flex-1 flex-col items-center px-[22px] pt-[56px] text-center">
        <span className={`${s.successMark} flex size-[76px] items-center justify-center rounded-full bg-(--dp-positive) text-white`}>
          <svg viewBox="0 0 24 24" className="size-[34px]" fill="none" stroke="currentColor" strokeWidth={2.6} strokeLinecap="round" strokeLinejoin="round">
            <path d="M5 12.5l4.5 4.5L19 7.5" pathLength={30} />
          </svg>
        </span>
        <p className="mt-[20px] text-[12px] font-medium text-(--dp-ink-500)" {...stagger(1)}>
          {screen.title}
        </p>
        <p className={`${s.tabular} mt-[6px] text-[30px] leading-none font-semibold tracking-[-0.03em] text-(--dp-ink)`} {...stagger(2)}>
          {screen.amount}
        </p>
        <p className="mt-[8px] text-[11.5px] text-(--dp-ink-500)" {...stagger(3)}>
          {screen.detail}
        </p>
        <div className="mt-[22px] w-full rounded-[16px] bg-white px-[14px] py-[11px]" {...stagger(4)}>
          <div className="flex items-center justify-between">
            <span className="text-[10.5px] text-(--dp-ink-500)">Reference</span>
            <span className={`${s.mono} text-[11.5px] font-semibold text-(--dp-ink)`}>{screen.reference}</span>
          </div>
          <div className="mt-[8px] flex items-center justify-between border-t border-(--dp-line) pt-[8px]">
            <span className="text-[10.5px] text-(--dp-ink-500)">Receipt</span>
            <span className="flex items-center gap-[4px] text-[11px] font-semibold text-(--dp-plum)">
              <Share2 className="size-[12px]" strokeWidth={2.2} /> Share
            </span>
          </div>
        </div>
      </div>
      <div className="shrink-0 px-[16px] pt-[10px] pb-[6px]" {...stagger(5)}>
        <span className="flex h-[44px] items-center justify-center rounded-[14px] bg-white text-[13px] font-semibold text-(--dp-ink)">
          Done
        </span>
      </div>
      <HomeIndicator />
    </>
  );
}

function ActivityScreen({ screen }: { screen: Extract<Screen, { kind: "activity" }> }) {
  return (
    <>
      <div className="px-[20px] pt-[12px]" {...stagger(0)}>
        <p className="text-[21px] font-semibold tracking-[-0.02em] text-(--dp-ink)">Activity</p>
      </div>
      <div className="flex gap-[6px] px-[16px] pt-[10px]" {...stagger(1)}>
        {["All", "Payments", "Deposits", "Transfers"].map((chip, index) => (
          <span
            key={chip}
            className={`rounded-full px-[10px] py-[5px] text-[10.5px] font-semibold ${
              index === 0 ? "bg-(--dp-ink) text-white" : "bg-white text-(--dp-ink-600)"
            }`}
          >
            {chip}
          </span>
        ))}
      </div>
      <div className="mx-[14px] mt-[12px] rounded-[18px] bg-white px-[12px] py-[6px]">
        {screen.groups.map((group) => (
          <div key={group.day}>
            <p className="pt-[6px] text-[10px] font-semibold tracking-[0.08em] text-(--dp-ink-500) uppercase">{group.day}</p>
            {group.items.map((item, index) => (
              <ActivityRow key={item.title} item={item} i={2 + index} />
            ))}
          </div>
        ))}
      </div>
      {screen.receipt && (
        <div className="mx-[14px] mt-[10px] rounded-[18px] bg-white p-[12px]" {...stagger(5)}>
          <div className="flex items-center justify-between">
            <span className="text-[11.5px] font-semibold text-(--dp-ink)">Receipt</span>
            <span className="rounded-full bg-(--dp-positive-soft) px-[7px] py-[2px] text-[9.5px] font-semibold text-(--dp-positive)">
              Completed
            </span>
          </div>
          {screen.receipt.rows
            .filter((row) => row.label !== "Status")
            .map((row) => (
              <div key={row.label} className="mt-[7px] flex items-center justify-between border-t border-(--dp-line) pt-[7px]">
                <span className="text-[10.5px] text-(--dp-ink-500)">{row.label}</span>
                <span className={`${s.tabular} text-[11px] font-semibold text-(--dp-ink)`}>{row.value}</span>
              </div>
            ))}
        </div>
      )}
      <TabBar active="activity" />
    </>
  );
}

function SendAbroadScreen({ focus }: { focus: string }) {
  const list = corridors.filter((c) => c.iso !== "ng").slice(0, 7);
  return (
    <>
      <FlowHeader title="Send abroad" />
      <div className="px-[16px] pt-[4px]" {...stagger(0)}>
        <div className="flex items-center gap-[8px] rounded-[14px] bg-white px-[12px] py-[10px]">
          <Search className="size-[14px] text-(--dp-ink-400)" strokeWidth={2.2} />
          <span className="text-[12px] text-(--dp-ink-400)">Search country or currency</span>
        </div>
      </div>
      <p className="px-[20px] pt-[12px] text-[10px] font-semibold tracking-[0.08em] text-(--dp-ink-500) uppercase" {...stagger(1)}>
        21 countries
      </p>
      <div className="mx-[14px] mt-[6px] rounded-[18px] bg-white px-[6px] py-[4px]">
        {list.map((c, index) => (
          <div
            key={c.iso}
            className={`flex items-center gap-[10px] rounded-[12px] px-[8px] py-[7px] ${c.iso === focus ? `${s.tap} bg-(--dp-plum-50)` : ""}`}
            {...stagger(2 + index)}
          >
            <Flag iso={c.iso} size={22} />
            <span className="min-w-0 flex-1">
              <span className="block text-[12px] font-semibold text-(--dp-ink)">{c.country}</span>
              <span className="block text-[10px] text-(--dp-ink-500)">{c.channels.join(" · ")}</span>
            </span>
            <span className={`${s.mono} text-[11px] font-medium text-(--dp-ink-600)`}>{c.currency}</span>
          </div>
        ))}
      </div>
      <TabBar active="payments" />
    </>
  );
}

function TrackScreen({ screen }: { screen: Extract<Screen, { kind: "track" }> }) {
  const steps = [
    { label: "Quote locked", time: "10:42" },
    { label: "USDT sent", time: "10:42" },
    { label: "Converted to local currency", time: "10:43" },
    { label: `Delivered to ${screen.name.split(" ")[0]}`, time: "10:44" },
  ];
  return (
    <>
      <FlowHeader title="Transfer" />
      <div className="flex flex-col items-center px-[16px] pt-[6px] text-center" {...stagger(0)}>
        <span className="relative">
          <Initials text={screen.name.split(" ").map((w) => w[0]).join("")} size={48} />
          <span className="absolute -right-[4px] -bottom-[2px] rounded-[4px] ring-2 ring-(--dp-paper)">
            <Flag iso={screen.flag} size={20} />
          </span>
        </span>
        <p className={`${s.tabular} mt-[12px] text-[26px] leading-none font-semibold tracking-[-0.03em] text-(--dp-ink)`}>{screen.receive}</p>
        <p className="mt-[6px] text-[11px] text-(--dp-ink-500)">
          {screen.amount} to {screen.name}
        </p>
      </div>
      <div className="mx-[16px] mt-[16px] rounded-[18px] bg-white p-[14px]">
        {steps.map((step, index) => (
          <div key={step.label} className="relative flex gap-[10px] pb-[12px] last:pb-0" {...stagger(1 + index)}>
            {index < steps.length - 1 && <span className="absolute top-[20px] bottom-0 left-[9px] w-[2px] bg-(--dp-positive)" />}
            <span className="relative z-10 flex size-[20px] shrink-0 items-center justify-center rounded-full bg-(--dp-positive) text-white">
              <Check className="size-[11px]" strokeWidth={3} />
            </span>
            <span className="flex flex-1 items-baseline justify-between gap-2 pt-[2px]">
              <span className="text-[11.5px] font-medium text-(--dp-ink)">{step.label}</span>
              <span className={`${s.mono} text-[10px] text-(--dp-ink-500)`}>{step.time}</span>
            </span>
          </div>
        ))}
      </div>
      <div className="mx-[16px] mt-[10px] flex items-center justify-between rounded-[14px] bg-(--dp-positive-soft) px-[12px] py-[10px]" {...stagger(5)}>
        <span className="flex items-center gap-[6px] text-[11.5px] font-semibold text-(--dp-positive)">
          <CircleCheck className="size-[14px]" strokeWidth={2.2} /> Delivered
        </span>
        <span className="flex items-center gap-[4px] text-[11px] font-semibold text-(--dp-plum)">
          <Share2 className="size-[12px]" strokeWidth={2.2} /> Receipt
        </span>
      </div>
      <div className="mt-auto" />
      <HomeIndicator />
    </>
  );
}

function MarketsScreen({ focus }: { focus?: string }) {
  const list = markets.slice(0, 5);
  return (
    <>
      <div className="flex items-center justify-between px-[20px] pt-[10px]" {...stagger(0)}>
        <p className="text-[21px] font-semibold tracking-[-0.02em] text-(--dp-ink)">Markets</p>
        <span className="flex size-[30px] items-center justify-center rounded-full bg-white text-(--dp-ink-600)">
          <Search className="size-[14px]" strokeWidth={2.2} />
        </span>
      </div>
      <div className="flex gap-[6px] overflow-hidden px-[16px] pt-[10px]" {...stagger(1)}>
        {["All", "Nigeria", "Economy", "Sports", "Tech"].map((chip, index) => (
          <span
            key={chip}
            className={`shrink-0 rounded-full px-[10px] py-[5px] text-[10.5px] font-semibold ${index === 0 ? "bg-(--dp-ink) text-white" : "bg-white text-(--dp-ink-600)"}`}
          >
            {chip}
          </span>
        ))}
      </div>
      <div className="mx-[14px] mt-[10px] grid gap-[6px]">
        {list.map((m, index) => (
          <div
            key={m.id}
            className={`rounded-[14px] bg-white p-[10px] ${m.id === focus ? `${s.tap} ring-2 ring-(--dp-plum)` : ""}`}
            {...stagger(2 + index)}
          >
            <div className="flex items-start gap-[8px]">
              <Flag iso={m.iso} size={18} className="mt-[1px]" />
              <span className="line-clamp-2 flex-1 text-[11px] leading-snug font-semibold text-(--dp-ink)">{m.short}</span>
              <span className={`${s.tabular} text-[13px] font-semibold text-(--dp-plum)`}>{m.yes}%</span>
            </div>
            <div className="mt-[7px] flex h-[4px] overflow-hidden rounded-full bg-(--dp-line)">
              <span className="h-full bg-(--dp-plum)" style={{ width: `${m.yes}%` }} />
            </div>
          </div>
        ))}
      </div>
      <TabBar active="home" />
    </>
  );
}

function MarketScreen({ screen }: { screen: Extract<Screen, { kind: "market" }> }) {
  const m = markets.find((x) => x.id === screen.id)!;
  const no = 100 - m.yes;
  const picked = screen.pick;
  const price = picked === "no" ? no : m.yes;
  return (
    <>
      <FlowHeader title={m.category} />
      <div className="px-[18px]" {...stagger(0)}>
        <span className="flex items-center gap-[6px]">
          <Flag iso={m.iso} size={16} />
          <span className="rounded-full bg-(--dp-positive-soft) px-[7px] py-[2px] text-[9.5px] font-semibold text-(--dp-positive)">{m.status}</span>
          <span className="text-[9.5px] text-(--dp-ink-500)">Closes {m.closes}</span>
        </span>
        <p className="mt-[8px] text-[14px] leading-snug font-semibold tracking-[-0.01em] text-(--dp-ink)">{m.question}</p>
      </div>
      <div className="mx-[14px] mt-[10px] rounded-[16px] bg-white px-[12px] pt-[10px] pb-[6px]" {...stagger(1)}>
        <div className="flex items-baseline gap-[6px]">
          <span className={`${s.tabular} text-[24px] font-semibold tracking-[-0.03em] text-(--dp-ink)`}>{m.yes}%</span>
          <span className="text-[10.5px] text-(--dp-ink-500)">chance of YES</span>
        </div>
        <ProbabilityChart key={m.id} data={m.history} width={240} height={70} />
      </div>
      <div className="grid grid-cols-2 gap-[8px] px-[14px] pt-[10px]" {...stagger(2)}>
        <span
          className={`flex flex-col items-center rounded-[14px] py-[9px] text-[12px] font-semibold ${
            picked === "yes" ? "bg-(--dp-positive) text-white" : "bg-(--dp-positive-soft) text-(--dp-positive)"
          } ${picked === "yes" ? s.tap : ""}`}
        >
          YES <span className={`${s.tabular} text-[10.5px] opacity-80`}>{m.yes}¢</span>
        </span>
        <span
          className={`flex flex-col items-center rounded-[14px] py-[9px] text-[12px] font-semibold ${
            picked === "no" ? "bg-[#b1213a] text-white" : "bg-[#fbe5e9] text-[#b1213a]"
          } ${picked === "no" ? s.tap : ""}`}
        >
          NO <span className={`${s.tabular} text-[10.5px] opacity-80`}>{no}¢</span>
        </span>
      </div>
      <div className="mx-[14px] mt-[10px] rounded-[14px] bg-(--dp-plum-50) p-[11px]" {...stagger(3)}>
        {picked ? (
          <p className="text-[10.5px] leading-snug text-(--dp-ink-700)">
            Each {picked.toUpperCase()} share costs {price}¢ and pays $1.00 if {picked.toUpperCase()} is the outcome.
          </p>
        ) : (
          <p className="text-[10.5px] leading-snug text-(--dp-ink-700)">{m.resolves}</p>
        )}
      </div>
      <div className="mt-auto" />
      <HomeIndicator />
    </>
  );
}

function GiftCardsScreen({ focus }: { focus?: string }) {
  return (
    <>
      <div className="px-[20px] pt-[10px]" {...stagger(0)}>
        <p className="text-[21px] font-semibold tracking-[-0.02em] text-(--dp-ink)">Gift cards</p>
      </div>
      <div className="px-[16px] pt-[10px]" {...stagger(1)}>
        <div className="grid grid-cols-2 gap-[4px] rounded-[14px] bg-(--dp-line) p-[4px]">
          {["Sell", "Buy"].map((t, i) => (
            <span
              key={t}
              className={`rounded-[10px] py-[7px] text-center text-[12px] font-semibold ${i === 0 ? "bg-white text-(--dp-ink) shadow-[0_1px_2px_rgba(20,15,25,0.1)]" : "text-(--dp-ink-500)"}`}
            >
              {t}
            </span>
          ))}
        </div>
      </div>
      <div className="grid grid-cols-2 gap-[8px] px-[16px] pt-[12px]">
        {giftCards.slice(0, 4).map((card, index) => (
          <div key={card.id} className={`rounded-[12px] ${card.id === focus ? `${s.tap} ring-2 ring-(--dp-plum) ring-offset-2 ring-offset-(--dp-paper)` : ""}`} {...stagger(2 + index)}>
            <GiftCardArt kind={card.id} width={120} />
          </div>
        ))}
      </div>
      <div className="mx-[16px] mt-[12px] flex items-center gap-[8px] rounded-[14px] bg-white p-[11px]" {...stagger(6)}>
        <AppMark size={22} tone="tint" />
        <span className="text-[10.5px] leading-snug text-(--dp-ink-600)">Sell and get paid in USDT, or buy with your balance.</span>
      </div>
      <TabBar active="home" />
    </>
  );
}

function GiftCardSellScreen({ screen }: { screen: Extract<Screen, { kind: "giftCardSell" }> }) {
  return (
    <>
      <FlowHeader title="Sell gift card" />
      <div className="flex justify-center px-[16px] pt-[6px]" {...stagger(0)}>
        <GiftCardArt kind={screen.card} value={screen.value} width={230} />
      </div>
      <div className="grid grid-cols-4 gap-[6px] px-[16px] pt-[14px]" {...stagger(1)}>
        {["$25", "$50", "$100", "$200"].map((v) => (
          <span
            key={v}
            className={`rounded-[10px] py-[7px] text-center text-[11.5px] font-semibold ${v === screen.value ? "bg-(--dp-ink) text-white" : "bg-white text-(--dp-ink-600)"}`}
          >
            {v}
          </span>
        ))}
      </div>
      <div className="mx-[16px] mt-[10px] rounded-[14px] bg-white px-[12px] py-[10px]" {...stagger(2)}>
        <span className="block text-[9.5px] text-(--dp-ink-500)">Card code</span>
        <span className={`${s.mono} block text-[12px] font-medium tracking-[0.1em] text-(--dp-ink)`}>XXXX-XXXX-7Q2K</span>
      </div>
      <div className="mx-[16px] mt-[10px] flex items-center justify-between rounded-[14px] bg-(--dp-plum-50) px-[12px] py-[11px]" {...stagger(3)}>
        <span className="text-[11px] text-(--dp-ink-600)">You receive</span>
        <span className="flex items-center gap-[6px] text-[15px] font-semibold text-(--dp-ink)">
          <Token asset="USDT" size={18} /> {screen.receive}
        </span>
      </div>
      <Primary>Continue</Primary>
      <HomeIndicator />
    </>
  );
}

/** Renders the inside of the phone (status bar plus the screen) for any Screen. */
export function ScreenView({ screen }: { screen: Screen }) {
  let body: ReactNode;
  switch (screen.kind) {
    case "home":
      body = <HomeScreen screen={screen} />;
      break;
    case "signup":
      body = <SignupScreen />;
      break;
    case "verifyEmail":
      body = <VerifyEmailScreen />;
      break;
    case "identity":
      body = <IdentityScreen />;
      break;
    case "walletsReady":
      body = <WalletsReadyScreen />;
      break;
    case "payments":
      body = <PaymentsScreen focus={screen.focus} />;
      break;
    case "receive":
      body = <ReceiveScreen asset={screen.asset} />;
      break;
    case "receiveAddress":
      body = <ReceiveAddressScreen asset={screen.asset} />;
      break;
    case "addMoney":
      body = <AddMoneyScreen screen={screen} />;
      break;
    case "funding":
      body = <FundingScreen screen={screen} />;
      break;
    case "findUser":
      body = <FindUserScreen screen={screen} />;
      break;
    case "bankDetails":
      body = <BankDetailsScreen screen={screen} />;
      break;
    case "amount":
      body = <AmountScreen screen={screen} />;
      break;
    case "review":
      body = <ReviewScreen screen={screen} />;
      break;
    case "success":
      body = <SuccessScreen screen={screen} />;
      break;
    case "activity":
      body = <ActivityScreen screen={screen} />;
      break;
    case "sendAbroad":
      body = <SendAbroadScreen focus={screen.focus} />;
      break;
    case "track":
      body = <TrackScreen screen={screen} />;
      break;
    case "markets":
      body = <MarketsScreen focus={screen.focus} />;
      break;
    case "market":
      body = <MarketScreen screen={screen} />;
      break;
    case "giftCards":
      body = <GiftCardsScreen focus={screen.focus} />;
      break;
    case "giftCardSell":
      body = <GiftCardSellScreen screen={screen} />;
      break;
  }
  return (
    <>
      <StatusBar />
      {body}
    </>
  );
}
