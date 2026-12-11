import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { maintenanceGate, parseManifest, rollbackDecision } from "./production-deploy.mjs";

const root = new URL("..", import.meta.url);

test("a manifest accepts only the nine verified release fields", () => {
  const text = [
    "REVISION=0123456789abcdef0123456789abcdef01234567",
    "DEYPAY_API_IMAGE=ghcr.io/kenule-africa/deypay-api@sha256:" + "a".repeat(64),
    "DEYPAY_FRONTEND_IMAGE=ghcr.io/kenule-africa/deypay-frontend@sha256:" + "b".repeat(64),
    "API_ID=sha256:" + "c".repeat(64),
    "FRONTEND_ID=sha256:" + "d".repeat(64),
    "API_MANIFEST_ID=sha256:" + "e".repeat(64),
    "FRONTEND_MANIFEST_ID=sha256:" + "f".repeat(64),
    "NGINX_IMAGE=nginx@sha256:" + "1".repeat(64),
    "POSTGRES_IMAGE=postgres@sha256:" + "2".repeat(64),
  ].join("\n");
  assert.equal(parseManifest(text).REVISION.length, 40);
  assert.throws(() => parseManifest(text + "\nDATABASE_URL=postgres://secret"), /Unknown release field/);
  assert.throws(() => parseManifest(text.replace("nginx@", "nginx:latest ")), /base image/);
});

test("an incompatible migration is refused unless the API was drained", () => {
  assert.equal(maintenanceGate({ pending: ["202612100001"], incompatible: ["202612100001"], maintenance: false }).action, "refuse");
  assert.equal(maintenanceGate({ pending: ["202612100001"], incompatible: ["202612100001"], maintenance: true }).action, "proceed");
  assert.equal(maintenanceGate({ pending: ["202612100002"], incompatible: ["202612100001"], maintenance: false }).action, "proceed");
});

test("rollback never restores a database and refuses a newer schema", () => {
  assert.equal(rollbackDecision({ previousMigrations: ["1"], appliedMigrations: ["1"], healthy: true }).action, "record");
  assert.equal(rollbackDecision({ previousMigrations: ["1"], appliedMigrations: ["1"], healthy: false }).action, "rollback-images");
  const refused = rollbackDecision({ previousMigrations: ["1"], appliedMigrations: ["1", "2"], healthy: false });
  assert.equal(refused.action, "refuse-rollback");
  assert.match(refused.reason, /not restored/);
  assert.equal(rollbackDecision({ previousMigrations: [], appliedMigrations: ["1"], healthy: false }).action, "refuse-rollback");
});

test("a second deployment cannot take the lock", { skip: process.platform === "win32" }, () => {
  const script = spawnSync("bash", ["-c", `
    set -euo pipefail
    command -v flock >/dev/null
    command -v timeout >/dev/null
    dir=$(mktemp -d)
    # A different process holds the lock for the whole check. flock is per
    # process, so a second attempt in this same shell would succeed.
    flock "$dir/deploy.lock" sleep 15 &
    holder=$!
    held=
    for _ in $(seq 1 50); do
      if timeout 0.2 flock --nonblock "$dir/deploy.lock" true; then
        sleep 0.05
      else
        held=1
        break
      fi
    done
    test "$held" = 1
    set +e
    timeout 3 flock --nonblock "$dir/deploy.lock" true
    code=$?
    set -e
    echo "second lock exit $code" >&2
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    # 1: refused. 0: a second deploy could proceed. 124: --nonblock was ignored.
    test "$code" -eq 1
  `], { encoding: "utf8" });
  assert.equal(script.status, 0, script.stderr || script.stdout);
});

test("production ingress redacts secrets and isolates the admin host", () => {
  const nginx = readFileSync(new URL("infrastructure/production/nginx.conf", root), "utf8");
  assert.match(nginx, /\$log_path/);
  assert.doesNotMatch(nginx, /\$http_cookie|\$http_authorization|\$request_body|\$query_string/);
  assert.match(nginx, /proxy_set_header X-Real-IP \$remote_addr;/);
  assert.doesNotMatch(nginx, /real_ip_header|set_real_ip_from/);
  assert.match(nginx, /location \^~ \/admin \{ return 404; \}/);
  assert.match(nginx, /location \^~ \/api\/v1\/admin\/ \{ return 404; \}/);
  assert.match(nginx, /server_name admin\.deypay\.app;/);
  assert.match(nginx, /limit_req zone=admin_auth burst=20 nodelay;/);
  assert.match(nginx, /location \^~ \/health\/ \{ return 404; \}/);
});

test("production compose keeps data services off the public network", () => {
  const compose = readFileSync(new URL("infrastructure/production/compose.yaml", root), "utf8");
  assert.match(compose, /ipv4_address: 172\.30\.10\.8/);
  assert.doesNotMatch(compose, /5432:5432|8000:8000|3000:3000/);
  assert.match(compose, /mem_limit: 560m/);
  assert.match(compose, /archive_mode=on/);
});

test("the provider template names the runtime's provider settings", () => {
  const example = readFileSync(new URL("infrastructure/production/runtime.env.example", root), "utf8");
  const rust = readFileSync(new URL("backend/crates/deypay-runtime/src/isolation/mod.rs", root), "utf8");
  for (const key of ["ONSWITCH_SERVICE_KEY", "BREVO_API_KEY", "BREVO_WEBHOOK_TOKEN", "DIDIT_API_KEY", "DIDIT_WEBHOOK_SECRET", "POLYGON_RPC_URL", "SOLANA_RPC_URL", "ADMIN_MFA_KEY", "CUSTODY_KEK"]) {
    assert.match(example, new RegExp(`^${key}=CHANGE_ME$`, "m"));
    assert.match(rust, new RegExp(key));
  }
});
