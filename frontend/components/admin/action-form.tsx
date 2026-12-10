"use client";

import * as React from "react";
import { RecordView } from "@/components/admin/record-view";
import { Button } from "@/components/ui/button";
import { Field, inputClass } from "@/components/ui/field";
import { Notice } from "@/components/ui/notice";
import { adminRequest } from "@/lib/admin-api";
import { cn } from "@/lib/utils";

export type ActionField =
  | { name: string; label: string; kind: "text"; hint?: string; required?: boolean; placeholder?: string }
  | { name: string; label: string; kind: "reason"; hint?: string; min?: number }
  | { name: string; label: string; kind: "select"; options: { value: string; label: string }[]; required?: boolean }
  | { name: string; label: string; kind: "boolean" }
  | { name: string; label: string; kind: "datetime"; required?: boolean }
  | { name: string; label: string; kind: "json"; hint?: string };

/**
 * A single administrative action. The backend checks every permission,
 * step-up, dual-control and financial rule; this form only collects the
 * declared fields and shows the real outcome.
 */
export function ActionForm({
  path,
  fields,
  submit,
  tone = "primary",
  onDone,
  fixed = {},
  description,
  transform,
}: {
  path: string;
  fields: ActionField[];
  submit: string;
  tone?: "primary" | "danger" | "ink";
  onDone?: (data: unknown) => void;
  fixed?: Record<string, unknown>;
  description?: React.ReactNode;
  /** Reshapes the collected body before it is sent (for nested payloads). */
  transform?: (body: Record<string, unknown>) => Record<string, unknown>;
}) {
  const [values, setValues] = React.useState<Record<string, string>>({});
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [result, setResult] = React.useState<unknown>(null);
  const set = (name: string, value: string) => setValues(current => ({ ...current, [name]: value }));

  async function onSubmit(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    setResult(null);
    const body: Record<string, unknown> = { ...fixed };
    for (const field of fields) {
      const raw = (values[field.name] ?? "").trim();
      if (field.kind === "boolean") {
        body[field.name] = values[field.name] === "true";
        continue;
      }
      if (!raw) {
        if ((field.kind === "reason") || ("required" in field && field.required)) {
          setError(`${field.label} is required.`);
          return;
        }
        continue;
      }
      if (field.kind === "reason" && raw.length < (field.min ?? 10)) {
        setError(`${field.label} must be at least ${field.min ?? 10} characters.`);
        return;
      }
      if (field.kind === "datetime") {
        const date = new Date(raw);
        if (Number.isNaN(date.getTime())) {
          setError(`${field.label} is not a valid time.`);
          return;
        }
        body[field.name] = date.toISOString();
      } else if (field.kind === "json") {
        try {
          body[field.name] = JSON.parse(raw);
        } catch {
          setError(`${field.label} must be valid JSON.`);
          return;
        }
      } else {
        body[field.name] = raw;
      }
    }
    setPending(true);
    const response = await adminRequest(path, { method: "POST", json: transform ? transform(body) : body });
    setPending(false);
    if (!response.ok) {
      setError(response.message);
      return;
    }
    setResult(response.data);
    setValues({});
    onDone?.(response.data);
  }

  return (
    <form onSubmit={onSubmit} className="grid gap-4" noValidate>
      {description && <div className="text-sm leading-relaxed text-ink-600">{description}</div>}
      {fields.map(field => (
        <Field key={field.name} label={field.label} hint={"hint" in field ? field.hint : undefined}>
          {({ id, describedBy, invalid }) =>
            field.kind === "select" ? (
              <select
                id={id}
                aria-describedby={describedBy}
                aria-invalid={invalid || undefined}
                className={inputClass}
                value={values[field.name] ?? ""}
                onChange={e => set(field.name, e.target.value)}
              >
                <option value="">Choose…</option>
                {field.options.map(option => (
                  <option key={option.value} value={option.value}>
                    {option.label}
                  </option>
                ))}
              </select>
            ) : field.kind === "boolean" ? (
              <select
                id={id}
                aria-describedby={describedBy}
                className={inputClass}
                value={values[field.name] ?? "false"}
                onChange={e => set(field.name, e.target.value)}
              >
                <option value="false">No</option>
                <option value="true">Yes</option>
              </select>
            ) : field.kind === "reason" || field.kind === "json" ? (
              <textarea
                id={id}
                aria-describedby={describedBy}
                rows={field.kind === "json" ? 6 : 3}
                className={cn(inputClass, "h-auto py-3", field.kind === "json" && "font-mono text-sm")}
                value={values[field.name] ?? ""}
                onChange={e => set(field.name, e.target.value)}
              />
            ) : (
              <input
                id={id}
                aria-describedby={describedBy}
                type={field.kind === "datetime" ? "datetime-local" : "text"}
                className={inputClass}
                placeholder={field.kind === "text" ? field.placeholder : undefined}
                autoComplete="off"
                value={values[field.name] ?? ""}
                onChange={e => set(field.name, e.target.value)}
              />
            )
          }
        </Field>
      ))}
      {error && <Notice tone="error">{error}</Notice>}
      {result !== null && result !== undefined && (
        <Notice tone="success" title="Done">
          <RecordView value={result as never} depth={1} />
        </Notice>
      )}
      <Button type="submit" variant={tone} loading={pending} className="w-full sm:w-fit">
        {submit}
      </Button>
    </form>
  );
}
