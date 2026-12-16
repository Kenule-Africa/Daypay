"use client";

import { Camera, Check, ImageUp, RefreshCw, Trash2 } from "lucide-react";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { useBlockingRequest } from "@/components/ui/loading-overlay";
import { Field, Input, inputClass } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { countries, DEFAULT_COUNTRY } from "@/lib/countries";
import {
  documentName,
  fitWithin,
  manualFieldProblems,
  manualFieldText,
  PHOTO_FALLBACK_EDGE,
  PHOTO_MAX_EDGE,
  PHOTO_PICK_LIMIT,
  PHOTO_QUALITIES,
  PHOTO_TARGET_BYTES,
  photoKind,
  photoProblemText,
  sizeLabel,
  type ManualField,
  type PhotoProblem,
} from "@/lib/kyc-photo";
import { cn } from "@/lib/utils";

// Manual identity verification (DEC-057). Every photo is decoded in the
// browser, scaled and re-encoded as a JPEG under the server's limit, then sent
// as base64 with the details; the server decodes and checks it again and names
// the one field to correct when it refuses. Nothing the customer entered is
// cleared by a refusal.

type Photo = { base64: string; preview: string; bytes: number; width: number; height: number };
type PhotoState = { state: "empty" } | { state: "working" } | { state: "ready"; photo: Photo } | { state: "error"; text: string };

class PhotoError extends Error {
  constructor(readonly problem: PhotoProblem) {
    super(problem);
  }
}

/** Decodes a picked image, honouring its orientation, by the fastest path the browser offers. */
async function decode(file: File): Promise<{ source: CanvasImageSource; width: number; height: number; close: () => void }> {
  if (typeof createImageBitmap === "function") {
    try {
      const bitmap = await createImageBitmap(file, { imageOrientation: "from-image" });
      return { source: bitmap, width: bitmap.width, height: bitmap.height, close: () => bitmap.close() };
    } catch {
      // Fall back to an image element (Safari opens HEIC this way).
    }
  }
  const url = URL.createObjectURL(file);
  try {
    const image = new Image();
    image.decoding = "async";
    image.src = url;
    await image.decode();
    return { source: image, width: image.naturalWidth, height: image.naturalHeight, close: () => URL.revokeObjectURL(url) };
  } catch {
    URL.revokeObjectURL(url);
    throw new PhotoError(photoKind(file) === "heic" ? "heic_unsupported" : "unreadable");
  }
}

function toBlob(canvas: HTMLCanvasElement, quality: number): Promise<Blob | null> {
  return new Promise(resolve => canvas.toBlob(resolve, "image/jpeg", quality));
}

function base64Of(blob: Blob): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result).split(",")[1] ?? "");
    reader.onerror = () => reject(new PhotoError("unreadable"));
    reader.readAsDataURL(blob);
  });
}

/** A picked photo as a JPEG the server will accept, or a PhotoError saying why not. */
async function normalize(file: File): Promise<Photo> {
  if (!photoKind(file) && !file.type.startsWith("image/")) throw new PhotoError("type");
  if (file.size > PHOTO_PICK_LIMIT) throw new PhotoError("too_large");
  const image = await decode(file);
  try {
    if (!image.width || !image.height) throw new PhotoError("unreadable");
    for (const edge of [PHOTO_MAX_EDGE, PHOTO_FALLBACK_EDGE]) {
      const size = fitWithin(image.width, image.height, edge);
      const canvas = document.createElement("canvas");
      canvas.width = size.width;
      canvas.height = size.height;
      const context = canvas.getContext("2d");
      if (!context) throw new PhotoError("unreadable");
      // JPEG has no transparency: a white page behind see-through PNG or WebP areas.
      context.fillStyle = "#ffffff";
      context.fillRect(0, 0, size.width, size.height);
      context.drawImage(image.source, 0, 0, size.width, size.height);
      for (const quality of PHOTO_QUALITIES) {
        const blob = await toBlob(canvas, quality);
        if (blob && blob.size <= PHOTO_TARGET_BYTES) {
          return { base64: await base64Of(blob), preview: URL.createObjectURL(blob), bytes: blob.size, ...size };
        }
      }
    }
    throw new PhotoError("still_too_large");
  } finally {
    image.close();
  }
}

function today(): string {
  const now = new Date();
  return `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, "0")}-${String(now.getDate()).padStart(2, "0")}`;
}

export function ManualVerification({ types, onDone }: { types: string[]; onDone: () => Promise<void> }) {
  const sendBlocking = useBlockingRequest();
  const [name, setName] = React.useState("");
  const [dob, setDob] = React.useState("");
  const [address, setAddress] = React.useState("");
  const [country, setCountry] = React.useState(DEFAULT_COUNTRY);
  const [kind, setKind] = React.useState(types[0] ?? "");
  const [documentPhoto, setDocumentPhoto] = React.useState<PhotoState>({ state: "empty" });
  const [selfie, setSelfie] = React.useState<PhotoState>({ state: "empty" });
  const [errors, setErrors] = React.useState<Partial<Record<ManualField, string>>>({});
  const [failure, setFailure] = React.useState<string | null>(null);
  const [busy, setBusy] = React.useState(false);
  const options = React.useMemo(() => countries(), []);

  const clear = (field: ManualField) => setErrors(current => (current[field] ? { ...current, [field]: undefined } : current));

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (busy) return;
    const problems = manualFieldProblems({ name, dob, address, country, kind, today: today() });
    if (documentPhoto.state !== "ready") problems.document = "Add a photo of your document.";
    if (selfie.state !== "ready") problems.selfie = "Add a selfie.";
    setErrors(problems);
    setFailure(null);
    if (Object.keys(problems).length > 0 || documentPhoto.state !== "ready" || selfie.state !== "ready") return;
    setBusy(true);
    const result = await sendBlocking("/api/v1/kyc/manual", {
      method: "POST",
      json: {
        legal_name: name.trim(),
        date_of_birth: dob,
        residential_address: address.trim(),
        country,
        document_type: kind,
        document: documentPhoto.photo.base64,
        selfie: selfie.photo.base64,
      },
    }, { timeoutMs: 120_000 });
    setBusy(false);
    if (result.ok) {
      await onDone();
      return;
    }
    if (result.status === 422) {
      const refused = manualFieldText(result.field);
      if (refused.field) setErrors({ [refused.field]: refused.text });
      else setFailure(refused.text);
    } else if (result.code === "KYC_BUSY") {
      setFailure("We're processing a lot of submissions. Your details are kept; please submit again in a moment.");
    } else if (result.status === 429) {
      setFailure("You've reached today's limit for submissions. Please try again tomorrow.");
    } else {
      setFailure("We couldn't accept your details right now. Your details are kept; please try again shortly.");
    }
  }

  return (
    <form onSubmit={submit} className="mt-5 grid grid-cols-1 gap-5" noValidate>
      <fieldset className="grid grid-cols-1 gap-4" disabled={busy}>
        <legend className="mb-1 text-sm font-semibold text-ink-900">Your details</legend>
        <Field label="Legal name" error={errors.name} hint="As it appears on your document.">
          {({ id, describedBy, invalid }) => (
            <Input
              id={id}
              aria-describedby={describedBy}
              invalid={invalid}
              autoComplete="name"
              maxLength={160}
              value={name}
              onChange={event => {
                setName(event.target.value);
                clear("name");
              }}
            />
          )}
        </Field>
        <Field label="Date of birth" error={errors.dob}>
          {({ id, describedBy, invalid }) => (
            <Input
              id={id}
              type="date"
              aria-describedby={describedBy}
              invalid={invalid}
              autoComplete="bday"
              max={today()}
              value={dob}
              onChange={event => {
                setDob(event.target.value);
                clear("dob");
              }}
            />
          )}
        </Field>
        <Field label="Residential address" error={errors.address}>
          {({ id, describedBy, invalid }) => (
            <textarea
              id={id}
              aria-describedby={describedBy}
              aria-invalid={invalid || undefined}
              autoComplete="street-address"
              maxLength={500}
              rows={2}
              value={address}
              onChange={event => {
                setAddress(event.target.value);
                clear("address");
              }}
              className={cn(inputClass, "h-auto min-h-12 resize-y py-3 leading-relaxed")}
            />
          )}
        </Field>
        <Field label="Country of residence" error={errors.country}>
          {({ id, describedBy, invalid }) => (
            <select
              id={id}
              aria-describedby={describedBy}
              aria-invalid={invalid || undefined}
              autoComplete="country"
              value={country}
              onChange={event => {
                setCountry(event.target.value);
                clear("country");
              }}
              className={cn(inputClass, "appearance-none pr-10")}
            >
              {options.map(option => (
                <option key={option.code} value={option.code}>
                  {option.name}
                </option>
              ))}
            </select>
          )}
        </Field>
      </fieldset>

      <fieldset className="grid grid-cols-1 gap-3" disabled={busy}>
        <legend className="mb-1 text-sm font-semibold text-ink-900">Identity document</legend>
        <div role="radiogroup" aria-label="Identity document" className="grid grid-cols-1 gap-1.5 sm:grid-cols-2">
          {types.map(type => {
            const current = type === kind;
            return (
              <button
                key={type}
                type="button"
                role="radio"
                aria-checked={current}
                onClick={() => {
                  setKind(type);
                  clear("kind");
                }}
                className={cn(
                  "flex min-h-12 items-center justify-between gap-3 rounded-panel px-4 py-3 text-left text-sm font-medium transition-colors",
                  current ? "bg-brand-50 text-brand-900" : "bg-paper text-ink-800 hover:bg-paper-2",
                )}
              >
                {documentName(type)}
                <Check aria-hidden className={cn("size-4 shrink-0 text-brand-600", !current && "invisible")} />
              </button>
            );
          })}
        </div>
        {errors.kind && <p className="text-sm font-medium text-danger">{errors.kind}</p>}
      </fieldset>

      <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
        <PhotoPicker
          label="Document photo"
          hint={`The whole ${documentName(kind).toLowerCase()}, flat and well lit, with every corner in view.`}
          capture="environment"
          value={documentPhoto}
          onChange={next => {
            setDocumentPhoto(next);
            clear("document");
          }}
          error={errors.document}
          disabled={busy}
          testId="document-photo"
        />
        <PhotoPicker
          label="Selfie"
          hint="Your face, straight on, in good light. No hat or sunglasses."
          capture="user"
          value={selfie}
          onChange={next => {
            setSelfie(next);
            clear("selfie");
          }}
          error={errors.selfie}
          disabled={busy}
          testId="selfie-photo"
        />
      </div>

      {failure && <Notice tone="error">{failure}</Notice>}
      <Button type="submit" loading={busy} className="w-full sm:w-auto sm:justify-self-start">
        {busy ? "Sending securely…" : "Submit for review"}
      </Button>
      <p className="text-xs leading-relaxed text-ink-500">
        Photos are prepared on this device and sent encrypted. Only DeyPay&apos;s verification team can open them.
      </p>
    </form>
  );
}

function PhotoPicker({
  label,
  hint,
  capture,
  value,
  onChange,
  error,
  disabled,
  testId,
}: {
  label: string;
  hint: string;
  capture: "user" | "environment";
  value: PhotoState;
  onChange: (next: PhotoState) => void;
  error?: string;
  disabled?: boolean;
  testId: string;
}) {
  const camera = React.useRef<HTMLInputElement>(null);
  const gallery = React.useRef<HTMLInputElement>(null);
  const id = React.useId();
  const preview = value.state === "ready" ? value.photo.preview : null;

  // A replaced or removed preview releases its memory.
  React.useEffect(() => {
    if (!preview) return;
    return () => URL.revokeObjectURL(preview);
  }, [preview]);

  async function pick(event: React.ChangeEvent<HTMLInputElement>) {
    const file = event.target.files?.[0];
    event.target.value = "";
    if (!file) return;
    onChange({ state: "working" });
    try {
      onChange({ state: "ready", photo: await normalize(file) });
    } catch (problem) {
      onChange({ state: "error", text: photoProblemText(problem instanceof PhotoError ? problem.problem : "unreadable") });
    }
  }

  const shownError = error ?? (value.state === "error" ? value.text : undefined);
  return (
    <div className="grid min-w-0 grid-cols-1 gap-2" data-testid={testId}>
      <span id={`${id}-label`} className="text-sm font-medium text-ink-800">
        {label}
      </span>
      <div
        className={cn(
          "relative grid min-h-44 grid-cols-1 place-items-center overflow-hidden rounded-panel bg-paper p-3",
          shownError && "bg-danger-soft/60",
        )}
        aria-labelledby={`${id}-label`}
        role="group"
      >
        {value.state === "working" ? (
          <span className="flex flex-col items-center gap-2 text-sm text-ink-600" role="status">
            <Spinner /> Preparing photo…
          </span>
        ) : preview && value.state === "ready" ? (
          <>
            {/* eslint-disable-next-line @next/next/no-img-element -- a local preview of the customer's own photo */}
            <img src={preview} alt={`${label} preview`} className="max-h-48 w-auto rounded-control object-contain" />
            <span className="mt-2 text-xs text-ink-500" data-testid={`${testId}-size`}>
              Ready · {sizeLabel(value.photo.bytes)}
            </span>
          </>
        ) : (
          <span className="flex flex-col items-center gap-1 px-2 text-center text-sm text-ink-500">
            <ImageUp aria-hidden className="size-6 text-ink-400" />
            {hint}
          </span>
        )}
      </div>
      <div className="flex flex-wrap gap-2">
        {value.state === "ready" ? (
          <>
            <Button type="button" variant="quiet" size="sm" disabled={disabled} onClick={() => gallery.current?.click()}>
              <RefreshCw aria-hidden /> Replace
            </Button>
            <Button type="button" variant="ghost" size="sm" disabled={disabled} onClick={() => onChange({ state: "empty" })}>
              <Trash2 aria-hidden /> Remove
            </Button>
          </>
        ) : (
          <>
            <Button type="button" variant="quiet" size="sm" disabled={disabled || value.state === "working"} onClick={() => camera.current?.click()}>
              <Camera aria-hidden /> Take photo
            </Button>
            <Button type="button" variant="ghost" size="sm" disabled={disabled || value.state === "working"} onClick={() => gallery.current?.click()}>
              <ImageUp aria-hidden /> Choose photo
            </Button>
          </>
        )}
      </div>
      <input
        ref={camera}
        type="file"
        accept="image/*"
        capture={capture}
        className="sr-only"
        tabIndex={-1}
        aria-label={`${label}: take a photo`}
        onChange={pick}
      />
      <input
        ref={gallery}
        type="file"
        accept="image/jpeg,image/png,image/webp,image/heic,image/heif,.heic,.heif"
        className="sr-only"
        tabIndex={-1}
        aria-label={`${label}: choose a photo`}
        onChange={pick}
      />
      {shownError && <p className="text-sm font-medium text-danger">{shownError}</p>}
    </div>
  );
}
