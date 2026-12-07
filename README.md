# DEYPAY

DeyPay runs a single Rust backend image with isolated Core, Auth and FinOps processes, one PostgreSQL database per environment and a Next.js frontend. Every financial product uses the same double-entry ledger. The private custody signer runs under its own operating-system and database identity.

- [Start and update the Docker stack from Windows Git Bash](docs/engineering/LOCAL-DEVELOPMENT.md)
- [Backend runtime, credentials and operations](docs/engineering/RUNTIME.md)
- [Render and Vercel configuration](docs/deployment/RENDER-VERCEL-SETUP.md)
- [Engineering status and activation gates](docs/engineering/HANDOFF.md)
- [Product requirements](docs/01-FRS.md) and [implementation roadmap](docs/08-IMPLEMENTATION-PLAN.md)
