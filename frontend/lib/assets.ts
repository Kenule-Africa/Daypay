// Token and network artwork. The files are CoinGecko's published logos,
// stored under public/tokens (see SOURCES.md there) and served by DEYPAY, so
// the browser never contacts a third party. Anything without a known logo
// falls back to its symbol; no icon is guessed.
export type Artwork = { src: string; name: string };

const assets: Record<string, Artwork> = {
  USDC: { src: "/tokens/usdc.png", name: "USD Coin" },
  USDT: { src: "/tokens/usdt.png", name: "Tether USD" },
};

const networks: Record<string, Artwork> = {
  solana: { src: "/tokens/sol.png", name: "Solana" },
  polygon: { src: "/tokens/pol.png", name: "Polygon" },
};

export function assetArtwork(symbol: string): Artwork | null {
  return assets[symbol.toUpperCase()] ?? null;
}

export function networkArtwork(code: string): Artwork | null {
  return networks[code.toLowerCase()] ?? null;
}

export const ICON_CREDIT = "Token icons: CoinGecko";
