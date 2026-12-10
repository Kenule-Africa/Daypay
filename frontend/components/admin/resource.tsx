"use client";

import { RotateCw } from "lucide-react";
import * as React from "react";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { adminRequest, type AdminFailure } from "@/lib/admin-api";

export type Resource<T> =
  | { state: "loading" }
  | { state: "error"; failure: AdminFailure }
  | { state: "ready"; data: T };

/** Loads an administrative read; `reload` re-fetches after an action. */
export function useAdminResource<T = unknown>(path: string | null) {
  const [resource, setResource] = React.useState<Resource<T>>({ state: "loading" });
  const [version, setVersion] = React.useState(0);
  React.useEffect(() => {
    if (!path) return;
    const controller = new AbortController();
    setResource(current => (current.state === "ready" ? current : { state: "loading" }));
    adminRequest<T>(path, { signal: controller.signal })
      .then(result =>
        setResource(result.ok ? { state: "ready", data: result.data } : { state: "error", failure: result }),
      )
      .catch(() => undefined);
    return () => controller.abort();
  }, [path, version]);
  const reload = React.useCallback(() => setVersion(v => v + 1), []);
  return { resource, reload };
}

/** Loading, refusal and unavailable states for one resource. */
export function ResourceState<T>({
  resource,
  reload,
  children,
}: {
  resource: Resource<T>;
  reload: () => void;
  children: (data: T) => React.ReactNode;
}) {
  if (resource.state === "loading") {
    return (
      <div className="flex items-center gap-3 py-10 text-sm text-ink-500" role="status">
        <Spinner /> Loading…
      </div>
    );
  }
  if (resource.state === "error") {
    const forbidden = resource.failure.status === 403;
    return (
      <div className="grid max-w-xl gap-3">
        <Notice tone={forbidden ? "warning" : "error"} title={forbidden ? "Not available to your roles" : "Could not load"}>
          {resource.failure.message}
        </Notice>
        {!forbidden && (
          <Button variant="quiet" size="sm" className="w-fit" onClick={reload}>
            <RotateCw aria-hidden /> Try again
          </Button>
        )}
      </div>
    );
  }
  return <>{children(resource.data)}</>;
}
