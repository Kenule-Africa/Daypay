// Local workstation password-screening dataset (APP_ENV=local only).
//
// Builds SHA-256 digests of Django's common-password list at a pinned commit:
// the download must match the reviewed Git blob, and the derived file must
// match the reviewed digest before it is published. This is the dataset that
// was approved for the loopback workstation on 2026-11-26. It is public test
// data, not an approved production screening release.
//
// Usage: node local-screening.mjs <private screening directory> [validity days]
// Prints: <sha256> <valid-until unix seconds>
import { createHash } from "node:crypto";
import { chmodSync, existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { gunzipSync } from "node:zlib";

export const PIN = Object.freeze({
  source:
    "https://raw.githubusercontent.com/django/django/4a96a199bbb1d3dca45ea16bf643216e179cb8bc/django/contrib/auth/common-passwords.txt.gz",
  blob: "c23afebf306a8a715638fbb08e31ee92738173f6",
  rows: 19640,
  sha256: "d248a96bc03eb7633e61b89627d1d1d3618c35b7383c76b525903c521663d47c",
});
export const FILE = "passwords.sha256";
const sha256 = data => createHash("sha256").update(data).digest("hex");

/** Converts the verified compressed list into one lowercase hex digest per line. */
export function derive(packed) {
  const blob = createHash("sha1").update(`blob ${packed.length}\0`).update(packed).digest("hex");
  if (blob !== PIN.blob) throw Error("Screening source does not match the pinned Git blob");
  const words = gunzipSync(packed).toString("latin1").split("\n");
  if (words.at(-1) === "") words.pop();
  const lines = words.map(word => sha256(Buffer.from(word.replace(/\r$/, ""), "latin1")) + "\n").join("");
  const data = Buffer.from(lines, "ascii");
  if (words.length !== PIN.rows || sha256(data) !== PIN.sha256) throw Error("Derived screening dataset does not match the reviewed digest");
  return data;
}

export async function ensure(dir, days = 30) {
  if (!Number.isSafeInteger(days) || days < 1 || days > 30) throw Error("Validity must be 1-30 days");
  const target = join(dir, FILE);
  const current = existsSync(target) ? readFileSync(target) : null;
  if (!current || sha256(current) !== PIN.sha256) {
    const response = await fetch(PIN.source, { redirect: "error", signal: AbortSignal.timeout(60000) });
    if (!response.ok) throw Error(`Screening source unavailable (HTTP ${response.status})`);
    const data = derive(Buffer.from(await response.arrayBuffer()));
    const staging = join(dir, `.${FILE}.${process.pid}`);
    writeFileSync(staging, data, { flag: "wx", mode: 0o644 });
    renameSync(staging, target);
  }
  // Container identities read the read-only bind mount; the content is public.
  try { chmodSync(target, 0o644); } catch {}
  const validUntil = Math.floor(Date.now() / 1000) + days * 86400;
  const release = { scope: "local-workstation-only", approved_for: "loopback workstation testing",
    not_for: "staging or production", ...PIN, valid_until_unix: validUntil };
  writeFileSync(join(dir, "release.json"), JSON.stringify(release, null, 2) + "\n");
  return { sha256: PIN.sha256, validUntil };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [dir, days] = process.argv.slice(2);
  if (!dir) throw Error("Expected the private screening directory");
  const { sha256: digest, validUntil } = await ensure(dir, days ? Number(days) : 30);
  console.log(`${digest} ${validUntil}`);
}
