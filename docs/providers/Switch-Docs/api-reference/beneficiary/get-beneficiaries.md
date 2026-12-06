> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Get beneficiaries

> Returns paginated beneficiaries previously used as payment destination.



## OpenAPI

````yaml /openapi.json get /beneficiary/fetch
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
  /beneficiary/fetch:
    get:
      tags:
        - Beneficiary
      summary: Get beneficiaries
      description: Returns paginated beneficiaries previously used as payment destination.
      operationId: getBeneficiary
      parameters:
        - name: country
          in: query
          required: false
          description: Filter by country.
          schema:
            $ref: '#/components/schemas/CountryCode'
        - name: currency
          in: query
          required: false
          description: Filter by currency.
          schema:
            $ref: '#/components/schemas/CurrencyCode'
        - name: channel
          in: query
          required: false
          description: Filter by channel.
          schema:
            $ref: '#/components/schemas/TransferChannel'
        - name: category
          in: query
          required: false
          description: Filter by account category.
          schema:
            $ref: '#/components/schemas/HolderType'
          example: INDIVIDUAL
        - name: search
          in: query
          required: false
          description: Filter by reference or keyword
          schema:
            type: string
            maxLength: 200
        - name: page
          in: query
          required: false
          description: Results page number. Default 1.
          schema:
            type: integer
            minimum: 1
            default: 1
        - name: limit
          in: query
          required: false
          description: Results per page. Default 10, maximum 100.
          schema:
            type: integer
            minimum: 1
            maximum: 100
            default: 10
      responses:
        '200':
          description: Beneficiaries retrieved successfully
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
                      - data
                      - page
                      - limit
                      - total
                      - pages
                    properties:
                      data:
                        type: array
                        description: Beneficiary records for the current page
                        items:
                          type: object
                          required:
                            - id
                            - reference
                            - name
                            - category
                            - channel
                            - details
                            - created_at
                            - updated_at
                          properties:
                            id:
                              type: string
                              pattern: ^[a-f0-9]{24}$
                              description: Unique identifier for the beneficiary
                            reference:
                              type: string
                            name:
                              type: string
                              description: Name of the beneficiary
                            category:
                              $ref: '#/components/schemas/HolderType'
                            channel:
                              type: string
                            country:
                              type: string
                              nullable: true
                            currency:
                              type: string
                              nullable: true
                            details:
                              description: Details of the beneficiary
                              nullable: true
                              additionalProperties: true
                            created_at:
                              type: string
                              format: date-time
                            updated_at:
                              type: string
                              format: date-time
                      page:
                        type: integer
                        description: Results page number. Default 1.
                      limit:
                        type: integer
                        description: Results per page. Default 10, maximum 100.
                      total:
                        type: integer
                        description: Total matching beneficiaries (all pages)
                      pages:
                        type: integer
                        description: Total number of pages for the current limit
              example:
                success: true
                message: Payment beneficiary fetched successfully
                timestamp: '2026-04-18T14:22:08.631Z'
                data:
                  data:
                    - id: 68d4f2a91eb37c15b8e3a4f7
                      reference: a3f9c2e1-7b4d-4a8e-9c62-1d8f4e6b2a90
                      name: Chinonso Adeyemi
                      category: INDIVIDUAL
                      channel: BANK
                      country: NG
                      currency: NGN
                      details:
                        holder_type: INDIVIDUAL
                        holder_name: Chinonso Adeyemi
                        account_number: '3048915627'
                        bank_code: '058'
                      created_at: '2026-04-18T14:22:08.631Z'
                      updated_at: '2026-04-18T14:22:08.631Z'
                  page: 1
                  limit: 10
                  total: 1
                  pages: 1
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
    TransferChannel:
      type: string
      enum:
        - BANK
        - MOBILEMONEY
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