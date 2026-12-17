# DEYPAY (DP)

## IMP-P9-001 · DEC-052 amendment

Authenticated GET /api/v1/kyc/status includes manual eligibility, document_types and reason. POST /api/v1/kyc/manual takes legal_name, date_of_birth (YYYY-MM-DD), residential_address, country (two uppercase letters), document_type, document and selfie (base64 JPEG, 768 KiB each). A refusal is `422 INVALID_MANUAL_KYC` with `details.field` naming the one field to correct (`legal_name`, `date_of_birth`, `residential_address`, `country`, `document_type`, `document`, `selfie`, or `request` for a malformed body); an unusable policy or sealing key is `503`, not a refusal (DEC-057). Admin GET /api/v1/admin/kyc/manual accepts after. POST /api/v1/admin/kyc/manual/{id}/evidence returns private review data. POST /api/v1/admin/kyc/manual/{id}/decision accepts decision, reason and checks. Wallet list and detail include nullable ngn_rate as exact decimal text. The manual queue exposes single_reviewer. REVOKE always needs two reviewers. APPROVE, REJECT and CORRECTIONS need one when the enabled policy explicitly authorizes this, otherwise two. [Current operating procedure](engineering/ONSWITCH-WALLET-RECOVERY.md)

# API SPECIFICATION AND CONTRACT DESIGN
## REST API Architecture, Authentication, Wallet Operations, Payment Orchestration, Provider Integration and Administrative Interfaces

**Document ID:** DP-API-004  
**Version:** 1.0  
**Status:** Proposed Engineering Baseline — Pending Implementation and Provider Validation  
**Product:** DEYPAY  
**Initial Market:** Nigeria  
**Backend:** Rust / Axum / Tokio / SQLx  
**Database:** PostgreSQL  
**API Style:** REST / JSON  
**API Version:** v1  
**Initial Customer Assets:** USDC and USDT  
**Settlement Currency:** NGN  
**Preferred Infrastructure Candidate:** Nuvion  
**Date:** 18 November 2026  
**Classification:** Confidential — Internal Engineering

**Related Documents**

- DP-001 — Functional Requirements Specification
- DP-002 — System Architecture Document
- DP-003 — Database Design Specification
- DP-005 — Financial Ledger and Accounting Design Specification
- DP-006 — Security Architecture and Threat Model

---

# DOCUMENT CONTROL

## 1. Purpose

This document defines the proposed application programming interface for the DEYPAY platform.

It establishes the contracts required for:

- Customer registration and authentication.
- Identity verification and KYC.
- Customer profiles and usernames.
- USDC and USDT wallets.
- Blockchain deposit addresses.
- Internal DEYPAY transfers.
- External stablecoin withdrawals.
- NGN funding.
- Stablecoin conversions.
- Nigerian bank withdrawals.
- Third-party Nigerian bank payments.
- Beneficiary management.
- Transaction history.
- Payment links and QR payments.
- Notifications.
- Customer support.
- Administrative operations.
- Provider integration.
- Financial reconciliation.

The specification is intended to guide backend implementation, frontend integration, automated testing, API documentation and future mobile application development.

It is a proposed API contract, not a claim that the endpoints already exist or that all provider capabilities have been confirmed.

## 2. Document Authority

The Functional Requirements Specification defines product behavior.

The System Architecture Document defines architectural responsibilities.

The Database Design Specification defines persistence structures.

The Financial Ledger and Accounting Design Specification defines financial posting rules.

This document defines how authorized clients and internal systems request and observe those behaviors.

If an API contract conflicts with financial integrity or compliance requirements, the affected contract must be corrected before implementation.

---

# TABLE OF CONTENTS

1. Executive Summary
2. API Architecture and Design Principles
3. System Boundaries and Ownership
4. API Environments and Versioning
5. Protocol and Data Standards
6. Authentication Architecture
7. Authorization and Access Control
8. API Security Controls
9. Standard Request and Response Contracts
10. Error Handling and Error Codes
11. Idempotency and Retry Contracts
12. Pagination, Filtering and Sorting
13. User Registration APIs
14. Authentication and Session APIs
15. Customer Profile APIs
16. Username and Recipient Discovery APIs
17. KYC and Compliance APIs
18. Wallet APIs
19. Deposit and Blockchain Network APIs
20. Internal Transfer APIs
21. External Stablecoin Withdrawal APIs
22. FX Quote and Conversion APIs
23. NGN On-Ramp APIs
24. Nigerian Bank Directory and Verification APIs
25. Beneficiary Management APIs
26. Own-Bank Withdrawal APIs
27. Pay Anyone APIs
28. Unified Transaction APIs
29. Payment Link and QR APIs
30. Notification APIs
31. Customer Support APIs
32. Administrative APIs
33. Treasury and Reconciliation APIs
34. Nuvion Integration Architecture
35. Other Provider Integration Contracts
36. Webhook Architecture
37. Background Jobs and Asynchronous Processing
38. Financial Transaction State Contracts
39. Validation and Business Rules
40. Privacy and Data Protection
41. Rate Limiting and Abuse Prevention
42. Observability and Auditability
43. OpenAPI Documentation
44. Rust Backend Implementation Structure
45. API Testing Strategy
46. Performance and Reliability Requirements
47. Deployment and Release Management
48. Implementation Sequence
49. Risks and Mitigations
50. Open Decisions and Dependencies
51. Acceptance Criteria
52. Final API Architecture Definition

---

# 1. EXECUTIVE SUMMARY

DEYPAY will expose a versioned REST API implemented in Rust using Axum.

The API will serve the responsive PWA and future mobile applications.

All customer financial operations must pass through DEYPAY-controlled backend services.

The backend is responsible for:

1. Authentication.
2. Authorization.
3. Customer identity.
4. KYC enforcement.
5. Transaction limits.
6. Fraud and compliance controls.
7. Financial quote validation.
8. Balance verification.
9. Ledger reservations.
10. Financial transaction orchestration.
11. Provider execution.
12. Settlement verification.
13. Transaction history.
14. Notifications.
15. Reconciliation.
16. Administrative oversight.

External providers must be accessed through internal integration adapters.

The frontend must not possess privileged provider API keys or independently execute financial transactions.

Financial operations must use idempotency, explicit state transitions and durable persistence.

The API must be designed for reliability, financial correctness and future extensibility.

---

# 2. API ARCHITECTURE AND DESIGN PRINCIPLES

## 2.1 REST Architecture

DEYPAY will use REST-style HTTP APIs with JSON payloads.

## 2.2 Versioning

Public application endpoints will use:

`/api/v1`

## 2.3 Resource-Oriented Design

Endpoints should represent identifiable resources.

Examples:

`/api/v1/wallets`

`/api/v1/transfers/internal`

`/api/v1/transactions`

## 2.4 Financial Correctness

API convenience must never override ledger integrity.

## 2.5 Backend Authority

The backend must independently validate every financial operation.

## 2.6 Provider Independence

Public API contracts must not expose provider-specific implementation details unless explicitly required for a supported user workflow.

## 2.7 Idempotency

Financial mutation requests must support durable idempotency.

## 2.8 Explicit States

Asynchronous operations must expose clear processing states.

## 2.9 Consistency

Responses must use consistent identifiers, amount representations, timestamps and error formats.

## 2.10 Documentation

All supported endpoints must be documented through OpenAPI.

---

# 3. SYSTEM BOUNDARIES AND OWNERSHIP

## 3.1 Frontend Responsibilities

The frontend is responsible for:

- Rendering interfaces.
- Collecting customer input.
- Displaying quotes.
- Displaying transaction states.
- Requesting authorized operations.
- Presenting notifications and receipts.

The frontend is not responsible for:

- Calculating authoritative balances.
- Executing privileged provider operations.
- Approving KYC.
- Finalizing financial settlement.
- Posting ledger entries.
- Bypassing transaction limits.

## 3.2 Backend Responsibilities

The DEYPAY backend owns all application business rules and financial orchestration.

## 3.3 Provider Responsibilities

Providers may execute approved infrastructure operations such as:

- Identity verification.
- Stablecoin custody.
- Blockchain transfers.
- Conversion.
- NGN collection.
- NGN payouts.

Their exact capabilities remain subject to written confirmation and integration testing.

## 3.4 Communication Model

```text
DEYPAY PWA / MOBILE APP
          |
          v
     DEYPAY API
          |
          v
 AUTHENTICATION / KYC
          |
          v
 PAYMENT ORCHESTRATION
          |
          +-------------------+
          |                   |
          v                   v
   FINANCIAL LEDGER     PROVIDER ADAPTERS
          |                   |
          v                   v
     POSTGRESQL        NUVION / OTHER
                          PROVIDERS
```

The backend is the controlled boundary between DEYPAY customers and external infrastructure.

---

# 4. API ENVIRONMENTS AND VERSIONING

## 4.1 Environments

Recommended environments:

- Local development.
- Automated testing.
- Staging.
- Production.

## 4.2 Base URL

Illustrative production URL:

`https://api.deypay.example/api/v1`

This is a placeholder, not an active domain.

## 4.3 Versioning Rules

Breaking contract changes require an approved versioning strategy.

Non-breaking additions may be introduced within v1.

## 4.4 Deprecation

Deprecated endpoints must have:

- Notice.
- Replacement guidance.
- Migration timeline.
- Defined removal date.

## 4.5 Environment Isolation

Staging and production must use separate:

- Credentials.
- Databases.
- Provider configurations.
- Webhook secrets.
- Financial test accounts.

---

# 5. PROTOCOL AND DATA STANDARDS

## 5.1 Transport

HTTPS is required for production.

## 5.2 Content Type

`application/json`

## 5.3 Character Encoding

UTF-8.

## 5.4 Identifiers

Public resource identifiers should use UUIDs or approved opaque identifiers.

## 5.5 Timestamps

Use ISO 8601 timestamps with explicit UTC indication.

Example:

`2026-11-18T12:30:00Z`

## 5.6 Financial Amounts

Financial amounts must be represented as decimal strings or exact integer accounting units.

JSON floating-point numbers must not be used for authoritative financial amounts.

Recommended public API representation:

```json
{
  "asset": "USDT",
  "amount": "25.50"
}
```

## 5.7 Currency Codes

Supported initial assets:

- USDC.
- USDT.
- NGN.

## 5.8 Blockchain Networks

Networks must use canonical backend-defined identifiers.

Example:

`ethereum`

`base`

`polygon`

`solana`

Actual availability must come from the backend capability registry.

## 5.9 Monetary Precision

The API must validate amount precision according to the relevant asset and network.

---

# 6. AUTHENTICATION ARCHITECTURE

## 6.1 Authentication Model

The Next.js PWA uses an opaque, server-side session with a random cookie identifier. The backend stores its hash, enforces configured idle and absolute lifetimes, and rejects expired or revoked sessions. Privileged administrators must also complete strong MFA.

## 6.2 Browser Security

Set Secure, HttpOnly and SameSite=Lax on the PWA session cookie. Login, privilege changes and authenticated refresh rotate the identifier and invalidate the prior one. Refresh requires an active session and cannot extend its absolute lifetime.

Cross-site request forgery protections must be applied to cookie-authenticated state-changing requests.

## 6.3 Mobile Security

Future mobile applications may use an approved token-based session model with platform-secure credential storage.

## 6.4 Password Security

Passwords must be securely hashed using an approved algorithm such as Argon2id.

## 6.5 Sensitive Actions

Financial operations may require additional verification.

Examples:

- New device.
- New withdrawal address.
- High-value transfer.
- Bank beneficiary change.
- Account recovery.

## 6.6 Session Revocation

Users must be able to revoke sessions.

Logout revokes the current session. Successful account recovery revokes all sessions and outstanding transaction challenges and proofs. Enforce the recovery withdrawal hold in 06-SECURITY-COMPLIANCE.md SEC-REC-005.

---

# 7. AUTHORIZATION AND ACCESS CONTROL

## 7.1 Authorization Layers

Authorization must consider:

1. Authentication status.
2. Customer account status.
3. KYC status.
4. Transaction limits.
5. Account restrictions.
6. Resource ownership.
7. Required financial permissions.
8. Risk controls.

## 7.2 Customer Authorization

Customers may access only resources they own or are explicitly permitted to access.

## 7.3 Administrative Authorization

Administrative APIs require separate role-based permissions.

## 7.4 Financial Authorization

Customer-initiated financial execution requires confirmation of the exact transaction (§20.6). High-risk execution also requires step-up verification. Check shared limits atomically at acceptance as specified in 03-DATABASE-DESIGN.md §10.6.

## 7.5 Object-Level Authorization

Every endpoint accepting a resource ID must validate the caller's access to that resource.

---

# 8. API SECURITY CONTROLS

Required controls include:

- TLS.
- Authentication.
- Authorization.
- Request validation.
- Rate limiting.
- Abuse detection.
- Secure cookies where applicable.
- CSRF protection.
- Sensitive response redaction.
- Audit logging.
- Provider credential isolation.
- Webhook signature verification.
- Financial idempotency.

Sensitive information must never be accepted as proof of authorization merely because it appears in a request body.

---

# 9. STANDARD REQUEST AND RESPONSE CONTRACTS

## 9.1 Successful Response

Recommended response format:

```json
{
  "data": {
    "id": "9d4a7c10-2a20-4c9e-a987-48b781aa0c55",
    "status": "completed"
  },
  "meta": {
    "request_id": "c73c8b0e-67e0-44c8-8ef7-8424c2d5a55f"
  }
}
```

## 9.2 Error Response

```json
{
  "error": {
    "code": "INSUFFICIENT_FUNDS",
    "message": "Insufficient available balance.",
    "details": {}
  },
  "meta": {
    "request_id": "c73c8b0e-67e0-44c8-8ef7-8424c2d5a55f"
  }
}
```

## 9.3 Response Metadata

Responses should include a request identifier.

## 9.4 Sensitive Data

Responses must not expose:

- Password hashes.
- Provider secrets.
- Internal risk scores.
- Private keys.
- Full sensitive identity documents.
- Unnecessary internal financial infrastructure details.

---

# 10. ERROR HANDLING AND ERROR CODES

## 10.1 HTTP Status Codes

| Status | Meaning |
|---|---|
| 200 | Successful request |
| 201 | Resource created |
| 202 | Accepted for asynchronous processing |
| 204 | Successful request with no response body |
| 400 | Invalid request |
| 401 | Authentication required |
| 403 | Operation forbidden |
| 404 | Resource not found |
| 409 | Conflict |
| 410 | Resource expired or unavailable |
| 422 | Business validation failure |
| 429 | Rate limit exceeded |
| 500 | Internal server error |
| 502 | Upstream provider failure |
| 503 | Service temporarily unavailable |
| 504 | Upstream timeout |

## 10.2 Standard Business Error Codes

- VALIDATION_ERROR.
- AUTHENTICATION_REQUIRED.
- INVALID_CREDENTIALS.
- SESSION_EXPIRED.
- ACCOUNT_RESTRICTED.
- KYC_REQUIRED.
- KYC_PENDING.
- KYC_REJECTED.
- INSUFFICIENT_FUNDS.
- INVALID_AMOUNT.
- UNSUPPORTED_ASSET.
- UNSUPPORTED_NETWORK.
- QUOTE_EXPIRED.
- QUOTE_UNAVAILABLE.
- BENEFICIARY_INVALID.
- BENEFICIARY_VERIFICATION_FAILED.
- TRANSACTION_LIMIT_EXCEEDED.
- DUPLICATE_REQUEST.
- IDEMPOTENCY_CONFLICT.
- TRANSACTION_NOT_FOUND.
- TRANSACTION_NOT_CANCELLABLE.
- PROVIDER_UNAVAILABLE.
- PROVIDER_OUTCOME_UNKNOWN.
- TRANSACTION_UNDER_REVIEW.
- INTERNAL_ERROR.

## 10.3 Error Safety

Provider timeouts must not automatically be represented as confirmed payment failures.

---

# 11. IDEMPOTENCY AND RETRY CONTRACTS

## 11.1 Idempotency Header

Customer financial execution endpoints require:

`Idempotency-Key`

## 11.2 Key Scope

Keys must be scoped to the authenticated customer and operation.

## 11.3 Repeated Request

Same key and same request:

Return the existing operation or stored response.

## 11.4 Conflicting Request

Same key with different request content:

Return HTTP 409.

## 11.5 Durable Storage

Idempotency must survive application restarts.

## 11.6 Provider Retry

External operations must not be blindly repeated when their execution outcome is unknown.

---

# 12. PAGINATION, FILTERING AND SORTING

## 12.1 Pagination

Cursor-based pagination is recommended for transaction history.

## 12.2 Example

`GET /api/v1/transactions?limit=20&cursor=...`

## 12.3 Filters

Supported filters may include:

- Transaction type.
- Asset.
- Status.
- Start date.
- End date.

## 12.4 Sorting

Transaction history should default to newest first.

## 12.5 Pagination Limits

The backend must enforce a maximum page size.

---

# 13. USER REGISTRATION APIS

## 13.1 Register Customer

**Endpoint**

`POST /api/v1/auth/register`

**Authentication**

Public.

**Request**

```json
{
  "first_name": "Ada",
  "last_name": "Okafor",
  "email": "ada@example.com",
  "phone": "+2348012345678",
  "country_code": "NG",
  "username": "adaokafor",
  "password": "A1!xxx",
  "terms_version": "1.0",
  "privacy_version": "1.0",
  "accept_terms": true,
  "acknowledge_privacy_notice": true
}
```

**Response**

HTTP 202 for a valid submission, replay or conflict with an existing identity or reserved username. These cases return the same body and headers.

```json
{"data": {}}
```

All eleven fields are required. The example uses the sandbox drafts. Require both booleans equal to true and the exact active versions. The customer gives them by pressing Create account beside the clickwrap notice (DEC-053); nothing is pre-recorded. DEYPAY generates the acceptance time and correlation ID. Unknown fields, including a client timestamp, return 400. Invalid field values, stale versions or a declined acknowledgement return 422. Rate limiting returns 429. An inactive release, unavailable mandatory screening, or disabled registration returns 503. DEYPAY creates an unverified customer and queues verification. The acknowledgement contains no identity, credentials or session cookie.

### Registration legal documents

`GET /api/v1/legal/documents` returns `data.scope` and an ordered `data.documents` array for the current registration release. The identifiers are DEP-LEG-001 (Terms), DEP-LEG-002 (Privacy) and DEP-LEG-003 (acceptance wording). Each entry includes `document_id`, `title`, `version`, `status`, `sha256` and a version-specific `url`. Clients display the sandbox label when `status` is `sandbox_draft`. Present the owner-approved clickwrap notice beside Create account: "By creating an account, you agree to our Terms and Conditions and acknowledge our Privacy Notice", with each name linking to its revision (DEC-053). Legal approval of this wording, and a DEP-LEG-003 revision that matches it, are still required before a release is published (BLOCKERS). Optional marketing is a separate choice outside this request.

`GET /api/v1/legal/documents/{document_id}/{version}` returns the referenced UTF-8 Markdown bytes, with `X-Deypay-Legal-Status` and `Cache-Control: no-store`. A digest covers exactly those bytes. Versions remain available within their release scope after a current release is replaced. Unknown revisions and the internal DEP-LEG-004 evidence specification return 404. Production lists only formally published releases. An empty list means there is no current release, and a registry outage returns 503.

## 13.2 Registration Rules

- Email must be normalized.
- The required phone must use E.164 format. Registration stores it with `phone_verified_at` NULL and queues only `EMAIL_VERIFICATION_REQUESTED`.
- Username must be available.
- Password must satisfy security policy (security SEC-AUTH-003): 8–128 Unicode characters with an ASCII uppercase letter, an ASCII lowercase letter, an ASCII digit and a punctuation or symbol character, and must pass compromised-password screening. The value is used exactly as submitted. A policy or screening rejection is part of the generic 422. Unavailable screening returns 503.
- Duplicate verified identity rules must be enforced.
- Financial activity requires separate KYC approval and eligibility checks after contact verification.

## 13.3 Registration Atomicity

Create the internal identity at registration. Eligibility approval triggers creation of the asset profiles and asynchronous provider provisioning under architecture §13.2. Publish deposit addresses only after verification.

---

# 14. AUTHENTICATION AND SESSION APIS

## 14.1 Login

`POST /api/v1/auth/login`

Request:

```json
{
  "identifier": "customer@example.com",
  "password": "user-supplied-secret"
}
```

Response:

Authenticated session or additional verification challenge.

## 14.2 Logout

`POST /api/v1/auth/logout`

## 14.3 Refresh Session

`POST /api/v1/auth/refresh`

## 14.4 Verify Email

`POST /api/v1/auth/verify-email`

Email is the sole MVP contact-verification requirement. Consuming a valid proof atomically records `email_verified_at` and advances an account in its initial contact state to `CONTACT_VERIFIED`. DEYPAY evaluates KYC and financial eligibility separately.

Submit `{"token":"<selector>.<secret>"}` as JSON. The email points to the configured application origin at `/verify-email#<token>`. Opening the link displays a confirmation button. Selecting it submits the token in the request body. The browser removes the fragment from its history entry. A successful submission returns HTTP 200 with `{"data":{}}`. Expired, incorrect, exhausted, superseded and consumed tokens return the same 422 response. A malformed JSON contract returns 400, admission limits return 429 and unavailable verification returns 503. Responses use `Cache-Control: no-store`.

## 14.5 Verify Phone

`POST /api/v1/auth/verify-phone` is reserved for post-MVP implementation. MVP clients collect the phone number at registration and prompt only for email verification.

## 14.6 Resend Verification

`POST /api/v1/auth/resend-verification`

For email verification submit `{"email":"customer@example.com"}`. Registration initiates the first email. A valid resend request returns HTTP 202 with `{"data":{}}` for known, unknown, already-verified and per-address throttled recipients. An eligible resend supersedes the previous link. Each endpoint also has a deployment-wide request limit.

## 14.7 Forgot Password

`POST /api/v1/auth/forgot-password`

Submit `{"email":"customer@example.com"}` as JSON with the configured browser `Origin`. The response is HTTP 202 with `{"data":{}}` for every valid address: known, unknown, unverified, ineligible, within the per-account cooldown or hourly cap, or over the address admission budget. The repository owner approved the recovery policy on 2026-11-25. A reset email goes only to a registered, already verified address whose account is in one of the active authentication release's allowed states. The email links to `/reset-password#<selector>.<secret>` on the configured application origin. The link is single use and expires after 30 minutes by default. A newer request supersedes older links. Each account receives at most one reset email per cooldown period (60 seconds by default) and a capped number per hour (5 by default). A malformed address returns 422 `VALIDATION_ERROR`. Unknown fields, a missing field or a non-JSON body return 400. A missing or foreign `Origin` returns 403. Admission limits return 429 and unavailable recovery returns 503. Responses use `Cache-Control: no-store`. The ingress routes this endpoint to the isolated authentication verifier; the general API returns 503.

## 14.8 Reset Password

`POST /api/v1/auth/reset-password`

Submit `{"token":"<selector>.<secret>","password":"<new password>"}` as JSON with the configured browser `Origin`. The reset page at `/reset-password` removes the token from the address bar and submits it in the body. The new password must satisfy the registration password policy (§13.2) and must not appear, exactly or in lowercase form, in the compromised-password dataset; it is stored only as an Argon2id hash. On success the response is HTTP 200 with `{"data":{}}` and an expired session cookie. Every session of the account is revoked, including the current one, so the customer signs in again with the new password (security SEC-REC-004). The reset is audited.

A malformed, unknown, expired, superseded, already used or exhausted link returns 422 `VALIDATION_ERROR` with `details.reason` `invalid_link`. The fifth wrong secret (by default) revokes the link. A rejected password returns 422 with `details.reason` `password_rejected` and does not spend the link. Unknown fields, missing fields or a non-JSON body return 400. A missing or foreign `Origin` returns 403. Admission limits return 429 and unavailable recovery returns 503. Unavailable compromised-password screening also returns 503 and does not spend the link. Responses use `Cache-Control: no-store`. The ingress routes this endpoint to the isolated authentication verifier; the general API returns 503.

## 14.9 List Sessions

`GET /api/v1/auth/sessions`

## 14.10 Revoke Session

`DELETE /api/v1/auth/sessions/{session_id}`

## 14.10a Account Security (Batch 3, DEC-040)

- **Remember me.** `POST /api/v1/auth/login` accepts an optional boolean `remember`. When the active release sets `remember_seconds` (approved: 30 days), a remembered session gets a persistent cookie and an absolute deadline at the end of that window. After the release's idle period it is accepted again only through `POST /api/v1/auth/refresh`. Without `remember`, sessions end after 15 minutes idle or 8 hours. `GET /api/v1/auth/sessions` adds `remembered`, `device` (a coarse label) and `last_active_at`.
- **Change password.** `POST /api/v1/auth/password` with `{"current_password","new_password"}` and the browser `Origin`. On success, every other session is revoked and the caller's session rotates (new cookie). Errors: 422 `VALIDATION_ERROR` with `details.reason` `current_password_incorrect`, `password_rejected` or `password_unchanged`; 409 `PASSWORD_CHANGED` when the password changed meanwhile (sign in again); 429 after five wrong current passwords in 15 minutes; 401 without a live session.
- **Login activity.** `GET /api/v1/auth/activity` returns the account's own events of the last 90 days, newest first: `{"data":[{"occurred_at","activity","detail","device","is_current"}]}`. `activity` is `sign_in`, `sign_in_failed`, `password_changed`, `password_change_failed`, `password_reset`, `session_ended` or `other`. No address, token or hash is returned.

## 14.10b Transaction PIN (DEC-055)

All four routes are served by Auth, need a live session and, for POST, the browser `Origin`.

- `GET /api/v1/auth/transaction-pin` returns `{"data":{"configured":bool,"locked_until":timestamp|null}}`.
- `POST /api/v1/auth/transaction-pin` with `{"pin"}` to create, or `{"pin","current_pin"}` to change, returns `{"data":{"configured":true}}`. Errors: 422 `VALIDATION_ERROR` (`details.reason` `pin_too_simple` or `pin_unchanged`); 409 `TRANSACTION_PIN_EXISTS` when changing without `current_pin`; the wrong-PIN errors below for a wrong `current_pin`.
- `POST /api/v1/auth/transaction-pin/reset` with `{}` returns 202 `{"data":{"sent":true}}` and emails a 6-digit code. 409 `TRANSACTION_PIN_NOT_SET`; 429 when throttled; 403 when the account cannot receive email; 503 when recovery is off.
- `POST /api/v1/auth/transaction-pin/reset/confirm` with `{"code","pin"}` returns `{"data":{"configured":true}}`. 422 `TRANSACTION_PIN_CODE_INCORRECT`, `TRANSACTION_PIN_CODE_EXPIRED`, or `VALIDATION_ERROR` (`code_invalid`, `pin_too_simple`).
- **Debit confirmation.** `POST /api/v1/withdrawals/authorizations/{challenge_id}/confirm` takes `{"confirm":true,"pin":"dddd"}`. Errors before the confirmation runs: 422 `TRANSACTION_PIN_REQUIRED`; 409 `TRANSACTION_PIN_NOT_SET`; 422 `TRANSACTION_PIN_INCORRECT` with `details.attempts_remaining`; 423 `TRANSACTION_PIN_LOCKED` with `details.locked_until`; 409 `TRANSACTION_PIN_CHANGED`.

## 14.11 Authentication Requirements

- Login attempts must be rate-limited.
- Password reset tokens must be short-lived and single-use.
- Session revocation must be enforced.
- Sensitive authentication events must be audited.

---

# 15. CUSTOMER PROFILE APIS

Every route in this section requires an active customer session and serves only that customer. A customer identifier in a path, query, header or body is never accepted. Missing, expired, logged-out and revoked sessions return 401 `AUTHENTICATION_REQUIRED`. State-changing requests must carry the configured browser `Origin`, or they return 403. JSON responses use `Cache-Control: no-store`. A route returns 503 `SERVICE_UNAVAILABLE` when customer authentication or profile storage is unavailable. The repository owner approved the editable fields, preference defaults, marketing-consent handling and profile-image contract below on 2026-11-25.

## 15.1 Get Current Profile

`GET /api/v1/me`

```json
{
  "data": {
    "id": "9d4a7c10-2a20-4c9e-a987-48b781aa0c55",
    "username": "adaokafor",
    "first_name": "Ada",
    "last_name": "Okafor",
    "email": "ada@example.com",
    "email_verified": true,
    "phone": "+2348012345678",
    "phone_verified": false,
    "country_code": "NG",
    "account_status": "contact_verified",
    "names_editable": true,
    "profile_image": null,
    "created_at": "2026-11-25T10:00:00Z",
    "updated_at": "2026-11-25T10:00:00Z"
  }
}
```

`profile_image` is `null` or the object described in §15.7. The response contains no credential, session, audit, risk or KYC data.

## 15.2 Update Profile

`PATCH /api/v1/me`

Send a JSON object with `first_name`, `last_name` or both. Each value is trimmed and must be 1–100 characters without control, invisible formatting, line-separator or non-space whitespace characters. Names can change while the account status is `contact_verified` or `kyc_required` and no KYC case has moved past draft; afterwards `names_editable` is `false`. A successful update returns the §15.1 profile.

Any other field, including the identifier, email, phone, username, country, account status, KYC or password, returns 400 `VALIDATION_ERROR`. So do `null`, non-string values, an empty object and a non-JSON body. Invalid names return 422 `VALIDATION_ERROR` with `details.fields` listing them. Locked names return 422 `VALIDATION_ERROR` with `details.reason` `names_locked`. Each update is atomic, and concurrent updates never mix fields from two requests. The audit event records which fields changed, not their values.

## 15.3 Get Preferences

`GET /api/v1/me/preferences`

```json
{
  "data": {
    "phone_discoverable": false,
    "email_notifications": true,
    "push_notifications": false,
    "marketing_consent": false,
    "updated_at": null
  }
}
```

These are the defaults before a customer changes anything; `updated_at` is then `null`. The notification flags cover optional notifications only. Security and service messages do not depend on them.

## 15.4 Update Preferences

`PATCH /api/v1/me/preferences`

Send a JSON object with one or more of the four boolean fields. Omitted fields stay unchanged, so concurrent updates to different fields are all kept. Other fields, `null`, non-boolean values and an empty object return 400. Setting `phone_discoverable` to `true` without a verified phone returns 422 `VALIDATION_ERROR` with `details.reason` `phone_unverified` (§16.5), and nothing is changed. `marketing_consent` can be granted or withdrawn; its audit event cites the DEP-LEG-003 consent wording the customer registered under. A successful update returns the §15.3 response.

## 15.5 Get Account Status

`GET /api/v1/me/status`

```json
{"data": {"account_status": "contact_verified"}}
```

The value is the FRS §8.4 account status in lowercase. It is the account lifecycle status. It is neither a KYC decision nor financial authorization, and no profile route can change it.

## 15.6 Profile Requirements

The customer must not be able to modify authoritative KYC fields without the approved verification process.

## 15.7 Profile Image

The customer's own profile image is private. Another customer cannot read, replace or remove it.

`PUT /api/v1/me/profile-image` uploads or replaces the image. Send the raw bytes with `Content-Type` `image/jpeg`, `image/png` or `image/webp`. The bytes must be that format, at most 5 MB (5,242,880 bytes) and at most 4096 pixels on each side. DEYPAY decodes the image within a fixed memory budget, applies its EXIF orientation, flattens transparency onto white, reduces the longest side to at most 512 pixels without enlarging it, and stores a new JPEG of at most 150 KB without any EXIF, GPS, ICC or other source metadata. Only that JPEG is ever stored or served. The response is:

```json
{
  "data": {
    "profile_image": {
      "version": "3f1d2b8e-7c55-4d1e-9a51-1b4c1f0d2e77",
      "content_type": "image/jpeg",
      "width": 512,
      "height": 384,
      "updated_at": "2026-11-25T10:05:00Z"
    }
  }
}
```

A missing or other type, or content that is not the declared type, returns 415. A larger body returns 413. An image that cannot be decoded, exceeds the dimension or memory limits, or cannot meet the size limit returns 422. Errors use `VALIDATION_ERROR` with `details.reason` `unsupported_type`, `too_large`, `undecodable`, `too_many_pixels` or `too_complex`. A body not received within 30 seconds returns 400 `VALIDATION_ERROR` with `details.reason` `incomplete_upload`. Each instance processes a bounded number of uploads at once; when none can start within 5 seconds, the request returns 503 `SERVICE_UNAVAILABLE` with `details.reason` `busy` and can be retried. Each replacement is atomic: a failure leaves the previous image in place, and no superseded image remains.

`GET /api/v1/me/profile-image` returns the JPEG with `ETag` set to the quoted version, `Cache-Control: private, no-cache`, `Vary: Cookie`, `X-Content-Type-Options: nosniff` and `Cross-Origin-Resource-Policy: same-site`. A matching `If-None-Match` returns 304. Without an image it returns 404 `NOT_FOUND`.

`DELETE /api/v1/me/profile-image` removes the image and returns 204, also when no image exists.

Images are stored in PostgreSQL, separate from KYC documents, behind a storage interface that an object-storage adapter can replace once the object-storage service is chosen (architecture §46.4).

---

# 16. USERNAME AND RECIPIENT DISCOVERY APIS

## 16.1 Check Username Availability

`GET /api/v1/usernames/availability?username=exampleuser`

The check is public and advisory; the repository owner approved this policy on 2026-11-25. A username in the §16.7 format returns HTTP 200:

```json
{"data": {"available": true}}
```

`available` is `false` when the username, ignoring letter case and the optional `@`, is reserved or belongs to an active account. The two cases are indistinguishable, and no information about an account is returned. Registration remains the authority, so a later registration can still find the username taken. A username outside the §16.7 format returns 422 `VALIDATION_ERROR` with `details.fields` `["username"]`. A missing, repeated or additional query parameter returns 400. Per-deployment and per-username admission limits return 429, and an unavailable check returns 503. Responses use `Cache-Control: no-store`.

## 16.2 Resolve Recipient

`GET /api/v1/recipients/resolve?username=exampleuser`

## 16.3 Response

```json
{
  "data": {
    "recipient_id": "2c5f2e63-5ec1-4c1f-8a39-507ce66bde31",
    "username": "exampleuser",
    "display_name": "Example User",
    "can_receive": true
  }
}
```

## 16.4 Privacy Requirements

Recipient resolution must not expose:

- Email address.
- Full phone number.
- KYC documents.
- Wallet balance.
- Internal compliance details.

## 16.5 Phone Discovery

Phone-based recipient discovery requires a verified phone, the recipient's discoverability preference and anti-enumeration controls. A phone collected at MVP signup remains ineligible while unverified.

## 16.6 Username Changes

Username changes must follow a controlled policy.

Historical transactions must reference immutable user IDs.

## 16.7 Username Format

A username contains only ASCII letters, digits, underscore and period. It is 3–30 characters long and does not start or end with a period or contain two consecutive periods. A leading `@` is optional and is not part of the username. Uniqueness and reserved-name checks ignore letter case. Registration returns 422 for any other format, and the database refuses new active usernames that do not comply. The repository owner approved this format on 2026-11-25.

## 16.8 Implemented Recipient Resolution (IMP-P7-001/002)

- `GET /api/v1/recipients/resolve?username=<handle>` requires an active customer session. Exactly one `username` parameter is accepted; anything else returns 400.
- A handle outside §16.7 returns 422 `VALIDATION_ERROR` with `details.fields` `["username"]`, before any lookup.
- Matching is exact, ignoring letter case and the optional `@`. There is no partial search or listing.
- An unknown, retired or ineligible username returns 404 `NOT_FOUND`.
- `can_receive` is false for the caller and for anyone who cannot receive now, without a reason. Only `recipient_id`, `username`, `display_name` (profile first and last name) and `can_receive` are returned.
- Every lookup, including one that finds nobody, is charged to the customer's budget in `payments.recipient_lookup_policy`. An exhausted budget returns 429 `RATE_LIMITED`. Without a recorded budget, lookups return 503 with `details.reason` `recipient_lookup_not_enabled`.
- Phone discovery (§16.5) is not implemented; it depends on phone verification (IMP-P3-003, deferred).

---

# 17. KYC AND COMPLIANCE APIS

## 17.1 Get KYC Status

`GET /api/v1/kyc/status`

## 17.2 Start KYC

`POST /api/v1/kyc/start`

## 17.3 Submit KYC Details

`POST /api/v1/kyc/details`

## 17.4 Request Document Upload

`POST /api/v1/kyc/documents/upload-request`

## 17.5 Complete KYC Submission

`POST /api/v1/kyc/submit`

## 17.6 KYC Response

```json
{
  "data": {
    "kyc_case_id": "d6c4e289-3fd0-4b1c-aec8-47ab5d0c6e84",
    "status": "pending_provider",
    "financial_access_enabled": false
  }
}
```

## 17.7 KYC Status Values

- not_started.
- draft.
- submitted.
- pending_provider.
- manual_review.
- approved.
- rejected.
- expired.

## 17.8 KYC Enforcement

Financial endpoints must verify customer eligibility on the backend.

Frontend display restrictions alone are insufficient.

## 17.9 Implemented Contract (Batch 3, DEC-042)

Identity verification uses Didit's hosted flow, so the customer submits details and documents to Didit, not to DEYPAY. §17.3 and §17.4 are therefore not implemented. All routes need an active customer session and serve only that customer.

- `GET /api/v1/kyc/status` returns the §17.6 shape plus `session_url`, `session_expires_at`, `can_start` and `updated_at`.
- `POST /api/v1/kyc/start` queues a verification: 202 when new, 200 when an open one already exists (replay). The hosted `session_url` appears once the worker has created the session.
- `POST /api/v1/kyc/submit` records that the customer came back from Didit and schedules a prompt check. It is never a result.
- Errors: 503 `KYC_UNAVAILABLE` (not enabled), 403 `KYC_NOT_ALLOWED`, 409 `KYC_ALREADY_APPROVED`, 409 `PROFILE_REQUIRED` (legal name missing), 429 `KYC_RATE_LIMITED` (5 starts a day).
- `status` values, which replace the §17.7 list for this implementation: `unavailable`, `not_started`, `in_progress`, `submitted`, `pending_review`, `additional_review`, `approved`, `unsuccessful`, `expired`. Only `approved` sets `financial_access_enabled`.
- Only a decision DEYPAY fetches from Didit changes the account. Contradictory or incomplete results go to `additional_review`, decided by two operators.

---

# 18. WALLET APIS

## 18.1 List Wallets

`GET /api/v1/wallets`

## 18.2 Get Wallet

`GET /api/v1/wallets/{wallet_id}`

## 18.3 Get Wallet Balance

`GET /api/v1/wallets/{wallet_id}/balance`

## 18.4 Example Balance Response

```json
{
  "data": {
    "wallet_id": "42e0fca0-5942-4ef0-974e-ef84594a35ef",
    "asset": "USDT",
    "available": "125.50",
    "reserved": "20.00",
    "total": "145.50"
  }
}
```

## 18.5 Balance Source

Balances must originate from the DEYPAY financial ledger. Customer interfaces display only `available`. The existing `reserved` and `total` response fields serve accounting and compatibility purposes.

Show pending deposits separately. The recognized total in §18.4 equals available plus reserved; pending amounts cannot be spent.

## 18.6 Wallet Status

Wallets may be:

- active.
- restricted.
- provisioning.
- suspended.
- closed.

## 18.7 Balance Security

The API must not accept a customer-supplied balance value as authoritative.

## 18.8 Implemented Contract (IMP-P6-006/009)

**Access and errors**
- Every route in §§18–19 requires an active customer session and serves only that customer; responses use `Cache-Control: no-store`.
- An unknown wallet, another customer's wallet and a malformed identifier all return the same 404 `NOT_FOUND`.
- When the wallet database or ledger is unavailable, the response is 503 `SERVICE_UNAVAILABLE`. No balance is substituted.

**Wallet creation**
- `GET /api/v1/wallets` first creates any missing USDC and USDT wallet, together with its zero-balance ledger accounts. This applies to customers who can hold a session.
- Creation is atomic and idempotent, and there is no customer NGN wallet.

**Wallet object**
- Fields: `id`, `asset`, `asset_name`, `status` (§18.6), `balance`, `restrictions`, `capabilities`, `created_at` and `updated_at`.
- `balance` holds `available`, `reserved` and `total` as exact decimal strings with the asset's accounting precision, or is null while the wallet is being set up.
- `restrictions` lists codes from: `wallet_provisioning`, `wallet_restricted`, `wallet_suspended`, `wallet_closed`, `account_restricted`, `kyc_required`, `asset_unavailable`, `asset_on_hold`, `financial_activity_not_enabled`.
- `capabilities` holds the booleans `deposit` and `send`.

**Wallet status**
- An active wallet is reported `restricted` while its account is restricted or its asset is suspended or on hold.
- `restricted` blocks outbound movement; `suspended` blocks all activity; `closed` is final and stays in history.
- Only an authenticated operator holding `WALLET_STATUS_CONTROL` changes a stored status. There is no customer endpoint for it.

**Other wallet routes**
- `GET /api/v1/wallets/{wallet_id}` adds `networks`: the enabled networks for the wallet's asset. Each includes its token contract and decimals, `deposit.available`, `deposit.address_status` (`active`, `pending`, `not_requested` or `unavailable`), the verified `deposit.address` only when active, and `withdrawal.available`.
- `GET /api/v1/wallets/{wallet_id}/balance` returns `wallet_id`, `asset`, `status`, `available`, `reserved` and `total`.
- Pending deposits are not part of any balance. They are reported separately by the deposit APIs (§§19.6–19.7).

---

# 19. DEPOSIT AND BLOCKCHAIN NETWORK APIS

## 19.1 List Supported Networks

`GET /api/v1/networks`

## 19.2 List Supported Asset Networks

`GET /api/v1/assets/{asset}/networks`

## 19.3 Get Deposit Address

`GET /api/v1/wallets/{wallet_id}/deposit-addresses?network=base`

## 19.4 Provision Deposit Address

`POST /api/v1/wallets/{wallet_id}/deposit-addresses`

Request:

```json
{
  "network": "base"
}
```

## 19.5 Response

```json
{
  "data": {
    "asset": "USDC",
    "network": "base",
    "address": "0x1234567890abcdef1234567890abcdef12345678",
    "memo": null,
    "status": "active"
  }
}
```

The address is illustrative.

### Implemented behaviour (IMP-P6-007/008)

**Supported networks**
- `GET /api/v1/networks` lists only enabled networks, each with its enabled asset contracts.
- `GET /api/v1/assets/{asset}/networks` does the same for one asset. Any asset other than USDC or USDT returns 422 `UNSUPPORTED_ASSET`.
- Nothing is presented as supported until the database administrator enables the network and a verified token contract.

**Reading a deposit address**
- `GET .../deposit-addresses` takes exactly one `network` query parameter and returns `address` and `memo` only for a verified, active address the wallet may receive on. Otherwise they are null, and `status` says why.

**Requesting a deposit address**
- `POST .../deposit-addresses` accepts exactly `{"network": "<code>"}` and needs the browser `Origin`.
- It returns:
  - the active address (200);
  - or a pending provisioning request (202), reusing an open one;
  - or one of these errors:
    - 422 `UNSUPPORTED_NETWORK`;
    - 403 `ACCOUNT_RESTRICTED` or `KYC_REQUIRED`;
    - 503 `SERVICE_UNAVAILABLE` with `details.reason` `deposits_not_enabled` (the asset's crediting is not activated);
    - 503 `PROVIDER_UNAVAILABLE` (no approved provider capability).
- The request never contacts a provider. A provider-integration worker submits it once, resolves an unknown outcome only by lookup with the same provider, and shows an assigned address only after verifying it.

## 19.6 Deposit History

`GET /api/v1/deposits`

## 19.7 Deposit Details

`GET /api/v1/deposits/{deposit_id}`

### Implemented behaviour (IMP-P9-008)

**Access**
- Both routes require an active customer session and serve only that customer; responses use `Cache-Control: no-store`.
- An unknown deposit, another customer's deposit and a malformed identifier all return the same 404 `TRANSACTION_NOT_FOUND`.
- 503 `SERVICE_UNAVAILABLE` when the deposit records cannot be read; no history is substituted.

**History**
- `GET /api/v1/deposits` lists the customer's deposits, newest first by detection time. Pages: `limit` 1–100 (default 20) and `cursor`, the last `id` of the previous page, each at most once. Any other parameter, or a cursor that is not one of the customer's deposits, returns 400 `VALIDATION_ERROR`. `meta.next_cursor` is null on the last page.

**Deposit object** (history items and `GET /api/v1/deposits/{deposit_id}`)
- `id`, `reference` (`DP-` plus 16 characters), `type` (`deposit`).
- `status`: the §38.3 public status (`pending`, `completed`, `under_review`, `failed` or `reversed`).
- `stage`: `detected`, `confirming`, `checking` (final on chain, awaiting DEYPAY's checks), `credited`, `under_review`, `failed` or `reversed`. Review and screening reasons are never returned, and a screening rejection is reported as `failed`.
- `asset`, `amount` (an exact decimal string at the asset's accounting precision, or null while an amount that is not exactly representable is under review).
- `network`, `network_name`, `chain_family` (`evm` or `solana`), `transaction_hash`, `address` (the DEYPAY address that received it) and `memo`.
- `confirmations` and `required_confirmations` (null when not known or not configured).
- `detected_at`, `credited_at` (null until credited) and `updated_at`.

**What a deposit is**
- A deposit exists only after an authenticated observation of a transfer to one of the customer's DEYPAY addresses. Customers cannot create, report or confirm deposits, and no customer-supplied transaction hash is accepted.
- Only a `credited` deposit is part of a balance. Pending, held, failed and reversed deposits never are; balances come only from §18.

## 19.8 Deposit Rules

- Only supported networks may be used.
- Deposit address ownership must be verified.
- Deposits must satisfy required confirmations.
- Duplicate blockchain events must not create duplicate credits.
- Unsupported deposits require an exception process.

## 19.9 Wallet Setup Progress (automatic onboarding) — pending owner review

◆ `GET /api/v1/wallets/setup` is session-protected and read-only. It creates any missing wallet profiles, as `GET /api/v1/wallets` does, and returns:

```json
{ "data": { "stage": "addresses", "required_routes": 4, "ready_routes": 2, "addresses_visible": false, "retry_at": null } }
```

- **`stage`:**
  - `unavailable`: nothing to set up now, because the email is unverified, the account is restricted, or no route is configured;
  - `account`: the wallets are being created;
  - `wallet`: no address is verified yet;
  - `addresses`: some addresses are verified;
  - `retrying`: a failed route will be retried automatically at `retry_at`;
  - `attention`: a permanent custody/provider decision or exhausted retries requires support;
  - `ready`: every route has a verified, persisted address.
- **Derivation.** Every value comes from persisted provisioning state, never from elapsed time.
- **`addresses_visible`.** True only when the deposit gate allows the customer to see addresses (KYC approved, deposits enabled, credit activation).
- **No request route.** Addresses are provisioned by the custody signer's sweep; there is no customer request route for automatic onboarding. `POST /api/v1/wallets/{id}/deposit-addresses` remains, behind the full deposit gate, and the web app no longer uses it.
---

# 20. INTERNAL TRANSFER APIS

## 20.1 Create Transfer

`POST /api/v1/transfers/internal`

## 20.2 Request

```json
{
  "recipient_id": "2c5f2e63-5ec1-4c1f-8a39-507ce66bde31",
  "authorization_token": "short-lived-authorization-proof",
  "asset": "USDT",
  "amount": "25.00",
  "description": "Payment"
}
```

Required header:

`Idempotency-Key`

## 20.3 Response

```json
{
  "data": {
    "transaction_id": "3f7cf7a9-1f2d-4d6b-a830-8cf41a1e9ad4",
    "type": "internal_transfer",
    "status": "completed",
    "asset": "USDT",
    "amount": "25.00"
  }
}
```

## 20.4 Transfer Rules

- Sender must be authenticated.
- Sender must satisfy KYC requirements.
- Recipient must be eligible.
- Sender and recipient must differ.
- Available balance must be sufficient.
- Transfer must satisfy limits.
- Ledger debit and credit must be atomic.
- Duplicate requests must not duplicate transfers.

## 20.5 Fees

The initial internal transfer fee is configurable.

The proposed MVP default is zero, subject to commercial approval.

## 20.6 Authorization

1. Resolve the username to the immutable recipient ID (§16), or obtain a server quote bound to the verified destination. POST /api/v1/transaction-authorizations with the operation type and quote ID or the immutable transfer terms. The authenticated server returns a challenge ID, normalized display terms, expiry and required verification method.
2. Display those terms. POST /api/v1/transaction-authorizations/{challenge_id}/confirm with explicit customer confirmation and the required step-up response, if applicable. Verify the same session, terms and expiry, complete the challenge once and return a short-lived, single-use authorization_token.
3. Submit the proof with the financial request and Idempotency-Key. For the authenticated customer and operation, return the stored acceptance on identical replay; conflicting content returns HTTP 409. For a new request, verify the bound details from SEC-TXN-002, reject expired, used or mismatched proofs, and consume the proof atomically with acceptance. This contract also applies to withdrawals, FX, funding orders and bank payments.

## 20.7 Implemented Contract (IMP-P7-003–008)

**Authorization**
- `POST /api/v1/transaction-authorizations` takes `operation_type` `internal_transfer`, `recipient_id`, `asset` (`USDC` or `USDT`), `amount` (a decimal string with at most the asset's 6 places) and an optional `description` of up to 140 characters.
- It validates the terms, eligibility and activation, then returns 201 with:
  - `challenge_id`, `expires_at` (5 minutes) and `verification_method` `confirmation`;
  - `terms`: the recipient's `id`, `username` and `display_name`, plus `asset`, `amount`, `fee`, `total` and `description`.
- The challenge is bound to the customer, the session, the operation type, the asset, the amount in accounting units, the recipient ID, the fee and the description.
- A new challenge revokes the session's earlier open one.

**Confirmation**
- `POST /api/v1/transaction-authorizations/{challenge_id}/confirm` takes exactly `{"confirm": true}` in the same session before expiry.
- It returns the single-use `authorization_token` once, with its `expires_at` (up to 2 minutes, bounded by the session expiry). Only the token's SHA-256 digest is stored.
- An unknown, foreign, expired, revoked or already-confirmed challenge returns 403 `AUTHORIZATION_INVALID`.

**Transfer**
- `POST /api/v1/transfers/internal` requires exactly one `Idempotency-Key` header of 8–128 characters from `A–Z a–z 0–9 _ . : -`, and the §20.2 body.
- On success it returns 201 with `transaction_id`, `reference`, `type`, `status` `completed`, `asset`, `amount`, `fee`, `description`, `recipient`, `created_at` and `completed_at`.
- An identical repeat returns the same body with `Idempotency-Replayed: true`. Different content under the same key returns 409 `IDEMPOTENCY_CONFLICT`.
- The token must come from the same customer and session, be unexpired and unused, and match the exact terms. Otherwise the response is 403 `AUTHORIZATION_INVALID`.
- One database transaction validates, consumes the token, posts the balanced journal and completes the transfer. A refusal records nothing and leaves the token unused.

**Errors**
- 422: `VALIDATION_ERROR`, `INVALID_AMOUNT`, `UNSUPPORTED_ASSET`, `RECIPIENT_NOT_FOUND`, `RECIPIENT_UNAVAILABLE`, `SELF_TRANSFER_NOT_PERMITTED`, `ASSET_UNAVAILABLE`, `INSUFFICIENT_FUNDS`, `TRANSACTION_LIMIT_EXCEEDED` (the activated per-operation ceiling).
- 403: `KYC_REQUIRED`, `ACCOUNT_RESTRICTED`.
- 503 with `details.reason` `transfers_not_enabled` while no approved policy or activation exists. Other 503 responses mean the transfer should be retried with the same key.

**Fees**
- The fee is zero (§20.5; DEC-010 is open).

---

# 21. EXTERNAL STABLECOIN WITHDRAWAL APIS

## 21.1 Get Withdrawal Quote

`POST /api/v1/withdrawals/quotes`

Request:

```json
{
  "asset": "USDT",
  "network": "ethereum",
  "destination_address": "0x1234567890abcdef1234567890abcdef12345678",
  "amount": "50.00"
}
```

## 21.2 Quote Response

```json
{
  "data": {
    "quote_id": "a52d0d0e-711c-45bd-a540-43d820d410db",
    "asset": "USDT",
    "amount": "50.00",
    "fee": "2.00",
    "total_debit": "52.00",
    "expires_at": "2026-11-18T12:35:00Z"
  }
}
```

Values are illustrative.

## 21.3 Execute Withdrawal

`POST /api/v1/withdrawals`

Request:

```json
{
  "quote_id": "a52d0d0e-711c-45bd-a540-43d820d410db",
  "authorization_token": "short-lived-authorization-proof"
}
```

Required header:

`Idempotency-Key`

## 21.4 Withdrawal Response

HTTP 202.

```json
{
  "data": {
    "transaction_id": "65dfbb35-9401-4b24-99f2-f3c285a20c14",
    "status": "processing"
  }
}
```

## 21.5 Withdrawal Requirements

For §21.2, reserve the full 52.00 USDT total debit once on acceptance. Consume the reserve on verified settlement or release the eligible amount on definitive non-execution as specified in 05-LEDGER-ACCOUNTING.md §15.

- Quote must be valid.
- Destination must be validated.
- Customer must authorize the operation.
- Funds must be reserved.
- Provider execution must be idempotent where supported.
- Unknown provider outcomes must remain reconcilable.
- Settlement status must be updated from verified evidence.

## 21.6 Implemented Contract (IMP-P10-001–008) — pending owner review

Branch `feat/deypay-complete-wallet-onswitch`. These routes follow §20.7's authorization pattern and the §19.6–19.7 deposit conventions. Every route is session-protected and `Cache-Control: no-store`. Amounts are exact decimal strings at the asset's accounting precision (6 places). **Contract decisions for owner review** are marked ◆.

**Quote.** `POST /api/v1/withdrawals/quotes` takes exactly `asset`, `network`, `destination_address` and `amount` (§21.1).

- The address is canonicalized for the network's chain family. Token contracts and DEYPAY-owned addresses are refused.
- It returns 201 with:
  - `quote_id` and `challenge_id`;
  - `operation_type` `withdrawal`, `verification_method` `confirmation`, and `expires_at` (5 minutes);
  - `terms`: `asset`, `network`, `network_name`, `chain_family`, `destination_address`, `amount`, `network_fee`, `service_fee`, `total`, `receive` and `available`.
- ◆ The quote carries its confirmation challenge, so one call replaces §20's separate authorization request. ◆ The §21.2 `fee` and `total_debit` are split into `network_fee` and `service_fee`, and named `total`. `receive` equals `amount`, because fees are charged on top.

**Confirmation.** ◆ `POST /api/v1/withdrawals/authorizations/{challenge_id}/confirm` takes exactly `{"confirm": true, "pin": "dddd"}` in the same session (§14.10b, DEC-055). It returns the single-use `authorization_token` once, with `expires_at` (2 minutes). An unknown, foreign or expired challenge returns 403 `AUTHORIZATION_INVALID`.

**Execute.** `POST /api/v1/withdrawals` (§21.3) needs exactly one `Idempotency-Key` header and the body `quote_id` and `authorization_token`.

- It returns 202 with the withdrawal: funds are reserved and execution follows asynchronously.
- An identical repeat returns the same withdrawal with `Idempotency-Replayed: true`. Different content under the same key returns 409 `IDEMPOTENCY_CONFLICT`.

**Withdrawal object.**

- Fields: `id`, `reference`, `type` `withdrawal`, `stage`, `asset`, `network`, `network_name`, `chain_family`, `destination_address`, `amount`, `network_fee`, `service_fee`, `total`, `transaction_hash`, `explorer_url`, `failure_code` (`NOT_EXECUTED`, `CANCELLED` or null), `cancellable`, `created_at`, `submitted_at`, `completed_at` and `updated_at`.
- ◆ `stage` is one of `pending`, `processing`, `under_review`, `completed`, `failed` or `cancelled`. It replaces §21.4's `status`, so no internal state (reconciliation, review reason) is exposed.
- ◆ `id` is the withdrawal's identifier, used by the detail and cancel routes.

**History and cancellation.**

- ◆ `GET /api/v1/withdrawals` (`limit` 1–100 and `cursor`; `meta.next_cursor`) and `GET /api/v1/withdrawals/{id}` return only the caller's withdrawals. Anything else returns 404 `TRANSACTION_NOT_FOUND`.
- ◆ `POST /api/v1/withdrawals/{id}/cancel` works only while `cancellable` (reserved and never submitted) and releases the full reservation. Repeating it returns the cancelled withdrawal; the reservation is released only once. Otherwise it returns 409 `NOT_CANCELLABLE`.

**Errors.**

| Status | Codes |
|---|---|
| 400 | `VALIDATION_ERROR` |
| 422 | `INVALID_AMOUNT`, `UNSUPPORTED_NETWORK`, `INVALID_ADDRESS`, `INTERNAL_ADDRESS`, `LIMIT_EXCEEDED`, `BELOW_MINIMUM`, `INSUFFICIENT_FUNDS` |
| 403 | `WITHDRAWALS_NOT_ENABLED`, `KYC_REQUIRED`, `ACCOUNT_RESTRICTED`, `AUTHORIZATION_INVALID` |
| 409 | `IDEMPOTENCY_CONFLICT`, `QUOTE_EXPIRED`, `NOT_CANCELLABLE`, `WALLET_NOT_READY` |
| 503 | `WITHDRAWALS_NOT_CONFIGURED` (no approved fees or limits), `NETWORK_FEE_UNAVAILABLE`, `TRY_AGAIN`, `SERVICE_UNAVAILABLE` |

**Requirements (§21.5) as implemented.**

- The total is reserved once at acceptance.
- Provider execution happens exactly once. An unknown outcome is reconciled, never resent.
- Settlement consumes the reservation only on final chain evidence.
- Release happens only on definitive non-execution or a dual-controlled resolution.

See [WALLET-OPERATIONS.md](engineering/WALLET-OPERATIONS.md).

## 21.7 Provider-backed internal transfers and custody status (DEC-028) — pending owner review

Branch `feat/deypay-production-wallet-completion`. A transfer to another DEYPAY customer moves the funds on chain between the two customers' custodial wallets. It uses the §21.6 confirmation, execution, history and cancellation routes. It replaces the ledger-only `POST /api/v1/transfers` for new transfers in the web app.

**Quote.** `POST /api/v1/transfers/internal/quotes` takes exactly:

- `recipient_id`, from `/api/v1/recipients/resolve`;
- `asset`;
- `amount`;
- optionally `network`; when omitted, DEYPAY chooses the cheapest eligible route.

It returns 201 with:

- `quote_id`, `challenge_id`, `expires_at` (5 minutes) and `verification_method` `confirmation`;
- `operation_type` `internal_transfer`;
- `terms`: `asset`, `network`, `network_name`, `chain_family`, `recipient_username`, `amount`, `network_fee`, `service_fee`, `total`, `receive` and `available`.

The recipient's address is not returned. Confirm with `POST /api/v1/withdrawals/authorizations/{challenge_id}/confirm`, then submit with `POST /api/v1/withdrawals`.

**Withdrawal object.** It gains these fields:

- `type`: `withdrawal` or `internal_transfer`;
- `recipient_username`: the recipient's username for an internal transfer, otherwise null.

**Crediting.** The recipient is credited only through the deposit pipeline, on final, screened chain evidence. Their activity shows an `internal_receipt`.

**Custody status.** `GET /api/v1/wallets/custody-status` returns `data`, a list of entries, each with:

- `asset` and `network`;
- `observed_at`: the latest chain observation of the custodial balance, or null;
- `synchronized`: whether that observation is less than 30 minutes old;
- `under_review`: whether an open custody shortfall holds spending of the asset.

Balances are never returned by this route.

**Activity types.** `deposit`, `internal_receipt`, `withdrawal`, `internal_transfer`, `incoming_transfer` and `ledger_transfer` (ledger-only transfers made before DEC-028).

**Additional errors**, for both quote routes and for execution:

| Status | Code | Meaning |
|---|---|---|
| 422 | `SELF_TRANSFER_NOT_PERMITTED` | The recipient is the sender. |
| 422 | `RECIPIENT_UNAVAILABLE` | The recipient has no eligible custodial address on any route. |
| 422 | `INSUFFICIENT_FUNDS` | No single network holds enough custodial funds for the amount and fees. |
| 409 | `BALANCE_UNDER_REVIEW` | A custody shortfall is open for the asset. |
| 503 | `BALANCES_SYNCING` | The custodial balance has not been observed on chain recently. |

---

# 22. FX QUOTE AND CONVERSION APIS

## 22.1 Create FX Quote

`POST /api/v1/fx/quotes`

Request:

```json
{
  "source_asset": "USDC",
  "destination_asset": "USDT",
  "source_amount": "100.00"
}
```

## 22.2 Quote Response

```json
{
  "data": {
    "quote_id": "bd90b7e2-b2b9-438e-a1cf-bc87912bb0e9",
    "source_asset": "USDC",
    "destination_asset": "USDT",
    "source_amount": "100.00",
    "destination_amount": "99.50",
    "rate": "0.995",
    "fee": "0.00",
    "expires_at": "2026-11-18T12:35:00Z"
  }
}
```

## 22.3 Execute Conversion

`POST /api/v1/fx/conversions`

Request:

```json
{
  "quote_id": "bd90b7e2-b2b9-438e-a1cf-bc87912bb0e9",
  "authorization_token": "short-lived-authorization-proof"
}
```

## 22.4 Conversion Requirements

- Quote must be valid.
- Customer must have sufficient balance.
- Conversion must use the accepted quote.
- Settlement must be tracked.
- Accounting must balance independently by asset.
- Fees and provider execution must be reconciled.

---

# 23. NGN ON-RAMP APIS

## 23.1 Create Funding Quote

`POST /api/v1/onramp/quotes`

Request:

```json
{
  "source_currency": "NGN",
  "destination_asset": "USDT",
  "source_amount": "150000.00"
}
```

## 23.2 Quote Response

```json
{
  "data": {
    "quote_id": "d54ec1c5-faf1-45e7-b7c0-9b4d3bb42e9c",
    "source_currency": "NGN",
    "destination_asset": "USDT",
    "source_amount": "150000.00",
    "destination_amount": "100.00",
    "expires_at": "2026-11-18T12:35:00Z"
  }
}
```

Illustrative values only.

## 23.3 Create Funding Order

`POST /api/v1/onramp/orders`

Accept the customer’s quote_id, authorization_token and Idempotency-Key. Return HTTP 201 with order_id, transaction_id, expected NGN amount, destination asset, verified funding instructions, expiry and status. Enforce quote ownership and one execution. Track collection and delivery separately under database §15.3.

## 23.4 Get Funding Order

`GET /api/v1/onramp/orders/{order_id}`

Only the owning customer may retrieve the order, its instructions, status and credited transaction reference. Expired or mismatched collections enter investigation before any credit.

## 23.5 On-Ramp Requirements

- Customer must satisfy KYC requirements.
- Funding instructions must originate from an approved provider.
- Payment confirmation must be verified.
- Stablecoin delivery must be confirmed.
- Customer credit must be idempotent.
- NGN must not automatically become a customer stored-value balance.

## 23.6 Provider Dependency

Production enablement requires confirmed NGN collection and stablecoin delivery capability.

---

# 24. NIGERIAN BANK DIRECTORY AND VERIFICATION APIS

## 24.1 List Banks

`GET /api/v1/banks?country=NG`

## 24.2 Verify Bank Account

`POST /api/v1/banks/resolve-account`

Request:

```json
{
  "bank_code": "BANK_CODE",
  "account_number": "0123456789"
}
```

## 24.3 Response

```json
{
  "data": {
    "bank_code": "BANK_CODE",
    "account_number_masked": "******6789",
    "account_name": "Example Business",
    "verification_status": "verified"
  }
}
```

## 24.4 Requirements

- Bank directory must come from an approved source.
- Account-name verification must use trusted infrastructure.
- Responses must minimize sensitive data.
- Requests must be rate-limited.
- Verification results must not be treated as permanent.

---

# 25. BENEFICIARY MANAGEMENT APIS

## 25.1 List Beneficiaries

`GET /api/v1/beneficiaries`

## 25.2 Create Beneficiary

`POST /api/v1/beneficiaries`

Accept a type and private display_label. For an internal recipient, store the resolved recipient_id. For a bank recipient, store the verified bank destination under the authenticated owner. Return the beneficiary ID and masked display data.

## 25.3 Get Beneficiary

`GET /api/v1/beneficiaries/{beneficiary_id}`

`PATCH /api/v1/beneficiaries/{beneficiary_id}` accepts display_label only and returns the renamed beneficiary. Enforce owner access for both types.

## 25.4 Delete Beneficiary

`DELETE /api/v1/beneficiaries/{beneficiary_id}`

## 25.5 Beneficiary Rules

- Customer must own the beneficiary.
- Bank account information must be protected.
- Beneficiary creation may require verification.
- High-risk beneficiary changes may require step-up authentication.

---

# 26. OWN-BANK WITHDRAWAL APIS

## 26.1 Create Withdrawal Quote

`POST /api/v1/offramp/quotes`

Request:

```json
{
  "source_asset": "USDT",
  "destination_currency": "NGN",
  "beneficiary_id": "7a7f91ad-3f3c-41a6-84f4-4c0c1c31d9c4",
  "receive_amount": "30000.00"
}
```

## 26.2 Execute Withdrawal

`POST /api/v1/offramp/withdrawals`

Accept quote_id, authorization_token and Idempotency-Key. Return HTTP 202 with withdrawal_id, transaction_id and public status. Verify ownership of the actual destination bank account under the approved route as well as ownership of the saved record.

## 26.3 Get Withdrawal

`GET /api/v1/offramp/withdrawals/{withdrawal_id}`

## 26.4 Requirements

- Beneficiary must belong to the customer.
- Bank ownership must be verified according to policy.
- Quote must be accepted.
- Stablecoins must be reserved.
- Conversion and payout must be tracked separately.
- Payout completion must be verified.

---

# 27. PAY ANYONE APIS

## 27.1 Purpose

Pay Anyone enables DEYPAY customers to send NGN to supported Nigerian bank accounts using stablecoin balances.

Recipients do not need DEYPAY accounts.

## 27.2 Create Bank Payment Quote

`POST /api/v1/payments/bank/quotes`

Request:

```json
{
  "funding_asset": "USDT",
  "bank_code": "BANK_CODE",
  "account_number": "0123456789",
  "receive_amount": "30000.00"
}
```

## 27.3 Quote Response

```json
{
  "data": {
    "quote_id": "c965f1bd-f95a-45b4-9819-5d87a929d69e",
    "recipient_name": "Example Grocery Store",
    "recipient_bank": "Example Bank",
    "receive_currency": "NGN",
    "receive_amount": "30000.00",
    "funding_asset": "USDT",
    "funding_amount": "20.00",
    "fee": "0.00",
    "total_debit": "20.00",
    "expires_at": "2026-11-18T12:35:00Z"
  }
}
```

All values are illustrative.

For bank quotes in §§26–27, accept exactly one amount: receive_amount in NGN or source_amount in the selected funding asset. The server calculates the other side, applicable fees and total debit. Display the verified destination and quote before authorization.

## 27.4 Execute Bank Payment

`POST /api/v1/payments/bank`

Request:

```json
{
  "quote_id": "c965f1bd-f95a-45b4-9819-5d87a929d69e",
  "authorization_token": "short-lived-authorization-proof"
}
```

Required header:

`Idempotency-Key`

## 27.5 Response

HTTP 202.

```json
{
  "data": {
    "transaction_id": "de9fdac9-1c85-45fd-9e2d-0bd16bdc9d72",
    "status": "processing",
    "receive_amount": "30000.00",
    "receive_currency": "NGN"
  }
}
```

## 27.6 Pay Anyone Requirements

- Customer must be KYC-approved.
- Recipient account must be verified.
- Quote must be valid.
- Funding asset must be supported.
- Customer must authorize.
- Funds must be reserved.
- Conversion must be tracked.
- Bank payout must be executed through an approved provider.
- Completion must be verified.
- Unknown outcomes must remain reconcilable.
- Duplicate execution must be prevented.

## 27.7 Regulatory Dependency

Third-party bank payments must not be enabled in production until the applicable legal permissions, partner responsibilities and payout arrangements are confirmed.

---

## 27.8 Implemented Contract (Batch 2, DEC-030) — pending owner review

This subsection records the routes §§22–27 describe, as built. Where it differs from the sections above, it governs the implementation; the differences are listed in [DECISIONS.md](engineering/DECISIONS.md) (DEC-030).

**Shared rules**
- **Session.** Every route needs a customer session (the session guard) and closes with `503 SERVICE_UNAVAILABLE` when customer authentication is disabled.
- **Amounts.** Exact decimal strings: NGN takes 2 decimals; USDC and USDT take 6.
- **Quote routes** return `201` with:

  ```json
  {"data": {
    "quote_id", "challenge_id", "operation_type", "expires_at", "verification_method",
    "terms": {
      "source": {"currency", "network", "amount"},
      "destination": {"currency", "network", "amount"},
      "exact_output", "rate",
      "fee": {"rate_bps", "amount", "currency", "included", "estimated"},
      "provider_fee", "execution_cost", "total_debit",
      "provider_limits": {"min_usd", "max_usd"} | null,
      "settlement_estimate": string | null,
      "beneficiary": {"id", "bank_code", "bank_name", "account_number_masked", "account_name"} | null
    }
  }}
  ```

  - `fee` (DEC-058): the DEYPAY fee is always inside the quoted amounts (`included: true`); it is never added to `total_debit` again. `estimated: true` means the provider's quote did not state the fee (OnSwitch fiat quotes requested with a fee price it into the rate and amounts but return no fee field; swap quotes cannot carry one), so `amount` is the policy's expectation. The provider's initiation record must then state the actual fee, in the expected asset, to DEYPAY's verified recipient and within the authorized ceiling (2 % over the estimate plus one minor unit) before anything is funded or any payment instructions are shown; otherwise the order is cancelled unfunded with `failure_code` `PROVIDER_FEE_UNDISCLOSED`, `PROVIDER_FEE_NOT_APPLIED`, `PROVIDER_FEE_EXCEEDS_AUTHORIZED`, `PROVIDER_FEE_ASSET_MISMATCH` or `PROVIDER_FEE_RECIPIENT_MISMATCH`.
  - Conversion (DEC-058): when the conversion policy charges a fee, the swap is quoted without it and DEYPAY lowers the receivable amount (or, for an exact output, raises the amount to pay) by the fee at its ceiling. The fee travels on the swap initiation as OnSwitch's native developer fee; an initiation that would deliver less than the quoted receivable amount is cancelled unfunded (`PROVIDER_TERMS_CHANGED`). No separate on-chain transfer collects the fee.
  - `provider_limits` (DEC-058): the payment partner's per-payment band in USD for the corridor, as it last stated it (USDC and USDT count at one dollar), and `settlement_estimate` its stated settlement time (for example `"30-120 seconds"`). Both are `null` when no band was confirmed in the last two hours, and for conversions.

  - `operation_type` is one of `conversion`, `onramp`, `offramp` or `bank_payment`.
  - `verification_method` is `confirmation`, or `none` for an on-ramp.
  - `execution_cost` is the most the funding transfer's network cost can be; the actual cost is charged (DEC-031).
  - The quote also carries `server_time` (RFC 3339, UTC) so a client counts down to `expires_at` on the server's clock, not the device's (DEC-057).
  - If the provider has not answered within about 12 s, the route returns `504 PROVIDER_TIMEOUT`. The waiting request is kept: repeating the same request within its life shares it instead of asking the provider again (DEC-057).
  - Admission (DEC-057), checked atomically per customer: while the provider has asked DEYPAY to wait, new quotes are refused for every customer (`429 RATE_LIMITED` with the remaining seconds); then the existing 20 quotes a minute per customer, at most 3 unanswered quotes per customer (a 4th returns `429 RATE_LIMITED`), and at most 200 unanswered across all customers (`503 TRY_AGAIN`). An identical unanswered request with more than 15 s left is reused before any limit is applied. These are DEYPAY's limits; the provider's own are not published.
  - Each refusal names its cause; none is reported as another:
    - `429 RATE_LIMITED`, `Retry-After`: the customer's limit (10 s), or the provider limited DEYPAY's requests (the provider's own delay, 1–3,600 s; 10 s when it gave none).
    - `503 TRY_AGAIN`, `Retry-After: 3`: DEYPAY's shared queue is full.
    - `503 QUOTE_QUEUE_DELAYED`, `Retry-After: 3`: the request expired before DEYPAY's worker reached it; the provider was never asked.
    - `503 PROVIDER_NOT_PERMITTED`: the provider refused DEYPAY's credentials, or its plan does not include the capability. Not retried automatically; an operator must act.
    - `503 PROVIDER_UNAVAILABLE`: the provider failed or could not be reached.
    - `502 QUOTE_REJECTED`: the provider answered, but the answer did not match the request or DEYPAY's fee and was not used.
    - `504 PROVIDER_TIMEOUT`: no answer in time, or the provider was asked and the request expired before it answered.
    - `503 RATE_UNAVAILABLE`, `Retry-After: 60` (DEC-058): the provider has no rate for this route right now (its 404 "No onramp rate found", observed in production on 2026-12-16). Retried at most once automatically.
    - `422 BELOW_PROVIDER_MINIMUM` / `422 ABOVE_PROVIDER_MAXIMUM` (DEC-058): the amount is outside the provider's current band; `details.limit_usd` is the bound as plain decimal text, or `null`. Checked before the provider is asked when the stablecoin side was entered, and on the provider's answer otherwise. DEYPAY's own limits (`LIMIT_EXCEEDED`) apply as well, so the stricter limit wins.
- **Confirmation.** A quote with a `challenge_id` is confirmed through `POST /api/v1/withdrawals/authorizations/{challenge_id}/confirm` (Auth), which returns `authorization_token`.
- **Submission routes.**
  - Required: header `Idempotency-Key` (8–128 of `A–Z a–z 0–9 _ . : -`).
  - Body: `quote_id` and, except for an on-ramp, `authorization_token`.
  - They return `202`, or `201` for an on-ramp. A repeat returns the original order with `Idempotency-Replayed: true`.
- **Order object.**

  ```json
  {"data": {
    "id", "reference", "type", "status", "source", "destination", "delivered_amount", "rate",
    "fee", "execution_cost", "actual_execution_cost", "total_debit",
    "beneficiary": {"bank_code", "bank_name", "account_number_masked", "account_name"} | null,
    "payment_instructions", "instructions_expire_at", "transaction_hash", "explorer_url",
    "credited", "failure_code", "created_at", "completed_at", "updated_at",
    "provider_status", "settlement_status",
    "refund": {"status", "expected_amount", "credited_amount"} | null
  }}
  ```

  - `status` is one of `pending`, `awaiting_payment`, `processing`, `finalizing`, `under_review`, `completed`, `failed`, `cancelled` or `expired` (DEC-035).
  - `finalizing`: the provider reports an on-ramp or conversion complete, but the deposit pipeline has not yet credited the delivery. Such an order becomes `completed` only after that credit.
  - `provider_status` is the provider's own status in lower case (for example `completed`, `failed` or `reversed`), or `null`. It is never DEYPAY's settlement.
  - `settlement_status` applies to on-ramp and conversion orders the provider has completed:
    - `awaiting_credit`;
    - `delayed` (not credited after 24 hours);
    - `credited`.
    It is `null` otherwise.
  - `refund` applies when the order failed or was reversed after DEYPAY funded it.
    - `status` is one of `expected`, `detected`, `verifying`, `credited`, `partial`, `resolved` or `under_investigation` (overdue or mismatched).
    - The amounts are exact decimal strings in the source asset. `credited_amount` counts only what the deposit pipeline has credited.
    - A failed, cancelled or expired spending order that was never funded has `refund: {"status": "not_required", ...}`, with both amounts `null`.
  - `payment_instructions` appears only while an on-ramp is `awaiting_payment`.
  - `credited` applies to on-ramp and conversion output; that output is credited by the deposit pipeline only.
  - `total_debit` becomes the actual amount taken once funding completes.
- **Detail routes** answer only for an order of their own kind; anything else is `404 TRANSACTION_NOT_FOUND`.
- **Refusals.**

  | Status | Codes |
  |---|---|
  | 422 | `VALIDATION_ERROR`, `INVALID_AMOUNT`, `UNSUPPORTED_ASSET`, `BENEFICIARY_INVALID`, `QUOTE_UNAVAILABLE`, `ACCOUNT_NOT_VERIFIED`, `LIMIT_EXCEEDED`, `INSUFFICIENT_FUNDS`, `BELOW_PROVIDER_MINIMUM`, `ABOVE_PROVIDER_MAXIMUM` (with `details.limit_usd`) |
  | 403 | `SERVICE_NOT_ENABLED`, `KYC_REQUIRED`, `ACCOUNT_RESTRICTED`, `AUTHORIZATION_INVALID` |
  | 409 | `QUOTE_EXPIRED`, `IDEMPOTENCY_CONFLICT`, `WALLET_NOT_READY`, `BALANCE_UNDER_REVIEW` |
  | 429 | `RATE_LIMITED` (with `Retry-After`) |
  | 502 | `QUOTE_REJECTED` |
  | 503 | `SERVICE_NOT_CONFIGURED`, `SERVICE_UNAVAILABLE` (also returned when the company revenue recipient is not verified), `PROVIDER_UNAVAILABLE`, `PROVIDER_NOT_PERMITTED`, `TRY_AGAIN`, `QUOTE_QUEUE_DELAYED`, `RATE_UNAVAILABLE` (with `Retry-After`) |
  | 504 | `PROVIDER_TIMEOUT` |

| Route | Body / query | Notes |
|---|---|---|
| `POST /api/v1/fx/quotes` | `source_asset`, `destination_asset`, `network`, one of `source_amount` / `destination_amount` | USDC↔USDT on one network. The DEYPAY fee is the conversion policy's (0 bps until the owner activates the approved 50 bps through `pricing-change.psql`); the swap quote carries no fee field, the swap initiation carries the developer fee (DEC-058) |
| `POST /api/v1/fx/conversions` | `quote_id`, `authorization_token` | 202 |
| `GET /api/v1/fx/conversions/{id}` | — | |
| `POST /api/v1/onramp/quotes` | `destination_asset`, `network`, optional `source_currency` (`NGN`), one of `source_amount` (NGN) / `destination_amount` | Fee in the destination asset |
| `POST /api/v1/onramp/orders` | `quote_id` | 201; debits nothing; the bank instructions follow as `awaiting_payment` |
| `GET /api/v1/onramp/orders/{id}` | — | |
| `GET /api/v1/banks` | none or `country=NG` | The provider's institution directory `[{code, name}]`; codes are strings |
| `POST /api/v1/banks/resolve-account` | `bank_code`, 10-digit `account_number` | `{lookup_id, bank_code, bank_name, account_number_masked, account_name, verification_status}`; rate-limited per customer (the DBA records the policy) |
| `GET`/`POST /api/v1/beneficiaries` | POST: `type` (`bank`), `lookup_id` from this session, optional `holder_type` (`individual`/`business`), `display_label`, optional boolean `save` (default `true`; `false` verifies the account for payment without saving it, DEC-061 §17) | Each beneficiary carries `saved`; GET lists only saved accounts. `relationship` is `self` when the verified name matches the customer's, otherwise `third_party` |
| `GET`/`PATCH`/`DELETE /api/v1/beneficiaries/{id}` | PATCH: exactly `display_label` (string or null) | DELETE returns 204 |
| `POST /api/v1/offramp/quotes` | `source_asset`, `network`, `beneficiary_id` (a `self` beneficiary verified within 30 days), optional `destination_currency` (`NGN`), one of `source_amount` / `receive_amount` | Cash Out; fee in the source asset |
| `POST /api/v1/offramp/withdrawals` | `quote_id`, `authorization_token` | 202 |
| `GET /api/v1/offramp/withdrawals/{id}` | — | Includes `bank_session_id` (see Pay Anyone detail) |
| `POST /api/v1/payments/bank/quotes` | `funding_asset`, `network`, `beneficiary_id`, optional `destination_currency`, one of `source_amount` / `receive_amount` | Pay Anyone (any verified beneficiary) |
| `POST /api/v1/payments/bank` | `quote_id`, `authorization_token` | 202 |
| `GET /api/v1/payments/bank/{id}` | — | Cash Out and Pay Anyone detail include `bank_session_id`: the NIP session ID from the provider's record, or null (DEC-061 §18) |

**Institution codes (DEC-034).**
- Codes are strings exactly as the provider issues them: 3 to 6 characters today, with leading zeros (GTBank is `000013`, not `058`). They are never padded, truncated or converted to numbers.
- `GET /api/v1/banks` returns the provider's latest directory, omitting any code the provider returned for more than one institution.
- For such a code, or one no longer in the directory:
  - `resolve-account` is refused with `422 VALIDATION_ERROR`;
  - saving a beneficiary, and quoting or submitting an off-ramp or Pay Anyone payment to an existing one, are refused with `403 SERVICE_NOT_ENABLED`;
  - an accepted order not yet funded is cancelled before anything is sent.
- `bank_code` in quotes, orders and beneficiaries is for presentation (logos) only. A logo is never evidence of verification.

**Unified activity.** `GET /api/v1/activity` also lists orders:
- `type`: `onramp`, `offramp`, `pay_anyone` or `conversion`.
- `direction`: `in` for an on-ramp, `swap` for a conversion, `out` otherwise.
- `counterparty`: `NGN bank transfer`, the target stablecoin, or the masked bank account.
- DEC-057, on every entry (null where it does not apply):
  - `counterparty_name`: the account name recorded on the verified beneficiary of an `offramp` or `pay_anyone` order;
  - `counterparty_relationship`: `self` or `third_party` for those orders;
  - `fiat_amount` (exact decimal text) and `fiat_currency`: the naira leg. For `offramp` and `pay_anyone` the delivered amount when known, otherwise the quoted amount; for `onramp` the amount paid in. Null for conversions and on-chain records.
  - `q` also matches `counterparty_name`.
- `status` for an order may also be `finalizing` (provider complete, credit pending), `refund_pending` (a refund is expected and not yet credited) or `refunded` (the refund was credited by the deposit pipeline). `finalizing` and `refund_pending` count as in progress.

# 28. UNIFIED TRANSACTION APIS

## 28.1 List Transactions

`GET /api/v1/transactions`

## 28.2 Get Transaction

`GET /api/v1/transactions/{transaction_id}`

## 28.3 Get Receipt

`GET /api/v1/transactions/{transaction_id}/receipt`

## 28.4 Transaction Response

```json
{
  "data": {
    "id": "de9fdac9-1c85-45fd-9e2d-0bd16bdc9d72",
    "reference": "DP-EXAMPLE-000001",
    "type": "bank_payment",
    "status": "completed",
    "source_asset": "USDT",
    "source_amount": "20.00",
    "destination_asset": "NGN",
    "destination_amount": "30000.00",
    "created_at": "2026-11-18T12:30:00Z",
    "completed_at": "2026-11-18T12:31:00Z"
  }
}
```

## 28.5 Transaction History Requirements

- Results must be customer-scoped.

- Include each internal transfer for its sender and recipient under the same transaction ID. Derive debit or credit direction for the caller. Apply the same participant check to detail and receipt queries, and deny unrelated callers.
- Pagination must be supported.
- Sensitive beneficiary data must be masked.
- Historical transaction records must remain consistent with ledger evidence.

## 28.6 Implemented Scope (IMP-P7-009)

- `GET /api/v1/transactions` and `GET /api/v1/transactions/{transaction_id}` serve internal transfers for their sender and recipient only. Other transaction types arrive with their phases, and filtering and receipts with IMP-P15-002/005.
- Each item has the §28.4 fields plus `direction` (`debit` or `credit` for the viewer), `fee` (zero for the recipient), `description` and `counterparty` (`id`, `username`, `display_name`).
- Pages: `limit` 1–100 (default 20) and `cursor`, the last `id` of the previous page. The response's `meta.next_cursor` is null on the last page.
- An unknown, unrelated or malformed transaction returns 404 `TRANSACTION_NOT_FOUND`.


## 28.7 Unified Activity (IMP-P15-001/003) — pending owner review

◆ `GET /api/v1/activity` lists the caller's deposits, withdrawals and internal transfers, newest first. It was added beside §28.1–28.6 so the merged internal-transfer contract of `GET /api/v1/transactions` (§28.6) stays unchanged. Whether to keep this route or converge it into `/api/v1/transactions` is an owner decision.

- Query: `limit` (1–100, default 20). For the next page, `before` and `before_id`, given together and taken from `meta.next`.
- ◆ DEC-061: `asset` (optional), an asset symbol such as `USDC`, returns only that asset's entries; it is applied before the page limit. A malformed symbol or a repeated parameter is a validation error.
- Each entry has:
  - `id`, `type` (`deposit`, `withdrawal`, `internal_transfer`) and `direction` (`in`, `out`);
  - `reference` and `status`, a customer-facing stage as the deposit and withdrawal routes show it; screening or review reasons never appear;
  - `asset`, `network`, `amount` and `fee`;
  - `counterparty`: a withdrawal's destination address, or the other customer's username for a transfer;
  - `transaction_hash` and `occurred_at`.
- Details come from the type's own route: deposits §19.7, withdrawals §21.6, transfers §28.2.

## 28.8 Activity Filters, Bank Codes and Refund States (IMP-P15-002/004/005) — pending owner review

- Optional query parameters, each at most once:
  - `type`: comma-separated activity types (at most 12), e.g. `deposit,withdrawal`;
  - `status`: comma-separated statuses (at most 20), e.g. `completed,credited`;
  - `from` and `to`: inclusive UTC dates (`YYYY-MM-DD`), `to` not before `from`;
  - `q`: 1–64 characters, matching a reference prefix or part of the counterparty (case ignored, matched literally: no wildcards).
- Any malformed filter is refused with `422 VALIDATION_ERROR`. Filters combine with `before`/`before_id` paging; the cursor stays the same.
- Each entry also has `bank_code`: the recipient institution's code for `offramp` and `pay_anyone`, exactly as the provider issued it, for logos only.
- Order statuses after a funded failure now distinguish the refund: `refund_expected`, `refund_processing` (detected or verifying), `refund_partial`, `refund_overdue` (overdue or mismatched) and `refunded` (credited by the deposit pipeline). `refund_pending` is no longer returned. `refund_expected` and `refund_processing` count as in progress.
- Receipts are rendered by the web app from each record's detail route; only a final successful record (a credited deposit, a completed withdrawal, transfer or order) is labelled a receipt. Every other record carries "Not proof of payment".
---

# 29. PAYMENT LINK AND QR APIS

## 29.1 Create Payment Link

`POST /api/v1/payment-links`

## 29.2 List Payment Links

`GET /api/v1/payment-links`

## 29.3 Get Payment Link

`GET /api/v1/payment-links/{payment_link_id}`

## 29.4 Resolve Public Payment Link

`GET /api/v1/public/payment-links/{token}`

## 29.5 QR Payment

QR codes may encode an approved DEYPAY payment link or structured payment request.

## 29.6 Requirements

- Tokens must be unpredictable.
- Links may expire.
- Payment authorization remains mandatory.
- Public resolution must not expose private customer information.

## 29.7 Implemented Scope (DEC-038) — pending owner review

A payment link is a **payment request**: one DeyPay customer asks to be paid in USDC or USDT, optionally an exact amount. It is paid **once**, by an ordinary internal transfer.

- `POST /api/v1/payment-links` (session) body: `asset` (`USDC`/`USDT`), optional `amount` (decimal string), optional `description` (≤140 characters, shown publicly), optional `expires_in_hours` (1–720, default 168). Returns 201 with the request. Refusals:
  - `USERNAME_REQUIRED` (422): the requester needs an active username, which payers see;
  - `RATE_LIMITED` (429): at most 20 open requests and 50 new requests a day;
  - `ACCOUNT_RESTRICTED` (403) for a restricted, suspended or closed account.
- A request: `id`, `token` (43 characters, base64url of 32 random bytes), `path` (`/pay/{token}`), `asset`, `amount`, `description`, `status`, `transaction_reference`, `expires_at`, `created_at`, `requester.username`.
- `status` is derived, never stored: `paid` once a linked transfer completed; `cancelled`; `processing` while a linked quote is still usable or its transfer is under way; `expired`; otherwise `open`.
- `GET /api/v1/payment-links` (paged like §28.7) and `GET /api/v1/payment-links/{id}`: the requester's own requests only; anything else is 404.
- ◆ `POST /api/v1/payment-links/{id}/cancel`: only while `open`; `409 PAYMENT_REQUEST_IN_PROGRESS` while a payment is under way, `409 PAYMENT_REQUEST_UNAVAILABLE` once paid, cancelled or expired.
- `GET /api/v1/public/payment-links/{token}` (no session): `requester.username`, `asset`, `amount`, `description`, `status` (`processing` is shown as `open`) and `expires_at`. Nothing else about either customer. Unknown and malformed tokens are the same 404.
- ◆ `POST /api/v1/payment-links/quotes` (session) body: `token`, optional `network`, and `amount` only when the request has none (a different amount is refused). It returns the **ordinary internal transfer quote** (§21.1 shape, `operation_type: internal_transfer`) to the requester, so KYC, eligibility, restrictions, limits, holdings and fees are exactly those of any transfer. The payer then confirms through Auth (`/api/v1/withdrawals/authorizations/{challenge}/confirm`) and submits with `POST /api/v1/withdrawals` and an `Idempotency-Key`.
- **Single-use semantics.**
  - Only one payment can be under way: while another payer's quote is live or their transfer is in flight, quoting is refused with `409 PAYMENT_REQUEST_IN_PROGRESS`.
  - A payer's own unconfirmed earlier quote is withdrawn when they quote again.
  - A failed or cancelled transfer re-opens the request. A completed transfer makes it `paid` for good; further quotes are `409 PAYMENT_REQUEST_UNAVAILABLE`.
  - The requester cannot pay their own request (`SELF_TRANSFER_NOT_PERMITTED`).
- The token is stored with its SHA-256 (used for lookup) and in plain form, so the requester can share it again from any device. Tokens are never logged by the API and the pay page is served with `Referrer-Policy: no-referrer` and `Cache-Control: no-store`.
- QR: the web app encodes the full link (`https://<app origin>/pay/{token}`) or, for "pay me", `https://<app origin>/app/payments/send?to={username}`. Both are labelled as DeyPay codes. A scanned code is only classified (DeyPay link on this origin, DeyPay username, external blockchain address, or unknown); nothing is paid or opened automatically.

---

# 30. NOTIFICATION APIS

## 30.1 List Notifications

`GET /api/v1/notifications`

## 30.2 Mark Notification Read

`POST /api/v1/notifications/{notification_id}/read`

## 30.3 Notification Preferences

`GET /api/v1/me/notification-preferences`

`PATCH /api/v1/me/notification-preferences`

## 30.4 Notification Categories

- Security.
- KYC.
- Deposit.
- Transfer.
- Withdrawal.
- Bank payment.
- Conversion.
- Account restriction.
- Support.

## 30.5 Notification Rules

Notifications must not be treated as authoritative evidence of financial settlement.

**Real-time sync (DEC-061).** `GET /api/v1/events` (customer session cookie) is a `text/event-stream`. Events are named `change` and carry no data; the client re-reads balances, activity and notifications through their authenticated endpoints. A stream lasts at most five minutes with keep-alive comments and a `retry` hint; a reconnect, a lagging client or a lost database listener is answered with a `change` event. Unauthenticated requests get 401. An event is sent only after the change committed.

## 30.6 Implemented Scope (DEC-036/037) — pending owner review

- Notifications come only from durable outbox events and are re-checked against the authoritative record before they are written (§ DEC-036). A completion is announced only when the record is final: a deposit once the pipeline credited it, a withdrawal or transfer once the chain evidence settled it, an order once its settlement deposit was credited, a refund once it was credited.
- `GET /api/v1/notifications`: `limit` (1–100), `before`/`before_id`, optional `unread=true`. Each item: `id`, `type`, `category` (`payment_activity`, `status_update`, `refund`, `support`), `tone`, `title`, `body`, `link` (an in-app `/app/...` path or null), `reference`, `required`, `email_status`, `created_at`, `read_at`. `meta.unread` carries the unread count.
- ◆ `GET /api/v1/notifications/summary`: `{ "unread": n }` for the badge.
- `POST /api/v1/notifications/{id}/read`: idempotent; returns the first `read_at`. Another customer's notification is 404.
- ◆ `POST /api/v1/notifications/read-all`: returns how many were marked.
- `GET /api/v1/me/notification-preferences` and `PATCH` (one or more booleans): `payment_activity`, `receipts` (whether transaction emails include amounts and counterparties), `status_updates`, `market_updates`, `product_news`. The response also echoes `email_notifications` and `marketing_consent` from `/api/v1/me/preferences` and the effective marketing topics. Transactional topics default on; marketing topics default off and switching one on without marketing consent is refused with `422 VALIDATION_ERROR` (`reason: marketing_consent_required`).
- Security, sign-in, KYC and other essential messages are not preferences (Batch 3). No real-time channel: the web app polls the summary at most once a minute while visible.

---

# 31. CUSTOMER SUPPORT APIS

## 31.1 Create Support Ticket

`POST /api/v1/support/tickets`

## 31.2 List Tickets

`GET /api/v1/support/tickets`

## 31.3 Get Ticket

`GET /api/v1/support/tickets/{ticket_id}`

## 31.4 Reply to Ticket

`POST /api/v1/support/tickets/{ticket_id}/messages`

## 31.5 Requirements

- Customer ownership must be enforced.
- Transaction references may be attached.
- Sensitive data must be protected.
- Support agents must not receive unrestricted financial adjustment access.

## 31.6 Implemented Scope (DEC-039) — pending owner review

- `POST /api/v1/support/tickets` with an `Idempotency-Key` (8–128 of `A–Z a–z 0–9 _ . : -`). Body: `category` (`deposit_not_received`, `withdrawal_problem`, `bank_payment_problem`, `conversion_problem`, `pending_transaction`, `failed_transaction`, `refund_not_received`, `incorrect_payment_details`, `account_security`, `general`), `subject` (3–120), `description` (10–4000), optional `transaction_reference` (one of the caller's own transactions, else 404). 201 on creation; a replay returns 200 with `Idempotency-Replayed: true`. No attachments.
- A case: `id`, `reference` (`SUP-…`), `category`, `subject`, `status` (`open`, `in_progress`, `awaiting_customer`, `resolved`, `closed`), `priority`, `transaction_reference`, `created_at`, `updated_at`, and on detail `messages` (`id`, `author` `customer`/`support`, `body`, `created_at`). Internal agent notes are never returned.
- `GET /api/v1/support/tickets` (paged) and `GET /api/v1/support/tickets/{id}`: own cases only; others are 404.
- `POST /api/v1/support/tickets/{id}/messages` body `{ "message": "…" }` (1–4000). A reply re-opens a resolved case. ◆ `POST /api/v1/support/tickets/{id}/close` closes it for good; replies to a closed case are `409 SUPPORT_CASE_CLOSED`.
- Limits: 10 new cases a day, 10 unresolved at once, 20 replies an hour (`429 RATE_LIMITED`).
- Operator functions for the Batch 5 admin UI (`deypay_ledger_controller`, permissions `SUPPORT_CASE_VIEW` / `SUPPORT_CASE_RESPOND`): `withdrawals.support_queue`, `withdrawals.support_case_detail` (audited per view) and `withdrawals.support_respond` (reply, internal note, status). No support function can change a balance, reservation, journal or payment.

---

# 32. ADMINISTRATIVE APIS

Administrative endpoints must be separated from customer APIs.

Recommended prefix:

`/api/v1/admin`

## 32.1 Customer Management

`GET /api/v1/admin/users`

`GET /api/v1/admin/users/{user_id}`

## 32.2 KYC Management

`GET /api/v1/admin/kyc/cases`

`GET /api/v1/admin/kyc/cases/{case_id}`

`POST /api/v1/admin/kyc/cases/{case_id}/decisions` accepts decision (approve, reject or request_information), reason and expected case status. Only a permitted KYC reviewer may act on a reviewable case. Return the new case status, reject stale or terminal-case decisions with HTTP 409, and commit the decision and audit evidence atomically. A request for information keeps financial eligibility restricted.

## 32.3 Transaction Monitoring

`GET /api/v1/admin/transactions`

`GET /api/v1/admin/transactions/{transaction_id}`

## 32.4 Risk Management

`GET /api/v1/admin/risk/cases`

## 32.5 Provider Monitoring

`GET /api/v1/admin/providers`

`GET /api/v1/admin/providers/{provider_id}/operations`

## 32.6 Financial Adjustments

`POST /api/v1/admin/financial-adjustments/requests`

## 32.7 Approval Workflow

`POST /api/v1/admin/approvals/{approval_id}/approve`

`POST /api/v1/admin/approvals/{approval_id}/reject`

## 32.8 Administrative Requirements

- Separate permissions.
- Strong authentication.
- Maker-checker for sensitive operations.
- Immutable audit logs.
- No direct balance editing.

## 32.9 Implemented Contract (Batch 5, DEC-044 – DEC-048) — pending owner review

Served by the separate admin process. JSON bodies (≤ 64 KiB, credential steps ≤ 8 KiB) carry only the declared fields, and unknown fields are refused, so no operator ID can be sent. Every route needs the `__Host-deypay_admin` session cookie except sign-in and invitation; `mfa` and `recovery` need the pending session that sign-in issued. State-changing requests need `Origin` = `ADMIN_ORIGIN`. Errors: `401 ADMIN_UNAUTHENTICATED` (cookie cleared), `403`, `404`, `409`, `422` (domain message), `423 ADMIN_LOCKED`, `428 STEP_UP_REQUIRED`, `429`, `503`.

- **Authentication** (`/api/v1/admin/auth/`): `sign-in`, `mfa`, `step-up`, `recovery`, `invitation`, `enrollment`, `enrollment/confirm`, `GET session`, `sign-out`, `password`, `GET security`, `DELETE sessions/{id}`; plus `GET /api/v1/admin/me`.
- **Overview:** `GET dashboard`, `GET configuration`.
- **Customers (32.1):** `GET customers` (`q`, `status`, keyset `before`/`before_id`, `limit` ≤ 100), `GET customers/{id}`, `POST customers/{id}/reveal|restrictions|sessions/end|notes`. Named `customers`, not `users`.
- **Identity review (32.2):** `GET kyc`, `POST kyc/{id}/decision` (`APPROVE` | `DECLINE`, reason). Only the existing two-person, evidence-correlated routine is used; there is no `request_information`.
- **Transactions (32.3):** `GET transactions`, `GET transactions/{id}`, `POST transactions/export`, `GET operations?kind=DEPOSIT|WITHDRAWAL|PAYMENT_ORDER|REFUND`.
- **Reviews:** `POST deposits/{id}/screening|review`, `GET withdrawals/reviews`, `POST withdrawals/{id}/resolutions`, `POST withdrawal-resolutions/{id}/decision`, `POST payment-orders/{id}/resolutions`, `POST payment-resolutions/{id}/decision`.
- **Ledger and adjustments (32.6):** `GET ledger`, `GET ledger/journals`, `GET ledger/journals/{id}`, `GET|POST corrections`, `POST corrections/{id}/decision|execute`. Named `corrections` (`REVERSAL` | `ADJUSTMENT`), not `financial-adjustments`.
- **Treasury and reconciliation (§33):** `GET treasury`, `GET revenue`, `GET reconciliation`, `GET reconciliation/runs/{id}`, `POST reconciliation/cases/{id}`, `POST reconciliation/requests`.
- **Approvals (32.7):** `GET|POST approvals`, `POST approvals/{id}/decision` (`approve: bool`), `POST approvals/{id}/cancel`. One decision route replaces `approve` and `reject`.
- **Providers (32.5):** `GET providers?section=SUMMARY|OPERATIONS|WEBHOOKS|JOBS`, `POST jobs/{id}/requeue`, `GET notifications/emails`.
- **Deposit recovery (DEC-061):** `POST deposits/recoveries` `{network, tx_hash, recipient, reason}` (PROVIDER_OPERATIONS_RECOVER with step-up; `recipient` must be a DEYPAY deposit address on `network`) queues one chain inspection and returns `{outcome: QUEUED|KNOWN|REQUEUED, network}`; it records nothing and credits nothing by itself (404 unknown network or address, 422 malformed hash or reason). `POST deposits/history/recheck` `{reason}` moves a paused wallet-history entitlement check to now (409 when history is not paused). Both are audited.
- **Webhook evidence (DEC-061):** `GET webhooks/{id}/evidence` (PROVIDER_OPERATIONS_VIEW) returns `{webhook_id, provider, event_type, received_at, evidence: NONE|STORED|HELD|DELETED, key_version, byte_length, stored_at, payload_sha256, hold_reason, held_at, deleted_at, expires_at, retention_days, can_open, can_manage}` and never the body. `POST webhooks/{id}/evidence/open` (WEBHOOK_EVIDENCE_VIEW, step-up) audits `WEBHOOK_EVIDENCE_OPENED`, then returns `{webhook_id, provider, event_type, received_at, key_version, payload_sha256, byte_length, integrity: VERIFIED, body_status: REDACTED_VIEW|WITHHELD_NOT_JSON, redacted_fields, body}` (`body` is the JSON with personal and secret fields replaced by `[REDACTED]`, or null) with `Cache-Control: private, no-store`; 404 unknown, 410 deleted, 422 `EVIDENCE_UNREADABLE` when no installed key opens it or the integrity check fails, 503 without keys. `POST webhooks/{id}/evidence/hold|release|delete` `{reason}` (WEBHOOK_EVIDENCE_MANAGE, step-up; delete refuses held evidence with 409). `POST webhook-evidence/retention` `{retention_days: 30–3650 | null, reason}`. All audited. Evidence is never replayed.
- **Support, audit, administrators, emergency:** `GET support`, `GET support/{id}`, `POST support/{id}/responses`; `GET audit`; `GET administrators`, `GET administrators/{id}`, `POST administrators/{id}/suspend|sessions/end|roles/remove`; `GET|POST emergency`.
- **Not built:** 32.4 risk cases (no risk-case model exists yet).

---

# 33. TREASURY AND RECONCILIATION APIS

## 33.1 Treasury Overview

`GET /api/v1/admin/treasury/overview`

## 33.2 Provider Balances

`GET /api/v1/admin/treasury/provider-balances`

## 33.3 Reconciliation Runs

`GET /api/v1/admin/reconciliation/runs`

## 33.4 Reconciliation Cases

`GET /api/v1/admin/reconciliation/cases`

## 33.5 Reconciliation Case Details

`GET /api/v1/admin/reconciliation/cases/{case_id}`

## 33.6 Requirements

- Financial data must be access-controlled.
- Reconciliation discrepancies must be auditable.
- Manual settlement changes must require authorization.
- Provider balances must be distinguished from internal ledger balances.

---

# 34. NUVION INTEGRATION ARCHITECTURE

## 34.1 Integration Principle

Nuvion is an external infrastructure provider.

DEYPAY owns the customer-facing API and internal financial orchestration.

## 34.2 Nuvion Adapter

Recommended internal interface:

`NuvionClient`

## 34.3 Adapter Responsibilities

The adapter may support:

- Provider customer/entity creation.
- Identity verification.
- Wallet provisioning.
- Deposit address retrieval.
- Blockchain transfers.
- FX quotes.
- Conversion execution.
- Fiat payouts.
- Provider transaction lookup.
- Webhook verification.

Only confirmed capabilities should be enabled.

## 34.4 Internal Provider Interfaces

Recommended interfaces:

- IdentityVerificationProvider.
- CustodyProvider.
- WalletAddressProvider.
- BlockchainTransferProvider.
- FxQuoteProvider.
- ConversionProvider.
- BankAccountVerificationProvider.
- FiatCollectionProvider.
- FiatPayoutProvider.

## 34.5 Provider Independence

DEYPAY services must depend on internal provider interfaces rather than directly on Nuvion-specific API models.

## 34.6 Provider References

Provider identifiers must be stored separately from DEYPAY identifiers.

## 34.7 Capability Registry

The backend must know which provider supports each:

- Asset.
- Network.
- Country.
- Currency corridor.
- Transaction type.
- Environment.

## 34.8 Nigeria-Specific Validation

The following must be confirmed before production activation:

- Nigerian customer onboarding.
- Nigerian retail KYC support.
- NGN collection.
- NGN conversion.
- Nigerian bank payouts.
- Third-party bank payouts.
- Bank account verification.
- Settlement structure.
- Commercial pricing.
- Legal permissions.

Provider marketing claims alone are insufficient for production authorization.

---

# 35. OTHER PROVIDER INTEGRATION CONTRACTS

## 35.1 Purpose

DEYPAY must support additional providers without redesigning its public APIs.

## 35.2 Provider Selection

Provider selection must consider:

- Capability.
- Availability.
- Country.
- Asset.
- Network.
- Pricing.
- Compliance.
- Operational health.

## 35.3 Fallback

Fallback must not cause duplicate execution.

An uncertain operation must be reconciled before another provider is instructed to execute the same payment.

## 35.4 Provider Data Mapping

Provider-specific statuses must be mapped into canonical DEYPAY transaction states.

---

# 36. WEBHOOK ARCHITECTURE

## 36.1 Provider Webhook Endpoint

Recommended structure:

`POST /api/v1/webhooks/{provider_code}`

Implemented endpoints: `/api/v1/webhooks/onswitch`, `/api/v1/webhooks/brevo` (delivery reports; shared token in `X-DeyPay-Webhook-Token`) and `/api/v1/webhooks/didit` (HMAC-SHA256 `X-Signature-V2` or `X-Signature`, `X-Timestamp` within 300 s, each `event_id` recorded once). A Didit notice only schedules a decision fetch. A Brevo report changes only a delivery's status, and a bounce is final. 401 means unauthenticated, 400 malformed, 503 not recorded (the provider retries).

## 36.2 Authentication

Provider webhooks must use the provider's supported authentication and signature verification method.

## 36.3 Processing

Webhook processing must:

1. Validate authenticity.
2. Validate payload structure.
3. Identify provider.
4. Persist the event.
5. Deduplicate.
6. Queue processing.
7. Return an appropriate acknowledgment.

## 36.4 Financial Safety

Webhook receipt must not automatically cause financial posting without validating the event against the expected transaction and provider state.

## 36.5 Duplicate Events

Duplicate events must be safe.

## 36.6 Out-of-Order Events

State transitions must handle events arriving out of order.

## 36.7 Recovery

Missing webhooks must be recoverable through provider status lookup and reconciliation.

---

# 37. BACKGROUND JOBS AND ASYNCHRONOUS PROCESSING

## 37.1 Purpose

Long-running financial operations must not depend on a single HTTP request remaining open.

## 37.2 Job Categories

- KYC status synchronization.
- Wallet provisioning.
- Deposit monitoring.
- Withdrawal execution.
- Conversion execution.
- Bank payout execution.
- Notification delivery.
- Reconciliation.
- Provider health checks.

## 37.3 Durable Jobs

Jobs must survive process restarts.

## 37.4 Retry Rules

Retries must be bounded and idempotent.

## 37.5 Unknown Outcomes

Unknown external outcomes require investigation or reconciliation, not blind re-execution.

---

# 38. FINANCIAL TRANSACTION STATE CONTRACTS

## 38.1 Canonical States

Public transaction states:

- created.
- awaiting_authorization.
- pending.
- processing.
- completed.
- failed.
- cancelled.
- under_review.
- pending_reconciliation.
- reversed.
- refunded.

## 38.2 State Semantics

`completed` means the operation has met its defined completion criteria.

`processing` means execution is ongoing.

`pending_reconciliation` means the final outcome is not yet established.

`failed` means a definitive failure has been established.

## 38.3 Internal States

Map the internal financial states in 05-LEDGER-ACCOUNTING.md §25 to public status as follows. Use the operation’s own state for this mapping; component states such as a settled conversion do not complete a bank payment.

| Internal state | Public status |
|---|---|
| CREATED | created |
| VALIDATED, BENEFICIARY_VERIFIED, QUOTED | awaiting_authorization |
| DETECTED, CONFIRMING, SCREENING, AWAITING_FUNDS, AUTHORIZED, RESERVED | pending |
| SUBMITTED, PROCESSING, CONVERTING, PAYOUT_PROCESSING, REFUND_PROCESSING | processing |
| CREDITED, COMPLETED | completed |
| REJECTED, FAILED | failed |
| CANCELLED, EXPIRED | cancelled |
| UNDER_REVIEW, REORG_REVIEW | under_review |
| PENDING_RECONCILIATION | pending_reconciliation |
| REVERSED | reversed |
| REFUNDED | refunded |

## 38.4 Financial Finality

Apply the per-operation evidence rules in 05-LEDGER-ACCOUNTING.md §25.5. A timeout or provider submission acknowledgment alone cannot establish success or failure.

---

# 39. VALIDATION AND BUSINESS RULES

## 39.1 Amount Validation

Amounts must be positive and within supported precision and limits.

## 39.2 Asset Validation

Assets must be enabled.

## 39.3 Network Validation

Network and asset combinations must be supported.

## 39.4 KYC Validation

Customer eligibility must be verified.

## 39.5 Balance Validation

Available balance must be sufficient.

## 39.6 Quote Validation

Quotes must be valid and belong to the authenticated customer.

## 39.7 Beneficiary Validation

Bank beneficiary ownership and verification must be enforced.

## 39.8 Risk Validation

Transactions must satisfy applicable compliance and fraud controls.

---

# 40. PRIVACY AND DATA PROTECTION

## 40.1 Data Minimization

API responses must contain only necessary data.

## 40.2 Sensitive Information

Sensitive personal and financial data must be protected.

## 40.3 Logging

Sensitive request fields must be redacted.

## 40.4 Data Access

Customers must not access other customers' private information.

## 40.5 Nigerian Data Protection

Implementation must account for applicable Nigerian data protection requirements.

---

# 41. RATE LIMITING AND ABUSE PREVENTION

## 41.1 Rate-Limited Operations

- Registration.
- Login.
- Verification challenges.
- Password reset.
- Username lookup.
- Phone discovery.
- Bank account resolution.
- Quote generation.
- Payment execution.

## 41.2 Rate Limit Scope

Limits may apply by:

- IP address.
- Customer.
- Device.
- Session.
- Endpoint.
- Risk tier.

## 41.3 Response

HTTP 429.

## 41.4 Financial Abuse

Financial abuse controls must operate independently of ordinary HTTP rate limits.

---

# 42. OBSERVABILITY AND AUDITABILITY

## 42.1 Request Identification

Every request must have a correlation identifier.

## 42.2 Structured Logging

Logs should include:

- Request ID.
- Operation.
- Result.
- Duration.
- Error code.
- Transaction reference where appropriate.

## 42.3 Metrics

Monitor:

- Request latency.
- Error rate.
- Authentication failures.
- Payment success rate.
- Provider timeout rate.
- Pending transactions.
- Reconciliation discrepancies.

## 42.4 Audit Events

Sensitive operations must create durable audit records.

---

# 43. OPENAPI DOCUMENTATION

## 43.1 OpenAPI Standard

The API must be documented using OpenAPI 3.1 or an approved compatible version.

## 43.2 Documentation Requirements

Each endpoint must define:

- Method.
- Path.
- Description.
- Authentication.
- Request schema.
- Response schema.
- Error responses.
- Examples.
- Idempotency requirements.
- Authorization requirements.

## 43.3 Rust Integration

A Rust OpenAPI library such as Utoipa may be used.

## 43.4 Contract Validation

Generated OpenAPI documentation must remain consistent with actual implementation.

---

# 44. RUST BACKEND IMPLEMENTATION STRUCTURE

## 44.1 Recommended Module Structure

```text
backend/
  crates/
    deypay-api/
      src/
        routes/
        handlers/
        middleware/
        dto/
        errors/

    deypay-application/
      src/
        auth/
        customers/
        compliance/
        wallets/
        transfers/
        payments/
        fx/
        reconciliation/

    deypay-domain/
      src/
        identity/
        wallet/
        ledger/
        payment/
        fx/
        compliance/

    deypay-infrastructure/
      src/
        database/
        repositories/
        providers/
          nuvion/
          banking/
          kyc/
        messaging/
        storage/

    deypay-worker/
      src/
        jobs/
        processors/
        reconciliation/
```

## 44.2 Dependency Direction

API handlers call application services.

Application services use domain rules and interfaces.

Infrastructure implements persistence and external integrations.

## 44.3 Provider Isolation

Provider-specific models must remain inside infrastructure adapters.

## 44.4 Shared Types

Financial amounts, identifiers and statuses must use approved shared domain types.

---

# 45. API TESTING STRATEGY

## 45.1 Unit Tests

Test validation and business rules.

## 45.2 Integration Tests

Test API handlers against real PostgreSQL test databases.

## 45.3 Contract Tests

Validate request and response schemas.

## 45.4 Authentication Tests

Test unauthorized and expired sessions.

## 45.5 Authorization Tests

Test resource ownership and privilege boundaries.

## 45.6 Financial Tests

Test insufficient funds, duplicate requests and transaction limits.

## 45.7 Provider Tests

Use controlled provider mocks and sandbox environments.

## 45.8 Failure Tests

Test:

- Provider timeouts.
- Duplicate webhooks.
- Out-of-order events.
- Worker crashes.
- Database transaction failures.
- Reconciliation recovery.

---

# 46. PERFORMANCE AND RELIABILITY REQUIREMENTS

## 46.1 API Availability

Production availability targets must be approved according to the operating model.

## 46.2 Latency

Ordinary read endpoints should have defined latency targets.

External financial execution must use asynchronous processing where appropriate.

## 46.3 Reliability

Financial correctness must take priority over speed.

## 46.4 Retry Safety

Client retries must not create duplicate financial operations.

## 46.5 Graceful Degradation

If a provider is unavailable, affected financial operations should be disabled or placed into safe states.

Other unaffected application features may remain available.

---

# 47. DEPLOYMENT AND RELEASE MANAGEMENT

## 47.1 Environment Separation

Production credentials must not be used in development.

## 47.2 Configuration

Provider endpoints and capabilities must be environment-specific.

## 47.3 Feature Flags

High-risk financial capabilities should use controlled feature flags.

## 47.4 Rollout

Financial features should be enabled gradually after validation.

## 47.5 Rollback

API deployment rollback must not reverse completed external financial transactions.

---

# 48. IMPLEMENTATION SEQUENCE

## Phase 1: API Foundation

- Axum application.
- Configuration.
- Health endpoints.
- Error handling.
- Logging.
- Authentication middleware.

## Phase 2: Identity

- Registration.
- Login.
- Verification.
- Sessions.
- Profiles.

## Phase 3: Compliance

- KYC.
- Account restrictions.
- Limits.

## Phase 4: Wallets

- Asset registry.
- Wallet profiles.
- Balances.
- Deposit addresses.

## Phase 5: Ledger and Transfers

- Ledger integration.
- Internal transfers.
- Idempotency.

## Phase 6: Provider Integration

- Nuvion adapter.
- Provider capability registry.
- Webhooks.
- Provider operations.

## Phase 7: External Stablecoin Operations

- Deposits.
- Withdrawals.
- Conversion.

## Phase 8: Nigerian Payment Operations

- Bank directory.
- Account verification.
- NGN on-ramp.
- Own-bank off-ramp.
- Pay Anyone.

## Phase 9: Operations

- Transaction history.
- Notifications.
- Support.
- Admin.
- Reconciliation.

## Phase 10: Production Validation

- Security testing.
- Contract testing.
- Financial testing.
- Provider sandbox testing.
- Regulatory launch checks.

---

# 49. RISKS AND MITIGATIONS

## Risk 1: Provider Lock-In

Mitigation: Internal provider interfaces and canonical API models.

## Risk 2: Duplicate Financial Execution

Mitigation: Idempotency and durable workflow records.

## Risk 3: Unauthorized Financial Actions

Mitigation: Strong authentication, authorization and step-up verification.

## Risk 4: Provider Timeout

Mitigation: Explicit unknown states and reconciliation.

## Risk 5: API Contract Drift

Mitigation: OpenAPI and automated contract tests.

## Risk 6: Sensitive Data Exposure

Mitigation: Data minimization and secure logging.

## Risk 7: Regulatory Incompatibility

Mitigation: Production feature gating and legal validation.

---

# 50. OPEN DECISIONS AND DEPENDENCIES

The following require confirmation:

1. Final production domain.
2. Browser session idle and absolute lifetime settings.
3. Step-up authentication mechanism.
4. Username change policy.
5. Supported blockchain networks.
6. Nuvion production capabilities.
7. NGN on-ramp provider.
8. NGN payout provider.
9. Bank account verification provider.
10. Fee schedule.
11. Transaction limits.
12. Quote expiry policy.
13. Provider failover policy.
14. Financial completion criteria.
15. Administrative approval rules.
16. Regulatory launch permissions.
17. Production availability and latency targets.

---

# 51. ACCEPTANCE CRITERIA

The API specification will be accepted when:

1. Every MVP feature has an API contract.
2. Authentication is consistently enforced.
3. Resource ownership is validated.
4. Financial requests are idempotent.
5. Monetary values use exact representations.
6. Transaction states are explicit.
7. Customer balances originate from the ledger.
8. Provider-specific implementation details remain isolated.
9. Nuvion can be integrated through internal adapters.
10. Other providers can be introduced without redesigning the public API.
11. Webhooks can be verified and deduplicated.
12. Unknown financial outcomes can be reconciled.
13. Administrative actions are permission-controlled.
14. API documentation matches implementation.
15. Automated tests validate critical contracts.
16. Production financial capabilities are enabled only after required approvals.

---

# 52. FINAL API ARCHITECTURE DEFINITION

DEYPAY will operate a versioned REST API implemented in Rust using Axum.

The API will serve the responsive PWA and future mobile applications.

All financial operations will be executed through DEYPAY-controlled backend services.

The backend will own customer identity, authorization, KYC enforcement, transaction limits, wallet balances, financial orchestration, ledger posting, transaction history and reconciliation.

External providers, including Nuvion where approved, will be integrated through internal adapters.

Provider-specific identifiers and payloads will not define DEYPAY's public API contracts.

Financial mutation requests will use durable idempotency.

Asynchronous financial operations will use explicit transaction states and recoverable background processing.

Customer balances will originate from DEYPAY's double-entry ledger.

Nigerian bank payments will require approved conversion and payout infrastructure.

Sensitive operations will use appropriate authorization and audit controls.

The API will be documented through OpenAPI and validated through automated tests.

**FINAL API ARCHITECTURE PRINCIPLE**

The frontend requests.

The DEYPAY backend validates.

The financial ledger records.

The provider executes.

The reconciliation system verifies.

The customer receives an accurate result.

No external infrastructure provider should control the complete DEYPAY product simply because DEYPAY uses its APIs.

---

**END OF DOCUMENT**

**DEYPAY API SPECIFICATION AND CONTRACT DESIGN**

**Document ID:** DP-API-004  
**Version:** 1.0  
**Status:** Proposed Engineering Baseline — Pending Final Validation

## Admin corporate finance · DEC-056

- `GET /api/v1/admin/revenue` requires `REVENUE_VIEW`. Omitted period bounds default to now and the preceding 30 days (maximum 366 days, end exclusive). `report` retains fee categories. `network_fees` groups earned and collected minor-unit strings by asset and route. `wallet` adds precision and CURRENT, STALE or UNAVAILABLE to latest positions. These observations are independent of the report period. `sync` gives provider, environment, enabled configuration, verification, availability, attempt and success times, sanitized failure and HTTP status, retry, lease activity and recheck eligibility per operation. `receipt_counts` covers recorded receipts. `open_cases` is null without case or ledger scope. `incidents` lists up to ten recent transitions.
- `POST /api/v1/admin/revenue/recheck` uses the existing admin session and write protections. Body fields are `provider` (provider code), `operation` (VERIFY, BALANCE or HISTORY) and `reason` (10–500 characters). Requires `REVENUE_VIEW`, `PROVIDER_OPERATIONS_RECOVER` and recent MFA. Returns `{"status":"SCHEDULED"}` inside the normal response. Invalid reason gives AD422. An unavailable operation, active lease, cooldown or provider floor gives AD409. No external call occurs in the request.

### DEC-056 review clarification

`sync[].resume_page` is the history overlap page. SCANNING means a further bounded pass is scheduled at `retry_at`. A successful history timestamp indicates a short page was observed. The contract offers no stable snapshot. BALANCE_INCOMPLETE leaves `succeeded_at` at the last full read or null. Use `wallet[].freshness` on each route.

## Payment confirmation, capabilities and service notices · DEC-059

- `POST /api/v1/onramp/orders/{order_id}/payment-declaration` (customer session, no body). Records "I've made the payment" for the customer's own on-ramp while it can still settle; idempotent per order (a repeat returns `200` with the first report). Queues one provider confirmation request and an immediate status lookup. Never credits anything. The order's `verification` object (also on `GET /api/v1/onramp/orders/{order_id}`) reports `declared_at`, `confirmation_status`, `confirmation_provider_status`, `confirmation_answered_at`, `reason`, `last_checked_at`, `delayed`, `under_investigation`, `watch_until` and `issue`.
- `POST /api/v1/onramp/orders/{order_id}/issues` (customer session, `Idempotency-Key`). Body: `transferred_at` (RFC 3339), `amount` (naira, decimal text), `originating_bank`, optional `bank_reference`, `nip_session_id`, `note`. Opens one high-priority `DEPOSIT_NOT_RECEIVED` support case linked to the order. Unknown fields are refused; no credentials, card data, PINs or codes are accepted; no file upload.
- `GET /api/v1/service-notices` (customer session): `data[]` of notices in force with `id`, `scope`, `provider`, `severity`, `title`, `message`, `published_at`; no personal data.
- Wallet listings report per-stablecoin capabilities (`deposit`, `send`, `withdraw`, `add_money`, `cash_out`, `pay_anyone`, `convert`) from `withdrawals.customer_capabilities` combined with account and wallet eligibility; when they cannot be read, nothing is offered as available.
- Admin: `GET /api/v1/admin/payment-indicators`, `GET /api/v1/admin/payment-orders/{id}/investigation`, `POST /api/v1/admin/payment-orders/{id}/rechecks` (`reason`), `GET|POST /api/v1/admin/service-notices` (`scope`, `provider`, `suspension_id`, `severity`, `title`, `message`), `POST /api/v1/admin/service-notices/{id}/end` (`reason`). Rechecks are audited and rate-limited (one a minute per order, thirty a minute overall).

## Administrative notifications and reports · DEC-060

All require an administrator session (`DASHBOARD_VIEW`); each administrator reads only their own notifications. Writes use the console's existing write protections.

- `GET /api/v1/admin/inbox?unread=&category=&priority=&before=&before_id=&limit=` → `{ items, next, unread }`. `category` ∈ KYC, SUPPORT, PAYMENTS, APPROVALS, RECONCILIATION, COMPLIANCE, CUSTODY, OPERATIONS, SYSTEM, SECURITY, ACCESS, REPORTS; `priority` ∈ CRITICAL, ACTION, INFO, REPORT; unknown values → `422`. Items: `id, event (OPENED|RESOLVED|REPORT|REMINDER), category, category_label, priority, title, body, link (console path), reference, created_at, read_at, report_id, open`.
- `GET /api/v1/admin/inbox/summary` → `{ unread, unread_attention, recent[8] }` (the bell).
- `POST /api/v1/admin/inbox/{id}/read`, `POST /api/v1/admin/inbox/read-all`.
- `GET /api/v1/admin/reports/{id}`: a weekly health report, for its recipients and `CONFIGURATION_VIEW` holders (others `404`). `content` holds `period, status (HEALTHY|DEGRADED|CRITICAL|UNKNOWN), status_note, infrastructure, financial, workload, issues`; items without evidence are `UNKNOWN`.
- `GET /api/v1/admin/alert-settings` → `mine` (muted categories, informational email choice, daily summary), `mutable_categories`, `mandatory`, `can_manage`; plus `settings`, `recipients`, `latest_run` and recent `reports` for `CONFIGURATION_VIEW` or `ADMIN_ROLE_MANAGE` holders (otherwise `null`).
- `POST /api/v1/admin/alert-settings` `{ settings, reason }` and `POST /api/v1/admin/alert-settings/recipients` `{ list (WEEKLY_REPORT|ESCALATION|OVERSIGHT), administrator, member, reason }`: `ADMIN_ROLE_MANAGE` with recent MFA (`428` otherwise), reason 10–1000 characters, audited. Only changed keys are sent; unknown keys, time zones or out-of-range values → `422`.
- `POST /api/v1/admin/alert-settings/mine` `{ email_muted[], informational_email (bool|null), daily_reminder }`: muting SECURITY, SYSTEM or CUSTODY → `422`.

## Autonomous execution and recovery · DEC-062

- Customer withdrawal `stage` adds `confirming`, `recovering` and `delayed` to `pending`, `processing`, `under_review`, `completed`, `failed` and `cancelled`. `under_review` now means a genuine hold only. No reason is exposed.
- Admin: `POST /api/v1/admin/withdrawals/{id}/rechecks` (`reason`, 10–500 characters), with `PROVIDER_OPERATIONS_RECOVER` and one operator. It is accepted only while the withdrawal is investigated automatically (409 otherwise), audited, and rate-limited to one a minute per withdrawal and thirty a minute overall (429). `GET /api/v1/admin/withdrawals/reviews` items add `automatic_recovery`, `recovering_since`, `escalated_at`, `next_check_at`, `check_attempts`, `last_failure_code` and `last_failure_at`; `permissions` adds `provider_recover`. `POST /api/v1/admin/payment-orders/{id}/rechecks` also accepts funding, settling and investigated orders.
