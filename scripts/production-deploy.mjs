// Decisions for a production deployment. The shell scripts enforce these
// results; tests call the functions directly. Nothing here contacts a server
// or prints a secret.
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const IMAGE = /^(ghcr\.io\/kenule-africa\/deypay-(api|frontend)|deypay\/deypay-(api|frontend))(@sha256:[0-9a-f]{64}|:[0-9a-f]{40})$/;
const DIGEST = /^sha256:[0-9a-f]{64}$/;
const BASE = /^(docker\.io\/library\/)?(postgres|nginx)@sha256:[0-9a-f]{64}$/;

export function parseManifest(text) {
  const found = new Map();
  for (const raw of text.split(/\r?\n/)) {
    if (!raw || raw.startsWith("#")) continue;
    const eq = raw.indexOf("=");
    if (eq < 1) throw new Error("Invalid release manifest");
    const key = raw.slice(0, eq);
    const value = raw.slice(eq + 1);
    if (found.has(key)) throw new Error("Duplicate release field");
    switch (key) {
      case "REVISION":
        if (!/^[0-9a-f]{40}$/.test(value)) throw new Error("Invalid release revision");
        break;
      case "API_ID":
      case "FRONTEND_ID":
      case "API_MANIFEST_ID":
      case "FRONTEND_MANIFEST_ID":
        if (!DIGEST.test(value)) throw new Error("Invalid image ID");
        break;
      case "NGINX_IMAGE":
      case "POSTGRES_IMAGE":
        if (!BASE.test(value)) throw new Error("Invalid base image digest");
        break;
      case "DEYPAY_API_IMAGE":
        if (!IMAGE.test(value) || !value.includes("deypay-api")) throw new Error("Invalid application image reference");
        break;
      case "DEYPAY_FRONTEND_IMAGE":
        if (!IMAGE.test(value) || !value.includes("deypay-frontend")) throw new Error("Invalid application image reference");
        break;
      default:
        throw new Error("Unknown release field");
    }
    found.set(key, value);
  }
  if (found.size !== 9) throw new Error("Incomplete release manifest");
  return Object.fromEntries(found);
}

export function versions(text) {
  return [...text.matchAll(/^(\d{12,})_/gm)].map(match => match[1]);
}

/** Refuse a migration the previous image cannot keep serving, unless the owner drained it. */
export function maintenanceGate({ pending, incompatible, maintenance }) {
  const blocked = pending.filter(version => incompatible.includes(version));
  if (blocked.length && !maintenance) {
    return { action: "refuse", blocked };
  }
  return { action: "proceed", blocked };
}

/**
 * After a deployment attempt. A newer schema is never rolled back and the
 * database is never restored from this decision.
 */
export function rollbackDecision({ previousMigrations, appliedMigrations, healthy }) {
  const extra = appliedMigrations.filter(version => !previousMigrations.includes(version));
  if (healthy) return { action: "record", extra };
  if (extra.length === 0 && previousMigrations.length > 0) return { action: "rollback-images", extra };
  return {
    action: "refuse-rollback",
    extra,
    reason: "The database was not restored. Revert it only through the reviewed recovery procedure.",
  };
}

export function incompatibleList(text) {
  return text.split(/\r?\n/).map(line => line.replace(/#.*/, "").trim()).filter(line => /^\d{12,}$/.test(line));
}

function readArg(name) {
  const index = process.argv.indexOf(name);
  if (index < 0 || !process.argv[index + 1]) throw new Error(`Missing ${name}`);
  return process.argv[index + 1];
}

function main() {
  const command = process.argv[2];
  if (command === "manifest") {
    parseManifest(readFileSync(readArg("--file"), "utf8"));
    return;
  }
  if (command === "gate") {
    const result = maintenanceGate({
      pending: readFileSync(readArg("--pending"), "utf8").split(/\s+/).filter(Boolean),
      incompatible: incompatibleList(readFileSync(readArg("--incompatible"), "utf8")),
      maintenance: process.argv.includes("--maintenance"),
    });
    console.log(result.action);
    if (result.action === "refuse") process.exit(12);
    return;
  }
  if (command === "rollback") {
    const result = rollbackDecision({
      previousMigrations: readFileSync(readArg("--previous"), "utf8").split(/\s+/).filter(Boolean),
      appliedMigrations: readFileSync(readArg("--applied"), "utf8").split(/\s+/).filter(Boolean),
      healthy: process.argv.includes("--healthy"),
    });
    console.log(result.action);
    if (result.action === "refuse-rollback") process.exit(11);
    if (result.action === "rollback-images") process.exit(10);
    return;
  }
  throw new Error("Expected manifest, gate or rollback");
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) main();
