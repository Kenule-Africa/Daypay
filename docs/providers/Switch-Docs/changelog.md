> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Changelog

> Release notes and updates for Switch.

**May 20, 2026**

Collect fiat across multiple countries

**Collect multiple local currencies** to stablecoin in a single transaction. You can collect **NGN**, **GHS**, **CDF**, **GMD**, **KES**, **LRD**, **MWK**, **RWF**, **SLE**, **TZS**, **UGX**, **XAF**, **XOF**, and **ZMW**.

See [Initiate onramp](https://docs.onswitch.xyz/api-reference/onramp/initiate.md) for guides.

**May 13, 2026**

AML screening for compliance is live

You can run **AML lookup** against individuals, businesses, and crypto wallet addresses, and retrieve PEP, sanctions, and other compliance and regulatory details.

See [Lookup AML](https://docs.onswitch.xyz/api-reference/compliance/aml-lookup.md) for guides.

**April 21, 2026**

Partners business dashboard is live

The Switch **partners** dashboard is live, seamlessly built to enable businesses to easily manage and monitor all stablecoin collection and settlement activities from one place.

**April 14, 2026**

Fund offramp from Switch wallet

Use your **Switch wallet** to fund offramp payments. Use it when the offramp deposit should be taken from your Switch wallet balance instead of sending from an external wallet.

**April 13, 2026**

Reuse any previous payment beneficiary

**Onramp** and **Offramp** can now reuse a previous payment beneficiary by just passing the **`beneficiary.id`** instead of entering the full beneficiary details every time.

**April 13, 2026**

Fetch all previous payment beneficiaries

Easily query and retrieve all previous payment beneficiaries you have used as payout destinations.

See [Get beneficiaries](https://docs.onswitch.xyz/api-reference/beneficiary/get-beneficiaries.md) for guides.

**April 6, 2026**

Static deposit address on Solana

Static deposit address is now supported on **Solana** — use the **`static`** parameter on initiate flows where you need a reusable deposit address for the same beneficiary details.

**April 1, 2026**

New developer documentation is live

We’ve launched improved **developer documentation** with clearer structure, refreshed guides, and easier navigation so you can integrate faster and find answers without digging.

**March 30, 2026**

Stellar blockchain is now supported!

We’ve added support for `USDC` on the `Stellar` network, significantly expanding our platform’s stabelcoin coverage.

Supported functionality includes:

* Offramp: Convert stablecoins to local currencies
* Onramp: Convert local currencies to stablecoins
* Swap: Swap between different stablecoins

**March 10, 2026**

Automatic developer fee payout is now live

Developer fees collected on payments are now paid out automatically. The collected fee is sent instantly to the **`developer_recipient`** address you specify on each transaction—no separate settlement step.

**February 28, 2026**

CNGN on BSC and Base is now supported

Support for the **`CNGN`** stablecoin on **BNB Smart Chain (BSC)** and **Base** is live. Enabling coverage for growing local stablecoin usage.

Supported functionality includes:

* Offramp: Convert stablecoins to local currencies

**February 10, 2026**

New and improved website is live

We’ve launched a refreshed and improved Switch marketing site with clearer product information and a smoother experience for visitors exploring what Switch can do.

**February 1, 2026**

Stablecoin Wallets are live on Switch. 🎉

**Switch Stablecoin Wallets** - One balance. Any chain.

Switch now lets you create **non-custodial stablecoin wallets** — you own your keys, and your funds can move anywhere.

What’s included:

* **Multi chain support**: Solana, Ethereum, Base, BSC, Arbitrum, Optimism, Polygon, Avalanche, Sonic, Berachain, Mantle, Monad, Linea, HyperEVM, Plasma, Blast, Manta, and Mode.
* **Unified balance** — no bridging, no swapping, no network switching, just transfer when you want.
* **Pay fees in any stablecoin** — as low as \$0.05 (Depending on the chain and amount) per transaction, with no native gas tokens required.
* **Send anywhere, instantly** — transfer to any supported chain, regardless of which chain holds your funds.
* **Deep liquidity across chains** — Withdraw and deposit to any supported chain, regardless of which chain holds your funds.

See [Create wallet](https://docs.onswitch.xyz/guides/create-wallet.md) for guides.


This documentation is built and hosted on [Mintlify](https://mintlify.com), a developer documentation platform.