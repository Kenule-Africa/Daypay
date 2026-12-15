import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { maintenanceGate, parseManifest, releaseCandidates, releaseRun, rollbackDecision } from "./production-deploy.mjs";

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

// Run 49413989052 failed: 2bb2123 had two successful Phase 1 verification runs, and the
// deployment picked the feature-branch push (49404583790), which never publishes, instead of the
// main push (49404383948) that uploaded deypay-production-manifest.
const REPO = "Kenule-Africa/Daypay";
const SHA = "2bb21235d7dc294cade3be9f3d8d06660e12299e";
const run = (id, head_branch, extra = {}) => ({
  id, head_sha: SHA, head_branch, event: "push", status: "completed", conclusion: "success",
  repository: { full_name: REPO }, head_repository: { full_name: REPO }, ...extra,
});
const mainRun = run(49404383948, "main");
const featureRun = run(49404583790, "feat/customer-ui-ux-redesign");
const published = { jobs: ["release", "production", "publish"].map(name => ({ name, conclusion: "success" })), artifacts: [{ name: "deypay-production-manifest", expired: false }] };
const unpublished = { jobs: [...published.jobs.slice(0, 2), { name: "publish", conclusion: "skipped" }], artifacts: [] };
const evidenceFor = map => id => map[id];

test("only a main push run that published its manifest is chosen for production", () => {
  const evidence = evidenceFor({ [mainRun.id]: published, [featureRun.id]: unpublished });
  // The feature run is newer and listed first, exactly as in the failed deployment.
  assert.deepEqual(releaseRun({ revision: SHA, repository: REPO, runs: [featureRun, mainRun], evidence }), { runId: mainRun.id });
  assert.deepEqual(releaseCandidates({ revision: SHA, repository: REPO, runs: [featureRun, mainRun] }).map(r => r.id), [mainRun.id]);
  assert.throws(() => releaseRun({ revision: SHA, repository: REPO, runs: [featureRun], evidence }), /No successful push to main/);
});

test("a main run without published images or an available manifest is refused", () => {
  const refuse = (runs, evidence, pattern) => assert.throws(() => releaseRun({ revision: SHA, repository: REPO, runs, evidence: () => evidence }), pattern);
  refuse([mainRun], unpublished, /publish did not succeed, no available deypay-production-manifest/);
  refuse([mainRun], { ...published, artifacts: [{ name: "deypay-production-manifest", expired: true }] }, /no available deypay-production-manifest/);
  refuse([mainRun], { ...published, jobs: published.jobs.filter(job => job.name !== "production") }, /production did not succeed/);
  refuse([run(1, "main", { conclusion: "failure" })], published, /No successful push/);
  refuse([run(1, "main", { event: "pull_request" })], published, /No successful push/);
  refuse([run(1, "main", { status: "in_progress" })], published, /No successful push/);
  refuse([run(1, "main", { head_sha: "f".repeat(40) })], published, /No successful push/);
  refuse([run(1, "main", { head_repository: { full_name: "someone/fork" } })], published, /No successful push/);
});

test("the release-run script asks GitHub only for main pushes and selects the published run", { skip: process.platform === "win32" }, () => {
  const dir = mkdtempSync(join(tmpdir(), "deypay-release-run-"));
  try {
    // A stand-in for the gh CLI that answers from the incident's recorded shape and logs each query.
    const answers = {
      runs: { workflow_runs: [featureRun, mainRun] },
      [`${mainRun.id}.jobs`]: { jobs: published.jobs }, [`${mainRun.id}.artifacts`]: { artifacts: published.artifacts },
      [`${featureRun.id}.jobs`]: { jobs: unpublished.jobs }, [`${featureRun.id}.artifacts`]: { artifacts: [] },
    };
    for (const [name, body] of Object.entries(answers)) writeFileSync(join(dir, `${name}.json`), JSON.stringify(body));
    writeFileSync(join(dir, "gh"), [
      "#!/usr/bin/env bash",
      'echo "$2" >> "$FIXTURES/queries.log"',
      'case "$2" in',
      '  */workflows/phase-one.yml/runs\?*) cat "$FIXTURES/runs.json" ;;',
      '  */jobs\?*) id=${2#*/runs/}; cat "$FIXTURES/${id%%/*}.jobs.json" ;;',
      '  */artifacts\?*) id=${2#*/runs/}; cat "$FIXTURES/${id%%/*}.artifacts.json" ;;',
      '  *) exit 1 ;;',
      "esac",
    ].join("\n") + "\n");
    chmodSync(join(dir, "gh"), 0o755);
    const env = { ...process.env, PATH: `${dir}:${process.env.PATH}`, FIXTURES: dir, REVISION: SHA, GITHUB_REPOSITORY: REPO };
    const chosen = spawnSync("bash", ["scripts/production-release-run.sh"], { cwd: root, env, encoding: "utf8" });
    assert.equal(chosen.status, 0, chosen.stderr);
    assert.equal(chosen.stdout.trim(), String(mainRun.id));
    const queries = readFileSync(join(dir, "queries.log"), "utf8");
    assert.match(queries, new RegExp(`runs\\?head_sha=${SHA}&branch=main&event=push&status=success`));
    assert.doesNotMatch(queries, new RegExp(String(featureRun.id)), "a feature-branch run is never inspected");

    writeFileSync(join(dir, "runs.json"), JSON.stringify({ workflow_runs: [featureRun] }));
    const refused = spawnSync("bash", ["scripts/production-release-run.sh"], { cwd: root, env, encoding: "utf8" });
    assert.equal(refused.status, 13);
    assert.equal(refused.stdout, "");
    assert.match(refused.stderr, /No successful push to main/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("the deployment preflight and ship script both use the release-run selection", () => {
  const workflow = readFileSync(new URL(".github/workflows/production-deploy.yml", root), "utf8");
  const ship = readFileSync(new URL("scripts/production-ship.sh", root), "utf8");
  for (const text of [workflow, ship]) {
    assert.match(text, /bash scripts\/production-release-run\.sh/);
    assert.doesNotMatch(text, /gh run list/, "commit and status alone also match feature-branch runs");
  }
  // The existing controls stay in place.
  assert.match(workflow, /git merge-base --is-ancestor "\$REVISION" origin\/main/);
  assert.match(workflow, /group: production-deploy\r?\n\s+cancel-in-progress: false/);
  assert.match(ship, /StrictHostKeyChecking=yes/);
  assert.match(ship, /production-deploy\.mjs manifest --file/);
  assert.match(ship, /grep -q "\^REVISION=\$REVISION\$"/);
  assert.match(ship, /Refusing rollback: this revision added database migrations/);
  // Maintenance is opt-in, validated, and reaches production.sh deploy only as DEYPAY_MAINTENANCE=1.
  assert.match(workflow, /maintenance:\r?\n\s+description:[^\n]*\r?\n\s+type: boolean\r?\n\s+default: false/);
  assert.match(workflow, /MAINTENANCE: \$\{\{ inputs\.maintenance \}\}/);
  assert.match(ship, /true\) maintenance='DEYPAY_MAINTENANCE=1 ';; false\) maintenance='';; \*\) echo "Unexpected maintenance setting"/);
  assert.match(ship, /\$\{maintenance\}DEYPAY_DOCKER_CONFIG=\/var\/lib\/deypay\/production bash scripts\/production\.sh deploy/);
});

test("deploy re-applies the email worker grants for an existing email login", () => {
  const script = readFileSync(new URL("scripts/production.sh", root), "utf8");
  const migrate = script.slice(script.indexOf("\nmigrate() {"), script.indexOf("\n}\n", script.indexOf("\nmigrate() {")));
  assert.match(migrate, /rolname='deypay_email' AND rolcanlogin/);
  assert.match(migrate, /email_worker_grants/);
  const grants = script.slice(script.indexOf("\nemail_worker_grants() {"), script.indexOf("\n}\n", script.indexOf("\nemail_worker_grants() {")));
  for (const file of ["email-verification", "password-recovery", "notification-mailer"]) assert.match(grants, new RegExp(file));
  assert.match(script.slice(script.indexOf("\ndeploy() {")), /^\s+migrate$/m);
});
