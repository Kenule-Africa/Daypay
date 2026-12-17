import { Notice } from "@/components/ui/notice";
import type { ServiceNotice } from "@/lib/contracts";

/** The service scopes a screen belongs to, as operators publish notices for them. */
export type ServiceScope = ServiceNotice["scope"];

/** Notices for this screen's service, or for every service. */
export function noticesFor(notices: ServiceNotice[], scope: ServiceScope | undefined): ServiceNotice[] {
  return notices.filter(notice => notice.scope === "all" || (scope !== undefined && notice.scope === scope));
}

/**
 * Operators' notices about a paused or degraded service (DEC-059), shown
 * before the customer starts anything. Payments already in progress keep
 * being checked; the text never promises an outcome.
 */
export function ServiceNotices({ notices, className }: { notices: ServiceNotice[]; className?: string }) {
  if (notices.length === 0) return null;
  return (
    <div className={className ?? "mb-6 grid gap-3"} data-service-notices>
      {notices.map(notice => (
        <Notice key={notice.id} tone={notice.severity === "maintenance" ? "info" : "warning"} title={notice.title} live={false}>
          {notice.message}
        </Notice>
      ))}
    </div>
  );
}
