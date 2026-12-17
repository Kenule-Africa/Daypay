import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import {
  MUTABLE_CATEGORIES,
  badgeCount,
  inboxQuery,
  infrastructureEvidence,
  notificationHref,
  priorityLabel,
  relativeTime,
  reportSections,
  settingsChanges,
  stateLabel,
  toggleMuted,
  weekdayName,
} from "../lib/admin-alerts.ts";

const root = fileURLToPath(new URL("..", import.meta.url));
const read = path => readFileSync(join(root, path), "utf8");
const UUID = "6f1c2b9e-1d2a-4c3b-9e8f-0a1b2c3d4e5f";

test("notifications open console paths only, reports their own page", () => {
  assert.equal(notificationHref({ link: "/admin/kyc", report_id: null }), "/admin/kyc");
  assert.equal(notificationHref({ link: `/admin/support/${UUID}`, report_id: null }), `/admin/support/${UUID}`);
  assert.equal(notificationHref({ link: null, report_id: UUID }), `/admin/reports/${UUID}`);
  for (const link of [null, "", "https://evil.test", "//evil.test", "/app/home", "/admin/../app", "/admin?x=1", "javascript:alert(1)"]) {
    assert.equal(notificationHref({ link, report_id: null }), "/admin/inbox", String(link));
  }
  assert.equal(notificationHref({ link: "/admin/kyc", report_id: "not-a-uuid" }), "/admin/kyc");
});

test("the bell badge is hidden at zero and capped", () => {
  assert.equal(badgeCount(0), null);
  assert.equal(badgeCount(-3), null);
  assert.equal(badgeCount(Number.NaN), null);
  assert.equal(badgeCount(7), "7");
  assert.equal(badgeCount(100), "99+");
});

test("relative times are short and never negative", () => {
  const now = Date.parse("2026-12-16T12:00:00Z");
  assert.equal(relativeTime("2026-12-16T11:59:40Z", now), "just now");
  assert.equal(relativeTime("2026-12-16T12:00:30Z", now), "just now");
  assert.equal(relativeTime("2026-12-16T11:55:00Z", now), "5 min ago");
  assert.equal(relativeTime("2026-12-16T09:00:00Z", now), "3 h ago");
  assert.equal(relativeTime("2026-12-14T12:00:00Z", now), "2 d ago");
  assert.match(relativeTime("2026-11-01T12:00:00Z", now), /01 Nov/);
  assert.equal(relativeTime("garbage", now), "");
});

test("priorities and states read plainly", () => {
  assert.equal(priorityLabel("CRITICAL"), "Critical");
  assert.equal(priorityLabel("ACTION"), "Action required");
  assert.equal(priorityLabel("anything"), "Information");
  assert.equal(stateLabel({ event: "RESOLVED", open: null }), "Resolved");
  assert.equal(stateLabel({ event: "OPENED", open: true }), "Open");
  assert.equal(stateLabel({ event: "OPENED", open: false }), "No longer open");
  assert.equal(stateLabel({ event: "REPORT", open: null }), null);
});

test("inbox filters send only known values", () => {
  assert.deepEqual(inboxQuery({ unread: false, category: "", priority: "" }), {
    unread: undefined, category: undefined, priority: undefined, before: undefined, before_id: undefined, limit: 25,
  });
  const query = inboxQuery({ unread: true, category: "KYC", priority: "BOGUS" }, { before: "2026-12-16T10:00:00Z", before_id: UUID });
  assert.equal(query.unread, "true");
  assert.equal(query.category, "KYC");
  assert.equal(query.priority, undefined);
  assert.equal(query.before_id, UUID);
});

test("mandatory categories can never be muted from the browser either", () => {
  assert.deepEqual(toggleMuted([], "KYC"), ["KYC"]);
  assert.deepEqual(toggleMuted(["KYC"], "KYC"), []);
  for (const mandatory of ["SECURITY", "SYSTEM", "CUSTODY"]) {
    assert.ok(!MUTABLE_CATEGORIES.includes(mandatory));
    assert.deepEqual(toggleMuted(["SUPPORT"], mandatory), ["SUPPORT"]);
    assert.deepEqual(toggleMuted([mandatory, "SUPPORT"], "KYC"), ["KYC", "SUPPORT"]);
  }
});

test("only changed organisation settings are sent", () => {
  const before = { weekly_enabled: true, weekly_weekday: 1, weekly_time: "09:00", timezone: "Africa/Lagos", updated_at: "x" };
  assert.deepEqual(settingsChanges(before, { ...before }), {});
  assert.deepEqual(settingsChanges(before, { ...before, weekly_time: "10:30", updated_at: "y" }), { weekly_time: "10:30" });
  assert.equal(weekdayName(1), "Monday");
  assert.equal(weekdayName(7), "Sunday");
  assert.equal(weekdayName(9), "—");
});

test("report sections come from stored evidence and show unknowns as such", () => {
  const content = {
    status: "UNKNOWN",
    infrastructure: {
      api_availability: { status: "UNKNOWN", evidence: "No probes." },
      database: { status: "HEALTHY" },
      monitoring: { status: "DEGRADED", runs: 9000, expected_runs: 10080 },
      revision: "abc123",
    },
    financial: { transactions: { total: 4, successful: 3, failed: 1, pending: 0, success_rate: null } },
    workload: { kyc_reviews: 2 },
  };
  const sections = reportSections(content);
  assert.deepEqual(sections.map(s => s.heading), ["Infrastructure", "Financial", "Administrative workload"]);
  const rows = Object.fromEntries(sections.flatMap(s => s.rows));
  assert.equal(rows["API availability"], "UNKNOWN");
  assert.equal(rows["Monitoring coverage"], "DEGRADED (9000 of 10080 runs)");
  assert.equal(rows["Backups"], "—");
  assert.equal(rows["Success rate"], "No completed or failed transactions");
  assert.equal(rows["Transactions"], "4 (3 successful, 1 failed, 0 pending)");
  assert.equal(rows["KYC reviews"], "2");
  assert.equal(rows["Open support tickets"], "—");
  const evidence = infrastructureEvidence(content);
  assert.equal(evidence.find(e => e.label === "API availability").evidence, "No probes.");
  assert.equal(evidence.find(e => e.label === "Backups").status, "UNKNOWN");
  assert.deepEqual(reportSections(null)[0].rows[0], ["API availability", "—"]);
});

test("the console reaches notifications only through the admin API and never approves from them", () => {
  const centre = read("components/admin/notification-centre.tsx");
  const settings = read("components/admin/alert-settings.tsx");
  for (const text of [centre, settings]) {
    for (const path of text.matchAll(/["'`](\/api\/v1\/[^"'`$?]*)/g)) assert.match(path[1], /^\/api\/v1\/admin\//, path[1]);
    assert.doesNotMatch(text, /\/approvals\/[^"'`]*decision/);
  }
  const shell = read("components/admin/console-shell.tsx");
  assert.match(shell, /href: "\/admin\/inbox"/);
  assert.match(shell, /href: "\/admin\/alert-settings"/);
  assert.match(shell, /<NotificationBell \/>/);
});
