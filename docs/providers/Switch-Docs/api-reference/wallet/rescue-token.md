> ## Documentation Index
> Fetch the complete documentation index at: https://docs.onswitch.xyz/llms.txt
> Use this file to discover all available pages before exploring further.

# Rescue token

> Transfer a specific token (by contract address) from the wallet to a recipient address. Use to recover tokens that are not part of the unified balance (e.g. unsupported or airdropped tokens). Supports EVM and Solana token addresses.



## OpenAPI

````yaml /openapi.json post /wallet/rescue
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
  /wallet/rescue:
    post:
      tags:
        - Wallet
      summary: Rescue token
      description: >-
        Transfer a specific token (by contract address) from the wallet to a
        recipient address. Use to recover tokens that are not part of the
        unified balance (e.g. unsupported or airdropped tokens). Supports EVM
        and Solana token addresses.
      operationId: walletRescueToken
      requestBody:
        required: true
        content:
          application/json:
            schema:
              type: object
              required:
                - wallet_id
                - blockchain
                - token_address
                - recipient
              properties:
                wallet_id:
                  type: string
                  description: Unique identifier for the wallet
                  pattern: ^[a-f0-9]{24}$
                blockchain:
                  type: string
                  description: Blockchain where the token is held
                  enum:
                    - BASE
                    - ETHEREUM
                    - SOLANA
                    - POLYGON
                    - BSC
                    - ARBITRUM
                    - OPTIMISM
                    - AVALANCHE
                    - MONAD
                    - GNOSIS
                    - PLASMA
                token_address:
                  type: string
                  description: Token contract address (EVM 0x... or Solana base58)
                recipient:
                  type: string
                  description: Recipient wallet address (format must match blockchain)
            example:
              wallet_id: 68d4f2a91eb37c15b8e3a4f7
              blockchain: BASE
              token_address: '0xe3cf8dbcbdc9b220ddead0bd6342e245daff934d'
              recipient: '0x2E1C4bD954853fe0dD025dCc74A9f5a67aad95f9'
      responses:
        '200':
          description: Token rescue initiated successfully
          content:
            application/json:
              schema:
                type: object
                required:
                  - success
                properties:
                  success:
                    type: boolean
                    description: Whether the rescue request was accepted
              example:
                success: true
        '400':
          $ref: '#/components/responses/BadRequest'
      security:
        - ServiceKey: []
components:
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