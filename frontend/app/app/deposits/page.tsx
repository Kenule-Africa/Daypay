import type { Metadata } from "next";
import type { ReactNode } from "react";
import { DepositHistory, DepositsUnavailable, ReceivePanel } from "@/components/account/deposits";
import { PageHeader } from "@/components/account/page-header";
import { loadDeposits, loadWallet, loadWallets, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Deposits" };

type Search = { asset?: string | string[]; network?: string | string[]; cursor?: string | string[] };

function one(value: string | string[] | undefined): string | undefined {
  return typeof value === "string" ? value : undefined;
}

async function receive(search: Search): Promise<ReactNode> {
  const wallets = await loadWallets();
  if (wallets.state !== "ok") {
    return (
      <DepositsUnavailable
        title="We can't load your deposit details right now"
        text="Deposit addresses come from your DEYPAY wallets, and they aren't responding. No address is shown rather than an unverified one. Please try again in a moment."
      />
    );
  }
  if (wallets.wallets.length === 0) {
    return (
      <DepositsUnavailable
        title="Your wallets aren't ready yet"
        text="USDC and USDT wallets are created once your account is verified. Deposit addresses become available after that, on networks DEYPAY has confirmed."
      />
    );
  }
  const asset = one(search.asset)?.toUpperCase();
  const wallet = wallets.wallets.find(candidate => candidate.asset === asset) ?? wallets.wallets[0];
  const detail = await loadWallet(wallet.id);
  if (detail.state !== "ok") {
    return (
      <DepositsUnavailable
        title="We can't load this wallet's networks right now"
        text="No deposit address is shown rather than an unverified one. Please try again in a moment."
      />
    );
  }
  const networks = detail.wallet.networks;
  const code = one(search.network);
  const network =
    networks.find(candidate => candidate.network === code) ??
    networks.find(candidate => candidate.deposit.address_status === "active") ??
    networks.find(candidate => candidate.deposit.available) ??
    networks[0] ??
    null;
  return <ReceivePanel wallets={wallets.wallets} wallet={detail.wallet} network={network} />;
}

export default async function DepositsPage({ searchParams }: { searchParams: Promise<Search> }) {
  await requireCustomer("/app/deposits");
  const search = await searchParams;
  const [panel, history] = await Promise.all([receive(search), loadDeposits(one(search.cursor))]);
  return (
    <>
      <PageHeader
        eyebrow="Deposits"
        title="Receive stablecoins"
        description="Choose the stablecoin and the network you are sending from. A deposit reaches your balance only after the network confirms it and DEYPAY completes its checks."
      />
      <div className="grid grid-cols-1 gap-6 lg:gap-8">
        {panel}
        {history.state === "ok" ? (
          <DepositHistory deposits={history.deposits} next={history.next} />
        ) : (
          <DepositsUnavailable
            title="We can't load your deposits right now"
            text="Your deposit history comes from DEYPAY's records, and they aren't responding. Nothing is shown rather than an incomplete history. Please try again in a moment."
          />
        )}
      </div>
    </>
  );
}
