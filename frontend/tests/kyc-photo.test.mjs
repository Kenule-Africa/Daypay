import assert from "node:assert/strict";
import { test } from "node:test";
import {
  PHOTO_LIMIT_BYTES,
  PHOTO_MAX_EDGE,
  PHOTO_TARGET_BYTES,
  documentName,
  fitWithin,
  manualFieldProblems,
  manualFieldText,
  photoKind,
  photoProblemText,
  sizeLabel,
} from "../lib/kyc-photo.ts";

test("JPEG, PNG, WebP and HEIC photos are recognised by type or name", () => {
  assert.equal(photoKind({ type: "image/jpeg", name: "a" }), "jpeg");
  assert.equal(photoKind({ type: "", name: "IMG_0062.JPEG" }), "jpeg");
  assert.equal(photoKind({ type: "image/png", name: "a" }), "png");
  assert.equal(photoKind({ type: "image/webp", name: "a" }), "webp");
  assert.equal(photoKind({ type: "image/heic", name: "a" }), "heic");
  assert.equal(photoKind({ type: "", name: "IMG_1234.HEIC" }), "heic");
  assert.equal(photoKind({ type: "application/pdf", name: "id.pdf" }), null);
});

test("photos are scaled down to fit, never enlarged, far under the server's 8 MP cap", () => {
  assert.deepEqual(fitWithin(4032, 3024, PHOTO_MAX_EDGE), { width: 1600, height: 1200 });
  assert.deepEqual(fitWithin(3024, 4032, PHOTO_MAX_EDGE), { width: 1200, height: 1600 });
  assert.deepEqual(fitWithin(800, 600, PHOTO_MAX_EDGE), { width: 800, height: 600 });
  assert.deepEqual(fitWithin(0, 600, PHOTO_MAX_EDGE), { width: 0, height: 0 });
  assert.ok(PHOTO_MAX_EDGE * PHOTO_MAX_EDGE < 8_000_000);
  // Room for the server's own quality-88 re-encode to grow the file.
  assert.ok(PHOTO_TARGET_BYTES < PHOTO_LIMIT_BYTES * 0.75);
});

test("sizes and problems read plainly", () => {
  assert.equal(sizeLabel(300 * 1024), "300 KB");
  assert.equal(sizeLabel(1.4 * 1024 * 1024), "1.4 MB");
  for (const problem of ["type", "too_large", "unreadable", "heic_unsupported", "still_too_large"]) {
    assert.ok(photoProblemText(problem).length > 20, problem);
  }
  assert.match(photoProblemText("heic_unsupported"), /HEIC/);
});

test("document codes are shown as their names", () => {
  assert.equal(documentName("INTERNATIONAL_PASSPORT"), "International passport");
  assert.equal(documentName("VERIFIABLE_NIN_SLIP"), "NIN slip");
  assert.equal(documentName("DRIVERS_LICENCE"), "Driver's licence");
  assert.equal(documentName("RESIDENCE_PERMIT"), "Residence permit");
});

test("the server's refused field maps to the form field and a precise message", () => {
  assert.deepEqual(manualFieldText("selfie").field, "selfie");
  assert.deepEqual(manualFieldText("document").field, "document");
  assert.deepEqual(manualFieldText("date_of_birth").field, "dob");
  assert.deepEqual(manualFieldText("legal_name").field, "name");
  assert.equal(manualFieldText(undefined).field, null);
});

test("the text fields are checked the way the server checks them", () => {
  const good = { name: "Ada Okafor", dob: "1990-05-01", address: "12 Marina, Lagos", country: "NG", kind: "NATIONAL_ID_CARD", today: "2026-12-16" };
  assert.deepEqual(manualFieldProblems(good), {});
  const bad = manualFieldProblems({ ...good, name: "A", dob: "2027-01-01", address: " ", country: "ng", kind: "" });
  assert.deepEqual(Object.keys(bad).sort(), ["address", "country", "dob", "kind", "name"]);
  assert.ok(manualFieldProblems({ ...good, name: "Ada\u0007Okafor" }).name, "control characters are refused");
});
