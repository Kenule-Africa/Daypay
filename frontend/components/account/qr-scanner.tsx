"use client";

import jsQR from "jsqr";
import { Camera, CameraOff, Copy, ImageUp, ScanLine, ShieldAlert } from "lucide-react";
import Link from "next/link";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { classifyScan, type ScannedCode } from "@/lib/experience";

const MAX_IMAGE_BYTES = 8 * 1024 * 1024;
const RELOADED_KEY = "deypay:scan-reloaded";

type PolicyDocument = Document & {
  permissionsPolicy?: { allowsFeature(feature: string): boolean };
  featurePolicy?: { allowsFeature(feature: string): boolean };
};

/**
 * Whether this document's Permissions-Policy lets it use the camera; null when
 * the browser can't say. The policy belongs to the document that was loaded:
 * after an in-app navigation from another screen it is that screen's policy.
 */
function cameraAllowedHere(): boolean | null {
  const policy = (document as PolicyDocument).permissionsPolicy ?? (document as PolicyDocument).featurePolicy;
  try {
    return policy ? policy.allowsFeature("camera") : null;
  } catch {
    return null;
  }
}

/** The camera permission the browser reports for this site, when it reports one. */
async function cameraPermission(): Promise<PermissionState | null> {
  try {
    const status = await navigator.permissions?.query({ name: "camera" as PermissionName });
    return status?.state ?? null;
  } catch {
    return null;
  }
}

/** A failed getUserMedia in the customer's terms: what happened and what to do. */
function cameraProblem(error: unknown): string {
  const name = error instanceof DOMException ? error.name : "";
  switch (name) {
    case "NotAllowedError":
      return "Camera access is off for DeyPay. Allow the camera for this site in your browser's settings, then try again, or choose a picture of the code.";
    case "NotFoundError":
    case "OverconstrainedError":
      return "We couldn't find a camera on this device. Choose a picture of the code instead.";
    case "NotReadableError":
    case "AbortError":
      return "Your camera is being used by another app. Close it, then try again, or choose a picture of the code.";
    case "SecurityError":
      return "The camera can only be used on DeyPay's secure page. Reload the page and try again.";
    default:
      return "We couldn't start the camera. Choose a picture of the code instead.";
  }
}

/** Reads a QR code from one frame of pixels; null when there is none. */
function decodeFrame(source: CanvasImageSource, width: number, height: number, canvas: HTMLCanvasElement): string | null {
  const scale = Math.min(1, 960 / Math.max(width, height));
  canvas.width = Math.max(1, Math.round(width * scale));
  canvas.height = Math.max(1, Math.round(height * scale));
  const context = canvas.getContext("2d", { willReadFrequently: true });
  if (!context) return null;
  context.drawImage(source, 0, 0, canvas.width, canvas.height);
  const pixels = context.getImageData(0, 0, canvas.width, canvas.height);
  return jsQR(pixels.data, pixels.width, pixels.height, { inversionAttempts: "attemptBoth" })?.data ?? null;
}

/**
 * Scans a QR code with the camera, or from a picture chosen on this device.
 * Everything stays in the browser: no image is uploaded. The result is
 * classified and shown; nothing is paid, sent or opened until the customer
 * chooses to continue, and every payment is reviewed and confirmed as usual.
 */
export function QrScanner() {
  const video = React.useRef<HTMLVideoElement>(null);
  const canvas = React.useRef<HTMLCanvasElement | null>(null);
  const stream = React.useRef<MediaStream | null>(null);
  const frame = React.useRef<number | null>(null);
  const [scanning, setScanning] = React.useState(false);
  const [problem, setProblem] = React.useState<string | null>(null);
  const [result, setResult] = React.useState<{ code: ScannedCode; raw: string } | null>(null);

  const stop = React.useCallback(() => {
    if (frame.current !== null) cancelAnimationFrame(frame.current);
    frame.current = null;
    stream.current?.getTracks().forEach(track => track.stop());
    stream.current = null;
    setScanning(false);
  }, []);

  React.useEffect(() => stop, [stop]);

  // A hidden page releases the camera; the customer starts it again on return.
  React.useEffect(() => {
    const hidden = () => {
      if (document.visibilityState === "hidden") stop();
    };
    document.addEventListener("visibilitychange", hidden);
    window.addEventListener("pagehide", stop);
    return () => {
      document.removeEventListener("visibilitychange", hidden);
      window.removeEventListener("pagehide", stop);
    };
  }, [stop]);

  // This page's own document allows the camera; reaching it in-app keeps the previous page's policy.
  React.useEffect(() => {
    if (cameraAllowedHere() !== false) {
      try {
        window.sessionStorage.removeItem(RELOADED_KEY);
      } catch {
        // Nothing to clear.
      }
    }
  }, []);

  const found = React.useCallback(
    (raw: string) => {
      stop();
      setResult({ code: classifyScan(raw, window.location.origin), raw: raw.slice(0, 512) });
    },
    [stop],
  );

  async function start() {
    setProblem(null);
    setResult(null);
    if (!window.isSecureContext || !navigator.mediaDevices?.getUserMedia) {
      setProblem("This browser can't use the camera here. Choose a picture of the code instead.");
      return;
    }
    if (cameraAllowedHere() === false) {
      // Load this page as its own document, once, so its camera permission applies.
      let reloaded = false;
      try {
        reloaded = window.sessionStorage.getItem(RELOADED_KEY) === "1";
        if (!reloaded) window.sessionStorage.setItem(RELOADED_KEY, "1");
      } catch {
        reloaded = true;
      }
      if (!reloaded) {
        window.location.reload();
        return;
      }
      setProblem("The camera isn't available on this page. Reload the page and try again, or choose a picture of the code.");
      return;
    }
    if ((await cameraPermission()) === "denied") {
      setProblem(cameraProblem(new DOMException("denied", "NotAllowedError")));
      return;
    }
    try {
      const media = await navigator.mediaDevices.getUserMedia({
        video: { facingMode: { ideal: "environment" } },
        audio: false,
      });
      stream.current = media;
      const element = video.current;
      if (!element) return stop();
      element.srcObject = media;
      await element.play();
      setScanning(true);
      canvas.current ??= document.createElement("canvas");
      const tick = () => {
        if (!stream.current || !video.current || !canvas.current) return;
        const { videoWidth, videoHeight } = video.current;
        if (videoWidth && videoHeight) {
          const text = decodeFrame(video.current, videoWidth, videoHeight, canvas.current);
          if (text) return found(text);
        }
        frame.current = requestAnimationFrame(tick);
      };
      frame.current = requestAnimationFrame(tick);
    } catch (error) {
      stop();
      setProblem(cameraProblem(error));
    }
  }

  async function fromImage(event: React.ChangeEvent<HTMLInputElement>) {
    const file = event.target.files?.[0];
    event.target.value = "";
    setProblem(null);
    setResult(null);
    if (!file) return;
    if (!file.type.startsWith("image/") || file.size > MAX_IMAGE_BYTES) {
      setProblem("Choose a picture (up to 8 MB) that shows the QR code.");
      return;
    }
    try {
      const bitmap = await createImageBitmap(file);
      canvas.current ??= document.createElement("canvas");
      const text = decodeFrame(bitmap, bitmap.width, bitmap.height, canvas.current);
      bitmap.close();
      if (text) found(text);
      else setProblem("We couldn't find a QR code in that picture. Try a sharper, closer photo.");
    } catch {
      setProblem("We couldn't read that picture.");
    }
  }

  return (
    <div className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] lg:gap-6">
      <section className="rounded-feature bg-surface p-4 shadow-soft sm:p-6">
        <div className="relative aspect-square w-full overflow-hidden rounded-panel bg-ink-950">
          <video ref={video} muted playsInline aria-label="Camera preview" className="size-full object-cover" />
          {!scanning && (
            <div className="absolute inset-0 flex flex-col items-center justify-center gap-3 p-5 text-center text-ink-300">
              <ScanLine aria-hidden className="size-10" />
              <p className="text-sm">Point your camera at a DeyPay QR code</p>
            </div>
          )}
          {scanning && (
            <div aria-hidden className="pointer-events-none absolute inset-[18%] rounded-panel border-2 border-white/80" />
          )}
        </div>
        <div className="mt-4 flex flex-wrap gap-2">
          {scanning ? (
            <Button type="button" variant="quiet" onClick={stop}>
              <CameraOff aria-hidden /> Stop camera
            </Button>
          ) : (
            <Button type="button" onClick={start}>
              <Camera aria-hidden /> Scan with camera
            </Button>
          )}
          <label className="inline-flex h-11 cursor-pointer items-center gap-2 rounded-control bg-paper-2 px-5 text-sm font-medium text-ink-800 hover:bg-paper-3 focus-within:ring-2 focus-within:ring-brand-500/40">
            <ImageUp aria-hidden className="size-[1.125rem]" /> Choose a picture
            <input type="file" accept="image/*" onChange={fromImage} className="sr-only" />
          </label>
        </div>
        <p className="mt-3 text-xs leading-relaxed text-ink-500">
          Pictures are read on this device and never uploaded.
        </p>
      </section>
      <section aria-live="polite" className="grid content-start gap-4">
        {problem && <Notice tone="warning">{problem}</Notice>}
        {result && <ScanResult code={result.code} raw={result.raw} />}
        {!problem && !result && (
          <Notice tone="info" title="Nothing happens automatically">
            After a scan we show what the code is. You choose whether to continue, and every payment is reviewed and
            confirmed as usual.
          </Notice>
        )}
      </section>
    </div>
  );
}

function ScanResult({ code, raw }: { code: ScannedCode; raw: string }) {
  const [copied, setCopied] = React.useState(false);
  switch (code.kind) {
    case "payment_request":
      return (
        <div className="rounded-feature bg-surface p-5 shadow-soft">
          <p className="text-xs font-semibold uppercase tracking-[0.12em] text-brand-600">DeyPay payment request</p>
          <p className="mt-2 text-sm text-ink-700">
            Open it to see who is requesting and how much. You&apos;ll review and confirm before paying.
          </p>
          <Link
            href={`/pay/${code.token}`}
            className="mt-4 inline-flex h-11 items-center rounded-control bg-brand-500 px-5 text-sm font-medium text-white hover:bg-brand-600"
          >
            Review request
          </Link>
        </div>
      );
    case "username":
      return (
        <div className="rounded-feature bg-surface p-5 shadow-soft">
          <p className="text-xs font-semibold uppercase tracking-[0.12em] text-brand-600">DeyPay customer</p>
          <p className="mt-2 font-display text-lg font-semibold text-ink-950">@{code.username}</p>
          <p className="mt-1 text-sm text-ink-600">Check that this is the person you mean to pay.</p>
          <Link
            href={`/app/payments/send?to=${encodeURIComponent(code.username)}`}
            className="mt-4 inline-flex h-11 items-center rounded-control bg-brand-500 px-5 text-sm font-medium text-white hover:bg-brand-600"
          >
            Send to @{code.username}
          </Link>
        </div>
      );
    case "external_address":
      return (
        <div className="rounded-feature bg-surface p-5 shadow-soft">
          <p className="flex items-center gap-2 text-xs font-semibold uppercase tracking-[0.12em] text-caution">
            <ShieldAlert aria-hidden className="size-4" /> External wallet address
          </p>
          <p className="mt-2 break-all font-mono text-[0.8125rem] text-ink-900">{code.address}</p>
          <p className="mt-2 text-sm leading-relaxed text-ink-600">
            {`This is a ${code.family === "evm" ? "Polygon-style" : "Solana"} address outside DeyPay, not a DeyPay code. Sending to it is a withdrawal: check the network and address carefully. Blockchain transfers can't be reversed.`}
          </p>
          <div className="mt-4 flex flex-wrap gap-2">
            <Button
              type="button"
              variant="quiet"
              onClick={async () => {
                try {
                  await navigator.clipboard.writeText(code.address);
                  setCopied(true);
                } catch {
                  setCopied(false);
                }
              }}
            >
              <Copy aria-hidden /> {copied ? "Copied" : "Copy address"}
            </Button>
            <Link
              href="/app/withdraw"
              className="inline-flex h-11 items-center rounded-control bg-paper-2 px-5 text-sm font-medium text-ink-800 hover:bg-paper-3"
            >
              Go to Withdraw
            </Link>
          </div>
        </div>
      );
    default:
      return (
        <Notice tone="warning" title="Not a DeyPay code">
          {`We can't use this code${raw ? ` (it starts “${raw.slice(0, 40)}”)` : ""}. DeyPay never opens links from other sites from a scan.`}
        </Notice>
      );
  }
}
