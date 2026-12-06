> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Quickstart

> Authenticate with your service key, configure payout beneficiary, and complete your first stablecoin to local currency payout in minutes.

### Step 1: Get your service key

> [accordion] Sign up and copy your key
>
> 1. Go to [Switch dashboard](https://app.onswitch.xyz/).
>
> 2. Create an account or sign in.
>
> 3. Go to the API keys section.
>
> 4. Copy your **service key** (sandbox or live).
>
> > [!WARNING]
> >
> > Keep your service key secret. Do not expose or share it publicly.

### Step 2: Fetch beneficiary fields

> [accordion] NGN Bank payout fields
>
> Before you build your payout form, call **`GET /requirement`** with the country, direction, and channel so you know which fields belong in the `beneficiary` object for **`Initiate a payout`**.
>
> Allowed values are listed under [Countries](https://docs.onswitch.xyz/countries.md).

### Step 3: Initiate a payout

> [accordion] Stablecoin to NGN
>
> **`Initiate a payout`** creates a payout instance and returns a stabelcoin deposit address. Send exactly **`deposit.amount`** of **`deposit.asset`** to **`deposit.address`** to complete the payment automatically.
>
> See [Stablecoin to NGN](https://docs.onswitch.xyz/guides/stablecoin-to-ngn.md) guide for more details.

## Next steps

You have called the API end-to-end. From here, deepen your integration:

> [card] [Countries](https://docs.onswitch.xyz/countries.md)
>
> Payout and top-up rails, currencies, and channels by market.

> [card] [Stablecoins](https://docs.onswitch.xyz/stablecoins.md)
>
> How we handle supported assets and networks.

> [card] [Webhooks](https://docs.onswitch.xyz/webhook.md)
>
> Subscribe to status updates for payouts and other events.

> [card] [Guides](https://docs.onswitch.xyz/guides/stablecoin-to-ghs.md)
>
> Step-by-step guides for different payout scenarios.

## Need Help?

> [card] [Email Support](mailto:contact@onswitch.xyz)
>
> Send us a message.

> [card] [Book a call](https://calendly.com/contact-onswitch/30min)
>
> Hop on a call with us.


This documentation is built and hosted on [Mintlify](https://mintlify.com), a developer documentation platform.