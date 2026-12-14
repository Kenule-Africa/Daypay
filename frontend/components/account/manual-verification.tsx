"use client";

import * as React from "react";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { request } from "@/lib/api";

const input = "mt-1 block min-h-11 w-full rounded-lg border border-ink-200 bg-white px-3 py-2";
async function photo(value: FormDataEntryValue | null): Promise<string> {
  if (!(value instanceof File) || !value.size || value.size > 768 * 1024 || value.type !== "image/jpeg") {
    throw new Error("Choose a JPEG photo under 768 KiB for each upload.");
  }
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result).split(",")[1]);
    reader.onerror = () => reject(new Error("The photo could not be read."));
    reader.readAsDataURL(value);
  });
}

export function ManualVerification({ types, onDone }: { types: string[]; onDone: () => Promise<void> }) {
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState("");
  async function submit(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = event.currentTarget;
    const values = new FormData(form);
    setBusy(true);
    setError("");
    try {
      const [document, selfie] = await Promise.all([photo(values.get("document")), photo(values.get("selfie"))]);
      const result = await request("/api/v1/kyc/manual", { method: "POST", json: {
        legal_name: values.get("name"), date_of_birth: values.get("dob"), residential_address: values.get("address"),
        country: String(values.get("country")).toUpperCase(), document_type: values.get("kind"), document, selfie,
      } });
      if (!result.ok) {
        setError(result.status === 422 ? "Check the details, date of birth and readability of both photos." :
          result.status === 429 ? "Please wait before submitting again." : "We could not accept these details. Check your verification status and try again.");
        return;
      }
      form.reset();
      await onDone();
    } catch (err) {
      setError(err instanceof Error ? err.message : "We could not read those photos.");
    } finally { setBusy(false); }
  }
  return <form onSubmit={submit} className="mt-5 grid gap-4 text-sm">
    <label>Legal name<input className={input} name="name" autoComplete="name" maxLength={160} required /></label>
    <label>Date of birth<input className={input} type="date" name="dob" autoComplete="bday" required /></label>
    <label>Residential address<input className={input} name="address" autoComplete="street-address" maxLength={500} required /></label>
    <label>Country of residence (two-letter code)<input className={input} name="country" autoComplete="country" maxLength={2} pattern="[A-Za-z]{2}" placeholder="NG" required /></label>
    <label>Identity document<select name="kind" className={input} required>{types.map(t => <option key={t} value={t}>{t.replaceAll("_", " ").toLowerCase()}</option>)}</select></label>
    <label>Document photo (JPEG, up to 768 KiB)<input className={input} type="file" name="document" accept="image/jpeg" required /></label>
    <label>Recent selfie (JPEG, up to 768 KiB)<input className={input} type="file" name="selfie" accept="image/jpeg" required /></label>
    {error && <Notice tone="error">{error}</Notice>}
    <Button type="submit" loading={busy}>Submit for review</Button>
  </form>;
}
