> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Create beneficiary

> Create and save a beneficiary details for future payments.



## OpenAPI

````yaml /openapi.json post /beneficiary/create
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
  /beneficiary/create:
    post:
      tags:
        - Beneficiary
      summary: Create beneficiary
      description: Create and save a beneficiary details for future payments.
      operationId: createBeneficiary
      requestBody:
        required: true
        content:
          application/json:
            schema:
              type: object
              required:
                - direction
                - country
                - beneficiary
              properties:
                direction:
                  $ref: '#/components/schemas/Direction'
                country:
                  $ref: '#/components/schemas/CountryCode'
                currency:
                  $ref: '#/components/schemas/CurrencyCode'
                channel:
                  $ref: '#/components/schemas/TransferChannel'
                beneficiary:
                  description: Beneficiary details.
                  oneOf:
                    - $ref: '#/components/schemas/InitiateOfframpBeneficiaryById'
                    - $ref: '#/components/schemas/OfframpBeneficiaryNGN'
                    - $ref: '#/components/schemas/OfframpBeneficiaryGHS'
                    - $ref: '#/components/schemas/OfframpBeneficiaryOther'
                    - $ref: '#/components/schemas/OnrampBeneficiaryInline'
              additionalProperties: true
            example:
              direction: OFFRAMP
              country: NG
              currency: NGN
              channel: BANK
              beneficiary:
                holder_type: INDIVIDUAL
                holder_name: Chinonso Adeyemi
                account_number: '3048915627'
                bank_code: '058'
      responses:
        '200':
          description: Beneficiary created successfully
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
                    type: object
                    required:
                      - id
                    properties:
                      id:
                        type: string
                        description: Created beneficiary ID.
                    additionalProperties: false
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
    TransferChannel:
      type: string
      enum:
        - BANK
        - MOBILEMONEY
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
    HolderType:
      type: string
      enum:
        - INDIVIDUAL
        - BUSINESS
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