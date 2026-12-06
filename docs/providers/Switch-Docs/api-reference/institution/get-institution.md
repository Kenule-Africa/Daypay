> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Get institution

> Retrieve institution-related data for the authenticated service. When `country` is provided, returns institutions (e.g. banks).



## OpenAPI

````yaml /openapi.json get /institution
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
  /institution:
    get:
      tags:
        - Institution
      summary: Get institution
      description: >-
        Retrieve institution-related data for the authenticated service. When
        `country` is provided, returns institutions (e.g. banks).
      operationId: getInstitution
      parameters:
        - name: country
          in: query
          required: false
          description: Country code (optional).
          schema:
            $ref: '#/components/schemas/CountryCode'
          example: NG
        - name: currency
          in: query
          required: false
          description: Currency code (optional).
          schema:
            $ref: '#/components/schemas/CurrencyCode'
          example: NGN
        - name: channel
          in: query
          required: false
          description: Transfer channel (optional filter).
          schema:
            $ref: '#/components/schemas/TransferChannel'
      responses:
        '200':
          description: Successfully retrieved institution data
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
                      Institution list or configuration payload (shape varies by
                      query parameters)
                    type: array
                    nullable: true
                    items:
                      type: object
                      required:
                        - code
                        - name
                        - country
                      properties:
                        code:
                          type: string
                        name:
                          type: string
                        country:
                          $ref: '#/components/schemas/CountryCode'
              example:
                success: true
                message: Retrieved 2 institutions for NG
                timestamp: '2026-04-18T14:22:08.631Z'
                data:
                  - code: '058'
                    name: Guaranty Trust Bank Plc
                    country: NG
                  - code: '033'
                    name: United Bank for Africa
                    country: NG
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