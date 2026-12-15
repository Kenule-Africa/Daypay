/**
 * Finds the first run of exactly `length` digits in copied text. Spaces and
 * dashes inside the run are ignored, so "0123 456 789" and "Acct: 0123-456-789,
 * GTBank" both give "0123456789"; longer or shorter runs never match.
 */
export function digitRun(text: string, length: number): string | null {
  for (const match of text.matchAll(/\d(?:[ \t-]?\d)*/g)) {
    const digits = match[0].replace(/\D/g, "");
    if (digits.length === length) return digits;
  }
  return null;
}

/** Reads the clipboard only after the browser has already granted access, so it never prompts. */
export async function readGrantedClipboard(): Promise<string | null> {
  if (typeof navigator === "undefined" || !navigator.clipboard?.readText || !navigator.permissions?.query) return null;
  try {
    const status = await navigator.permissions.query({ name: "clipboard-read" as PermissionName });
    if (status.state !== "granted") return null;
    return await navigator.clipboard.readText();
  } catch {
    return null;
  }
}

/** Reads the clipboard in response to a tap; the browser may ask the person first. */
export async function readClipboard(): Promise<string | null> {
  if (typeof navigator === "undefined" || !navigator.clipboard?.readText) return null;
  try {
    return await navigator.clipboard.readText();
  } catch {
    return null;
  }
}
