> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Get coverage

> Retrieve information about supported countries, currencies, and payment rails.



## OpenAPI

````yaml /openapi.json get /coverage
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
  /coverage:
    get:
      tags:
        - Miscellaneous
      summary: Get coverage
      description: >-
        Retrieve information about supported countries, currencies, and payment
        rails.
      operationId: getCoverage
      parameters:
        - name: direction
          in: query
          required: true
          description: Transaction direction
          schema:
            $ref: '#/components/schemas/Direction'
          example: OFFRAMP
        - name: country
          in: query
          required: false
          description: Filter by specific country (optional)
          schema:
            $ref: '#/components/schemas/CountryCode'
          example: NG
        - name: currency
          in: query
          required: false
          description: >-
            Filter by specific currency (optional). If not specified, defaults
            to the country's local currency.
          schema:
            $ref: '#/components/schemas/CurrencyCode'
          example: NGN
      responses:
        '200':
          description: Successfully retrieved coverage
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
                    description: >-
                      Supported corridors: currencies, channels, directions,
                      settlement times, and payout limits per country.
                    type: array
                    items:
                      $ref: '#/components/schemas/CoverageItem'
                    nullable: true
              example:
                success: true
                message: Coverage fetched successfully
                timestamp: '2026-08-04T10:44:30.935Z'
                data:
                  - country: NG
                    currency:
                      - NGN
                    continent: AFRICA
                    default_channel: BANK
                    channel:
                      - BANK
                    direction:
                      - ONRAMP
                      - OFFRAMP
                    settlement_time:
                      BANK: 30-120 seconds
                      MOBILEMONEY: 5-10 minutes
                    payout_limit:
                      BANK:
                        min: $1
                        max: $100,000
                      note: >-
                        This represents the maximum USD value allowed per
                        transaction.
                  - country: GH
                    currency:
                      - GHS
                    continent: AFRICA
                    default_channel: MOBILEMONEY
                    channel:
                      - MOBILEMONEY
                    direction:
                      - OFFRAMP
                      - ONRAMP
                    settlement_time:
                      MOBILEMONEY: 5-10 minutes
                    payout_limit:
                      MOBILEMONEY:
                        min: $10
                        max: $100,000
                      note: >-
                        This represents the maximum USD value allowed per
                        transaction.
                  - country: KE
                    currency:
                      - KES
                    continent: AFRICA
                    default_channel: MOBILEMONEY
                    channel:
                      - MOBILEMONEY
                      - BANK
                    direction:
                      - OFFRAMP
                      - ONRAMP
                    settlement_time:
                      BANK: 5-10 minutes
                      MOBILEMONEY: 5-10 minutes
                    payout_limit:
                      MOBILEMONEY:
                        min: $10
                        max: $100,000
                      BANK:
                        min: $10
                        max: $100,000
                      note: >-
                        This represents the maximum USD value allowed per
                        transaction.
                  - country: ZA
                    currency:
                      - ZAR
                    continent: AFRICA
                    default_channel: BANK
                    channel:
                      - BANK
                    direction:
                      - OFFRAMP
                    settlement_time:
                      BANK: 5-10 minutes
                    payout_limit:
                      BANK:
                        min: $100
                        max: $100,000
                      note: >-
                        This represents the maximum USD value allowed per
                        transaction.
                  - country: CD
                    currency:
                      - CDF
                    continent: AFRICA
                    default_channel: MOBILEMONEY
                    channel:
                      - MOBILEMONEY
                    direction:
                      - OFFRAMP
                      - ONRAMP
                    settlement_time:
                      MOBILEMONEY: 5-10 minutes
                    payout_limit:
                      MOBILEMONEY:
                        min: $10
                        max: $100,000
                      note: >-
                        This represents the maximum USD value allowed per
                        transaction.
        '400':
          $ref: '#/components/responses/BadRequest'
      security:
        - ServiceKey: []
components:
  schemas:
    Direction:
      type: string
      enum:
        - OFFRAMP
        - ONRAMP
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
    CoverageItem:
      type: object
      required:
        - country
        - currency
        - continent
        - default_channel
        - channel
        - direction
        - settlement_time
        - payout_limit
      properties:
        country:
          $ref: '#/components/schemas/CountryCode'
        currency:
          type: array
          description: Supported fiat currency codes for this corridor.
          items:
            $ref: '#/components/schemas/CurrencyCode'
          minItems: 1
        continent:
          type: string
          description: Region label (e.g. AFRICA).
        default_channel:
          allOf:
            - $ref: '#/components/schemas/TransferChannel'
          description: Default channel when the payment payload does not specify `channel`.
          example: BANK
        channel:
          type: array
          description: Supported transfer channels for this corridor.
          items:
            $ref: '#/components/schemas/TransferChannel'
          minItems: 1
        direction:
          type: array
          description: Whether onramp, offramp, or both apply for this row.
          items:
            $ref: '#/components/schemas/Direction'
          minItems: 1
        settlement_time:
          type: object
          description: Human-readable settlement time keyed by channel code.
          additionalProperties:
            type: string
        payout_limit:
          type: object
          description: >-
            Per-channel `min`/`max` strings plus optional `note`. Other keys
            match channel codes.
          properties:
            note:
              type: string
              description: >-
                Explains how limits are interpreted (e.g. USD notional per
                transaction).
          additionalProperties:
            oneOf:
              - $ref: '#/components/schemas/CoveragePayoutLimitBand'
              - type: string
      additionalProperties: true
    TransferChannel:
      type: string
      enum:
        - BANK
        - MOBILEMONEY
    CoveragePayoutLimitBand:
      type: object
      description: Display-formatted min/max for a single channel within `payout_limit`.
      properties:
        min:
          type: string
          description: Minimum payout (human-readable, e.g. USD).
        max:
          type: string
          description: Maximum payout (human-readable, e.g. USD).
      additionalProperties: false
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