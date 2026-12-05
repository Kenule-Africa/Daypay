// The Render Blueprints (render/staging.yaml, render/production.yaml) describe
// one topology: a public deypay-core web service and a restricted deypay-finops
// worker. Staging and production may differ only in names, deploy trigger,
// plan, region and the listed environment values; secrets are never committed;
// each service receives only its own identities.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const root = new URL("../", import.meta.url);
const read = path => readFileSync(new URL(path, root), "utf8");

/** Parses the Blueprint subset used here: services, scalars, buildFilter paths and envVars. */
function blueprint(text) {
  const services = [];
  let service, env, list;
  for (const raw of text.split("\n")) {
    const line = raw.replace(/\s+#.*$/, "").replace(/^\s*#.*$/, "");
    if (!line.trim()) continue;
    const indent = line.search(/\S/);
    const item = line.trim().startsWith("- ");
    const body = line.trim().replace(/^- /, "");
    const [key, ...rest] = body.split(":");
    const value = rest.join(":").trim().replace(/^"(.*)"$/, "$1");
    if (indent === 0) {
      assert.equal(body, "services:", `unexpected top-level entry: ${body}`);
    } else if (indent === 2 && item) {
      service = { [key]: value, env: [], paths: [] };
      services.push(service);
      list = null;
    } else if (indent === 4) {
      list = value === "" ? key : null;
      if (list === null) service[key] = value;
    } else if (indent === 6 && list === "buildFilter") {
      assert.equal(body, "paths:");
    } else if (indent === 8 && list === "buildFilter") {
      service.paths.push(body);
    } else if (indent === 6 && item && list === "envVars") {
      assert.equal(key, "key");
      env = { key: value };
      service.env.push(env);
    } else if (indent === 8 && list === "envVars") {
      env[key] = value;
    } else {
      assert.fail(`unexpected line: ${raw}`);
    }
  }
  return services;
}

/** The string constants of `name` in backend/crates/deypay-api/src/runtime.rs. */
function rustList(name) {
  const source = read("backend/crates/deypay-api/src/runtime.rs");
  const match = source.match(new RegExp(`pub const ${name}: \\[&str; \\d+\\] = \\[([^\\]]*)\\]`));
  assert.ok(match, `${name} not found`);
  return [...match[1].matchAll(/"([A-Z0-9_]+)"/g)].map(m => m[1]);
}

const staging = blueprint(read("render/staging.yaml"));
const production = blueprint(read("render/production.yaml"));
const SERVICE_DIFFERENCES = new Set(["name", "autoDeployTrigger", "plan", "region"]);
const VALUE_DIFFERENCES = new Set(["APP_ENV", "ONSWITCH_ENVIRONMENT", "CUSTODY_PROVISIONING_ENABLED"]);
// A path to a secret file (`*_FILE`) and the protector name are not secrets.
const secret = key => /(DATABASE_URL|_KEY|KEK|RPC_URL|TOKEN)/.test(key) && !/(_FILE|_PROTECTOR)$/.test(key);

test("staging and production deploy the same three services", () => {
  for (const services of [staging, production]) {
    assert.deepEqual(services.map(s => [s.type, s.runtime, s.dockerfilePath, s.dockerContext]), [
      ["web", "docker", "backend/deploy/core.Dockerfile", "backend"],
      ["web", "docker", "backend/deploy/auth.Dockerfile", "backend"],
      ["worker", "docker", "backend/deploy/finops.Dockerfile", "backend"],
    ]);
  }
  staging.forEach((service, index) => {
    const other = production[index];
    for (const key of new Set([...Object.keys(service), ...Object.keys(other)])) {
      if (SERVICE_DIFFERENCES.has(key)) continue;
      if (key === "env") {
        assert.deepEqual(other.env.map(e => e.key), service.env.map(e => e.key), `${service.name} variables`);
        service.env.forEach((variable, i) => {
          if (VALUE_DIFFERENCES.has(variable.key)) return;
          assert.deepEqual(other.env[i], variable, `${service.name} ${variable.key}`);
        });
      } else {
        assert.deepEqual(other[key], service[key], `${service.name} ${key}`);
      }
    }
  });
  assert.match(staging[0].name, /-staging$/);
  assert.match(production[0].name, /-production$/);
  assert.equal(production[0].autoDeployTrigger, "off");
});

test("environment values match each environment", () => {
  for (const [services, app] of [
    [staging, "staging", "sandbox"],
    [production, "production", "production"],
  ]) {
    for (const service of services) {
      const value = key => service.env.find(e => e.key === key)?.value;
      assert.equal(value("APP_ENV"), app);
      assert.equal(value("ONSWITCH_ENVIRONMENT"), undefined);
    }
  }
  const provisioning = services => services[2].env.find(e => e.key === "CUSTODY_PROVISIONING_ENABLED").value;
  assert.equal(provisioning(production), "false", "production provisioning waits for its approvals");
});

test("secrets are never committed and no process uses the database owner login", () => {
  for (const file of ["render/staging.yaml", "render/production.yaml"]) {
    const settings = read(file)
      .split("\n")
      .filter(line => !line.trim().startsWith("#"))
      .join("\n");
    assert.doesNotMatch(settings, /fromDatabase|fromService|generateValue/);
  }
  for (const service of [...staging, ...production]) {
    for (const variable of service.env) {
      if (secret(variable.key)) {
        assert.deepEqual(variable, { key: variable.key, sync: "false" }, `${variable.key} must be entered in the Dashboard`);
      } else {
        assert.ok("value" in variable || variable.sync === "false", variable.key);
      }
    }
  }
});

test("the public core holds no financial-operations identity and activates nothing", () => {
  const refused = new Set([...rustList("FINANCIAL_OPERATIONS_ONLY"), ...rustList("ISOLATED_CREDENTIALS"), ...rustList("FINANCIAL_ACTIVATION_FLAGS")]);
  assert.ok(refused.has("CUSTODY_KEK_BASE64") && refused.has("WITHDRAWALS_DATABASE_URL"));
  for (const core of [staging[0], production[0]]) {
    assert.equal(core.healthCheckPath, "/health/ready");
    for (const variable of core.env) assert.ok(!refused.has(variable.key), `${variable.key} on the core`);
    const urls = core.env.filter(e => e.key.endsWith("DATABASE_URL")).map(e => e.key);
    assert.deepEqual(urls.filter(key => !rustList("CORE_DATABASE_URLS").includes(key)), []);
  }
});

test("the financial-operations worker holds no core identity and keeps execution disabled", () => {
  const core = new Set([
    ...rustList("CORE_DATABASE_URLS"),
    "DB_MAX_CONNECTIONS",
    "DEYPAY_AUTH_SIGNING_KEY_FILE",
    "RESEND_API_KEY",
    "EMAIL_VERIFY_TOKEN_KEY",
    "PASSWORD_RESET_TOKEN_KEY",
    "CUSTODY_KEK_FILE",
    "CUSTODY_KEK_SOURCE",
    "WORKER_MODE",
  ]);
  for (const finops of [staging[2], production[2]]) {
    const value = key => finops.env.find(e => e.key === key)?.value;
    for (const variable of finops.env) assert.ok(!core.has(variable.key), `${variable.key} on finops`);
    assert.equal(finops.healthCheckPath, undefined);
    assert.equal(finops.numInstances, "1");
    assert.equal(value("FINOPS_PROCESSES"), "custody");
    for (const flag of rustList("FINANCIAL_ACTIVATION_FLAGS")) assert.equal(value(flag), "false", flag);
  }
});

test("Render's shutdown delay covers the drain deadline", () => {
  for (const service of [...staging, ...production]) {
    const grace = Number(service.env.find(e => e.key === "SHUTDOWN_GRACE_SECONDS").value);
    const delay = Number(service.maxShutdownDelaySeconds);
    assert.ok(delay <= 300 && grace + 10 <= delay, service.name);
    assert.deepEqual(service.paths, ["backend/**"]);
  }
});

test("only the independent verifier receives the signing key", () => {
  for (const [core, auth, finops] of [staging, production]) {
    assert.equal(auth.healthCheckPath, "/health/ready");
    assert.deepEqual(auth.env.filter(v => v.key.endsWith("DATABASE_URL")).map(v => v.key), ["DATABASE_URL"]);
    assert.equal(auth.env.find(v => v.key === "DEYPAY_AUTH_SIGNING_KEY_FILE").value, "/etc/secrets/auth-signing-key");
    for (const service of [core, finops]) assert.ok(!service.env.some(v => v.key.startsWith("DEYPAY_AUTH_SIGNING_KEY")));
    assert.ok(!auth.env.some(v => /^(ONSWITCH_|CUSTODY_|FINOPS_|WEBHOOKS_)/.test(v.key)));
    assert.equal(finops.env.find(v => v.key === "CUSTODY_PROVISIONING_ENABLED").value, "false");
  }
});
