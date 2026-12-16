// Receipt files the customer can keep or share: a PNG image and a one-page
// PDF, both made in the browser from what the receipt already shows. Nothing
// is uploaded anywhere and no third-party library is involved. The PDF is a
// minimal, valid PDF 1.4 file that holds the receipt image (JPEG, DCTDecode).

/** A safe file name from a reference: letters, digits and dashes only. */
export function receiptFileBase(reference: string | null | undefined): string {
  const safe = (reference ?? "").replace(/[^A-Za-z0-9-]/g, "").slice(0, 40);
  return `deypay-receipt${safe ? `-${safe}` : ""}`;
}

/** One line of a receipt as drawn: a label and value pair, or a heading. */
export type ReceiptRow = { label: string | null; value: string };

/** Collapses whitespace and drops empty rows and values. */
export function cleanRows(rows: ReceiptRow[]): ReceiptRow[] {
  const tidy = (text: string) => text.replace(/\s+/g, " ").trim();
  const out: ReceiptRow[] = [];
  for (const row of rows) {
    const value = tidy(row.value);
    const label = row.label === null ? null : tidy(row.label);
    if (!value) continue;
    if (out.some(seen => seen.label === label && seen.value === value)) continue;
    out.push({ label, value });
  }
  return out;
}

/**
 * Splits text into lines no wider than `max`, measured by `width` (the
 * canvas's measureText in the browser). Very long words, such as hashes,
 * are broken by character.
 */
export function wrapText(text: string, max: number, width: (text: string) => number): string[] {
  const lines: string[] = [];
  let line = "";
  const push = (word: string) => {
    const candidate = line ? `${line} ${word}` : word;
    if (width(candidate) <= max) {
      line = candidate;
      return;
    }
    if (line) lines.push(line);
    line = "";
    if (width(word) <= max) {
      line = word;
      return;
    }
    let part = "";
    for (const char of word) {
      if (width(part + char) > max && part) {
        lines.push(part);
        part = "";
      }
      part += char;
    }
    line = part;
  };
  for (const word of text.split(/\s+/).filter(Boolean)) push(word);
  if (line) lines.push(line);
  return lines.length ? lines : [""];
}

const encoder = new TextEncoder();

/**
 * A one-page PDF showing a JPEG image across the page. `width` and `height`
 * are the image's pixel size; the page is A4 wide (595 pt) and as tall as the
 * image needs at that width.
 */
export function pdfFromJpeg(jpeg: Uint8Array, width: number, height: number): Uint8Array {
  if (!(width > 0 && height > 0) || jpeg.length < 4 || jpeg[0] !== 0xff || jpeg[1] !== 0xd8) {
    throw new Error("a JPEG image is required");
  }
  const pageWidth = 595;
  const pageHeight = Math.max(1, Math.round((height * pageWidth) / width));
  const content = `q ${pageWidth} 0 0 ${pageHeight} 0 0 cm /Im0 Do Q`;
  const parts: Uint8Array[] = [];
  const offsets: number[] = [];
  let length = 0;
  const add = (chunk: string | Uint8Array) => {
    const bytes = typeof chunk === "string" ? encoder.encode(chunk) : chunk;
    parts.push(bytes);
    length += bytes.length;
  };
  const object = (body: () => void) => {
    offsets.push(length);
    add(`${offsets.length} 0 obj\n`);
    body();
    add("\nendobj\n");
  };
  add("%PDF-1.4\n%\xE2\xE3\xCF\xD3\n");
  object(() => add("<< /Type /Catalog /Pages 2 0 R >>"));
  object(() => add("<< /Type /Pages /Kids [3 0 R] /Count 1 >>"));
  object(() =>
    add(
      `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${pageWidth} ${pageHeight}] ` +
        "/Resources << /XObject << /Im0 4 0 R >> >> /Contents 5 0 R >>",
    ),
  );
  object(() => {
    add(
      `<< /Type /XObject /Subtype /Image /Width ${width} /Height ${height} /ColorSpace /DeviceRGB ` +
        `/BitsPerComponent 8 /Filter /DCTDecode /Length ${jpeg.length} >>\nstream\n`,
    );
    add(jpeg);
    add("\nendstream");
  });
  object(() => add(`<< /Length ${encoder.encode(content).length} >>\nstream\n${content}\nendstream`));
  const xref = length;
  add(`xref\n0 ${offsets.length + 1}\n0000000000 65535 f \n`);
  for (const offset of offsets) add(`${String(offset).padStart(10, "0")} 00000 n \n`);
  add(`trailer\n<< /Size ${offsets.length + 1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`);
  const out = new Uint8Array(length);
  let at = 0;
  for (const part of parts) {
    out.set(part, at);
    at += part.length;
  }
  return out;
}
