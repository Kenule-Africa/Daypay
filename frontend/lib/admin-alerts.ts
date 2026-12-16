// Administrator notification centre (DEC-060). Notifications, reports and
// settings are produced and authorized by PostgreSQL (admin.run_alerts and
// the admin.* console functions); these helpers only shape what the API
// returns for display. Nothing here decides who sees an alert.

export type AlertPriority = "CRITICAL" | "ACTION" | "INFO" | "REPORT";
export type AlertEvent = "OPENED" | "RESOLVED" | "REPORT" | "REMINDER";

export type AdminNotification = {
  id: string;
  event: AlertEvent;
  category: string;
  category_label: string;
  priority: AlertPriority;
  title: string;
  body: string;
  link: string | null;
  reference: string | null;
  created_at: string;
  read_at: string | null;
  report_id: string | null;
  /** Whether the condition behind it is still open; null for reports and reminders. */
  open: boolean | null;
};

export type NotificationSummary = {
  unread: number;
  unread_attention: number;
  recent: AdminNotification[];
};

export type NotificationPage = {
  items: AdminNotification[];
  next: { before: string; before_id: string } | null;
  unread: number;
};

export type HealthStatus = "HEALTHY" | "DEGRADED" | "CRITICAL" | "UNKNOWN";

export const CATEGORIES: { value: string; label: string }[] = [
  { value: "KYC", label: "Identity verification" },
  { value: "SUPPORT", label: "Customer support" },
  { value: "PAYMENTS", label: "Payments" },
  { value: "APPROVALS", label: "Approvals" },
  { value: "RECONCILIATION", label: "Reconciliation" },
  { value: "COMPLIANCE", label: "Compliance" },
  { value: "CUSTODY", label: "Custody" },
  { value: "OPERATIONS", label: "Operations" },
  { value: "SYSTEM", label: "System health" },
  { value: "SECURITY", label: "Security" },
  { value: "ACCESS", label: "Administrator access" },
  { value: "REPORTS", label: "Reports" },
];

export const PRIORITIES: { value: AlertPriority; label: string }[] = [
  { value: "CRITICAL", label: "Critical" },
  { value: "ACTION", label: "Action required" },
  { value: "INFO", label: "Information" },
  { value: "REPORT", label: "Report" },
];

export const categoryLabel = (value: string) => CATEGORIES.find(c => c.value === value)?.label ?? value;

export function priorityLabel(priority: string): string {
  return PRIORITIES.find(p => p.value === priority)?.label ?? "Information";
}

/** Tailwind classes for a priority badge, using the console's status tones. */
export function priorityTone(priority: string): string {
  switch (priority) {
    case "CRITICAL":
      return "bg-danger-soft text-danger";
    case "ACTION":
      return "bg-caution-soft text-caution";
    case "REPORT":
      return "bg-brand-50 text-brand-700";
    default:
      return "bg-paper-2 text-ink-700";
  }
}

export function healthTone(status: string): string {
  switch (status) {
    case "HEALTHY":
      return "bg-positive-soft text-positive";
    case "DEGRADED":
      return "bg-caution-soft text-caution";
    case "CRITICAL":
      return "bg-danger-soft text-danger";
    default:
      return "bg-paper-2 text-ink-700";
  }
}

export function healthLabel(status: string): string {
  switch (status) {
    case "HEALTHY":
      return "Healthy";
    case "DEGRADED":
      return "Degraded";
    case "CRITICAL":
      return "Critical";
    default:
      return "Unknown";
  }
}

const CONSOLE_LINK = /^\/admin(\/[a-z0-9-]+)*(\/[0-9a-f-]{36})?$/;

/**
 * The console path a notification opens. Only console paths are followed;
 * anything else (which PostgreSQL already refuses) falls back to the inbox.
 * Reports open their own page.
 */
export function notificationHref(n: Pick<AdminNotification, "link" | "report_id">): string {
  if (n.report_id && /^[0-9a-f-]{36}$/i.test(n.report_id)) return `/admin/reports/${n.report_id}`;
  return n.link && CONSOLE_LINK.test(n.link) ? n.link : "/admin/inbox";
}

/** "Resolved" for a recovery notice, "Open" while the condition persists. */
export function stateLabel(n: Pick<AdminNotification, "event" | "open">): string | null {
  if (n.event === "RESOLVED") return "Resolved";
  if (n.open === true) return "Open";
  if (n.open === false && n.event === "OPENED") return "No longer open";
  return null;
}

/** Short relative time: "just now", "5 min ago", "3 h ago", "2 d ago", or a date. */
export function relativeTime(value: string, now: number = Date.now()): string {
  const at = new Date(value).getTime();
  if (Number.isNaN(at)) return "";
  const seconds = Math.max(0, Math.round((now - at) / 1000));
  if (seconds < 60) return "just now";
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes} min ago`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours} h ago`;
  const days = Math.floor(hours / 24);
  if (days < 7) return `${days} d ago`;
  return new Intl.DateTimeFormat("en-GB", { day: "2-digit", month: "short", timeZone: "Africa/Lagos" }).format(at);
}

/** The bell's badge: nothing at zero, "99+" beyond 99. */
export function badgeCount(unread: number): string | null {
  if (!Number.isFinite(unread) || unread <= 0) return null;
  return unread > 99 ? "99+" : String(Math.floor(unread));
}

export type InboxFilters = { unread: boolean; category: string; priority: string };

/** Query for `/api/v1/admin/inbox`; unknown values are dropped, not sent. */
export function inboxQuery(filters: InboxFilters, cursor?: { before: string; before_id: string } | null) {
  return {
    unread: filters.unread ? "true" : undefined,
    category: CATEGORIES.some(c => c.value === filters.category) ? filters.category : undefined,
    priority: PRIORITIES.some(p => p.value === filters.priority) ? filters.priority : undefined,
    before: cursor?.before,
    before_id: cursor?.before_id,
    limit: 25,
  };
}

export const WEEKDAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"];

/** ISO weekday (1 = Monday) to its name. */
export const weekdayName = (day: number) => WEEKDAYS[day - 1] ?? "—";

/** Categories an administrator may mute; mandatory ones are always emailed. */
export const MUTABLE_CATEGORIES = ["KYC", "SUPPORT", "PAYMENTS", "APPROVALS", "RECONCILIATION", "COMPLIANCE", "OPERATIONS", "ACCESS"];

export function toggleMuted(current: string[], category: string): string[] {
  if (!MUTABLE_CATEGORIES.includes(category)) return current.filter(c => MUTABLE_CATEGORIES.includes(c));
  const next = current.includes(category) ? current.filter(c => c !== category) : [...current, category];
  return next.filter(c => MUTABLE_CATEGORIES.includes(c)).sort();
}

/** Only changed organisation settings are sent; times stay HH:MM. */
export function settingsChanges(before: Record<string, unknown>, draft: Record<string, unknown>): Record<string, unknown> {
  const keys = [
    "weekly_enabled",
    "weekly_weekday",
    "weekly_time",
    "daily_enabled",
    "daily_time",
    "timezone",
    "informational_email",
    "escalation_minutes",
    "oversight_enabled",
    "hourly_email_cap",
  ];
  const changes: Record<string, unknown> = {};
  for (const key of keys) {
    if (key in draft && draft[key] !== before[key]) changes[key] = draft[key];
  }
  return changes;
}

export type ReportSection = { heading: string; rows: [string, string][] };

type Json = Record<string, unknown>;
const get = (value: unknown, ...path: string[]): unknown =>
  path.reduce<unknown>((at, key) => (at && typeof at === "object" ? (at as Json)[key] : undefined), value);
const text = (value: unknown) => (value === null || value === undefined || value === "" ? "—" : String(value));

/** The weekly report's content as label/value rows, from evidence only. */
export function reportSections(content: unknown): ReportSection[] {
  const infra = (key: string) => text(get(content, "infrastructure", key, "status"));
  const tx = (key: string) => text(get(content, "financial", "transactions", key));
  const rate = get(content, "financial", "transactions", "success_rate");
  const work = (key: string) => text(get(content, "workload", key));
  return [
    {
      heading: "Infrastructure",
      rows: [
        ["API availability", infra("api_availability")],
        ["Database", infra("database")],
        [
          "Monitoring coverage",
          `${infra("monitoring")} (${text(get(content, "infrastructure", "monitoring", "runs"))} of ${text(
            get(content, "infrastructure", "monitoring", "expected_runs"),
          )} runs)`,
        ],
        ["Workers", infra("workers")],
        ["Providers", infra("providers")],
        ["Blockchain RPC", infra("blockchain_rpc")],
        ["Webhooks", infra("webhooks")],
        ["Customer email", infra("email")],
        ["Backups", infra("backups")],
        ["TLS certificate", infra("tls_certificate")],
        ["Deployed revision", text(get(content, "infrastructure", "revision"))],
      ],
    },
    {
      heading: "Financial",
      rows: [
        ["Transactions", `${tx("total")} (${tx("successful")} successful, ${tx("failed")} failed, ${tx("pending")} pending)`],
        ["Success rate", rate === null || rate === undefined ? "No completed or failed transactions" : `${rate}%`],
        ["Delayed settlements", text(get(content, "financial", "delayed_settlements"))],
        ["Pending refunds", text(get(content, "financial", "pending_refunds"))],
        [
          "Developer fees authorized / earned / collected",
          `${text(get(content, "financial", "developer_revenue", "authorized"))} / ${text(
            get(content, "financial", "developer_revenue", "earned"),
          )} / ${text(get(content, "financial", "developer_revenue", "collected"))}`,
        ],
        ["Open custody discrepancies", text(get(content, "financial", "custody_discrepancies_open"))],
      ],
    },
    {
      heading: "Administrative workload",
      rows: [
        ["KYC reviews", work("kyc_reviews")],
        ["Open support tickets", work("support_open")],
        ["Unresolved disputes", work("disputes_open")],
        ["Pending approvals", work("approvals_pending")],
        ["Open compliance cases", work("compliance_cases_open")],
        ["Open reconciliation cases", work("reconciliation_cases_open")],
        ["Active suspensions", work("suspensions_active")],
        ["Overdue actions", work("overdue_actions")],
      ],
    },
  ];
}

/** Status of each infrastructure item with its evidence note, for the report page. */
export function infrastructureEvidence(content: unknown): { label: string; status: string; evidence: string | null }[] {
  const items: [string, string][] = [
    ["api_availability", "API availability"],
    ["database", "Database"],
    ["monitoring", "Monitoring coverage"],
    ["workers", "Workers"],
    ["providers", "Providers"],
    ["blockchain_rpc", "Blockchain RPC"],
    ["webhooks", "Webhooks"],
    ["email", "Email"],
    ["backups", "Backups"],
    ["tls_certificate", "TLS certificate"],
  ];
  return items.map(([key, label]) => {
    const status = get(content, "infrastructure", key, "status");
    const evidence = get(content, "infrastructure", key, "evidence");
    return {
      label,
      status: typeof status === "string" ? status : "UNKNOWN",
      evidence: typeof evidence === "string" ? evidence : null,
    };
  });
}
