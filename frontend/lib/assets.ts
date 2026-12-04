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

export function networkArtwork(code: string): Artwork | null {
  return networkArt[code.trim().toLowerCase()] ?? null;
}

export const ICON_CREDIT = "Powered by CoinGecko";
