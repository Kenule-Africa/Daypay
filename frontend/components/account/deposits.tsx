import { depositReceipt } from "@/lib/receipts";
import { ReceiptFrame } from "@/components/account/receipt-frame";
import { ArrowDownLeft, ArrowRight, Check, Clock, ExternalLink, Info, Network, ServerCrash, TriangleAlert } from "lucide-react";
import Link from "next/link";
import type { ReactNode } from "react";
import { DepositRefresh } from "@/components/account/deposit-refresh";
import { CopyAddress } from "@/components/account/wallet-actions";
import { CopyText } from "@/components/ui/copy-value";
import type { Deposit, Wallet, WalletDetail, WalletNetwork } from "@/lib/contracts";
import {
  confirmationText,
  depositProgress,
  depositStage,
  isInProgress,
  networkWarning,
  qrModules,
  qrPath,
} from "@/lib/deposits";
import { cn } from "@/lib/utils";
import { displayAmount, restrictionText, type Tone } from "@/lib/wallets";
import { explorerUrl } from "@/lib/withdrawals";

const toneClass: Record<Tone, string> = {
  positive: "bg-positive-soft text-positive",
  caution: "bg-caution-soft text-caution",
  danger: "bg-danger-soft text-danger",
  neutral: "bg-paper-2 text-ink-600",
};

function when(value: string): string {
  const date = new Date(value);
  return Number.isNaN(date.getTime())
    ? value
    : date.toLocaleString("en-NG", { dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Lagos" });
}

function StagePill({ deposit }: { deposit: Deposit }) {
  const stage = depositStage[deposit.stage] ?? { label: "Unknown", tone: "neutral" as Tone };
  return (
    <span className={cn("inline-flex w-fit items-center whitespace-nowrap rounded-full px-2.5 py-1 text-xs font-semibold", toneClass[stage.tone])}>
      {stage.label}
    </span>
  );
}

/** An exact amount from the API; an unrepresentable one is never shown as a number. */
function DepositAmount({ deposit, className }: { deposit: Deposit; className?: string }) {
  const shown = deposit.amount === null ? null : displayAmount(deposit.amount);
  return (
    <span className={cn("tabular-nums", deposit.stage === "credited" ? "text-positive" : "text-ink-950", className)}>
      {shown ? `+${shown}` : "Amount under review"}{" "}
      <span className="text-[0.7em] font-medium text-ink-500">{deposit.asset}</span>
    </span>
  );
}

export function DepositsUnavailable({ title, text }: { title: string; text: string }) {
  return (
    <section className="rounded-feature bg-surface p-5 shadow-soft sm:p-6">
      <span className="inline-flex size-12 items-center justify-center rounded-feature bg-caution-soft text-caution">
        <ServerCrash aria-hidden className="size-6" />
      </span>
      <h2 className="mt-5 font-display text-lg font-semibold text-ink-950">{title}</h2>
      <p className="mt-2 max-w-xl text-sm leading-relaxed text-ink-600">{text}</p>
    </section>
  );
}

// ---------------------------------------------------------------------------
// Receive: asset, network, verified address and QR code
// ---------------------------------------------------------------------------

function networkState(network: WalletNetwork): { label: string; usable: boolean } {
  const { deposit } = network;
  if (deposit.address_status === "active" && deposit.address) return { label: "Address ready", usable: true };
  if (deposit.address_status === "pending") return { label: "Being prepared", usable: true };
  if (deposit.address_status === "not_requested" && deposit.available) return { label: "Being prepared", usable: true };
  return { label: "Not available", usable: false };
}

function selectionHref(asset: string, network?: string): string {
  const query = new URLSearchParams({ asset });
  if (network) query.set("network", network);
  return `/app/deposits?${query.toString()}`;
}

function AssetChoice({ wallets, selected }: { wallets: Wallet[]; selected: Wallet }) {
  return (
    <nav aria-label="Stablecoin" className="grid grid-cols-2 gap-1 rounded-panel bg-paper-2 p-1">
      {wallets.map(wallet => {
        const current = wallet.id === selected.id;
        return (
          <Link
            key={wallet.id}
            href={selectionHref(wallet.asset)}
            aria-current={current ? "page" : undefined}
            className={cn(
              "flex h-11 items-center justify-center rounded-control text-sm font-semibold transition-colors",
              current ? "bg-surface text-ink-950 shadow-soft" : "text-ink-600 hover:text-ink-900",
            )}
          >
            {wallet.asset}
          </Link>
        );
      })}
    </nav>
  );
}

function NetworkChoice({ wallet, selected }: { wallet: WalletDetail; selected: WalletNetwork | null }) {
  if (wallet.networks.length === 0) {
    return (
      <p className="text-sm leading-relaxed text-ink-600">
        {`No network is available for ${wallet.asset} deposits yet. Supported networks appear here once DeyPay has confirmed them.`}
      </p>
    );
  }
  return (
    <nav aria-label="Network">
      <ul className="grid grid-cols-1 gap-1.5">
        {wallet.networks.map(network => {
          const current = network.network === selected?.network;
          const state = networkState(network);
          return (
            <li key={network.network}>
              <Link
                href={selectionHref(wallet.asset, network.network)}
                aria-current={current ? "page" : undefined}
                className={cn(
                  "flex min-h-12 items-center justify-between gap-3 rounded-panel px-3.5 py-2.5 transition-colors",
                  current ? "bg-brand-50" : "hover:bg-paper",
                )}
              >
                <span className="min-w-0">
                  <span className={cn("block truncate font-medium", state.usable ? "text-ink-900" : "text-ink-500")}>
                    {network.name}
                  </span>
                  <span className="block text-xs text-ink-500">{state.label}</span>
                </span>
                {current && <Check aria-hidden className="size-4 shrink-0 text-brand-600" />}
              </Link>
            </li>
          );
        })}
      </ul>
    </nav>
  );
}

/** The QR code of exactly the verified address the API returned. */
function AddressQr({ address, asset, network }: { address: string; asset: string; network: string }) {
  const modules = qrModules(address);
  const size = modules.length;
  return (
    <figure className="flex flex-col items-center gap-2">
      <div className="rounded-panel bg-white p-2 shadow-soft">
        <svg
          role="img"
          aria-label={`QR code of your ${asset} deposit address on ${network}`}
          viewBox={`0 0 ${size} ${size}`}
          shapeRendering="crispEdges"
          className="size-48 sm:size-52"
          data-qr-value={address}
        >
          <rect width={size} height={size} className="fill-white" />
          <path d={qrPath(modules)} className="fill-ink-950" />
        </svg>
      </div>
      <figcaption className="text-xs text-ink-500">Scan with the wallet you are sending from</figcaption>
    </figure>
  );
}

function Restrictions({ wallet }: { wallet: Wallet }) {
  const shown = wallet.restrictions.filter(code => code !== "financial_activity_not_enabled");
  if (shown.length === 0) return null;
  return (
    <ul className="mt-4 grid gap-1.5">
      {shown.map(code => (
        <li key={code} className="flex items-start gap-2 text-sm leading-snug text-ink-600">
          <Info aria-hidden className="mt-0.5 size-4 shrink-0 text-ink-400" />
          {restrictionText[code]}
        </li>
      ))}
    </ul>
  );
}

function AddressPanel({ wallet, network }: { wallet: WalletDetail; network: WalletNetwork | null }) {
  if (!network) {
    return (
      <div>
        <span className="inline-flex size-11 items-center justify-center rounded-feature bg-paper-2 text-ink-500">
          <Network aria-hidden className="size-5" />
        </span>
        <h2 className="mt-4 font-display text-base font-semibold text-ink-950">{`${wallet.asset} deposits aren't available yet`}</h2>
        <p className="mt-2 max-w-lg text-sm leading-relaxed text-ink-600">
          Deposit addresses appear only once DeyPay has confirmed a network and verified your address. Nothing is shown
          before then.
        </p>
        <Restrictions wallet={wallet} />
      </div>
    );
  }
  const { deposit } = network;
  const title = `${wallet.asset} on ${network.name}`;
  if (deposit.address_status === "active" && deposit.address) {
    const { address, memo } = deposit.address;
    const confirmations = network.required_confirmations
      ? `after ${network.required_confirmations} network confirmations and DeyPay's checks`
      : "after the network confirms the transfer and DeyPay completes its checks";
    return (
      <div>
        <p className="text-sm text-ink-500">Your deposit address</p>
        <h2 className="mt-1 font-display text-base font-semibold text-ink-950">{title}</h2>
        <div className="mt-5 grid grid-cols-1 gap-5 md:grid-cols-[auto_minmax(0,1fr)] md:items-start">
          {network.memo_required ? null : <AddressQr address={address} asset={wallet.asset} network={network.name} />}
          <div className="grid min-w-0 gap-3">
            <p
              data-testid="deposit-address"
              className="break-all rounded-control bg-paper px-3.5 py-3 font-mono text-sm leading-relaxed text-ink-900"
            >
              {address}
            </p>
            {memo && (
              <p className="text-sm text-ink-700">
                Memo (required): <span className="break-all font-mono">{memo}</span>
              </p>
            )}
            <div>
              <CopyAddress address={address} />
            </div>
            <div
              role="note"
              className="flex gap-2.5 rounded-[0.9rem] bg-caution-soft px-3.5 py-3 text-sm leading-relaxed text-caution"
            >
              <TriangleAlert aria-hidden className="mt-0.5 size-4 shrink-0" />
              <span>{networkWarning(wallet.asset, network.name)}</span>
            </div>
            <p className="text-sm leading-relaxed text-ink-600">
              {`Deposits are credited ${confirmations}. Until then they show as pending and are not part of your balance.`}
            </p>
          </div>
        </div>
      </div>
    );
  }
  if (deposit.address_status === "pending") {
    return (
      <div>
        <span className="inline-flex size-11 items-center justify-center rounded-feature bg-caution-soft text-caution">
          <Clock aria-hidden className="size-5" />
        </span>
        <h2 className="mt-4 font-display text-base font-semibold text-ink-950">{`Your ${title} address is being prepared`}</h2>
        <p className="mt-2 max-w-lg text-sm leading-relaxed text-ink-600">
          It appears here once the provider has assigned it and DeyPay has verified it. Don&apos;t send funds until you
          see the address.
        </p>
        <div className="mt-3">
          <DepositRefresh active />
        </div>
      </div>
    );
  }
  if (deposit.address_status === "not_requested" && deposit.available) {
    return (
      <div>
        <span className="inline-flex size-11 items-center justify-center rounded-feature bg-caution-soft text-caution">
          <Clock aria-hidden className="size-5" />
        </span>
        <h2 className="mt-4 font-display text-base font-semibold text-ink-950">{`Your ${title} address is on its way`}</h2>
        <p className="mt-2 max-w-lg text-sm leading-relaxed text-ink-600">
          DeyPay sets up your addresses automatically. This one appears here as soon as it has been verified. Don&apos;t
          send funds until you see it.
        </p>
        <div className="mt-3">
          <DepositRefresh active />
        </div>
      </div>
    );
  }
  return (
    <div>
      <span className="inline-flex size-11 items-center justify-center rounded-feature bg-paper-2 text-ink-500">
        <Network aria-hidden className="size-5" />
      </span>
      <h2 className="mt-4 font-display text-base font-semibold text-ink-950">{`Deposits on ${network.name} aren't available`}</h2>
      <p className="mt-2 max-w-lg text-sm leading-relaxed text-ink-600">
        {`You can't receive ${wallet.asset} on ${network.name} right now, so no address is shown. Don't send funds to any address for this network.`}
      </p>
      <Restrictions wallet={wallet} />
    </div>
  );
}

export function ReceivePanel({
  wallets,
  wallet,
  network,
}: {
  wallets: Wallet[];
  wallet: WalletDetail;
  network: WalletNetwork | null;
}) {
  return (
    <div className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,19rem)_minmax(0,1fr)] lg:gap-6">
      <section aria-labelledby="choose-title" className="min-w-0 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        <h2 id="choose-title" className="text-sm font-semibold text-ink-700">
          Stablecoin
        </h2>
        <div className="mt-3">
          <AssetChoice wallets={wallets} selected={wallet} />
        </div>
        <h2 className="mt-6 text-sm font-semibold text-ink-700">Network</h2>
        <div className="mt-3">
          <NetworkChoice wallet={wallet} selected={network} />
        </div>
      </section>
      <section aria-label="Deposit address" className="min-w-0 rounded-feature bg-surface p-5 shadow-soft sm:p-6">
        <AddressPanel wallet={wallet} network={network} />
      </section>
    </div>
  );
}

// ---------------------------------------------------------------------------
// History and detail
// ---------------------------------------------------------------------------

export function DepositHistory({ deposits, next }: { deposits: Deposit[]; next: string | null }) {
  const refreshing = deposits.some(deposit => isInProgress(deposit.stage));
  return (
    <section aria-labelledby="history-title" className="min-w-0 rounded-feature bg-surface p-2 shadow-soft sm:p-3">
      <div className="flex flex-wrap items-center justify-between gap-2 px-3 pb-1 pt-3 sm:px-4">
        <h2 id="history-title" className="font-display text-base font-semibold text-ink-900">
          Deposits
        </h2>
        <DepositRefresh active={refreshing} />
      </div>
      {deposits.length === 0 ? (
        <p className="px-3 pb-4 pt-2 text-sm leading-relaxed text-ink-600 sm:px-4">
          No deposits yet. Transfers to your DeyPay addresses appear here as soon as they are detected, and move to your
          balance only once they are credited.
        </p>
      ) : (
        <>
          {/* Phones and tablets: a compact list. */}
          <ul className="grid grid-cols-1 lg:hidden">
            {deposits.map(deposit => (
              <li key={deposit.id}>
                <Link
                  href={`/app/deposits/${deposit.id}`}
                  className="flex items-center gap-3.5 rounded-panel p-3 transition-colors duration-200 hover:bg-paper sm:p-4"
                >
                  <span
                    aria-hidden
                    className="inline-flex size-10 shrink-0 items-center justify-center rounded-full bg-positive-soft text-positive"
                  >
                    <ArrowDownLeft className="size-5" />
                  </span>
                  <span className="min-w-0 flex-1">
                    <span className="block truncate font-medium text-ink-900">{`${deposit.asset} on ${deposit.network_name}`}</span>
                    <span className="block truncate text-sm text-ink-500">{when(deposit.detected_at)}</span>
                  </span>
                  <span className="flex flex-col items-end gap-1">
                    <DepositAmount deposit={deposit} className="text-sm font-medium" />
                    <StagePill deposit={deposit} />
                  </span>
                </Link>
              </li>
            ))}
          </ul>
          {/* Desktop: a structured table. */}
          <table className="hidden w-full text-left text-sm lg:table">
            <thead className="text-xs uppercase tracking-[0.08em] text-ink-500">
              <tr>
                <th scope="col" className="px-4 py-3 font-semibold">Detected</th>
                <th scope="col" className="px-4 py-3 font-semibold">Amount</th>
                <th scope="col" className="px-4 py-3 font-semibold">Network</th>
                <th scope="col" className="px-4 py-3 font-semibold">Status</th>
                <th scope="col" className="px-4 py-3 font-semibold">Reference</th>
                <th scope="col" className="px-4 py-3"><span className="sr-only">Details</span></th>
              </tr>
            </thead>
            <tbody>
              {deposits.map(deposit => (
                <tr key={deposit.id} className="transition-colors odd:bg-paper/60 hover:bg-paper">
                  <td className="whitespace-nowrap px-4 py-3.5 text-ink-700">{when(deposit.detected_at)}</td>
                  <td className="px-4 py-3.5 font-medium">
                    <DepositAmount deposit={deposit} />
                  </td>
                  <td className="px-4 py-3.5 text-ink-700">{deposit.network_name}</td>
                  <td className="px-4 py-3.5">
                    <StagePill deposit={deposit} />
                  </td>
                  <td className="px-4 py-3.5 font-mono text-xs text-ink-600">{deposit.reference}</td>
                  <td className="px-4 py-3.5 text-right">
                    <Link
                      href={`/app/deposits/${deposit.id}`}
                      className="inline-flex items-center gap-1 font-medium text-brand-600 hover:underline"
                    >
                      Details <ArrowRight aria-hidden className="size-4" />
                    </Link>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </>
      )}
      {next && (
        <div className="flex justify-center p-3">
          <Link
            href={`/app/deposits?cursor=${next}`}
            className="inline-flex items-center gap-1.5 text-sm font-medium text-brand-600 hover:underline"
          >
            Older deposits <ArrowRight aria-hidden className="size-4" />
          </Link>
        </div>
      )}
    </section>
  );
}

function Progress({ deposit }: { deposit: Deposit }) {
  const reached = depositProgress.indexOf(deposit.stage);
  if (reached < 0) return null;
  return (
    <ol className="mt-6 grid grid-cols-4 gap-2" aria-label="Deposit progress">
      {depositProgress.map((stage, index) => {
        const done = index <= reached;
        return (
          <li key={stage} aria-current={index === reached ? "step" : undefined} className="min-w-0">
            <span className={cn("block h-1.5 rounded-full", done ? "bg-brand-500" : "bg-paper-3")} />
            <span className={cn("mt-2 block truncate text-xs", done ? "font-medium text-ink-800" : "text-ink-400")}>
              {depositStage[stage].label}
            </span>
          </li>
        );
      })}
    </ol>
  );
}

export function DepositDetailView({ deposit }: { deposit: Deposit }) {
  const stage = depositStage[deposit.stage];
  const confirmations = confirmationText(deposit);
  // Built only from the network and a well-formed hash, never a provider link.
  const explorer = explorerUrl(deposit.network, deposit.transaction_hash);
  const rows: [string, ReactNode][] = [
    ["Reference", <CopyText key="reference" value={deposit.reference} label="reference" />],
    ["Network", deposit.network_name],
    ["Confirmations", confirmations ?? "—"],
    ["Detected", when(deposit.detected_at)],
    ["Credited", deposit.credited_at ? when(deposit.credited_at) : "—"],
    ["To your address", <CopyText key="address" value={deposit.address} label="address" className="text-[0.8125rem]" />],
    [
      "Transaction",
      <span key="hash" className="grid grid-cols-1 gap-1">
        <CopyText value={deposit.transaction_hash} label="transaction hash" className="text-[0.8125rem]" />
        {explorer && (
          <a href={explorer} target="_blank" rel="noopener noreferrer" className="inline-flex w-fit items-center gap-1 text-brand-600 hover:underline print:hidden">
            View on explorer <ExternalLink aria-hidden className="size-3.5" />
          </a>
        )}
      </span>,
    ],
  ];
  if (deposit.memo) rows.splice(6, 0, ["Memo", <span key="memo" className="break-all font-mono">{deposit.memo}</span>]);
  return (
    <ReceiptFrame
      title="Deposit receipt"
      state={depositReceipt(deposit.stage)}
      reference={deposit.reference}
      celebrate={{
        direction: "in",
        line: deposit.amount ? `${displayAmount(deposit.amount) ?? deposit.amount} ${deposit.asset} is in your wallet.` : `Your ${deposit.asset} is in your wallet.`,
      }}
    >
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0">
          <p className="text-sm text-ink-500">{`${deposit.asset} deposit on ${deposit.network_name}`}</p>
          <DepositAmount deposit={deposit} className="mt-1 block font-display text-2xl font-semibold" />
        </div>
        <StagePill deposit={deposit} />
      </div>
      <Progress deposit={deposit} />
      <p className="mt-5 max-w-2xl text-sm leading-relaxed text-ink-600">{stage?.detail}</p>
      {isInProgress(deposit.stage) && (
        <div className="mt-2">
          <DepositRefresh active />
        </div>
      )}
      <dl className="mt-6 grid gap-3 rounded-panel bg-paper p-4 text-sm sm:grid-cols-2">
        {rows.map(([label, value]) => (
          <div key={label} className="min-w-0">
            <dt className="text-ink-500">{label}</dt>
            <dd className="mt-0.5 break-words font-medium text-ink-900">{value}</dd>
          </div>
        ))}
      </dl>
      {deposit.stage !== "credited" && (
        <p className="mt-4 text-sm text-ink-500">Only credited deposits are part of your balance.</p>
      )}
    </ReceiptFrame>
  );
}
