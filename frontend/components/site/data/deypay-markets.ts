/**
 * Illustrative African prediction markets for the DeyPay showcase.
 *
 * Every market, probability, chart, date and status here is an example written for the
 * website. None is live. Questions are written to resolve objectively against a named source.
 */

export type MarketCategory = "Economy" | "Tech" | "Sports" | "Culture" | "Infrastructure";

export type Market = {
  id: string;
  category: MarketCategory;
  iso: string; // flag shown with the market
  question: string;
  short: string; // compact title for lists and the phone
  resolves: string; // how and when it settles
  closes: string;
  status: "Open" | "Closing soon";
  yes: number; // illustrative probability of YES, in percent
  history: number[]; // illustrative YES probability over time, oldest first
};

export const marketCategories: MarketCategory[] = ["Economy", "Tech", "Sports", "Culture", "Infrastructure"];

/** Filter tabs: everything, Nigeria (by country), then categories. */
export const marketFilters = ["All", "Nigeria", ...marketCategories] as const;
export type MarketFilter = (typeof marketFilters)[number];

export function filterMarkets(filter: MarketFilter) {
  if (filter === "All") return markets;
  if (filter === "Nigeria") return markets.filter((m) => m.iso === "ng");
  return markets.filter((m) => m.category === filter);
}

/** Deterministic, gently wandering series that ends exactly at `end`. */
function series(seed: number, start: number, end: number, points = 32): number[] {
  let state = seed;
  const rand = () => {
    state = (state * 1664525 + 1013904223) >>> 0;
    return state / 4294967296 - 0.5;
  };
  const out: number[] = [];
  let drift = 0;
  for (let i = 0; i < points; i++) {
    const t = i / (points - 1);
    drift = drift * 0.7 + rand() * 6;
    const base = start + (end - start) * t;
    const value = i === points - 1 ? end : base + drift * (1 - t * 0.6);
    out.push(Math.max(3, Math.min(97, Math.round(value))));
  }
  return out;
}

export const markets: Market[] = [
  {
    id: "ng-inflation",
    category: "Economy",
    iso: "ng",
    question: "Will Nigeria's headline inflation be below 15% in the NBS report for June 2027?",
    short: "Nigeria inflation below 15% by June 2027",
    resolves: "Resolves YES if the National Bureau of Statistics reports year-on-year headline inflation for June 2027 below 15.0%.",
    closes: "15 Jul 2027",
    status: "Open",
    yes: 38,
    history: series(11, 24, 38),
  },
  {
    id: "afcon",
    category: "Sports",
    iso: "ng",
    question: "Will Nigeria win the 2027 Africa Cup of Nations?",
    short: "Super Eagles win AFCON 2027",
    resolves: "Resolves YES if Nigeria is the official winner of the 2027 Africa Cup of Nations final, as confirmed by CAF.",
    closes: "At the final whistle",
    status: "Open",
    yes: 17,
    history: series(23, 12, 17),
  },
  {
    id: "coastal-highway",
    category: "Infrastructure",
    iso: "ng",
    question: "Will the first section of the Lagos-Calabar Coastal Highway open to traffic by 30 June 2027?",
    short: "Lagos-Calabar highway section open by June 2027",
    resolves: "Resolves YES if the Federal Ministry of Works confirms the first section is open to public traffic on or before 30 June 2027.",
    closes: "30 Jun 2027",
    status: "Open",
    yes: 46,
    history: series(37, 58, 46),
  },
  {
    id: "ghana-growth",
    category: "Economy",
    iso: "gh",
    question: "Will Ghana's real GDP growth for 2027 be reported at 5% or higher?",
    short: "Ghana grows 5% or more in 2027",
    resolves: "Resolves YES if the Ghana Statistical Service's first full-year 2027 estimate shows real GDP growth of 5.0% or more.",
    closes: "30 Apr 2028",
    status: "Open",
    yes: 54,
    history: series(41, 47, 54),
  },
  {
    id: "startup-round",
    category: "Tech",
    iso: "ke",
    question: "Will an African startup announce a single funding round of $100M or more in Q1 2027?",
    short: "African startup raises $100M+ in Q1 2027",
    resolves: "Resolves YES if a company headquartered in Africa publicly announces an equity round of at least $100M between 1 Jan and 31 Mar 2027.",
    closes: "31 Mar 2027",
    status: "Closing soon",
    yes: 63,
    history: series(53, 49, 63),
  },
  {
    id: "grammy",
    category: "Culture",
    iso: "ng",
    question: "Will a Nigerian artist win a Grammy at the 2027 Grammy Awards?",
    short: "Nigerian artist wins a 2027 Grammy",
    resolves: "Resolves YES if any artist of Nigerian nationality is announced as a winner in any category at the 2027 Grammy Awards.",
    closes: "Ceremony night",
    status: "Closing soon",
    yes: 44,
    history: series(67, 36, 44),
  },
  {
    id: "eskom",
    category: "Economy",
    iso: "za",
    question: "Will South Africa go through Q1 2027 without any stage of load shedding?",
    short: "No load shedding in South Africa in Q1 2027",
    resolves: "Resolves YES if Eskom announces no load shedding stage between 1 Jan and 31 Mar 2027.",
    closes: "31 Mar 2027",
    status: "Closing soon",
    yes: 58,
    history: series(79, 66, 58),
  },
  {
    id: "lagos-rail",
    category: "Infrastructure",
    iso: "ng",
    question: "Will the Lagos Red Line rail run passenger services to Agege by 31 December 2027?",
    short: "Lagos Red Line runs to Agege in 2027",
    resolves: "Resolves YES if LAMATA confirms scheduled passenger services to Agege station on or before 31 Dec 2027.",
    closes: "31 Dec 2027",
    status: "Open",
    yes: 71,
    history: series(83, 60, 71),
  },
  {
    id: "afrobeats",
    category: "Culture",
    iso: "ng",
    question: "Will an Afrobeats song reach the top 10 of the Billboard Hot 100 in 2027?",
    short: "Afrobeats song in the Hot 100 top 10",
    resolves: "Resolves YES if a song credited to a lead artist of African origin, released as Afrobeats, charts in the Billboard Hot 100 top 10 during 2027.",
    closes: "31 Dec 2027",
    status: "Open",
    yes: 29,
    history: series(97, 22, 29),
  },
  {
    id: "fintech-license",
    category: "Tech",
    iso: "ng",
    question: "Will the CBN publish a new regulatory framework for digital assets before 30 June 2027?",
    short: "CBN digital asset framework by June 2027",
    resolves: "Resolves YES if the Central Bank of Nigeria publishes a final framework or guideline covering digital assets on or before 30 June 2027.",
    closes: "30 Jun 2027",
    status: "Open",
    yes: 41,
    history: series(103, 33, 41),
  },
];
