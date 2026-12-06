> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Initiate

> Initiate a stablecoin to local currency transaction.



## OpenAPI

````yaml /openapi.json post /offramp/initiate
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
  /offramp/initiate:
    post:
      tags:
        - Offramp
      summary: Initiate
      description: Initiate a stablecoin to local currency transaction.
      operationId: initiateOfframp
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
                wallet:
                  type: string
                  description: Wallet to send the offramp amount from
                country:
                  $ref: '#/components/schemas/CountryCode'
                asset:
                  $ref: '#/components/schemas/AssetCode'
                currency:
                  allOf:
                    - $ref: '#/components/schemas/CurrencyCode'
                  description: Currency code (optional).
                beneficiary:
                  description: The recipient of the offramp transaction.
                  oneOf:
                    - $ref: '#/components/schemas/InitiateOfframpBeneficiaryById'
                    - $ref: '#/components/schemas/OfframpBeneficiaryNGN'
                    - $ref: '#/components/schemas/OfframpBeneficiaryGHS'
                    - $ref: '#/components/schemas/OfframpBeneficiaryOther'
                sender_name:
                  type: string
                  description: >-
                    Bank transfer sender name. Only applicable for Nigeria bank
                    transfers.
                narration:
                  type: string
                  description: >-
                    Transfer narration or memo; appears on the recipient's
                    statement.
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
                    Optional transfer channel. If not specified, defaults to the
                    country's default channel.
                reason:
                  description: Purpose of the payment.
                  allOf:
                    - $ref: '#/components/schemas/PaymentPurposeCode'
                developer_fee:
                  type: number
                  description: Optional developer fee percentage (0-100)
                  minimum: 0
                  maximum: 100
                developer_recipient:
                  type: string
                  description: Optional wallet address to receive developer fee.
                refund_address:
                  type: string
                  description: >-
                    Optional wallet address to receive refunds for
                    failed/expired deposits.
                static:
                  type: boolean
                  description: >-
                    Optional. When true, deposit address will always be the same
                    for the same beneficiary.
            example:
              amount: 100
              wallet: 68d4f2a91eb37c15b8e3a4f7
              country: NG
              currency: NGN
              asset: base:usdc
              beneficiary:
                holder_type: INDIVIDUAL
                holder_name: Chinonso Adeyemi
                account_number: '3048915627'
                bank_code: '058'
              narration: Bank transfer to Chinonso Adeyemi
              exact_output: false
              callback_url: https://your-app.com/webhook
              reference: a3f9c2e1-7b4d-4a8e-9c62-1d8f4e6b2a90
              channel: BANK
              reason: PERSONAL_TRANSFER
              developer_fee: 0.5
              developer_recipient: '0x8F3aC91d2B741E59f064E9053a4d2E8F1c0b6D93a'
              refund_address: '0x8F3aC91d2B741E59f064E9053a4d2E8F1c0b6D93a'
              static: false
      responses:
        '200':
          description: Successfully initiated offramp transaction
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
                message: Offramp initiated successfully
                timestamp: '2026-04-23T14:35:04.264Z'
                data:
                  status: AWAITING_DEPOSIT
                  type: OFFRAMP
                  reference: 61f9a35a-e535-4f04-ba50-3058b4c856c4
                  beneficiary: 69e8e664b9fea9f9e6dc3cbb
                  rate: 1380.845
                  developer_fee:
                    amount: 0
                    amount_usd: 0
                    currency: USDC
                    network: BASE
                  source:
                    amount: 10
                    amount_usd: 10
                    network: BASE
                    currency: USDC
                  destination:
                    amount: 13808.45
                    amount_usd: 10
                    network: FIAT
                    currency: NGN
                  deposit:
                    amount: 10
                    address: '0x3131b6f6a32751C9d99C1710e357A6C4297d17Bc'
                    asset: base:usdc
                    note:
                      - >-
                        Kindly send the exact amount to the wallet address to
                        complete the transaction.
                      - >-
                        This wallet address is for one-time use only and has a
                        30 minutes expiry window.
                  meta: {}
                  created_at: '2026-04-23T14:35:02.448Z'
                  updated_at: '2026-04-23T14:35:02.448Z'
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
    InitiateOfframpBeneficiaryById:
      title: Receive to saved beneficiary
      type: object
      required:
        - id
      description: Reuse a saved beneficiary from **GET /payment/beneficiary**.
      properties:
        id:
          $ref: '#/components/schemas/BeneficiaryObjectId'
      additionalProperties: true
    OfframpBeneficiaryNGN:
      title: Receive to NGN bank account
      description: Typical beneficiary for Nigerian naira bank payouts.
      allOf:
        - $ref: '#/components/schemas/OfframpBeneficiaryCommon'
        - type: object
          required:
            - account_number
            - bank_code
          properties:
            account_number:
              type: string
              description: Recipient bank account number.
            bank_code:
              type: string
              description: Nigerian bank / institution code (see Switch bank list).
    OfframpBeneficiaryGHS:
      title: Receive to GHS mobile money
      description: Typical beneficiary for Ghanaian cedi mobile money.
      allOf:
        - $ref: '#/components/schemas/OfframpBeneficiaryCommon'
        - type: object
          required:
            - mobile_network
            - mobile_number
          properties:
            mobile_network:
              type: string
              description: Mobile money operator (e.g. MTN, Vodafone).
            mobile_number:
              type: string
              description: Wallet phone number in local format.
    OfframpBeneficiaryOther:
      title: Receive to other destinations
      description: >-
        For other payout destinations. Call **`GET /requirement`** to retrieve
        the beneficiary fields.
      allOf:
        - $ref: '#/components/schemas/OfframpBeneficiaryCommon'
        - type: object
          properties:
            account_number:
              type: string
            bank_code:
              type: string
            mobile_network:
              type: string
            mobile_number:
              type: string
            holder_city:
              type: string
            holder_postal_code:
              type: string
            holder_street:
              type: string
          additionalProperties: true
    TransferChannel:
      type: string
      enum:
        - BANK
        - MOBILEMONEY
    PaymentPurposeCode:
      type: string
      description: >-
        Payment purpose for compliance (e.g. offramp initiate or beneficiary
        fields where required).
      enum:
        - ADVERTISING_EXPENSES
        - ADVISORY_FEES
        - BUSINESS_INSURANCE
        - COMPUTER_SERVICES
        - CONSTRUCTION_EXPENSES
        - DELIVERY_FEES
        - EDUCATION
        - EXPORTED_GOODS
        - FAMILY_SUPPORT
        - FUND_INVESTMENT
        - GIFT_AND_DONATION
        - HOTEL_ACCOMMODATION
        - INFLUENCER_PAYMENT
        - INSURANCE_CLAIMS
        - LIBERALIZED_REMITTANCE
        - LOAN_PAYMENT
        - MAINTENANCE_EXPENSES
        - MEDICAL_TREATMENT
        - OFFICE_EXPENSES
        - OTHER
        - OTHER_FEES
        - PERSONAL_TRANSFER
        - PROPERTY_PURCHASE
        - PROPERTY_RENTAL
        - REWARD_PAYMENT
        - ROYALTY_FEES
        - SALARY_PAYMENT
        - SERVICE_CHARGES
        - SHARES_INVESTMENT
        - SMALL_VALUE_REMITTANCE
        - TAX_PAYMENT
        - TRAVEL
        - TRANSPORTATION_FEES
        - UTILITY_BILLS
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
    OfframpBeneficiaryCommon:
      type: object
      required:
        - holder_type
        - holder_name
      properties:
        holder_type:
          allOf:
            - $ref: '#/components/schemas/HolderType'
          description: Whether the payout recipient is an individual or a business.
        holder_name:
          type: string
          description: Legal name of the account holder or business.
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
    HolderType:
      type: string
      enum:
        - INDIVIDUAL
        - BUSINESS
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