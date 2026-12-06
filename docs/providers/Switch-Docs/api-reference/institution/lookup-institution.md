> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Lookup institution

> Resolve bank or payment institution details from country-specific identifiers.



## OpenAPI

````yaml /openapi.json post /institution/lookup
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
  /institution/lookup:
    post:
      tags:
        - Institution
      summary: Lookup institution
      description: >-
        Resolve bank or payment institution details from country-specific
        identifiers.
      operationId: lookupInstitution
      requestBody:
        required: true
        content:
          application/json:
            schema:
              type: object
              required:
                - country
                - beneficiary
              additionalProperties: true
              properties:
                country:
                  $ref: '#/components/schemas/CountryCode'
                beneficiary:
                  type: object
                  description: Beneficiary account details to lookup.
                  additionalProperties: true
                  properties:
                    account_number:
                      type: string
                      description: 'Bank account number. Required for `country: NG`.'
                    bank_code:
                      type: string
                      description: 'Bank code (e.g. NIBSS code). Required for `country: NG`.'
                      example: '058'
                    mobile_network:
                      type: string
                      description: Mobile money network.
                    phone_number:
                      type: string
                      description: Mobile money number.
            example:
              country: NG
              beneficiary:
                account_number: '3048915627'
                bank_code: '058'
      responses:
        '200':
          description: Successfully resolved institution details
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
                    nullable: true
                    description: Resolved institution details
                    properties:
                      bank_code:
                        type: string
                        description: Bank code (e.g. NIBSS code).
                      account_number:
                        type: string
                        description: Bank account number.
                      account_name:
                        type: string
                        description: Bank account name.
                    additionalProperties: true
              example:
                success: true
                message: Institution lookup successful
                timestamp: '2026-04-18T14:22:08.631Z'
                data:
                  bank_code: '058'
                  account_number: '3048915627'
                  account_name: Chinonso Adeyemi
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