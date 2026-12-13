# Secure custody foundation

Owner-directed assignment, 2026-12-02. It has no roadmap task ID and relates to IMP-P0-005 (custody model), IMP-P10-005/007 (step-up authorization and provider execution) and IMP-P18-010/011 (backup and disaster recovery). It implements security SEC-CUS-002/003/004/006/007/009 and SEC-TXN-001–007 for customer wallet keys that DEYPAY would hold. **Nothing here is activated.** No production root-key protector, chain transaction builder or OnSwitch key import exists, so the custody signer refuses to start and no key can sign.

Code:

- Migration `backend/migrations/202612020001_secure_custody.sql`.
- Roles and grants in `infrastructure/postgres/custody-roles.psql` and `custody-grants.psql`.
- Domain rules in `deypay-domain/src/custody.rs`.
- The `deypay-custody` crate, containing the vault and the `deypay-custody-signer` binary.
- Tests in `deypay-custody/tests/custody.rs`.

## 1. Architecture and trust boundaries

| Process | Database login | Can do | Cannot do |
|---|---|---|---|
| Public API (`deypay-api`) | `deypay_app` | Customer and wallet functions | Reach the `custody` schema (no USAGE, no function, no role). Its crate does not link `deypay-custody` (checked in CI). |
| Worker and webhook listener | Their own logins | Provider and outbox work | Reach custody. They do not link `deypay-custody`. |
| **Custody signer** (`deypay-custody-signer`) | A dedicated login granted only `deypay_custody_signer` | Import keys; take signing decisions; execute approved custody jobs | Read any table. It only executes 16 fixed functions, never operator functions, and never writes the ledger or payments. |
| Custody operators | Personal logins bound in `ledger.operator_logins`, granted `deypay_custody_controller` | Freeze, suspend, revoke; request, approve, reject and revoke custody actions | Read tables, take signing decisions, or see key material. |
| Database administrator | Migration owner | Register root keys and signing activations; run the restore quarantine | Hold root keys: they never enter PostgreSQL. |

Why a separate signer process: decrypting a key needs the root-key protector. If the public API held that capability, an API compromise (or an injected query) would reach every customer key. The signer has no network listener and no HTTP client, runs under its own identity, and is the only process that would be given protector credentials. All signer functions are `SECURITY DEFINER` routines owned by the NOLOGIN `deypay_custody_owner`, and each pins `search_path` to `pg_catalog, pg_temp`. Key material is returned only in two cases:

- for an authorization that may be signed now, where `custody.signable` re-runs every check under the freeze lock in the caller's transaction;
- for an approved custody job locked by that transaction.

No function relies on a session or transaction setting, which a login could set itself.

## 2. Key protection

- **Envelope encryption** (`envelope.rs`):
  - **Since 2026-12-04 (`feat/deypay-complete-wallet-onswitch`, owner decision of 2026-12-03):** new key records and data-key rotations use **AES-256-GCM** (RustCrypto `aes-gcm` 0.10) with envelope version 2. Each record gets its own random 256-bit DEK and a random 96-bit nonce. One DEK seals one record version, so a random nonce is never reused under the same key. The 48-byte ciphertext includes the tag.
  - Records sealed before then with XChaCha20-Poly1305 (`chacha20poly1305` 0.10, random 192-bit nonce) stay readable under their declared cipher until a data-key rotation re-seals them with AES-256-GCM. The cipher is a stored, constrained column, never inferred.
  - The associated data binds the record id, customer, network, canonical address, algorithm and encryption version (fixed-width ids and length-prefixed text). A ciphertext moved to another record, customer, network or version fails authentication, as do a forged or garbage envelope (tests: `envelope.rs` unit tests, `a_sealed_key_moved_to_another_record_fails_authentication`, `tampered_key_material_stops_signing_and_needs_recovery`).
- **Data keys** are stored only wrapped by the root-key protector, bound to record id, encryption version and root-key id.
- **What is stored**: the stored key is the 32-byte Ed25519 seed or secp256k1 scalar (48-byte ciphertext with its tag). There is no plaintext column; the column list is asserted by a test.
- **Secret types** (`secret.rs`) zero themselves on drop and print as `redacted`. Decryption and encryption use pre-sized, zeroed buffers. Errors never carry material.
- **Imports always verify the key** (`keys.rs`):
  - Only two declared encodings are accepted, each for one algorithm: `Secp256k1Hex` (EVM) and `SolanaKeypairBase58`. The keypair's public half must match its seed.
  - The key must derive the stated address: Ed25519 → base58 for Solana; secp256k1 → Keccak-256 → last 20 bytes for EVM. This is checked against RFC 8032 and known EVM vectors.
  - A key is never assumed to serve another network family.
  - The database then binds the record to that customer's own current, memo-free deposit address on that network (`custody.begin_key_import`).
  - A completed import is `IMPORTED_ENCRYPTED`, never `ACTIVE`.

**Root keys.** `custody.root_keys` stores only references: `protector`, `key_reference` and `status` (ACTIVE, DECRYPT_ONLY or RETIRED). The root keys never enter the database, so its backups contain no root key, and a stolen database cannot be decrypted.

The protector boundary is the `KeyProtector` trait. **Production protector (owner decision of 2026-12-03): DEYPAY's software KEK, `SOFTWARE_KEK_AES256GCM`.**

- `select_production_protector` accepts only that value. It reads the versioned KEKs from `CUSTODY_KEK_FILE`, in the signer process only. A malformed or duplicate line, or an all-zero key, refuses startup.
- Each wrap derives a single-use AES-256-GCM key with HKDF-SHA256 from the KEK version, a random 32-byte salt and the wrap context (record, version and root key). Wrapped DEKs are `0x01 ‖ salt ‖ nonce ‖ ciphertext+tag` (93 bytes). A different KEK version, context or byte fails authentication.
- This supersedes the earlier "no file master-key fallback" rule for this protector only.
- **Residual risk.** The KEK is not hardware-backed: whoever controls the signer host and its secret mount can unwrap every DEK. Host isolation, file permissions, an offline backup and rotation are in [WALLET-OPERATIONS.md](WALLET-OPERATIONS.md) §3. A hardware-backed protector can replace it later through the same trait.

The in-memory `TestSoftwareProtector` exists only under `cfg(test)` or the `test-key-protector` feature, which only `postgres-tests` enables:

- A binary compiled with it refuses to run.
- No configuration value selects it.
- CI proves that a default build does not enable it.

**Which processes can decrypt.** Only the custody signer, once given a protector, and only for:

- a signing decision approved in its own transaction;
- an approved data-key rotation, root-key rewrap or recovery verification it claimed;
- the import it is performing.

## 3. Lifecycle, dual control and freezes

The lifecycle is enforced by a trigger and mirrored in `KeyLifecycle::allows`:

- `PENDING_IMPORT` → `IMPORTED_ENCRYPTED` → (two operators) `ACTIVE`.
- `ACTIVE` ⇄ `SIGNING_SUSPENDED`: one operator suspends; two resume.
- `ROTATION_PENDING`, `RECOVERY_REQUIRED` and `RETIRED`.
- `COMPROMISED` is final.

Every change is written to append-only `custody.key_transitions` with its actor and approval. Binding columns are immutable. Key material changes only by a rewrap (same ciphertext, another root key) or a rotation (next encryption version). Nothing is ever deleted.

**Dual control** (`custody.approvals`) reuses the existing administrator identity:

- the operator login binding;
- `ledger.authenticated_operator`;
- `audit.admin_roles` and `admin_assignments`;
- three new permissions: `CUSTODY_PROTECT`, `CUSTODY_REQUEST` and `CUSTODY_APPROVE`.

How a request is handled:

- The request stores the system-derived target snapshot and its SHA-256 digest.
- The approver must:
  - hold `CUSTODY_APPROVE`;
  - be a different person from the requester, and the session's bound operator (`LE016` otherwise);
  - name the reviewed digest;
  - decide before expiry (5–1440 minutes).
- The target must be unchanged at the decision.
- One open request is allowed per action and target. Requests can be revoked by their requester or by any approver.
- Key, lifecycle and freeze-lift actions execute in the approving transaction. Data-key rotation, root rewrap and recovery verification are executed afterwards by the signer.
- There is no key-export action.

**Freezes** (`custody.freezes`):

- Scopes are global, customer, wallet key, network, and token on a network.
- One operator places a freeze. Placement is idempotent and durable, and survives restarts.
- Only two operators can lift it. Nothing lifts it automatically.
- Freezes, suspensions, revocations and approvals take the `custody.signing_control` row exclusively. A signing decision holds it shared until its transaction commits. So a freeze waits for a decision in flight and binds every later one, and no signature is recorded after a committed freeze (test `freezes_serialize_with_signing_and_lift_only_with_two_operators`).

A freeze cannot undo a signature already recorded or a broadcast. It also cannot stop OnSwitch, which can move funds with its service key alone (§6).

## 4. Customer authorization and signing

Customers authorize through DEYPAY exactly as for internal transfers (Phase 7, unchanged):

1. The future withdrawal workflow issues a `WITHDRAWAL` challenge whose binding digest is `custody.signing_binding(...)`. The digest covers operation, customer, wallet, token on its network (asset, network, contract), canonical recipient, amount and fee.
2. The workflow consumes the resulting proof when it accepts the withdrawal and reserves funds.
3. It then calls `custody.authorize_signing`, which checks that the proof was consumed accepting exactly that `payments.transactions` row for exactly those terms. The call is idempotent on the transaction, and the authorization expires with the proof (no new lifetime is invented).

No OTP or PIN is added. The contract is mechanism-independent: custody checks the consumed proof's binding, never the challenge type. A transaction PIN, passkey or step-up confirmation adopted later under an approved policy will produce the same bound proof.

`custody.begin_signing` re-checks everything inside the signer's transaction, and the authorization is consumed by `custody.record_signature` in that same transaction. The 15 checks are:

| # | Check |
|---|---|
| 1 | Operation |
| 2 | Wallet: the active address of the wallet, and its restrictions |
| 3 | Customer: status, restrictions and KYC through `wallets.restrictions` |
| 4 | Network enabled for withdrawals |
| 5 | Token enabled for withdrawals |
| 6 | Canonical recipient on a network that needs no memo |
| 7 | Amount |
| 8 | Fee: 7 and 8 are checked against the binding and the reserved transaction |
| 9 | The customer proof |
| 10 | Policy: no reconciliation hold, plus the administrator's signing activation and per-operation ceiling |
| 11 | Freezes |
| 12 | Revocation of the proof or the authorization |
| 13 | Expiry |
| 14 | Duplicate consumption: row lock with `SKIP LOCKED` and status |
| 15 | Key lifecycle `ACTIVE` |

Decisions:

- **DEFER** leaves the authorization untouched.
- **REFUSED** and **EXPIRED** are recorded.
- Concurrent signers sign exactly once (test).
- A key that fails authentication during signing moves to `RECOVERY_REQUIRED`.
- A lost commit is reported as uncertain and never re-signed elsewhere.

**Serialization with revocation and cancellation (CUS-REV-001, PR #29 review).**

The problem: the decision used to read the customer proof and the withdrawal without locking them. A proof revocation or withdrawal cancellation could therefore commit between that read and the signature's commit.

The fix: both rows are now read only through `payments.lock_execution_authorization`.

- It is owned by the payments owner, which already updates both rows.
- It takes `FOR SHARE` row locks: on the withdrawal, then on its proof. They are held until the deciding transaction ends.
- `authorize_signing`, `begin_signing` and every re-check in `signing_material` and `record_signature` go through it.
- Any revocation or status change is an `UPDATE` of one of those rows, so it conflicts with the lock:
  - if the change commits first, the decision sees it and refuses (`authorize_signing` raises `CU007`);
  - if the decision locks first, the change waits until the signature is committed or the decision rolls back.
- No function revokes a proof or cancels a withdrawal before Phase 10, so the tests make those changes as the payments owner, on separate connections.

**Lock order in a signing transaction:**

1. `custody.signing_control` (shared);
2. the authorization row;
3. the withdrawal row;
4. its proof row;
5. the key row.

Phase 10 code that changes both a withdrawal and its proof must lock the withdrawal first. A cancellation that waited behind a recorded signature must then keep that signed authorization from ever being broadcast.

**The fencing boundary.** Today the protector unwrap and the test-only chain signer run inside this transaction, bounded by its 10 s statement and 30 s idle timeouts. If a later signer computes a signature after releasing these locks, `record_signature` stays the fence: it re-runs every check under the locks and records nothing if any fails. A signature computed in the meantime must then be discarded and never leave the signer. These locks do not protect cryptographic work done outside the transaction.

**Not lock-serialized.** Wallet and account restrictions (for example a newly inserted account restriction) are re-checked at recording, but they are not lock-serialized. Use a custody freeze for an immediate, serialized stop.

What a signature is and is not:

- A chain signer builds the transaction from the authorized intent. It never signs caller-supplied bytes, and there is no signing API.
- **Chain signing is disabled.** No production `ChainSigner` exists, no signing activation is registered, and broadcast is out of scope.
- The signer never mutates the ledger or payments.

## 5. Backup, restore, rotation and recovery

**What backups contain.** Database backups hold vault records, envelope metadata, root-key references, lifecycle, freezes and approvals. The protector's key versions must be preserved separately, by the KMS or HSM, for as long as any record references them. A root key is retired only when no record uses it; a trigger enforces this.

**Restore.**

1. Before any signer connects, the administrator runs `SELECT custody.quarantine_after_restore('<reason>')`. It places a global freeze, moves every signing-capable key to `RECOVERY_REQUIRED`, and revokes open authorizations and custody requests.
2. Each key then needs a dual-controlled `VERIFY_RECOVERY`. The signer:
   - unwraps the DEK with the referenced root-key version;
   - authenticates the envelope against its binding;
   - re-derives the address.
3. On success the key returns to `IMPORTED_ENCRYPTED`. A new `ACTIVATE_KEY` is needed before it signs, plus a dual-controlled lift of the freeze.
4. If a root-key version is missing, the job waits. A corrupt record fails the job and stays `RECOVERY_REQUIRED`.

**The four rotations are distinct:**

| Rotation | How it works | Implemented? |
|---|---|---|
| Data key | `ROTATE_DATA_KEY` re-seals one key under a fresh DEK at the next encryption version. | Yes |
| Root wrapping key | 1. The administrator marks the current root `DECRYPT_ONLY` and registers the new one `ACTIVE`. 2. `REWRAP_ROOT_KEY` rewraps DEKs in batches of 50, each a committed transaction. This is resumable: an interruption keeps finished batches. 3. The old root key retires when unused. | Yes |
| Blockchain key | `BEGIN_KEY_ROTATION` stops signing (`ROTATION_PENDING`). Moving funds on-chain to a new address is **not implemented**; then `RETIRE_KEY`. | Lifecycle only |
| Provider service key | The OnSwitch key lives in the protected secret store, outside the vault. Rotate it at OnSwitch, update the secret, restart the provider processes. | Procedure only |

## 6. OnSwitch boundaries

- `/wallet/create` returns a private key, `/wallet/export` exists, and `/wallet/transfer` moves funds with the service key alone. OnSwitch therefore holds signing authority that no local control removes (SEC-CUS-007 needs contractual and technical evidence).
- **Creation capture (DEC-051).** The signer prepares a fresh wrapped data key and commits the original provider credential under AES-256-GCM before its verification read. Only the signer can open a captured credential through a request-scoped or approved rewrap interface. Root retirement accounts for both credential and chain-key envelopes. Back up the entire database and the corresponding KEK versions together.
- The provider credential has no signing lifecycle or chain algorithm. A network address enters the customer wallet only after provider confirmation and an exact independent control proof. Existing chain keys retain their original lifecycle. Repeated export 404 and the independent Solana mismatch are documented in the [recovery procedure](ONSWITCH-WALLET-RECOVERY.md).
- **Route A** (local signing) needs verified transaction builders, a chain-state source, broadcast and reconciliation.
- **Route B is implemented and not activated** (OnSwitch-executed withdrawals; the owner chose it over local signing). The customer authorizes the exact terms through the session-bound `WITHDRAWAL` challenge and single-use proof. Before any `POST /wallet/transfer`, the withdrawal executor calls `custody.lock_provider_execution`. It holds `custody.signing_control` shared, as a signing decision does, so a committed freeze stops the submission and a later freeze waits for the claim to commit. Uncertain outcomes are reconciled and never resent. Route A stays unbuilt.
- Treat the service key as fund-moving.

## 7. Scaling

- The API stays stateless.
- Signer concurrency is the number of signer processes. Each runs one unit of work at a time with a bounded pool (`DB_MAX_CONNECTIONS`). Every claim uses PostgreSQL row locks with `SKIP LOCKED`, so processes never share work.
- Locks end with the transaction. A crashed signer's session releases them, and only committed work counts.
- Signer transactions set a 10 s statement timeout and a 30 s idle timeout, so a stalled signer cannot hold the freeze lock.
- Shutdown finishes the current unit of work first.
- No queue, mesh or new database is involved.

## 8. Threat model

"Implemented" means present in this commit and tested. "Prerequisite" means a deployment or owner item that is not done.

| Threat | Surface and boundary | Consequence | Prevention (implemented / prerequisite) | Detection | Recovery | Residual risk |
|---|---|---|---|---|---|---|
| Database theft | Disk, replica or dump | Encrypted vault exposed | **Implemented:** only envelopes and root-key references are stored; AEAD; no plaintext column. **Prerequisite:** KMS/HSM root key with IAM separate from the database | Cloud access logs (prerequisite) | Rotate root wrap key; assess exposure | Safe only while the root key is not also compromised |
| Application server compromise | Public API process | API privileges abused | **Implemented:** `deypay_app` has no custody schema access; the API binary excludes the custody crate (CI) | Audit events, database logs | Rotate API credentials | API can still create customer financial requests through existing flows |
| API credential leakage | `deypay_app` password | Same as above | **Implemented:** same grants; customer authorization proofs are still required | Database login monitoring (prerequisite) | Rotate password | — |
| Signing-service compromise | Signer host and login | Signing of authorized intents; key decryption | **Implemented:** no listener; transaction-bound authorizations only; per-transaction release of material; freezes; no table access. **Prerequisite:** isolated host, network policy, protector IAM bound to the signer identity | Audit `CUSTODY_SIGNED`, protector call logs | Global freeze; revoke signer login and protector grant; rotate keys at risk | An attacker on the host with the protector can decrypt keys it can unwrap |
| Root-key compromise | KMS/HSM | Every DEK unwrappable | **Prerequisite:** KMS/HSM policy, dual-controlled IAM | KMS audit (prerequisite) | Register a new root key, `REWRAP_ROOT_KEY`; treat keys as exposed and plan blockchain-key rotation | Old backups plus the old root key remain decryptable |
| Privileged database abuse | DBA or owner role | Vault tampering, approval forgery | **Implemented:** triggers block binding rewrites, invalid transitions, deletes and history edits; AEAD detects material swaps; signing activations are DBA-only. **Prerequisite:** DBA access review | `key_transitions` with actor `DATABASE`, audit | Quarantine, verify recovery | A superuser can disable triggers, though not decrypt without the protector |
| Insider threat | Operator login | Unauthorized activation, unfreeze | **Implemented:** dual control, digest binding, expiry, no self-approval, session-bound identity; one operator can only make protective changes | Audit events | Revoke assignment and login binding | One insider can still freeze (availability) |
| Administrator collusion | Two operators | Approved activation or unfreeze | **Implemented:** both actions audited; activation still needs DBA signing activation and the customer's proof to sign anything | Audit review (process prerequisite) | Revoke, mark compromised | Collusion with the DBA defeats in-database controls |
| Private-key export | Any interface | Key exfiltration | **Implemented:** no export action, function or column | — | — | A compromised signer with the protector |
| Replay | Authorization or proof reuse | Double withdrawal | **Implemented:** proof is single use (Phase 7); one authorization per transaction and per proof; consumed in the signing transaction | Status history | — | — |
| Concurrent duplicate requests | Two signers or operators | Double signature or decision | **Implemented:** `SKIP LOCKED` row lock and status; approval row lock (tested) | — | — | — |
| Revocation or cancellation racing a signature (CUS-REV-001) | Proof or withdrawal changed while a decision is in progress | Signature recorded after its authorization was withdrawn | **Implemented:** decisions lock the withdrawal and proof rows `FOR SHARE` until they commit; both orders tested on separate connections. **Prerequisite:** Phase 10 locks the withdrawal before the proof | — | — | A signature computed outside the locked transaction by a future signer; restriction changes are re-checked, not lock-serialized |
| Wallet ownership substitution | Import with another customer's address | Key bound to wrong owner | **Implemented:** key must derive the address; address must be the importing customer's memo-free deposit address; AAD binds customer and record | CU004/CU005 refusals | — | — |
| Cross-network key misuse | Key reused on another family | Wrong-chain signing | **Implemented:** algorithm per family, refused before any write; AAD binds network | CU001 | — | — |
| Malicious provider responses | OnSwitch data | Wrong address or key | **Implemented:** key/address derivation check; import disabled for OnSwitch | — | — | Provider still controls its own keys |
| Backup theft | Backup media | As database theft | **Implemented:** no root key in backups. **Prerequisite:** encrypted, access-controlled backups | Storage audit | As database theft | Same as database theft |
| Recovery mistakes | Restore procedure | Restored keys signing early | **Implemented:** quarantine function, dual-controlled verification and reactivation. **Prerequisite:** runbook adherence (the quarantine must be run) | Lifecycle history | Re-run quarantine | A restore that skips the quarantine before starting a signer |
| Failed rotation | Rewrap or rotation | Unreadable records | **Implemented:** verify-before-write; batch commits; integrity failure fails the job and marks the key for recovery; old root retained until unused | Job `FAILED`, audit | Retry with protector restored | Loss of the old root version before the rewrap ends |
| Freeze bypass | Direct writes, race | Signing while frozen | **Implemented:** no runtime role writes freezes; lifts need an approval (constraint); freeze lock serializes with signing (tested) | Audit | — | Superuser bypass |
| Provider service-key compromise | OnSwitch key | Provider-executed transfers | **Prerequisite:** secret store, OnSwitch IP/permission limits, contractual stop (SEC-CUS-007). Local freezes cannot stop OnSwitch | OnSwitch webhooks, reconciliation | Rotate key at OnSwitch; incident process | Unbounded until OnSwitch controls exist |

## 9. Operations guide

**Prerequisites.** These are not met, so custody stays disabled:

1. An owner-selected KMS or HSM, with a protector adapter implemented and reviewed. IAM must grant wrap and unwrap only to the signer identity.
2. An isolated signer host or container with no inbound network access.
3. Bound personal operator logins holding `deypay_custody_controller` and the custody permissions.
4. A verified chain transaction builder before any signing activation.

**First-time bootstrap** (DBA, once per environment):

1. Apply migrations, then the role scripts in order: `ledger-roles`, `wallet-roles`, `payments-roles`, `provider-roles`, `custody-roles`.
2. Apply the grant scripts in order: `ledger-grants`, `wallet-grants`, `payments-grants`, `provider-grants`, `custody-grants`. Each script aborts if its rules do not hold.
3. Create the signer login, `CREATE ROLE <login> LOGIN ... IN ROLE deypay_custody_signer`, and never grant it any other DEYPAY role. Set `statement_timeout` and `idle_in_transaction_session_timeout` on that login (`ALTER ROLE <login> SET ...`). A stalled or hostile signer session then cannot hold the proof and withdrawal locks and delay revocations.
4. Create the root key in the KMS or HSM (never generated by deployment), then register its reference: `INSERT INTO custody.root_keys(protector, key_reference, approval_reference) ...`.
5. Grant operators their roles and bind their logins.

**Routine release.**

- Apply new migrations and re-run the grant scripts. They are idempotent and self-verifying.
- Deploy the same artifacts, then restart the signer.
- No secret or privilege is reconfigured.

**Signer configuration and startup.**

| Setting | Meaning |
|---|---|
| `APP_ENV` | Environment. `staging` and `production` require TLS certificate verification. |
| `DATABASE_URL` | The signer's own login. |
| `DB_MAX_CONNECTIONS` | Connection pool size. |
| `LOG_LEVEL` | Log verbosity. |
| `CUSTODY_POLL_SECONDS` | Poll interval, 1–60 seconds. |
| `CUSTODY_KEY_PROTECTOR` | Selects the root-key protector. |

`deypay-custody-signer --check`:

1. Validates configuration.
2. Verifies the login acts as `deypay_custody_signer`, is not a superuser, and is not the API, operator or owner.
3. Selects the protector.

It exits non-zero while no protector exists. No health endpoint is exposed.

**Recovery.** Follow §5 and the approvals in §3.

**Rollback limits.**

- Migrations are forward-only, and a code rollback must keep the custody schema.
- Rolling back the signer is safe: authorizations are consumed only at commit.
- Never restore an older database without the quarantine.
- Never delete a root-key version while `custody.wallet_keys` references it.

**Incident response.**

1. Suspected signer compromise:
   1. Place a global freeze.
   2. Revoke the signer login and its protector grant.
   3. Rotate the root key and rewrap.
   4. Mark exposed keys compromised. Funds migration is a separate, unimplemented procedure.
2. Suspected OnSwitch key compromise: rotate it at OnSwitch and in the secret store, and stop provider processes. The local freeze does not stop OnSwitch.
3. Operator compromise: revoke the assignment and the login binding, then review `audit.audit_events` and `custody.key_transitions`.
