import { ArrowDownLeft } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { WalletList, WalletsUnavailable } from "@/components/account/wallets";
import { loadWallets, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Wallets" };

export default async function WalletsPage() {
  await requireCustomer("/app/wallets");
  const wallets = await loadWallets();
  return (
    <>
      <PageHeader
        eyebrow="Wallets"
        title="Your digital dollars"
        description="Balances come straight from DEYPAY's ledger. Available funds are yours to use once payments open; reserved funds are held for operations in progress."
      />
      <div className="mb-6">
        <Link
          href="/app/deposits"
          className="inline-flex h-11 items-center gap-2 rounded-control bg-paper-2 px-5 text-[0.9375rem] font-medium text-ink-800 transition-colors hover:bg-paper-3"
        >
          <ArrowDownLeft aria-hidden className="size-[1.125rem]" /> Deposits
        </Link>
      </div>
      {wallets.state === "ok" ? <WalletList wallets={wallets.wallets} /> : <WalletsUnavailable />}
    </>
  );
}
