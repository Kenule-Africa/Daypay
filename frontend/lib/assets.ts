export type Artwork = { src: string; name: string };

const assets: Record<string, Artwork> = {
  USDC: { src: "/tokens/usdc.png", name: "USD Coin" },
  USDT: { src: "/tokens/usdt.png", name: "Tether USD" },
};

const networks: Record<string, string> = {
  polygon: "POL",
  solana: "SOL",
};

const networkArt: Record<string, Artwork> = {
  solana: { src: "/tokens/sol.png", name: "Solana" },
  polygon: { src: "/tokens/pol.png", name: "Polygon" },
};

export function tokenMark(symbol: string): string {
  return symbol.trim().slice(0, 4).toUpperCase();
}

export function networkMark(code: string): string {
  const normalized = code.trim().toLowerCase();
  return networks[normalized] ?? code.trim().slice(0, 3).toUpperCase();
}

export function assetArtwork(symbol: string): Artwork | null {
  return assets[symbol.trim().toUpperCase()] ?? null;
}

/** Local currencies shown by their country's flag (cropped to a circle). */
const currencyFlags: Record<string, Artwork> = {
  NGN: { src: "/site/flags/ng.svg", name: "Nigerian naira" },
  GHS: { src: "/site/flags/gh.svg", name: "Ghanaian cedi" },
  KES: { src: "/site/flags/ke.svg", name: "Kenyan shilling" },
  UGX: { src: "/site/flags/ug.svg", name: "Ugandan shilling" },
  TZS: { src: "/site/flags/tz.svg", name: "Tanzanian shilling" },
  RWF: { src: "/site/flags/rw.svg", name: "Rwandan franc" },
  ZAR: { src: "/site/flags/za.svg", name: "South African rand" },
  MWK: { src: "/site/flags/mw.svg", name: "Malawian kwacha" },
  ETB: { src: "/site/flags/et.svg", name: "Ethiopian birr" },
  GMD: { src: "/site/flags/gm.svg", name: "Gambian dalasi" },
  LRD: { src: "/site/flags/lr.svg", name: "Liberian dollar" },
  CDF: { src: "/site/flags/cd.svg", name: "Congolese franc" },
};

export function currencyArtwork(code: string): Artwork | null {
  return currencyFlags[code.trim().toUpperCase()] ?? null;
}

export function networkArtwork(code: string): Artwork | null {
  return networkArt[code.trim().toLowerCase()] ?? null;
}

