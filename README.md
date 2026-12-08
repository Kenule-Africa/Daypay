# DEYPAY

DeyPay runs a single Rust backend image with isolated Core, Auth and FinOps processes, one PostgreSQL database per environment and a Next.js frontend. Every financial product uses the same double-entry ledger. The private custody signer runs under its own operating-system and database identity.

- [Start and update the Docker stack from Windows Git Bash](docs/engineering/LOCAL-DEVELOPMENT.md): `dp init`, `dp pull`, `dp local-auth`, then register and verify through `dp mail`
- [Local email outbox for verification and password reset](docs/engineering/LOCAL-EMAIL-VERIFICATION.md)
- [Password policy and local screening](docs/engineering/LOCAL-DEVELOPMENT.md#61-password-policy-and-local-screening): 8–128 characters with upper, lower, number and special; screened at submission; the local dataset is workstation coverage only
- [Decommission the legacy native Windows environment](docs/engineering/LOCAL-DEVELOPMENT.md#11-decommission-the-legacy-native-environment): dry run by default, destructive run only from an administrator PowerShell
- [Backend runtime, credentials and operations](docs/engineering/RUNTIME.md)
- [Render and Vercel configuration](docs/deployment/RENDER-VERCEL-SETUP.md)
- [Engineering status and activation gates](docs/engineering/HANDOFF.md)
- [Product requirements](docs/01-FRS.md) and [implementation roadmap](docs/08-IMPLEMENTATION-PLAN.md)
