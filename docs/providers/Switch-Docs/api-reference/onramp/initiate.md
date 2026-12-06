> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Initiate

> Initiate a local currency to stablecoin transaction.



## OpenAPI

````yaml /openapi.json post /onramp/initiate
openapi: 3.0.3
info:
  title: Receive stablecoin. Get fiat in seconds.
  description: Stablecoin collection and settlement layer.
  version: 1.0.0
  contact:
    name: Switch Labs
    email: contact@onswitch.xyz
  license:
    name: Proprietary
  x-tagGroups:
    - name: Institution
      tags:
        - Institution
    - name: Miscellaneous
      tags:
        - Miscellaneous
    - name: History
      tags:
        - History
    - name: Payment
      tags:
        - Payment
    - name: Webhook
      tags:
        - Webhook
    - name: Offramp
      tags:
        - Offramp
    - name: Onramp
      tags:
        - Onramp
    - name: Swap
      tags:
        - Swap
    - name: Developer
      tags:
        - Developer
    - name: Wallet
      tags:
        - Wallet
    - name: Compliance
      tags:
        - Compliance
servers:
  - url: https://api.onswitch.xyz
    description: Production server
security: []
tags:
  - name: Institution
    description: Institution discovery and bank or payment-rail lookup
  - name: Miscellaneous
    description: Requirements, coverage, assets, confirmation, and transaction status
  - name: History
    description: Payment history and summaries for the partner's account
  - name: Payment
    description: Saved payment beneficiaries, payment confirmation, and status
  - name: Webhook
    description: Webhook delivery history and callback resend
  - name: Offramp
    description: Offramp transaction endpoints for converting stablecoins to local currency
  - name: Onramp
    description: Onramp transaction endpoints for converting local currency to stablecoins
  - name: Swap
    description: Swap endpoints for exchanging between different stablecoin assets
  - name: Developer
    description: Developer fee balance and withdrawal
  - name: Wallet
    description: >-
      Wallet endpoints for creating and managing chain abstracted stablecoin
      wallets
  - name: Compliance
    description: AML compliance screening for PEP, sanctions, and other regulatory reasons
paths:
  /onramp/initiate:
    post:
      tags:
        - Onramp
      summary: Initiate
      description: Initiate a local currency to stablecoin transaction.
      operationId: initiateOnramp
      requestBody:
        required: true
        content:
          application/json:
            schema:
              type: object
              required:
                - amount
                - country
                - asset
                - beneficiary
              properties:
                amount:
                  type: number
                  minimum: 0
                country:
                  allOf:
                    - $ref: '#/components/schemas/CountryCode'
                  description: ISO 3166-1 alpha-2 country code.
                currency:
                  $ref: '#/components/schemas/CurrencyCode'
                asset:
                  $ref: '#/components/schemas/AssetCode'
                beneficiary:
                  description: The recipient of the onramp transaction.
                  oneOf:
                    - $ref: '#/components/schemas/InitiateOnrampBeneficiaryById'
                    - $ref: '#/components/schemas/InitiateOnrampBeneficiaryByWallet'
                    - $ref: '#/components/schemas/OnrampBeneficiaryInline'
                exact_output:
                  type: boolean
                  default: false
                callback_url:
                  type: string
                  format: uri
                  description: Webhook URL to receive transaction status updates.
                reference:
                  type: string
                  format: uuid
                channel:
                  allOf:
                    - $ref: '#/components/schemas/TransferChannel'
                  description: >-
                    Transfer channel for the local-currency payment (`BANK` or
                    `MOBILEMONEY`).
                payer:
                  description: Required when `channel` is `MOBILEMONEY`.
                  allOf:
                    - $ref: '#/components/schemas/OnrampPayer'
                developer_fee:
                  type: number
                  description: Optional developer fee percentage (0-100)
                  minimum: 0
                  maximum: 100
                developer_recipient:
                  type: string
                  description: Optional wallet address to receive developer fee.
            example:
              amount: 150050
              country: NG
              currency: NGN
              asset: base:usdc
              beneficiary:
                holder_type: INDIVIDUAL
                holder_name: Chinonso Adeyemi
                wallet_address: '0x8F3aC91d2B741E59f064E9053a4d2E8F1c0b6D93a'
              exact_output: false
              callback_url: https://your-app.com/webhook
              reference: a3f9c2e1-7b4d-4a8e-9c62-1d8f4e6b2a90
              channel: BANK
              developer_fee: 0.5
              developer_recipient: '0x8F3aC91d2B741E59f064E9053a4d2E8F1c0b6D93a'
      responses:
        '200':
          description: Successfully initiated onramp transaction
          content:
            application/json:
              schema:
                type: object
                required:
                  - success
                  - message
                  - timestamp
                  - data
                properties:
                  success:
                    type: boolean
                  message:
                    type: string
                  timestamp:
                    type: string
                    format: date-time
                  data:
                    allOf:
                      - $ref: '#/components/schemas/PaymentTransactionData'
                    nullable: true
              example:
                success: true
                message: Onramp initiated successfully
                timestamp: '2026-04-23T14:41:52.183Z'
                data:
                  status: AWAITING_DEPOSIT
                  type: ONRAMP
                  reference: 8f82e3fe-a881-4182-8af0-7cb36d9dd858
                  beneficiary: 69ea2fb0d4a6a8e1d4600027
                  rate: 1396.176
                  developer_fee:
                    amount: 0
                    amount_usd: 0
                    currency: USDC
                    network: BASE
                  source:
                    amount: 2000
                    amount_usd: 1.432484
                    network: FIAT
                    currency: NGN
                  destination:
                    amount: 1.432484
                    amount_usd: 1.432484
                    network: BASE
                    currency: USDC
                  deposit:
                    amount: 2000
                    expires_at: '2026-04-23T15:11:52.180Z'
                    account_number: '6022671694'
                    account_name: Switchlabsltd Checkout
                    bank_code: '090286'
                    bank_name: Safehaven Microfinance Bank
                    asset: base:usdc
                    note:
                      - >-
                        Kindly send the exact amount to the bank account to
                        complete the transaction.
                      - >-
                        This dynamic bank account has a 30 minutes expiry window
                        and can only be used once.
                  meta: {}
                  created_at: '2026-04-23T14:41:52.180Z'
                  updated_at: '2026-04-23T14:41:52.180Z'
        '400':
          $ref: '#/components/responses/BadRequest'
      security:
        - ServiceKey: []
components:
  schemas:
    CountryCode:
      type: string
      enum:
        - BJ
        - CD
        - CI
        - CM
        - ET
        - GA
        - GH
        - GM
        - GN
        - KE
        - LR
        - ML
        - MW
        - NG
        - RW
        - SL
        - SN
        - TZ
        - UG
        - ZA
        - ZM
    CurrencyCode:
      type: string
      enum:
        - CDF
        - ETB
        - GHS
        - GMD
        - GNF
        - KES
        - LRD
        - MWK
        - NGN
        - RWF
        - SLE
        - TZS
        - UGX
        - USD
        - XAF
        - XOF
        - ZAR
        - ZMW
    AssetCode:
      type: string
      enum:
        - base:usdc
        - solana:usdc
        - solana:usdt
        - ethereum:usdc
        - ethereum:usdt
        - polygon:usdc
        - polygon:usdt
        - bsc:usdc
        - bsc:usdt
        - arbitrum:usdc
        - optimism:usdc
        - gnosis:usdc
        - gnosis:usdt
        - arbitrum:usdt
        - avalanche:usdc
        - monad:usdc
        - optimism:usdt
        - monad:usdt
        - plasma:usdt
        - avalanche:usdt
        - tron:usdt
        - linea:usdt
        - mantle:usdt
        - hyperevm:usdt
        - berachain:usdt
        - linea:usdc
        - berachain:usdc
        - sonic:usdc
        - base:cngn
        - bsc:cngn
    InitiateOnrampBeneficiaryById:
      title: Receive to saved beneficiary
      type: object
      required:
        - id
      description: Reuse a saved beneficiary from **GET /payment/beneficiary**.
      properties:
        id:
          $ref: '#/components/schemas/BeneficiaryObjectId'
      additionalProperties: true
    InitiateOnrampBeneficiaryByWallet:
      title: Receive to Switch wallet
      type: object
      required:
        - wallet
      description: Receive stablecoins to existing Switch wallet.
      properties:
        wallet:
          type: string
          description: Internal switch wallet `id`
      additionalProperties: true
    OnrampBeneficiaryInline:
      title: Receive to external wallet
      type: object
      required:
        - holder_type
        - holder_name
        - wallet_address
      description: New beneficiary details.
      properties:
        holder_type:
          $ref: '#/components/schemas/HolderType'
        holder_name:
          type: string
        wallet_address:
          type: string
      additionalProperties: true
    TransferChannel:
      type: string
      enum:
        - BANK
        - MOBILEMONEY
    OnrampPayer:
      type: object
      description: Payer details for mobile money collection.
      properties:
        mobile_number:
          type: string
          description: Mobile money wallet phone number.
        mobile_network:
          type: string
          description: Mobile money operator (e.g. MTN, MPESA).
      additionalProperties: true
    PaymentTransactionData:
      type: object
      required:
        - status
        - type
        - reference
        - beneficiary
        - rate
        - source
        - destination
        - deposit
        - meta
        - created_at
        - updated_at
      properties:
        status:
          type: string
          enum:
            - AWAITING_DEPOSIT
            - PROCESSING
            - COMPLETED
            - FAILED
        type:
          type: string
          enum:
            - OFFRAMP
            - ONRAMP
            - SWAP
            - WALLET
        reference:
          type: string
          format: uuid
        beneficiary:
          type: string
        rate:
          type: number
          nullable: true
        developer_fee:
          $ref: '#/components/schemas/PaymentDeveloperFee'
        source:
          $ref: '#/components/schemas/PaymentTransactionAmountDetail'
        destination:
          $ref: '#/components/schemas/PaymentTransactionAmountDetail'
        deposit:
          $ref: '#/components/schemas/PaymentTransactionDeposit'
        meta:
          $ref: '#/components/schemas/PaymentTransactionMeta'
        created_at:
          type: string
          format: date-time
        updated_at:
          type: string
          format: date-time
    BeneficiaryObjectId:
      type: string
      pattern: ^[a-f0-9]{24}$
      description: Unique identifier for the beneficiary
    HolderType:
      type: string
      enum:
        - INDIVIDUAL
        - BUSINESS
    PaymentDeveloperFee:
      type: object
      required:
        - amount
        - amount_usd
        - currency
        - network
      properties:
        amount:
          type: number
        amount_usd:
          type: number
        currency:
          type: string
        network:
          type: string
        recipient:
          type: string
          nullable: true
    PaymentTransactionAmountDetail:
      type: object
      required:
        - amount
        - amount_usd
        - network
        - currency
      properties:
        amount:
          type: number
        amount_usd:
          type: number
        network:
          type: string
        currency:
          type: string
    PaymentTransactionDeposit:
      oneOf:
        - $ref: '#/components/schemas/PaymentTransactionDepositCrypto'
        - $ref: '#/components/schemas/PaymentTransactionDepositBank'
      description: Payment deposit details
    PaymentTransactionMeta:
      type: object
      description: Metadata may be an empty object until a payment session is available.
      additionalProperties: true
      properties:
        sender:
          type: object
          nullable: true
          additionalProperties: true
        session_id:
          type: string
          nullable: true
        hash:
          type: string
          nullable: true
        explorer_url:
          type: string
          nullable: true
          format: uri
    PaymentTransactionDepositCrypto:
      type: object
      required:
        - amount
        - address
        - asset
        - note
      properties:
        amount:
          type: number
        address:
          type: string
        asset:
          type: string
        note:
          type: array
          items:
            type: string
    PaymentTransactionDepositBank:
      type: object
      required:
        - amount
        - asset
        - note
        - account_number
        - account_name
        - bank_code
        - bank_name
        - expires_at
      properties:
        amount:
          type: number
        expires_at:
          type: string
          format: date-time
        account_number:
          type: string
        account_name:
          type: string
        bank_code:
          type: string
        bank_name:
          type: string
        asset:
          type: string
        note:
          type: array
          items:
            type: string
  responses:
    BadRequest:
      description: Bad request - Invalid input parameters or validation error
      content:
        application/json:
          schema:
            type: object
            required:
              - success
              - message
              - timestamp
            properties:
              success:
                type: boolean
                example: false
              message:
                type: string
                description: Error message describing what went wrong
              timestamp:
                type: string
                format: date-time
              data:
                description: Additional error details
                nullable: true
          example:
            success: false
            message: amount must be greater than 0 for the selected corridor
            timestamp: '2026-04-18T14:22:08.631Z'
            data: null
  securitySchemes:
    ServiceKey:
      type: apiKey
      in: header
      name: x-service-key
      description: Service key for API authentication

````

This documentation is built and hosted on [Mintlify](https://mintlify.com), a developer documentation platform.