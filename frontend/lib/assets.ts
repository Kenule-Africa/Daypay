const networks: Record<string, string> = {
  polygon: "POL",
  solana: "SOL",
};

export function tokenMark(symbol: string): string {
  return symbol.trim().slice(0, 4).toUpperCase();
}

export function networkMark(code: string): string {
  return networks[code.toLowerCase()] ?? code.trim().slice(0, 3).toUpperCase();
}
