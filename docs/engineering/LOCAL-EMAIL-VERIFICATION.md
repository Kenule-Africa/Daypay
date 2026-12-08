# Local email outbox: verification and password reset

The Docker deployment delivers local verification (IMP-P3-002) and password-reset (IMP-P3-008) messages to a private outbox instead of an email provider. Use it on a workstation or in CI. It is not evidence of external email delivery: IMP-P3-002 stays In testing until a real Resend message is delivered and confirmed in staging.

## How it works

`dp local-auth` ([Local Deployment Guide §6](LOCAL-DEVELOPMENT.md#6-enable-local-authentication-registration-and-email)) enables the existing Email workload with `EMAIL_EMAIL_PROVIDER=outbox`. The workload runs the production `VerificationWorker` and `RecoveryWorker`. Each job is dispatched, claimed, signed with the dedicated HMAC key, prepared and finished exactly as in a hosted environment. The only difference is the delivery adapter: `deypay_providers::resend::LocalOutbox` writes the message to a file rather than calling Resend.

- **Storage.** Messages live in the `outbox` Docker volume mounted at `/var/lib/deypay/outbox` in the API container. The volume survives `down`, restarts and image updates. No bind mount, extra container or Windows account is involved.
- **Isolation.** On every start the supervisor sets the directory to owner UID 10104 (the Email workload) and mode `0700`. The worker refuses a directory that grants group or other access. Core, Auth, webhook intake, the gateway and other workloads run under different UIDs and cannot list or read it. CI checks this for UIDs 10101, 10102, 10103 and 10108.
- **Writes.** The file name is the durable message UUID (`<id>.txt`), never content. A message is staged as `.<id>.tmp` with mode `0600`, flushed to disk, then published with a hard link that cannot overwrite an existing file. A retried or reclaimed job regenerates byte-identical content because the token keys persist, so the retry is accepted without a duplicate. Different content under an existing ID is refused as a permanent failure.
- **Tokens.** PostgreSQL stores only token digests. A link works once. Verification links expire after 15 minutes and reset links after 30, as before. A resend supersedes the previous verification link. A reset signs the account out everywhere. The new password must meet the enrollment policy and pass screening ([guide §6.1](LOCAL-DEVELOPMENT.md#61-password-policy-and-local-screening)). A rejected password (422) or unavailable screening (503) does not consume the link, so the same message can be used again.
- **Logs.** Worker logs contain message IDs and outcomes only. They never contain addresses, links or tokens.
- **Environment.** Only `APP_ENV=local` or `test` can select the outbox. In staging and production, the supervisor refuses to start the Email workload with it, and the worker accepts only Resend. The directory path is set by the supervisor and cannot be configured through `runtime.env`.

## Use

Run the following in the deployment checkout after loading the session block in [§2 of the guide](LOCAL-DEVELOPMENT.md#2-prepare-the-deployment-checkout).

```bash
dp mail                 # list: message ID, UTC time, recipient, subject (newest first)
dp mail show latest     # print the newest message
dp mail show <id>       # print one message
dp mail delete <id>     # remove a message you have used
```

The helper reads the outbox **as the Email workload's own identity** (`docker compose exec --user 10104:10104`). It never copies messages to the Windows filesystem. Open the link from the message in the browser. Use `/verify-email` and select **Verify email**, or use `/reset-password` and choose a new password. The workers usually publish a message within a few seconds.

Treat links as passwords. Do not paste them into chats, tickets or logs, and delete each message after use. Never point the outbox at a hosted database.

## Replaced workflow

Earlier workstation runs used a Cargo example (`local_verification_outbox`) and a native Windows environment with separate service accounts. Both are retired. The example was removed and its delivery logic now lives in `LocalOutbox`. To remove the native environment, see [legacy decommissioning](LOCAL-DEVELOPMENT.md#11-decommission-the-legacy-native-environment).
