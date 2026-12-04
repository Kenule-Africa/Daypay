// Reads the effective model privately. Never dump Compose's resolved environment.
import { execFileSync } from "node:child_process";
import assert from "node:assert/strict";

export function verify(model, capacity, reserve) {
  const api = model.services.api;
  assert.ok(api && model.services.frontend && model.services.ingress, "Core services are required");
  assert.ok(["production", "staging", "test"].includes(api.environment.APP_ENV), "Invalid release APP_ENV");
  assert.match(model.services.ingress.environment.DEYPAY_HOST, /^(?=.{1,253}$)(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)*[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$/);
  assert.match(model.services.ingress.environment.WEBHOOK_RATE, /^[1-9]\d{0,5}r\/[sm]$/);
  const webhooks = model.services.webhooks;
  if (webhooks) {
    const attached = Object.keys(webhooks.networks ?? {});
    assert.ok(
      attached.length > 0 && attached.every(network => model.networks?.[network]?.internal === true),
      "Webhook receiver networks must be internal-only",
    );
  }
  assert.ok(Number.isInteger(capacity) && Number.isInteger(reserve) && reserve > 0 && reserve < capacity, "Invalid database connection budget");
  let total = 0;
  const users = new Set();
  for (const [name, service] of Object.entries(model.services)) {
    if (name !== "ingress") assert.ok(!service.ports?.length, "Unexpected public service port");
    if (name === "postgres" || name === "ingress") assert.match(service.image, /@sha256:[a-f0-9]{64}$/);
    if (name === "postgres") continue;
    assert.ok(service.user && !users.has(service.user) && !service.user.startsWith("0:"), "Runtime identities must be distinct");
    users.add(service.user);
    if (name === "ingress") continue;
    assert.match(service.image, /:[a-f0-9]{40}$/);
    assert.equal(service.image.slice(-40), api.image.slice(-40), "Mixed source revisions");
    if (name === "frontend") continue;
    const pool = Number(service.environment.DB_MAX_CONNECTIONS);
    const grace = Number(service.environment.SHUTDOWN_GRACE_SECONDS);
    assert.ok(Number.isInteger(pool) && pool >= 1 && pool <= 100, "Invalid database pool");
    assert.ok(Number.isInteger(grace) && grace >= 1 && grace < 90, "Process drain must fit the container grace period");
    const replicas = Number(service.scale ?? service.deploy?.replicas ?? 1);
    assert.ok(Number.isInteger(replicas) && replicas >= 1);
    total += pool * replicas;
    for (const key of [
      "DATABASE_URL",
      "ONSWITCH_SERVICE_KEY",
      "RESEND_API_KEY",
      "EMAIL_VERIFY_TOKEN_KEY",
      "PASSWORD_RESET_TOKEN_KEY",
      "POLYGON_RPC_URL",
      "SOLANA_RPC_URL",
    ]) {
      assert.ok(!(key in service.environment), "Inject credential values through the assigned secret mount");
    }
  }
  assert.ok(total + reserve <= capacity, "Runtime pools and reserved connections exceed PostgreSQL capacity");
  return total;
}

if (process.argv[1] && import.meta.url === (await import("node:url")).pathToFileURL(process.argv[1]).href) {
  const output = execFileSync("docker", ["compose", "-f", "compose.release.yaml", "config", "--format", "json"], { encoding: "utf8" });
  const model = JSON.parse(output);
  const total = verify(model, Number(process.env.PG_CONNECTIONS), Number(process.env.PG_RESERVED_BUDGET));
  for (const name of ["api", "frontend"]) {
    const label = execFileSync("docker", ["image", "inspect", "--format", '{{index .Config.Labels "org.opencontainers.image.revision"}}', model.services[name].image], { encoding: "utf8" }).trim();
    assert.equal(label, model.services.api.image.slice(-40), "Release image label mismatch");
  }
  console.log(`Runtime pool budget: ${total} connections`);
}
