// Local workstation password-screening dataset (APP_ENV=local only).
//
// The dataset is one lowercase SHA-256 hex digest per line, built from:
//   1. Django's common-password list at a pinned commit. The download must
//      match the reviewed Git blob and its digests the reviewed checksum.
//   2. Deterministic policy-shaped variants of the most common alphabetic
//      entries: typical digit/symbol suffixes and leetspeak substitutions.
//      Django's list is lowercase and mostly lacks digits and symbols, so on
//      its own it could never refuse a password that meets the enrollment
//      policy (8-128 characters, upper, lower, digit, special).
//   3. A committed, integrity-pinned supplement of commonly reused compliant
//      passwords (local-screening-supplement.txt).
// Every candidate is lowercase; the backend screens the exact password and its
// lowercase form, so capitalized variants are refused too. The whole derived
// file must match the pinned dataset digest before it is published.
//
// This is public test data for the loopback workstation. It is not a
// production screening release and does not expire: production screening is
// a separate, approval-gated release with its own freshness deadline.
//
// Usage: node local-screening.mjs <private screening directory>
// Prints: <sha256 of the published dataset>
import { createHash } from "node:crypto";
import { chmodSync, existsSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { gunzipSync } from "node:zlib";

export const PIN = Object.freeze({
  source:
    "https://raw.githubusercontent.com/django/django/4a96a199bbb1d3dca45ea16bf643216e179cb8bc/django/contrib/auth/common-passwords.txt.gz",
  blob: "c23afebf306a8a715638fbb08e31ee92738173f6",
  rows: 19640,
  source_sha256: "d248a96bc03eb7633e61b89627d1d1d3618c35b7383c76b525903c521663d47c",
  supplement_sha256: "01146f5d850f069d645f6ed6ba20f5f678603261d2501b8d254d1b39797fba8f",
  dataset_rows: 59009,
  dataset_sha256: "d9d4f1cd1df20f9a17f7e92471fad7e02f7be671002a3741067f933c5f952eaa",
});
export const FILE = "passwords.sha256";
export const SUPPLEMENT = fileURLToPath(new URL("./local-screening-supplement.txt", import.meta.url));
const sha256 = data => createHash("sha256").update(data).digest("hex");

// Variant rules. Changing any of these changes the pinned dataset digest.
const BASES = 1000;
const SUFFIXES = [
  "1!", "!1", "12!", "123!", "1234!", "12345!", "!123", "01!", "007!", "69!", "99!",
  "@1", "@12", "@123", "@1234", "1@", "123@", "#1", "#123", "1#", "$1", "1$",
  "1.", "1?", "1*", "*1", "2024!", "2025!", "2026!", "@2024", "@2025", "@2026",
];
const LEET = [
  { a: "@", o: "0" },
  { a: "@", o: "0", s: "$" },
  { a: "@", e: "3", i: "1", o: "0", s: "$" },
  { a: "4", e: "3", i: "1", o: "0", s: "5" },
];
const LEET_SUFFIXES = ["", "1", "!", "1!", "123", "123!"];

/** A lowercase candidate whose capitalized form meets the enrollment policy. */
export function compliant(candidate) {
  const length = [...candidate].length;
  return length >= 8 && length <= 128 && candidate === candidate.toLowerCase()
    && (candidate.match(/[a-z]/g) ?? []).length >= 2
    && /[0-9]/.test(candidate) && /[\p{P}\p{S}]/u.test(candidate);
}

/** Verified Django words, in list order. */
export function words(packed) {
  const blob = createHash("sha1").update(`blob ${packed.length}\0`).update(packed).digest("hex");
  if (blob !== PIN.blob) throw Error("Screening source does not match the pinned Git blob");
  const list = gunzipSync(packed).toString("latin1").split("\n");
  if (list.at(-1) === "") list.pop();
  const clean = list.map(word => word.replace(/\r$/, ""));
  const digests = clean.map(word => sha256(Buffer.from(word, "latin1")) + "\n").join("");
  if (clean.length !== PIN.rows || sha256(digests) !== PIN.source_sha256) {
    throw Error("Screening source does not match the reviewed digest");
  }
  return clean;
}

/** The pinned supplement, normalized so line endings cannot change the pin. */
export function supplement(text = readFileSync(SUPPLEMENT, "utf8")) {
  const lines = text.split("\n").map(line => line.replace(/\r$/, ""));
  if (sha256(lines.join("\n")) !== PIN.supplement_sha256) {
    throw Error("Screening supplement does not match the reviewed digest");
  }
  const entries = lines.filter(line => line && !line.startsWith("# "));
  if (!entries.every(compliant)) throw Error("Screening supplement entry is not policy-shaped");
  return entries;
}

/** Policy-shaped variants of the most common alphabetic words. */
export function variants(list) {
  const bases = list.filter(word => /^[a-z]{4,}$/.test(word)).slice(0, BASES);
  const out = [];
  for (const base of bases) {
    for (const suffix of SUFFIXES) out.push(base + suffix);
    for (const map of LEET) {
      const leet = base.replace(/[a-z]/g, c => map[c] ?? c);
      if (leet !== base) for (const suffix of LEET_SUFFIXES) out.push(leet + suffix);
    }
  }
  return out.filter(compliant);
}

/** The complete dataset: verified source, variants and supplement digests. */
export function derive(packed, extra = supplement()) {
  const list = words(packed);
  const seen = new Set();
  const lines = [];
  const add = (word, encoding) => {
    const digest = sha256(Buffer.from(word, encoding));
    if (!seen.has(digest)) { seen.add(digest); lines.push(digest + "\n"); }
  };
  for (const word of list) add(word, "latin1");
  for (const word of [...variants(list), ...extra]) add(word, "utf8");
  const data = Buffer.from(lines.join(""), "ascii");
  if (lines.length !== PIN.dataset_rows || sha256(data) !== PIN.dataset_sha256) {
    throw Error("Derived screening dataset does not match the reviewed digest");
  }
  return data;
}

export async function ensure(dir) {
  const target = join(dir, FILE);
  const current = existsSync(target) ? readFileSync(target) : null;
  if (!current || sha256(current) !== PIN.dataset_sha256) {
    const response = await fetch(PIN.source, { redirect: "error", signal: AbortSignal.timeout(60000) });
    if (!response.ok) throw Error(`Screening source unavailable (HTTP ${response.status})`);
    const data = derive(Buffer.from(await response.arrayBuffer()));
    const staging = join(dir, `.${FILE}.${process.pid}`);
    writeFileSync(staging, data, { flag: "wx", mode: 0o644 });
    renameSync(staging, target);
  }
  // Container identities read the read-only bind mount; the content is public.
  try { chmodSync(target, 0o644); } catch {}
  const release = {
    scope: "local-workstation-only", approved_for: "loopback workstation testing",
    not_for: "staging or production", expires: false, ...PIN,
  };
  const staging = join(dir, `.release.json.${process.pid}`);
  rmSync(staging, { force: true });
  writeFileSync(staging, JSON.stringify(release, null, 2) + "\n", { mode: 0o644 });
  renameSync(staging, join(dir, "release.json"));
  return PIN.dataset_sha256;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [dir] = process.argv.slice(2);
  if (!dir) throw Error("Expected the private screening directory");
  console.log(await ensure(dir));
}
