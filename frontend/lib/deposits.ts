// Display rules for deposits and the deposit-address QR code. Statuses come
// from the DEYPAY API; nothing here decides whether a deposit is credited, and
// no wording reveals review or screening reasons.
import { encode } from "uqr";
import type { Deposit, DepositStage } from "./contracts";
import type { Tone } from "./wallets";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function isDepositId(value: string): boolean {
  return UUID.test(value);
}

export const depositStage: Record<DepositStage, { label: string; tone: Tone; detail: string }> = {
  detected: {
    label: "Detected",
    tone: "caution",
    detail: "We've seen this transfer and are waiting for the network to confirm it.",
  },
  confirming: {
    label: "Confirming",
    tone: "caution",
    detail: "The network is confirming this transfer.",
  },
  checking: {
    label: "Final checks",
    tone: "caution",
    detail: "Confirmed on the network. DEYPAY is completing its checks before crediting your wallet.",
  },
  credited: {
    label: "Credited",
    tone: "positive",
    detail: "This deposit is in your available balance.",
  },
  under_review: {
    label: "Under review",
    tone: "caution",
    detail: "DEYPAY is reviewing this deposit. It isn't in your balance yet. Contact support with the reference if you have questions.",
  },
  failed: {
    label: "Not credited",
    tone: "danger",
    detail: "This deposit wasn't credited. Contact support with the reference if you have questions.",
  },
  reversed: {
    label: "Reversed",
    tone: "neutral",
    detail: "This deposit's credit was reversed. Contact support with the reference if you have questions.",
  },
};

/** The normal path; review, failure and reversal sit outside it. */
export const depositProgress: DepositStage[] = ["detected", "confirming", "checking", "credited"];

/** Still moving without anyone's action, so worth refreshing. */
export function isInProgress(stage: DepositStage): boolean {
  return stage === "detected" || stage === "confirming" || stage === "checking";
}

/** "3 of 12 confirmations", or null when there is nothing exact to say. */
export function confirmationText(deposit: Pick<Deposit, "confirmations" | "required_confirmations">): string | null {
  const { confirmations, required_confirmations: required } = deposit;
  if (confirmations === null) return null;
  if (required === null) return `${confirmations} confirmation${confirmations === 1 ? "" : "s"}`;
  return `${Math.min(confirmations, required)} of ${required} confirmations`;
}

/** The exact-network warning shown beside every deposit address. */
export function networkWarning(asset: string, networkName: string): string {
  return `Send only ${asset} on ${networkName} to this address. Other tokens, or ${asset} sent on another network, may be lost and may not be recoverable.`;
}

/** "0x5c4c…9a8f": for compact lists only; full values are always available on the detail page. */
export function shortValue(value: string): string {
  return value.length > 14 ? `${value.slice(0, 6)}…${value.slice(-4)}` : value;
}

/**
 * QR modules for exactly `text` (the deposit address and nothing else), with a
 * four-module quiet zone and medium error correction. No payment URI is
 * invented; wallets that scan it read the address as plain text.
 */
export function qrModules(text: string): boolean[][] {
  return encode(text, { ecc: "M", border: 4 }).data;
}

/** One SVG path that draws every dark module, merged into horizontal runs. */
export function qrPath(modules: boolean[][]): string {
  const parts: string[] = [];
  modules.forEach((row, y) => {
    let x = 0;
    while (x < row.length) {
      if (!row[x]) {
        x += 1;
        continue;
      }
      const start = x;
      while (x < row.length && row[x]) x += 1;
      parts.push(`M${start} ${y}h${x - start}v1h-${x - start}z`);
    }
  });
  return parts.join("");
}
