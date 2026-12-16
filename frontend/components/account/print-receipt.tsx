"use client";

import { Check, FileDown, ImageDown, Printer, Share2 } from "lucide-react";
import * as React from "react";
import { BRAND } from "@/components/brand/logo-assets";
import { type ReceiptState, receiptNotice } from "@/lib/receipts";
import { cn } from "@/lib/utils";
import { cleanRows, pdfFromJpeg, receiptFileBase, type ReceiptRow, wrapText } from "@/lib/receipt-file";

const action =
  "inline-flex size-9 items-center justify-center rounded-control text-ink-600 transition-colors hover:bg-paper-2 hover:text-ink-900 disabled:opacity-50 print:hidden";

/** The receipt's rows as the customer sees them, including "More details". */
function receiptRows(receipt: Element): ReceiptRow[] {
  const rows: ReceiptRow[] = [];
  const status = receipt.querySelector("[data-receipt-status]")?.textContent;
  if (status) rows.push({ label: "Status", value: status });
  receipt.querySelectorAll("[data-receipt-heading], dt").forEach(node => {
    if (node.closest("[data-receipt-actions]")) return;
    if (node.tagName === "DT") {
      rows.push({ label: node.textContent ?? "", value: node.nextElementSibling?.textContent ?? "" });
    } else {
      rows.push({ label: null, value: node.textContent ?? "" });
    }
  });
  return cleanRows(rows);
}

function loadImage(src: string): Promise<HTMLImageElement | null> {
  return new Promise(resolve => {
    const image = new Image();
    image.onload = () => resolve(image);
    image.onerror = () => resolve(null);
    image.src = src;
  });
}

const SCALE = 2;
const WIDTH = 540;
const PAD = 32;
const FONT = '"Instrument Sans Variable", system-ui, -apple-system, "Segoe UI", sans-serif';

/**
 * Draws the receipt on a canvas: the DeyPay logo, the title, the "Not proof
 * of payment" notice where it applies, every row, and when it was generated.
 * Only what the page already shows; the canvas is same-origin only.
 */
async function drawReceipt(title: string, state: ReceiptState, rows: ReceiptRow[]): Promise<HTMLCanvasElement> {
  const logo = await loadImage(BRAND.full.src);
  const canvas = document.createElement("canvas");
  const context = canvas.getContext("2d");
  if (!context) throw new Error("canvas unavailable");
  const notice = state === "proof" ? null : receiptNotice[state];
  const inner = WIDTH - PAD * 2;
  const labelWidth = 170;
  const valueWidth = inner - labelWidth - 12;

  context.font = `500 14px ${FONT}`;
  const measure = (font: string) => (text: string) => {
    context.font = font;
    return context.measureText(text).width;
  };
  const valueFont = `600 14px ${FONT}`;
  const laid = rows.map(row => ({
    row,
    lines: row.label === null ? [row.value] : wrapText(row.value, valueWidth, measure(valueFont)),
  }));
  const noticeLines = notice ? wrapText(`${notice.title}. ${notice.text}`, inner - 24, measure(`500 12px ${FONT}`)) : [];

  let height = PAD + 28 + 24 + 30;
  if (noticeLines.length) height += noticeLines.length * 17 + 24 + 16;
  for (const { lines, row } of laid) height += row.label === null ? 34 : lines.length * 20 + 16;
  height += 56;

  canvas.width = WIDTH * SCALE;
  canvas.height = Math.ceil(height * SCALE);
  context.scale(SCALE, SCALE);
  context.fillStyle = "#ffffff";
  context.fillRect(0, 0, WIDTH, height);
  context.textBaseline = "top";

  let y = PAD;
  if (logo) {
    const h = 26;
    context.drawImage(logo, PAD, y, (logo.width / logo.height) * h, h);
  } else {
    context.fillStyle = "#6c3cff";
    context.font = `700 22px ${FONT}`;
    context.fillText("DeyPay", PAD, y);
  }
  context.fillStyle = "#6b6878";
  context.font = `600 11px ${FONT}`;
  const kind = state === "proof" ? "RECEIPT" : "TRANSACTION RECORD";
  context.fillText(kind, WIDTH - PAD - context.measureText(kind).width, y + 8);
  y += 28 + 24;
  context.fillStyle = "#121019";
  context.font = `600 20px ${FONT}`;
  context.fillText(title, PAD, y);
  y += 30;

  if (noticeLines.length) {
    y += 8;
    const box = noticeLines.length * 17 + 24;
    context.fillStyle = "#fdf3e1";
    context.fillRect(PAD, y, inner, box);
    context.fillStyle = "#93590a";
    context.font = `500 12px ${FONT}`;
    noticeLines.forEach((line, index) => context.fillText(line, PAD + 12, y + 12 + index * 17));
    y += box + 8;
  }

  for (const { row, lines } of laid) {
    if (row.label === null) {
      context.fillStyle = "#121019";
      context.font = `600 15px ${FONT}`;
      context.fillText(row.value, PAD, y + 10);
      y += 34;
      continue;
    }
    context.fillStyle = "#6b6878";
    context.font = `500 13px ${FONT}`;
    context.fillText(row.label, PAD, y + 8);
    context.fillStyle = "#121019";
    context.font = valueFont;
    lines.forEach((line, index) => {
      context.fillText(line, WIDTH - PAD - context.measureText(line).width, y + 8 + index * 20);
    });
    y += lines.length * 20 + 16;
    context.fillStyle = "#efedf3";
    context.fillRect(PAD, y - 1, inner, 1);
  }

  y += 20;
  context.fillStyle = "#8a8796";
  context.font = `400 11px ${FONT}`;
  const stamp = new Date().toLocaleString("en-NG", { dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Lagos" });
  context.fillText(`Generated ${stamp} (Lagos) from your DeyPay account.`, PAD, y);
  return canvas;
}

function toBlob(canvas: HTMLCanvasElement, type: string, quality?: number): Promise<Blob> {
  return new Promise((resolve, reject) =>
    canvas.toBlob(blob => (blob ? resolve(blob) : reject(new Error("export failed"))), type, quality),
  );
}

function save(blob: Blob, name: string) {
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = name;
  link.rel = "noopener";
  document.body.appendChild(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

/**
 * Share the receipt as an image (the device's share sheet where it can take
 * files, otherwise the image is saved), save it as an image or a PDF, or
 * print it. Everything is made in the browser; nothing is uploaded.
 */
export function ReceiptActions({ state, reference, title }: { state: ReceiptState; reference?: string; title: string }) {
  const [done, setDone] = React.useState<string | null>(null);
  const [busy, setBusy] = React.useState(false);
  const ref = React.useRef<HTMLSpanElement>(null);
  const base = receiptFileBase(reference);

  // Printing shows "More details" opened.
  React.useEffect(() => {
    const open = () => {
      ref.current?.closest("[data-receipt]")?.querySelectorAll("details").forEach(details => {
        details.open = true;
      });
    };
    window.addEventListener("beforeprint", open);
    return () => window.removeEventListener("beforeprint", open);
  }, []);

  const render = async () => {
    const receipt = ref.current?.closest("[data-receipt]");
    return drawReceipt(title, state, receipt ? receiptRows(receipt) : []);
  };

  const announce = (message: string) => {
    setDone(message);
    setTimeout(() => setDone(null), 2500);
  };

  const run = (task: () => Promise<void>) => async () => {
    if (busy) return;
    setBusy(true);
    try {
      await task();
    } catch (error) {
      if (!(error instanceof DOMException && error.name === "AbortError")) announce("We couldn't create the file. Try printing instead.");
    } finally {
      setBusy(false);
    }
  };

  const share = run(async () => {
    const png = await toBlob(await render(), "image/png");
    const file = new File([png], `${base}.png`, { type: "image/png" });
    if (typeof navigator.canShare === "function" && navigator.canShare({ files: [file] })) {
      await navigator.share({ files: [file], title });
      return;
    }
    save(png, file.name);
    announce("Receipt image saved");
  });

  const image = run(async () => {
    save(await toBlob(await render(), "image/png"), `${base}.png`);
    announce("Receipt image saved");
  });

  const pdf = run(async () => {
    const canvas = await render();
    const jpeg = new Uint8Array(await (await toBlob(canvas, "image/jpeg", 0.92)).arrayBuffer());
    const bytes = pdfFromJpeg(jpeg, canvas.width, canvas.height);
    save(new Blob([bytes.buffer as ArrayBuffer], { type: "application/pdf" }), `${base}.pdf`);
    announce("Receipt PDF saved");
  });

  return (
    <span ref={ref} data-receipt-actions className="flex items-center gap-0.5 print:hidden">
      <button type="button" onClick={share} disabled={busy} aria-label="Share this receipt" className={action}>
        {done ? <Check aria-hidden className="size-4 text-positive" /> : <Share2 aria-hidden className="size-4" />}
      </button>
      <button type="button" onClick={image} disabled={busy} aria-label="Save this receipt as an image" className={action}>
        <ImageDown aria-hidden className="size-4" />
      </button>
      <button type="button" onClick={pdf} disabled={busy} aria-label="Save this receipt as a PDF" className={action}>
        <FileDown aria-hidden className="size-4" />
      </button>
      <button type="button" onClick={() => window.print()} aria-label="Print this receipt" className={cn(action, "max-sm:hidden")}>
        <Printer aria-hidden className="size-4" />
      </button>
      <span aria-live="polite" className="sr-only">
        {done ?? ""}
      </span>
    </span>
  );
}

/** Kept for existing imports: printing only. */
export function PrintReceipt() {
  return (
    <button type="button" onClick={() => window.print()} aria-label="Print or save this receipt" className={action}>
      <Printer aria-hidden className="size-4" />
    </button>
  );
}
