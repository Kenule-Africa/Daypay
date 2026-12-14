/**
 * Content for the public DeyPay site at /, carried over from the DeyPay waitlist showcase
 * (Kenule Africa, src/data/deypay.ts). Kept short on purpose: the visuals
 * carry the story.
 *
 * Wallets, transfers, Pay Anyone, conversion and activity come from DeyPay's functional
 * requirements (docs/01-FRS.md). Gift cards and the African prediction market were added at
 * the product owner's direction (newupdate.md); the FRS lists them as later modules.
 * Currency coverage lives in deypay-currencies.ts, markets in deypay-markets.ts.
 *
 * Names, usernames, amounts, rates, fees, probabilities and references in the phone screens
 * are fictional examples, labelled as illustrative on the page. Do not add providers,
 * networks, pricing, dates, partners, brands or regulatory claims here.
 */

export type Asset = "USDC" | "USDT";

export type ActivityKind = "deposit" | "received" | "sent" | "bank" | "added" | "converted" | "abroad" | "giftcard";

export type ActivityItem = {
  kind: ActivityKind;
  title: string;
  meta: string;
  amount: string;
  credit?: boolean;
};

export type Row = { label: string; value: string; strong?: boolean };

export type GiftCardKind = "shopping" | "gaming" | "streaming" | "apps" | "travel";

/** One phone screen. The phone component renders each kind; data only describes it. */
export type Screen =
  | {
      kind: "home";
      total: string;
      usdc: string;
      usdt: string;
      activity: ActivityItem[];
      toast?: { title: string; detail: string };
      focus?: "deposit" | "send" | "receive" | "convert" | "pay";
    }
  | { kind: "signup" }
  | { kind: "verifyEmail" }
  | { kind: "identity" }
  | { kind: "walletsReady" }
  | { kind: "payments"; focus: "user" | "bank" | "abroad" }
  | { kind: "receive"; asset: Asset }
  | { kind: "receiveAddress"; asset: Asset }
  | { kind: "addMoney"; pay: string; fee: string; rate: string; receive: string }
  | { kind: "funding"; amount: string; reference: string }
  | { kind: "findUser"; username: string; name: string; initials: string }
  | { kind: "bankDetails"; account: string; name: string }
  | { kind: "sendAbroad"; focus: string }
  | {
      kind: "amount";
      title: string;
      value: string;
      unit: string;
      secondary: string;
      asset: Asset;
      balance: string;
      flag?: string;
    }
  | {
      kind: "review";
      title: string;
      recipient?: { name: string; detail: string; initials?: string; bank?: boolean; flag?: string };
      rows: Row[];
      expiry?: string;
      cta: string;
      note?: string;
    }
  | { kind: "success"; title: string; amount: string; detail: string; reference: string }
  | { kind: "track"; flag: string; amount: string; receive: string; name: string }
  | { kind: "markets"; focus?: string }
  | { kind: "market"; id: string; pick?: "yes" | "no" }
  | { kind: "giftCards"; focus?: GiftCardKind }
  | { kind: "giftCardSell"; card: GiftCardKind; value: string; receive: string }
  | {
      kind: "activity";
      groups: { day: string; items: ActivityItem[] }[];
      receipt?: { title: string; rows: Row[] };
    };

export type Step = { label: string; caption: string; screen: Screen };

const RATE = "1 USDT = ₦1,520.00";

export const heroScreen: Screen = {
  kind: "home",
  total: "1,952,440.00",
  usdc: "842.10",
  usdt: "442.40",
  activity: [
    { kind: "received", title: "From @tolu", meta: "Transfer · Today", amount: "+25.00 USDC", credit: true },
    { kind: "bank", title: "Paid Chinedu Eze", meta: "Bank payout · Today", amount: "-₦45,000.00" },
    { kind: "abroad", title: "To Wanjiru, Kenya", meta: "Mobile money", amount: "-12,920 KES" },
  ],
};

/* ------------------------------------------------------------------ */
/* Hero and ecosystem index                                            */
/* ------------------------------------------------------------------ */

export const hero = {
  eyebrow: "From Kenule Africa",
  lead: "Hold USDC and USDT, spend in naira, and send money at home and abroad. All in one app.",
};

export type CapabilityIcon =
  | "wallets"
  | "send"
  | "bank"
  | "global"
  | "convert"
  | "giftcards"
  | "markets"
  | "activity";

/** The ecosystem index: each tile links to where the capability is shown. */
export const capabilities: { icon: CapabilityIcon; name: string; line: string; href: string; soon?: boolean }[] = [
  { icon: "wallets", name: "Dollar wallets", line: "USDC and USDT, side by side", href: "#use-cases" },
  { icon: "send", name: "Pay by @username", line: "Instant between DeyPay users", href: "#use-cases" },
  { icon: "bank", name: "Pay Anyone", line: "Naira to any Nigerian bank", href: "#use-cases" },
  { icon: "global", name: "Send across Africa", line: "21 countries, 17 currencies", href: "#global", soon: true },
  { icon: "convert", name: "Convert", line: "A clear quote, every time", href: "#journey" },
  { icon: "markets", name: "African markets", line: "Predict real African outcomes", href: "#markets", soon: true },
  { icon: "giftcards", name: "Gift cards", line: "Buy or sell, settled in USDT", href: "#gift-cards", soon: true },
  { icon: "activity", name: "One history", line: "Every move, with a receipt", href: "#journey" },
];

/* ------------------------------------------------------------------ */
/* Gift cards (categories only: no brands are verified)                */
/* ------------------------------------------------------------------ */

export const giftCards: { id: GiftCardKind; name: string; tone: "ink" | "plum" | "deep" | "paper" | "lilac" }[] = [
  { id: "shopping", name: "Shopping", tone: "plum" },
  { id: "gaming", name: "Gaming", tone: "ink" },
  { id: "streaming", name: "Streaming", tone: "deep" },
  { id: "apps", name: "App stores", tone: "lilac" },
  { id: "travel", name: "Travel", tone: "paper" },
];

/** Illustrative USDT per $1 of card value, by direction. Examples only, not rates. */
export const giftCardExampleRate = { sell: 0.83, buy: 1.02 };
export const giftCardValues = [25, 50, 100, 200];

/* ------------------------------------------------------------------ */
/* Use cases                                                           */
/* ------------------------------------------------------------------ */

export type UseCase = { id: string; label: string; persona: string; title: string; steps: Step[]; soon?: boolean };

export const useCases: UseCase[] = [
  {
    id: "client",
    label: "Get paid",
    persona: "Amaka, designer",
    title: "A client abroad pays her in USDC.",
    steps: [
      { label: "Open Receive", caption: "Receive sits on the home screen.", screen: { ...heroScreen, focus: "receive" } },
      { label: "Choose USDC", caption: "Pick what the client is sending.", screen: { kind: "receive", asset: "USDC" } },
      { label: "Share address", caption: "Address and QR, with a clear note.", screen: { kind: "receiveAddress", asset: "USDC" } },
      {
        label: "Money arrives",
        caption: "Available once confirmed.",
        screen: {
          ...heroScreen,
          total: "2,712,440.00",
          usdc: "1,342.10",
          activity: [
            { kind: "deposit", title: "Deposit", meta: "USDC · Just now", amount: "+500.00 USDC", credit: true },
            ...heroScreen.activity.slice(0, 2),
          ],
          toast: { title: "Deposit confirmed", detail: "+500.00 USDC is now available" },
        },
      },
    ],
  },
  {
    id: "supplier",
    label: "Pay a bank",
    persona: "Chidi, store owner",
    title: "He pays a supplier in naira from USDT.",
    steps: [
      { label: "Choose Pay", caption: "Three ways to pay. He picks a bank.", screen: { kind: "payments", focus: "bank" } },
      { label: "Check name", caption: "The account name comes from the bank.", screen: { kind: "bankDetails", account: "0123456789", name: "Chinedu Eze" } },
      {
        label: "Enter naira",
        caption: "Naira first. DeyPay works out the USDT.",
        screen: { kind: "amount", title: "Pay Chinedu Eze", value: "45,000", unit: "₦", secondary: "≈ 30.01 USDT including fees", asset: "USDT", balance: "442.40 USDT available" },
      },
      {
        label: "Review",
        caption: "Rate, fee and total before he confirms.",
        screen: {
          kind: "review",
          title: "Review payment",
          recipient: { name: "Chinedu Eze", detail: "Account 0123 •••• 89", bank: true },
          rows: [
            { label: "They receive", value: "₦45,000.00" },
            { label: "Rate", value: RATE },
            { label: "Fee", value: "0.40 USDT" },
            { label: "Total", value: "30.01 USDT", strong: true },
          ],
          expiry: "Quote holds for 0:42",
          cta: "Confirm and pay",
          note: "They receive naira by bank transfer.",
        },
      },
      {
        label: "Paid",
        caption: "One receipt, one reference.",
        screen: { kind: "success", title: "Payment sent", amount: "₦45,000.00", detail: "To Chinedu Eze by bank transfer", reference: "DP-8Q4M-27KD" },
      },
    ],
  },
  {
    id: "abroad",
    soon: true,
    label: "Send abroad",
    persona: "Ifeoma, consultant",
    title: "She sends money to a partner in Kenya.",
    steps: [
      { label: "Pick a country", caption: "Choose where the money goes.", screen: { kind: "sendAbroad", focus: "ke" } },
      {
        label: "Enter amount",
        caption: "See what arrives in shillings.",
        screen: { kind: "amount", title: "Send to Kenya", value: "100.00", unit: "USDT", secondary: "They receive ≈ 12,920 KES", asset: "USDT", balance: "442.40 USDT available", flag: "ke" },
      },
      {
        label: "Review",
        caption: "Rate, fee and arrival, up front.",
        screen: {
          kind: "review",
          title: "Review transfer",
          recipient: { name: "Wanjiru Kamau", detail: "Mobile money · Kenya", flag: "ke" },
          rows: [
            { label: "You send", value: "100.00 USDT" },
            { label: "Rate", value: "1 USDT = 129.20 KES" },
            { label: "Fee", value: "0.80 USDT" },
            { label: "They receive", value: "12,920 KES", strong: true },
          ],
          expiry: "Quote holds for 0:38",
          cta: "Send 100.80 USDT",
        },
      },
      {
        label: "Track it",
        caption: "Follow it until it lands.",
        screen: { kind: "track", flag: "ke", amount: "100.00 USDT", receive: "12,920 KES", name: "Wanjiru Kamau" },
      },
    ],
  },
  {
    id: "giftcard",
    soon: true,
    label: "Sell a gift card",
    persona: "Musa, student",
    title: "He turns an unused gift card into USDT.",
    steps: [
      { label: "Browse cards", caption: "Pick a card type.", screen: { kind: "giftCards", focus: "shopping" } },
      { label: "Enter value", caption: "See what you get before you sell.", screen: { kind: "giftCardSell", card: "shopping", value: "$50", receive: "41.50 USDT" } },
      {
        label: "Review",
        caption: "Checked before anything settles.",
        screen: {
          kind: "review",
          title: "Review sale",
          rows: [
            { label: "Card", value: "Shopping · $50" },
            { label: "Rate", value: "$1 = 0.83 USDT" },
            { label: "You receive", value: "41.50 USDT", strong: true },
          ],
          cta: "Sell card",
          note: "Paid into your USDT wallet once verified.",
        },
      },
      {
        label: "Settled",
        caption: "Straight into his wallet.",
        screen: { kind: "success", title: "Gift card sold", amount: "41.50 USDT", detail: "Added to your USDT wallet", reference: "DP-GC72-4KQA" },
      },
    ],
  },
  {
    id: "markets",
    soon: true,
    label: "Follow a market",
    persona: "Tunde, analyst",
    title: "He checks what people expect on inflation.",
    steps: [
      { label: "Browse markets", caption: "African events, by category.", screen: { kind: "markets", focus: "ng-inflation" } },
      { label: "Open a market", caption: "The question, the odds, the rules.", screen: { kind: "market", id: "ng-inflation" } },
      { label: "See outcomes", caption: "What YES or NO would mean.", screen: { kind: "market", id: "ng-inflation", pick: "no" } },
    ],
  },
  {
    id: "friend",
    label: "Pay a friend",
    persona: "Tolu, student",
    title: "She splits the rent by @username.",
    steps: [
      { label: "Find @username", caption: "The name shows before she pays.", screen: { kind: "findUser", username: "amaka", name: "Amaka Okoro", initials: "AO" } },
      {
        label: "Enter amount",
        caption: "Straight from her USDC.",
        screen: { kind: "amount", title: "Send to @amaka", value: "25.00", unit: "USDC", secondary: "Note: Rent share", asset: "USDC", balance: "131.80 USDC available" },
      },
      {
        label: "Sent",
        caption: "Instant, with a shared reference.",
        screen: { kind: "success", title: "Sent to @amaka", amount: "25.00 USDC", detail: "Amaka has been notified", reference: "DP-3TX7-9MLA" },
      },
    ],
  },
];

/* ------------------------------------------------------------------ */
/* Customer journey                                                    */
/* ------------------------------------------------------------------ */

export type JourneyStage = Step & { id: string; chapter: string; title: string; detail: string; balance: string | null };

export const journey: JourneyStage[] = [
  {
    id: "create",
    chapter: "Start",
    label: "Create account",
    title: "Sign up in minutes",
    detail: "Name, email, phone, password.",
    caption: "Create your account",
    balance: null,
    screen: { kind: "signup" },
  },
  {
    id: "email",
    chapter: "Start",
    label: "Confirm email",
    title: "Confirm it's you",
    detail: "One link in your inbox.",
    caption: "Email confirmed",
    balance: null,
    screen: { kind: "verifyEmail" },
  },
  {
    id: "identity",
    chapter: "Verify",
    label: "Verify identity",
    title: "Verify once",
    detail: "Needed before money leaves your wallet.",
    caption: "Identity approved",
    balance: null,
    screen: { kind: "identity" },
  },
  {
    id: "wallets",
    chapter: "Hold",
    label: "Wallets ready",
    title: "Your wallets appear",
    detail: "USDC and USDT, created for you.",
    caption: "Wallets created",
    balance: "0.00 USDT",
    screen: { kind: "walletsReady" },
  },
  {
    id: "fund",
    chapter: "Hold",
    label: "Add money",
    title: "Naira in, dollars held",
    detail: "See exactly what you'll receive.",
    caption: "Quote before you pay",
    balance: "98.19 USDT",
    screen: { kind: "addMoney", pay: "₦150,000.00", fee: "₦750.00", rate: RATE, receive: "98.19 USDT" },
  },
  {
    id: "pay",
    chapter: "Move",
    label: "Pay anyone",
    title: "Pay a bank in naira",
    detail: "Verified name, clear quote, your confirmation.",
    caption: "Review, then pay",
    balance: "78.15 USDT",
    screen: {
      kind: "review",
      title: "Review payment",
      recipient: { name: "Ngozi Bello", detail: "Account 2208 •••• 14", bank: true },
      rows: [
        { label: "They receive", value: "₦30,000.00" },
        { label: "Rate", value: RATE },
        { label: "Fee", value: "0.30 USDT" },
        { label: "Total", value: "20.04 USDT", strong: true },
      ],
      expiry: "Quote holds for 0:45",
      cta: "Confirm and pay",
      note: "They receive naira by bank transfer.",
    },
  },
  {
    id: "track",
    chapter: "Track",
    label: "Track everything",
    title: "One history",
    detail: "Every move, with a receipt.",
    caption: "One activity history",
    balance: "78.15 USDT",
    screen: {
      kind: "activity",
      groups: [
        {
          day: "Today",
          items: [
            { kind: "bank", title: "Paid Ngozi Bello", meta: "Bank payout · 20.04 USDT", amount: "-₦30,000.00" },
            { kind: "added", title: "Money added", meta: "Naira funding", amount: "+98.19 USDT", credit: true },
          ],
        },
      ],
      receipt: {
        title: "Paid Ngozi Bello",
        rows: [
          { label: "Status", value: "Completed" },
          { label: "They received", value: "₦30,000.00" },
          { label: "Reference", value: "DP-6NB2-14QZ" },
        ],
      },
    },
  },
];

/* ------------------------------------------------------------------ */
/* Trust                                                               */
/* ------------------------------------------------------------------ */

export const reviewAnatomy = [
  { title: "Name from the bank", text: "Never typed by hand." },
  { title: "Rate and fees up front", text: "Before you commit." },
  { title: "Quotes expire", text: "The price can't drift." },
  { title: "You confirm", text: "Nothing moves without you." },
];

export const safeguards = [
  { icon: "verified" as const, title: "Verified first", text: "Identity checks before money moves." },
  { icon: "sessions" as const, title: "Your sessions", text: "See and sign out any device." },
  { icon: "warnings" as const, title: "Plain warnings", text: "Clear notes where mistakes cost." },
  { icon: "records" as const, title: "Fixed records", text: "Receipts that can't be edited." },
];

/* ------------------------------------------------------------------ */
/* FAQ                                                                 */
/* ------------------------------------------------------------------ */

export const faqs = [
  {
    q: "What is DeyPay?",
    a: "A financial app from Kenule Africa. Hold USDC and USDT, send to other DeyPay users and pay in naira. Gift cards, prediction markets and transfers across Africa are on the way.",
  },
  {
    q: "Do I need to understand crypto?",
    a: "No. Usernames replace wallet addresses, and the people you pay receive local money.",
  },
  {
    q: "Will I have a naira balance?",
    a: "Balances are held in USDC and USDT. Naira, and other local currencies, are how money comes in and goes out.",
  },
  {
    q: "What is a prediction market?",
    a: "A market on a real question, like an inflation figure or a match result. The price shows how likely people think YES is, from 0% to 100%.",
  },
  {
    q: "What can I do today?",
    a: "Create your account and receive USDC and USDT. Sending, converting and paying out open after identity verification. Gift cards, markets and transfers across Africa are coming soon.",
  },
  {
    q: "Why do I need to verify my identity?",
    a: "Verification protects your account and is required before money leaves your wallet. You can receive deposits before you verify.",
  },
];
