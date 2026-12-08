import { execFileSync } from "node:child_process";
import { pathToFileURL } from "node:url";
export function verify(model, budget = 32, databaseLimit = 60) {
  const services = model.services;
  if (Object.keys(services).sort().join(",") !== "api,frontend,ingress,postgres") throw Error("Expected exactly four services");
  if (services.api.ports?.length || services.postgres.ports?.length || services.frontend.ports?.length) throw Error("Only local TLS ingress may publish a port");
  if (!services.api.read_only || !services.api.security_opt.includes("no-new-privileges:true") || !services.api.cap_drop.includes("ALL")) throw Error("Missing runtime isolation");
  if (services.frontend.environment?.DATABASE_URL) throw Error("Unexpected frontend database credential");
  for (const [name, service] of Object.entries(services)) {
    if (name !== "api" && (service.volumes ?? []).some(v => v.source === "outbox")) throw Error("Only the API may mount the local email outbox");
  }
  const screening = (services.api.volumes ?? []).find(v => v.target === "/opt/deypay/screening");
  if (screening && !screening.read_only) throw Error("The screening dataset must be mounted read-only");
  const replicas = Number(services.api.deploy?.replicas ?? 1);
  if (!Number.isSafeInteger(replicas) || replicas < 1 || replicas*budget+10>databaseLimit) throw Error("Database connection budget exceeded");
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const data = execFileSync("docker", ["compose","-p",process.argv[2],"--env-file",process.env.DEYPAY_DOCKER_CONFIG+"/images.env","-f","compose.yaml","config","--format","json"],{stdio:["ignore","pipe","inherit"]});
  const model = JSON.parse(data);
  verify(model, Number(model.services.api.environment.DEYPAY_POOL_BUDGET ?? 32), Number(process.env.PG_CONNECTIONS ?? 60));
}
