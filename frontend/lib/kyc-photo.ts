// Identity photos for manual verification (DEC-057). The backend accepts one
// JPEG per photo, at most 768 KiB, at most 8 megapixels, and re-encodes it at
// quality 88 before checking the size again. So the browser decodes what the
// customer picks (JPEG, PNG, WebP, and HEIC where the browser can open it),
// scales it down and re-encodes it as a JPEG well under the limit. The server
// still decodes and validates every photo itself.
//
// No value imports: this module is loaded directly by the node test runner.

/** The backend's per-photo limit, in bytes. */
export const PHOTO_LIMIT_BYTES = 768 * 1024;
/** Aim this far under the limit: the server's own re-encode can grow a file. */
export const PHOTO_TARGET_BYTES = 520 * 1024;
/** Longest side after scaling: sharp enough to read a document, far under 8 MP. */
export const PHOTO_MAX_EDGE = 1600;
/** A smaller fallback edge when a detailed photo is still too large. */
export const PHOTO_FALLBACK_EDGE = 1280;
/** JPEG qualities tried in order until the photo fits. */
export const PHOTO_QUALITIES = [0.85, 0.78, 0.7, 0.62] as const;
/** Anything larger than this is refused before decoding (a phone photo is far smaller). */
export const PHOTO_PICK_LIMIT = 40 * 1024 * 1024;

export type PhotoKind = "jpeg" | "png" | "webp" | "heic";

/** What a picked file claims to be, by type or, failing that, by name. */
export function photoKind(file: { type: string; name: string }): PhotoKind | null {
  const type = file.type.toLowerCase();
  const name = file.name.toLowerCase();
  if (type === "image/jpeg" || type === "image/jpg" || /\.jpe?g$/.test(name)) return "jpeg";
  if (type === "image/png" || name.endsWith(".png")) return "png";
  if (type === "image/webp" || name.endsWith(".webp")) return "webp";
  if (type === "image/heic" || type === "image/heif" || /\.hei[cf]$/.test(name)) return "heic";
  return null;
}

/** Dimensions scaled to fit `max` on the longest side, never enlarged. */
export function fitWithin(width: number, height: number, max: number): { width: number; height: number } {
  if (width <= 0 || height <= 0) return { width: 0, height: 0 };
  const scale = Math.min(1, max / Math.max(width, height));
  return { width: Math.max(1, Math.round(width * scale)), height: Math.max(1, Math.round(height * scale)) };
}

/** "512 KB", "1.4 MB": a file size for people. */
export function sizeLabel(bytes: number): string {
  if (bytes < 1024 * 1024) return `${Math.max(1, Math.round(bytes / 1024))} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export type PhotoProblem = "type" | "too_large" | "unreadable" | "heic_unsupported" | "still_too_large";

/** Customer wording for each photo problem: what happened and what to do. */
export function photoProblemText(problem: PhotoProblem): string {
  switch (problem) {
    case "type":
      return "Choose a photo (JPEG, PNG, WebP or HEIC).";
    case "too_large":
      return "That file is too large. Choose a photo under 40 MB.";
    case "heic_unsupported":
      return "This browser can't open HEIC photos. Take the photo with the camera button, or choose a JPEG or PNG.";
    case "unreadable":
      return "We couldn't open that photo. Try another one or take a new photo.";
    case "still_too_large":
      return "That photo has too much detail to send. Take a closer, plainer photo and try again.";
  }
}

/** The backend's document codes in plain words. */
const DOCUMENT_NAMES: Record<string, string> = {
  NATIONAL_ID_CARD: "National ID card",
  VERIFIABLE_NIN_SLIP: "NIN slip",
  INTERNATIONAL_PASSPORT: "International passport",
  DRIVERS_LICENCE: "Driver's licence",
  VERIFIABLE_PERMANENT_VOTERS_CARD: "Permanent voter's card",
};

export function documentName(code: string): string {
  if (DOCUMENT_NAMES[code]) return DOCUMENT_NAMES[code];
  const words = code.toLowerCase().split("_").filter(Boolean).join(" ");
  return words.charAt(0).toUpperCase() + words.slice(1);
}

/** The field the server refused (details.field) in customer wording. */
export function manualFieldText(field: string | undefined): { field: ManualField | null; text: string } {
  switch (field) {
    case "legal_name":
      return { field: "name", text: "Enter your full legal name as it appears on your document." };
    case "date_of_birth":
      return { field: "dob", text: "Check your date of birth. You must meet DeyPay's minimum age." };
    case "residential_address":
      return { field: "address", text: "Enter your full residential address." };
    case "country":
      return { field: "country", text: "Choose your country of residence." };
    case "document_type":
      return { field: "kind", text: "Choose one of the listed documents." };
    case "document":
      return { field: "document", text: "We couldn't read the document photo. Take a clear, well-lit photo of the whole document." };
    case "selfie":
      return { field: "selfie", text: "We couldn't read the selfie. Take a clear, well-lit photo of your face." };
    default:
      return { field: null, text: "Check your details and both photos, then try again." };
  }
}

export type ManualField = "name" | "dob" | "address" | "country" | "kind" | "document" | "selfie";

/** The same checks the server makes on the text fields, so nothing certain to fail is sent. */
export function manualFieldProblems(values: {
  name: string;
  dob: string;
  address: string;
  country: string;
  kind: string;
  today: string;
}): Partial<Record<ManualField, string>> {
  const problems: Partial<Record<ManualField, string>> = {};
  const text = (value: string, max: number) => {
    const length = [...value.trim()].length;
    // The server refuses control characters too.
    const control = [...value].some(char => {
      const code = char.charCodeAt(0);
      return code < 0x20 || (code >= 0x7f && code <= 0x9f);
    });
    return length >= 2 && length <= max && !control;
  };
  if (!text(values.name, 160)) problems.name = "Enter your full legal name.";
  if (!/^\d{4}-\d{2}-\d{2}$/.test(values.dob) || values.dob >= values.today) problems.dob = "Enter your date of birth.";
  if (!text(values.address, 500)) problems.address = "Enter your residential address.";
  if (!/^[A-Z]{2}$/.test(values.country)) problems.country = "Choose your country of residence.";
  if (!values.kind) problems.kind = "Choose a document.";
  return problems;
}
