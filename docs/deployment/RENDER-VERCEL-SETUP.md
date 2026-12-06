# Render backend and Vercel frontend

Configure one image-backed Render web service per environment. Use its existing environment-specific PostgreSQL database. Set the backend image to the digest of the reviewed `deypay-api` image, the health check path to `/health/ready` and `APP_ENV` to staging or production. Keep the image entrypoint. The platform terminates HTTPS and passes HTTP to `PORT`. Use the same image for AWS or the Docker stack.

The image requires root for bootstrap, UID/GID transitions, chown, signaling its own children, dropping capability bounds, Linux seccomp and a writable private `/run/deypay`. Confirm these platform features in an authorized acceptance window before admitting customers. The app exits on isolation setup failures. Supply scoped secrets as server-side environment variables. Give each enabled workload its separate database login, verified TLS, private root certificate where required and the configured role grants. [Runtime configuration](../engineering/RUNTIME.md)

Point the OnSwitch callback directly to `https://<backend-host>/api/v1/webhooks/onswitch`. Use the approved environment and matching service key. An authenticated inbox receipt records an observation. Crediting or settlement requires separately verified evidence and the database gates.

Configure Vercel with the `frontend` root, `DEYPAY_EDGE_PROXY=1` and the single server-side HTTPS `API_BASE_URL` before building. Set the approved browser origin in the authentication release and its Core/Auth settings. Browser requests use same-origin URLs and the existing secure session cookie.

Staging's 28 migrations through `202612050001` were verified on PR #39's merge SHA `63c7d0536f73e3d68876be8b0fa545f5501bef50`. The new Auth confirmation grants require a separate authorized rollout. Apply the versioned payments and withdrawal grant scripts under the existing administrative procedure with access drained. Verify both role matrices before opening the new backend. Rollback requires a compatible matching application and role assignment. [Hosted initialization evidence](https://github.com/Kenule-Africa/Daypay/actions/runs/47511081721)
