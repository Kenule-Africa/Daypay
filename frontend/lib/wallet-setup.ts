// The wallet setup screen's steps, derived only from the stage the API
// reports. Nothing here advances on a timer: a step is done only when the
// backend has persisted it.
import type { WalletSetup, WalletSetupStage } from "./contracts";

export type StepState = "done" | "current" | "retrying" | "error" | "pending";

export const SETUP_STEPS = [
  { key: "account", label: "Creating your account" },
  { key: "wallet", label: "Setting up your secure wallet" },
  { key: "addresses", label: "Preparing your wallet addresses" },
  { key: "ready", label: "Your wallet is ready" },
] as const;

export type SetupStep = { key: (typeof SETUP_STEPS)[number]["key"]; label: string; state: StepState };

const IN_PROGRESS: WalletSetupStage[] = ["account", "wallet", "addresses", "retrying"];

/** Still moving without the customer's action: show the setup screen and keep checking. */
export function isSetupInProgress(stage: WalletSetupStage): boolean {
  return IN_PROGRESS.includes(stage);
}

/** No further change will happen on its own (ready, attention or nothing to set up). */
export function isSetupSettled(stage: WalletSetupStage): boolean {
  return !isSetupInProgress(stage);
}

/** The index of the step the backend is working on; 4 when everything is done. */
function reached(setup: WalletSetup): number {
  switch (setup.stage) {
    case "ready":
      return SETUP_STEPS.length;
    case "addresses":
      return 2;
    case "retrying":
    case "attention":
      return setup.ready_routes > 0 ? 2 : 1;
    default:
      return 1;
  }
}

export function setupSteps(setup: WalletSetup): SetupStep[] {
  const at = reached(setup);
  return SETUP_STEPS.map((step, index) => {
    let state: StepState = index < at ? "done" : index === at ? "current" : "pending";
    if (index === at && setup.stage === "retrying") state = "retrying";
    if (index === at && setup.stage === "attention") state = "error";
    return { ...step, state };
  });
}

/** "2 of 4 addresses ready", or null when there is nothing to count. */
export function addressProgress(setup: WalletSetup): string | null {
  if (setup.required_routes <= 0) return null;
  const noun = setup.required_routes === 1 ? "address" : "addresses";
  return `${Math.min(setup.ready_routes, setup.required_routes)} of ${setup.required_routes} ${noun} ready`;
}

/** The headline and explanation for the current stage. */
export function setupMessage(setup: WalletSetup): { title: string; detail: string } {
  switch (setup.stage) {
    case "ready":
      return setup.addresses_visible
        ? { title: "Your wallet is ready", detail: "Open your wallet to see which deposit addresses are available to use." }
        : {
            title: "Your wallet is ready",
            detail:
              "Your secure wallet and its addresses are set up. Deposit addresses appear in your wallet once your identity is verified and deposits are enabled.",
          };
    case "retrying":
      return {
        title: "Still setting up your wallet",
        detail: "One step didn't finish, so DEYPAY is retrying it automatically. You don't need to do anything.",
      };
    case "attention":
      return {
        title: "Your wallet needs a hand",
        detail:
          "Part of your wallet setup couldn't be completed automatically. Contact DEYPAY support to finish it; you can keep using your account in the meantime.",
      };
    case "unavailable":
      return {
        title: "Wallet setup isn't available yet",
        detail: "Your wallet will be set up automatically as soon as DEYPAY opens it for your account.",
      };
    case "addresses":
      return {
        title: "Preparing your wallet addresses",
        detail: "Your secure wallet exists. DEYPAY is verifying each address before it's added.",
      };
    default:
      return {
        title: "Setting up your secure wallet",
        detail: "You can use your account while DEYPAY prepares your wallet. Check back here for progress.",
      };
  }
}

/** Polling pace: brisk at first, then gentler; never faster than 2 seconds. */
export function pollDelay(attempt: number): number {
  return attempt < 20 ? 3000 : 10000;
}
