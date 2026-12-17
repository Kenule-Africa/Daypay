# Administrative roles and permissions

Source of truth: `backend/migrations/202612100001_administration.sql` (catalogue and role grants) and the earlier permission rows in `audit.admin_permissions`. Every administrative SQL function checks its named permission for the operator that `admin.bind()` established from a verified session (DEC-045). The console hides what a role cannot use, but the database enforces it. The console filter is a convenience, not the control.

An administrator may hold several roles; effective permissions are their union. Roles are granted only through a two-person `ROLE_GRANT` request and can be removed at once by `ADMIN_ROLE_MANAGE`. Assignments are history: revoked, never deleted.

## Roles

| Role | Purpose | Financial authority |
|---|---|---|
| `PLATFORM_ADMINISTRATION` | Administrator accounts, roles, audit, configuration | None |
| `SECURITY_OPERATIONS` | Administrator security, sessions, audit, emergency controls, provider and email diagnostics | Suspend and restore new operations only |
| `COMPLIANCE_OPERATIONS` | Identity review, restrictions, deposit screening, notes | Restrictions stop spending; no money moves |
| `FINANCE_OPERATIONS` | Transactions, reviews, refunds, corrections, reconciliation, revenue | Proposes and approves under dual control |
| `TREASURY_OPERATIONS` | Custody positions, revenue wallet, ledger accounts, reconciliation | View and reconcile only |
| `CUSTOMER_SUPPORT` | Support cases with the minimum customer and transaction context | None |
| `READ_ONLY_AUDITOR` | Read-only records and the audit log | None |

## Matrix

`●` held. Permissions marked † need a recent authenticator confirmation (step-up, 5 minutes). Permissions marked ‡ need a second administrator; the requester can never approve their own request.

| Permission | Platform | Security | Compliance | Finance | Treasury | Support | Auditor |
|---|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| `DASHBOARD_VIEW` | ● | ● | ● | ● | ● | ● | ● |
| `ADMIN_DIRECTORY_VIEW` | ● | ● | | | | | ● |
| `ADMIN_PROVISION` †‡ | ● | | | | | | |
| `ADMIN_ROLE_MANAGE` † (grant ‡) | ● | | | | | | |
| `ADMIN_STATUS_CONTROL` † (reactivation ‡) | ● | ● | | | | | |
| `ADMIN_SESSION_CONTROL` | ● | ● | | | | | |
| `AUDIT_VIEW` | ● | ● | | | | | ● |
| `CONFIGURATION_VIEW` | ● | ● | | | | | ● |
| `CUSTOMER_VIEW` (masked) | | ● | ● | ● | | ● | ● |
| `CUSTOMER_PII_VIEW` † (audited reveal) | | | ● | | | | |
| `CUSTOMER_RESTRICT` † | | | ● | | | | |
| `CUSTOMER_RESTRICTION_APPROVE` †‡ (lift) | | | ● | | | | |
| `CUSTOMER_SESSION_REVOKE` | | ● | ● | | | | |
| `CUSTOMER_NOTE` | | | ● | ● | | ● | |
| `COMPLIANCE_VIEW` | | | ● | | | | ● |
| `KYC_REVIEW_VIEW` | | | ● | | | | ● |
| `KYC_REVIEW_DECIDE` †‡ | | | ● | | | | |
| `DEPOSIT_SCREENING_DECIDE` † | | | ● | | | | |
| `TRANSACTION_VIEW` | | | ● | ● | ● | ● | ● |
| `TRANSACTION_EXPORT` † (audited, 5,000 rows) | | | | ● | | | |
| `LEDGER_VIEW` | | | | ● | ● | | ● |
| `LEDGER_CORRECTION_REQUEST` † | | | | ● | | | |
| `LEDGER_CORRECTION_APPROVE` †‡ | | | | ● | | | |
| `RECONCILIATION_OPERATE` | | | | ● | ● | | |
| `DEPOSIT_REVIEW_RESOLVE` † | | | | ● | | | |
| `WITHDRAWAL_REVIEW_REQUEST` † | | | | ● | | | |
| `WITHDRAWAL_REVIEW_APPROVE` †‡ | | | | ● | | | |
| `REVENUE_VIEW` | | | | ● | ● | | ● |
| `TREASURY_VIEW` | | | | ● | ● | | ● |
| `PROVIDER_OPERATIONS_VIEW` | | ● | | ● | ● | | ● |
| `PROVIDER_OPERATIONS_RECOVER` † | | | | ● | | | |
| `NOTIFICATION_VIEW` | | ● | | | | ● | ● |
| `SUPPORT_CASE_VIEW` | | | ● | ● | | ● | ● |
| `SUPPORT_CASE_RESPOND` | | | | | | ● | |
| `EMERGENCY_SUSPEND` † | | ● | ● | ● | ● | | |
| `EMERGENCY_RESTORE` †‡ | | ● | | | | | |

The step-up and dual-control markings follow the SQL routines (`admin.sensitive_actor`, `admin.request_approval`, and the existing financial routines); the routines are authoritative if this table and the code ever disagree.

## What no role can do

- Edit a balance, a posted journal or an audit event. Corrections post new reversal or adjustment journals after a second approval (DEC-046).
- Approve identity verification without correlated provider evidence (DEC-042 §9, DEC-043; `KY424` / `KY422`). There is no "mark approved".
- Force a deposit, withdrawal or payment to complete, fail or release. Reviews offer only the bounded resolutions of the existing routines.
- Replay a webhook or retry an arbitrary job. Only a dead-lettered provider status check can be requeued; it re-reads the provider and moves no money.
- Act as another administrator, or act for themselves on their own account (suspension, reset, role grant).
- Read MFA secrets, recovery codes, password hashes, provider credentials or custody keys.

## DEC-056 · Revenue read recovery

Revenue monitoring uses `REVENUE_VIEW`. Open case totals require reconciliation or ledger access. Rechecking also requires `PROVIDER_OPERATIONS_RECOVER`, recent MFA and an audited reason (`REVENUE_READ_REQUESTED`). Finance can schedule a failed read. Treasury and audit access alone cannot. The gateway cannot update schedules directly or publish results.

## DEC-062 · Withdrawal rechecks

`PROVIDER_OPERATIONS_RECOVER` also allows one operator to request a fresh check of a withdrawal the workers are still investigating (`POST /api/v1/admin/withdrawals/{id}/rechecks`). It needs an audited reason and is limited to one a minute per withdrawal and thirty a minute in all. It moves no money and decides nothing, so it needs no second administrator. Withdrawal and payment resolutions keep dual control.
