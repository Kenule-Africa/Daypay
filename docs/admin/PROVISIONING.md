# Administrator bootstrap, provisioning and recovery

No administrator, password or authenticator is seeded by any migration, image or script. Every account starts as a one-time invitation and is completed by its holder, who sets a password (12–128 characters with upper- and lower-case letters, a digit and a special character) and enrolls a TOTP authenticator before the account can act (DEC-044).

## 1. First administrators (bootstrap)

Run once per environment, under change control, by the **database administrator** — never by the running service, whose login cannot create administrators.

**Hosted environments**

```sh
DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL=postgres://<dba>@<host>/<db>?sslmode=verify-full \
ADMIN_ORIGIN=https://admin.deypay.app \
deypay-admin bootstrap --email <work email> --name '<display name>' \
  --roles PLATFORM_ADMINISTRATION --approval <change ticket>
```

- Prints the invitation link once: `https://<admin origin>/admin/invitation#<token>`. The token sits in the URL fragment, so browsers never send it to a server, proxy or log. Only its SHA-256 is stored.
- The link expires after 24 hours and is single-use. Deliver it over a separate trusted channel, never in the same message as the email address.
- `--approval` records the owner's change reference in the audit log (`ADMIN_BOOTSTRAPPED`).
- Bootstrap at least **two** administrators with provisioning authority. Every later account, role grant, reset and reactivation needs a second person.
- Bootstrap refuses an email that already belongs to any user, customer or administrator.

**Local (`APP_ENV=local`)**

```sh
dp admin-console     # migrates, creates the admin lane login, a local MFA key and enables the lane
dp admin-invite you@example.com 'Your Name' PLATFORM_ADMINISTRATION LOCAL-1
```

`admin-invite` uses the same database function and prints the link once. Both commands refuse any environment other than `local`.

## 2. Accepting an invitation

1. Open the link. The page reads the token from the fragment, then removes it from the address bar and history.
2. Choose a password (12–128 characters with upper- and lower-case letters, a digit and a special character).
3. Scan the QR code or type the key into an authenticator app (RFC 6238, SHA-1, 6 digits, 30 seconds), then confirm with a current code.
4. Store the ten recovery codes. They are shown once, stored only as hashes, and each works once.

Until enrollment is confirmed the session can do nothing else. The invitation cannot be reused.

## 3. Further administrators

Approvals page → *New request* → `ADMIN_PROVISION` with `{"email","display_name","roles":[…]}` (or Administrators → *Invite an administrator*). A **different** administrator with `ADMIN_PROVISION` approves after a fresh authenticator confirmation. The approver receives the one-time invitation link in the approval response. It is not stored and not shown again. Requests expire after 24 hours.

## 4. Lost authenticator, lost password, lost recovery codes

There is no self-service reset and no support override.

- **Recovery code.** If the authenticator is lost but a recovery code remains, sign in with it, then replace the authenticator under *Your security*. Replacing it issues new recovery codes and ends other sessions.
- **Reset.** Otherwise another administrator files `ADMIN_RESET` for the account, and a different administrator with `ADMIN_PROVISION` approves it. Approval revokes the old password, authenticator, recovery codes and sessions, and issues a new one-time invitation link.
- **Suspended or locked.** Five failed second-factor attempts lock the account for 15 minutes. Suspension is immediate and ends every session; reactivation needs `ADMIN_REACTIVATE` approved by a second administrator.

## 5. Offboarding

Suspend the account (immediate), remove its roles, and end its sessions. Accounts and their history are never deleted.

## 6. Secrets

| Secret | Where | Never |
|---|---|---|
| `ADMIN_MFA_KEY` (seals TOTP secrets, AES-256-GCM) | Deployment secret store → file readable only by uid 10115 | In Git, logs, the database or any other lane |
| Admin lane database URL (`ADMIN_DATABASE_URL`) | Deployment secret store | A database owner or superuser login |
| `DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL` | DBA's workstation, for the bootstrap command only | In the running service's environment |

Rotating `ADMIN_MFA_KEY` makes existing authenticators unreadable: every administrator must then be reset. Plan rotations as a reset of all administrators.
