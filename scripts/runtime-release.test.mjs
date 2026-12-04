import assert from "node:assert/strict";
import { test } from "node:test";
import { verify } from "../infrastructure/runtime/verify-release.mjs";

const digest = "a".repeat(64);
const revision = "b".repeat(40);
function config() {
  return { services: {
    api: { user: "10101:10101", image: "api:" + revision, environment: { APP_ENV: "test", DB_MAX_CONNECTIONS: "4", SHUTDOWN_GRACE_SECONDS: "75" } },
    frontend: { user: "10106:10106", image: "frontend:" + revision },
    ingress: { user: "10108:10108", image: "nginx@sha256:" + digest, environment: { DEYPAY_HOST: "pay.example.test", WEBHOOK_RATE: "5r/s" } },
  } };
}
test("release accounts for replicas, reserved connections and drain time", () => {
  const model = config();
  model.services.api.deploy = { replicas: 2 };
  assert.equal(verify(model, 10, 2), 8);
  assert.throws(() => verify(model, 9, 2));
  model.services.api.environment.SHUTDOWN_GRACE_SECONDS = "90";
  assert.throws(() => verify(model, 10, 2));
});
test("release refuses mixed revisions, shared identities, public backend ports and inline credentials", () => {
  for (const mutate of [
    s => { s.frontend.image = "web:" + "c".repeat(40); },
    s => { s.api.ports = [{ published: "8000" }]; },
    s => { s.frontend.user = s.api.user; },
    s => { s.api.environment.DATABASE_URL = "test"; },
    s => { s.api.environment.POLYGON_RPC_URL = "https://rpc.example.invalid/test"; },
    s => { s.ingress.environment.DEYPAY_HOST = "a b"; },
  ]) {
    const model = config();
    mutate(model.services);
    assert.throws(() => verify(model, 100, 10));
  }
});
test("webhook receiver is attached only to internal networks", () => {
  const model = config();
  model.networks = {
    "webhooks-db": { internal: true },
    "webhook-edge": { internal: true },
  };
  model.services.webhooks = {
    user: "10103:10103",
    image: "webhooks:" + revision,
    environment: { DB_MAX_CONNECTIONS: "2", SHUTDOWN_GRACE_SECONDS: "75" },
    networks: { "webhooks-db": null, "webhook-edge": null },
  };
  assert.equal(verify(model, 100, 10), 6);
  model.networks["webhooks-db"].internal = false;
  assert.throws(() => verify(model, 100, 10), /internal-only/);
});
