//! Administrative operations API (IMP-P16-002 to IMP-P16-012).
//!
//! Each route maps to exactly one `admin.*` PostgreSQL function, executed
//! in a transaction bound to the operator of the `__Host-deypay_admin`
//! session (`deypay_auth::admin::call`). Authorization, permission checks,
//! step-up, maker-checker separation, auditing and every financial rule live
//! in those functions and the domain functions they call; this layer only
//! validates the shape of the input. No route edits a balance, approves KYC
//! without the existing evidence rules, forces a provider outcome, or
//! replays a webhook.
use axum::{
    Router,
    body::to_bytes,
    extract::{Path, RawQuery, Request, State},
    http::{HeaderMap, StatusCode, header},
    response::Response,
    routing::{MethodRouter, get, post},
};
use deypay_auth::admin::{
    Arg, call, failure, invalid_request, request_digest, routes::AdminAuth, token_digest,
    unauthenticated, unavailable,
};
use deypay_auth::sessions::postgres::SessionToken;
use deypay_shared::errors::json_response;
use percent_encoding::percent_decode_str;
use serde_json::{Map, Value, json};
use std::sync::Arc;
use uuid::Uuid;

const MAX_BODY: usize = 64 * 1024;
const MAX_TEXT: usize = 8 * 1024;

#[derive(Clone, Copy)]
enum Kind {
    Text,
    Id,
    Bool,
    Int,
    BigInt,
    /// An ISO-8601 instant, cast by PostgreSQL.
    Time,
    Json,
}

type Param = (&'static str, Kind);

/// One administrative function. With `id`, the path identifier is the
/// first argument; `params` follow in order, from the query string of a
/// read or the JSON body of a write.
struct Endpoint {
    sql: &'static str,
    id: bool,
    params: &'static [Param],
}

use Kind::*;

macro_rules! endpoint {
    ($name:ident, $sql:literal, id, [$($param:expr),* $(,)?]) => {
        const $name: Endpoint = Endpoint { sql: $sql, id: true, params: &[$($param),*] };
    };
    ($name:ident, $sql:literal, [$($param:expr),* $(,)?]) => {
        const $name: Endpoint = Endpoint { sql: $sql, id: false, params: &[$($param),*] };
    };
}

// Dashboard and directory reads.
endpoint!(DASHBOARD, "SELECT admin.dashboard()", []);
endpoint!(CONFIGURATION, "SELECT admin.configuration()", []);
endpoint!(
    CUSTOMERS,
    "SELECT admin.customers($1, $2, $3::timestamptz, $4, $5)",
    [
        ("q", Text),
        ("status", Text),
        ("before", Time),
        ("before_id", Id),
        ("limit", Int)
    ]
);
endpoint!(CUSTOMER, "SELECT admin.customer_detail($1)", id, []);
endpoint!(
    RISK_CASES,
    "SELECT admin.risk_case_queue($1)",
    [("status", Text)]
);
endpoint!(RISK_CASE, "SELECT admin.risk_case_detail($1)", id, []);
endpoint!(
    RISK_OPEN,
    "SELECT to_jsonb(admin.open_risk_case($1, $2, $3, $4, $5))",
    [
        ("customer", Id),
        ("transaction", Id),
        ("category", Text),
        ("severity", Text),
        ("summary", Text)
    ]
);
endpoint!(
    RISK_TRANSITION,
    "SELECT to_jsonb(admin.transition_risk_case($1, $2, $3))",
    id,
    [("status", Text), ("note", Text)]
);
endpoint!(
    RISK_ASSIGN,
    "SELECT to_jsonb(admin.assign_risk_case($1, $2))",
    id,
    [("assignee", Id)]
);
endpoint!(
    RISK_NOTE,
    "SELECT to_jsonb(admin.annotate_risk_case($1, $2))",
    id,
    [("note", Text)]
);
endpoint!(
    RISK_EVIDENCE,
    "SELECT to_jsonb(admin.attach_risk_evidence($1, $2, $3, $4))",
    id,
    [("source", Text), ("reference", Text), ("note", Text)]
);
endpoint!(ACCESS_REVIEWS, "SELECT admin.access_review_queue()", []);
endpoint!(
    ACCESS_PREPARE,
    "SELECT to_jsonb(admin.prepare_access_reviews())",
    []
);
endpoint!(
    ACCESS_DECIDE,
    "SELECT to_jsonb(admin.decide_access_review($1, $2, $3))",
    [("review", Id), ("decision", Text), ("note", Text)]
);
endpoint!(
    ACCESS_INTERVAL,
    "SELECT to_jsonb(admin.set_access_review_interval($1))",
    [("days", Int)]
);
endpoint!(
    CUSTOMER_REVEAL,
    "SELECT admin.reveal_customer($1, $2)",
    id,
    [("reason", Text)]
);
endpoint!(
    CUSTOMER_RESTRICT,
    "SELECT to_jsonb(admin.restrict_customer($1, $2, $3, $4))",
    id,
    [("type", Text), ("reason_code", Text), ("note", Text)]
);
endpoint!(
    CUSTOMER_END_SESSIONS,
    "SELECT to_jsonb(admin.end_customer_sessions($1, $2))",
    id,
    [("reason", Text)]
);
endpoint!(
    CUSTOMER_NOTE,
    "SELECT to_jsonb(admin.add_customer_note($1, $2, $3))",
    id,
    [("category", Text), ("body", Text)]
);

// Transactions, ledger, treasury and revenue.
endpoint!(
    TRANSACTIONS,
    "SELECT admin.transactions($1, $2, $3, $4, $5::timestamptz, $6, $7)",
    [
        ("q", Text),
        ("type", Text),
        ("status", Text),
        ("customer", Id),
        ("before", Time),
        ("before_id", Id),
        ("limit", Int)
    ]
);
endpoint!(TRANSACTION, "SELECT admin.transaction_detail($1)", id, []);
endpoint!(
    OPERATIONS,
    "SELECT admin.operations_list($1, $2, $3::timestamptz, $4, $5)",
    [
        ("kind", Text),
        ("status", Text),
        ("before", Time),
        ("before_id", Id),
        ("limit", Int)
    ]
);
endpoint!(
    EXPORT,
    "SELECT admin.export_transactions($1::timestamptz, $2::timestamptz, $3, $4)",
    [
        ("from", Time),
        ("to", Time),
        ("type", Text),
        ("reason", Text)
    ]
);
endpoint!(LEDGER, "SELECT admin.ledger_overview()", []);
endpoint!(
    JOURNALS,
    "SELECT admin.journals($1, $2, $3, $4)",
    [
        ("event_type", Text),
        ("account", Id),
        ("before_sequence", BigInt),
        ("limit", Int)
    ]
);
endpoint!(JOURNAL, "SELECT admin.journal_detail($1)", id, []);
endpoint!(TREASURY, "SELECT admin.treasury()", []);
endpoint!(
    REVENUE,
    "SELECT admin.revenue($1::timestamptz, $2::timestamptz)",
    [("from", Time), ("to", Time)]
);

endpoint!(
    RECHECK_REVENUE,
    "SELECT admin.recheck_revenue($1, $2, $3)",
    [("provider", Text), ("operation", Text), ("reason", Text)]
);

// Ledger corrections (maker-checker, DEC-046).
endpoint!(
    CORRECTIONS,
    "SELECT admin.corrections($1, $2)",
    [("status", Text), ("limit", Int)]
);
endpoint!(
    CORRECTION_REQUEST,
    "SELECT to_jsonb(admin.request_correction($1, $2, $3, $4, $5))",
    [
        ("type", Text),
        ("target_journal", Id),
        ("lines", Json),
        ("reason", Text),
        ("evidence_reference", Text)
    ]
);
endpoint!(
    CORRECTION_DECISION,
    "SELECT to_jsonb(admin.decide_correction($1, $2, $3))",
    id,
    [("approve", Bool), ("reason", Text)]
);
endpoint!(
    CORRECTION_EXECUTE,
    "SELECT admin.execute_correction($1)",
    id,
    []
);

// Deposits, withdrawals and payment orders under review.
endpoint!(
    DEPOSIT_SCREENING,
    "SELECT to_jsonb(admin.decide_deposit_screening($1, $2, $3))",
    id,
    [("decision", Text), ("reason", Text)]
);
endpoint!(
    DEPOSIT_REVIEW,
    "SELECT to_jsonb(admin.resolve_deposit_review($1, $2, $3))",
    id,
    [("resolution", Text), ("reason", Text)]
);
endpoint!(WITHDRAWAL_REVIEWS, "SELECT admin.withdrawal_reviews()", []);
endpoint!(
    WITHDRAWAL_RESOLUTION,
    "SELECT to_jsonb(admin.request_withdrawal_resolution($1, $2, $3, $4, $5, $6))",
    id,
    [
        ("resolution", Text),
        ("provider_reference", Text),
        ("evidence_reference", Text),
        ("evidence_sha256", Text),
        ("reason", Text)
    ]
);
endpoint!(
    WITHDRAWAL_RESOLUTION_DECISION,
    "SELECT to_jsonb(admin.decide_withdrawal_resolution($1, $2))",
    id,
    [("approve", Bool)]
);
// Payment investigation (DEC-059): read-only evidence, indicators, and a
// rate-limited, audited request for a fresh provider lookup. There is no
// way to mark a payment completed.
endpoint!(
    PAYMENT_INVESTIGATION,
    "SELECT admin.payment_investigation($1)",
    id,
    []
);
endpoint!(PAYMENT_INDICATORS, "SELECT admin.payment_indicators()", []);
endpoint!(
    PAYMENT_RECHECK,
    "SELECT admin.request_payment_recheck($1, $2)",
    id,
    [("reason", Text)]
);
// DEC-062: a fresh check of a withdrawal the workers still investigate.
// One operator may request it (it moves no money and decides nothing); it
// is audited and rate-limited like the payment recheck.
endpoint!(
    WITHDRAWAL_RECHECK,
    "SELECT admin.request_withdrawal_recheck($1, $2)",
    id,
    [("reason", Text)]
);
endpoint!(
    PAYMENT_RESOLUTION,
    "SELECT to_jsonb(admin.request_payment_resolution($1, $2, $3, $4, $5, $6, $7, $8, $9))",
    id,
    [
        ("resolution", Text),
        ("refund_id", Id),
        ("late_record_id", Id),
        ("deposit_id", Id),
        ("outcome", Text),
        ("evidence_reference", Text),
        ("evidence_sha256", Text),
        ("reason", Text)
    ]
);
endpoint!(
    PAYMENT_RESOLUTION_DECISION,
    "SELECT to_jsonb(admin.decide_payment_resolution($1, $2))",
    id,
    [("approve", Bool)]
);

// KYC review (DEC-043 and the PR #45 evidence rules are enforced in SQL).
endpoint!(
    MANUAL_QUEUE,
    "SELECT admin.manual_kyc_queue($1)",
    [("after", Id)]
);
endpoint!(
    MANUAL_DECISION,
    "SELECT admin.manual_kyc_decision($1,$2,$3,$4)",
    id,
    [("decision", Text), ("reason", Text), ("checks", Json)]
);
endpoint!(KYC_QUEUE, "SELECT admin.kyc_queue()", []);
endpoint!(
    KYC_DECISION,
    "SELECT to_jsonb(admin.kyc_decide($1, $2, $3))",
    id,
    [("decision", Text), ("reason", Text)]
);

// Support and disputes.
endpoint!(
    SUPPORT_QUEUE,
    "SELECT admin.support_queue($1)",
    [("status", Text)]
);
endpoint!(SUPPORT_CASE, "SELECT admin.support_case($1)", id, []);
endpoint!(
    SUPPORT_RESPOND,
    "SELECT to_jsonb(admin.support_respond($1, $2, $3, $4))",
    id,
    [("body", Text), ("internal_only", Bool), ("status", Text)]
);

// Reconciliation.
endpoint!(
    RECONCILIATION,
    "SELECT admin.reconciliation_overview($1)",
    [("limit", Int)]
);
endpoint!(
    RECONCILIATION_RUN,
    "SELECT admin.reconciliation_run($1)",
    id,
    []
);
endpoint!(
    RECONCILIATION_CASE,
    "SELECT to_jsonb(admin.update_case($1, $2, $3, $4, $5))",
    id,
    [
        ("status", Text),
        ("assigned_to", Id),
        ("note", Text),
        ("evidence", Text)
    ]
);
endpoint!(
    RECONCILIATION_REQUEST,
    "SELECT to_jsonb(admin.request_reconciliation($1, $2::timestamptz, $3::timestamptz))",
    [
        ("suite", Text),
        ("period_start", Time),
        ("period_end", Time)
    ]
);

// Dual-control requests.
endpoint!(APPROVALS, "SELECT admin.approval_queue()", []);
endpoint!(
    APPROVAL_REQUEST,
    "SELECT to_jsonb(admin.request_approval($1, $2, $3, $4))",
    [
        ("action", Text),
        ("target_id", Id),
        ("payload", Json),
        ("reason", Text)
    ]
);
endpoint!(
    APPROVAL_CANCEL,
    "SELECT to_jsonb(admin.cancel_approval($1, $2))",
    id,
    [("reason", Text)]
);

// Providers, jobs, notifications, audit.
endpoint!(
    PROVIDERS,
    "SELECT admin.provider_activity($1, $2, $3::timestamptz, $4)",
    [
        ("section", Text),
        ("status", Text),
        ("before", Time),
        ("limit", Int)
    ]
);
endpoint!(
    JOB_REQUEUE,
    "SELECT to_jsonb(admin.requeue_job($1, $2))",
    id,
    [("reason", Text)]
);
// DEC-061: encrypted webhook evidence. Its state is readable with provider
// operations; opening it (POST, audited, step-up) is a separate handler.
endpoint!(
    WEBHOOK_EVIDENCE,
    "SELECT admin.webhook_evidence_status($1)",
    id,
    []
);
endpoint!(
    WEBHOOK_EVIDENCE_HOLD,
    "SELECT admin.hold_webhook_evidence($1, $2)",
    id,
    [("reason", Text)]
);
endpoint!(
    WEBHOOK_EVIDENCE_RELEASE,
    "SELECT admin.release_webhook_evidence($1, $2)",
    id,
    [("reason", Text)]
);
endpoint!(
    WEBHOOK_EVIDENCE_DELETE,
    "SELECT admin.delete_webhook_evidence($1, $2)",
    id,
    [("reason", Text)]
);
endpoint!(
    WEBHOOK_EVIDENCE_RETENTION,
    "SELECT admin.set_webhook_evidence_retention($1, $2)",
    [("retention_days", Int), ("reason", Text)]
);
// DEC-061: an operator-requested chain inspection of one transaction, and
// an immediate wallet-history entitlement check after a plan change.
endpoint!(
    DEPOSIT_RECOVERY,
    "SELECT admin.request_deposit_recovery($1, $2, $3, $4)",
    [
        ("network", Text),
        ("tx_hash", Text),
        ("recipient", Text),
        ("reason", Text)
    ]
);
endpoint!(
    DEPOSIT_HISTORY_RECHECK,
    "SELECT admin.recheck_deposit_history($1)",
    [("reason", Text)]
);
endpoint!(
    EMAILS,
    "SELECT admin.email_deliveries($1, $2::timestamptz, $3)",
    [("status", Text), ("before", Time), ("limit", Int)]
);
endpoint!(
    AUDIT,
    "SELECT admin.audit_log($1, $2, $3, $4, $5::timestamptz, $6::timestamptz, $7::timestamptz, $8, $9)",
    [
        ("actor", Id),
        ("action", Text),
        ("resource_type", Text),
        ("resource", Id),
        ("from", Time),
        ("to", Time),
        ("before", Time),
        ("before_id", Id),
        ("limit", Int)
    ]
);

// Administrators.
endpoint!(ADMINISTRATORS, "SELECT admin.administrators_list()", []);
endpoint!(
    ADMINISTRATOR,
    "SELECT admin.administrator_detail($1)",
    id,
    []
);
endpoint!(
    ADMINISTRATOR_SUSPEND,
    "SELECT to_jsonb(admin.suspend_administrator($1, $2))",
    id,
    [("reason", Text)]
);
endpoint!(
    ADMINISTRATOR_END_SESSIONS,
    "SELECT to_jsonb(admin.end_administrator_sessions($1, $2))",
    id,
    [("reason", Text)]
);
endpoint!(
    ADMINISTRATOR_REMOVE_ROLE,
    "SELECT to_jsonb(admin.remove_role($1, $2, $3))",
    id,
    [("role", Text), ("reason", Text)]
);

// Emergency suspension. Lifting one is an EMERGENCY_RESTORE approval request.
endpoint!(SUSPENSIONS, "SELECT admin.suspensions()", []);
// Customer-facing service notices (DEC-059). Informational only: a notice
// never suspends or restores anything; a suspension's notice ends with its
// approved restoration.
endpoint!(SERVICE_NOTICES, "SELECT admin.service_notices()", []);
endpoint!(
    SERVICE_NOTICE_PUBLISH,
    "SELECT admin.publish_service_notice($1, $2, $3, $4, $5, $6)",
    [
        ("scope", Text),
        ("provider", Text),
        ("suspension_id", Id),
        ("severity", Text),
        ("title", Text),
        ("message", Text)
    ]
);
endpoint!(
    SERVICE_NOTICE_END,
    "SELECT admin.end_service_notice($1, $2)",
    id,
    [("reason", Text)]
);

// Administrator notification centre, alert settings and health reports
// (DEC-060). Every read and write is bound to the calling operator in
// PostgreSQL; organisation settings require ADMIN_ROLE_MANAGE with step-up.
endpoint!(
    ADMIN_NOTIFICATIONS,
    "SELECT admin.my_notifications($1, $2, $3, $4::timestamptz, $5, $6)",
    [
        ("unread", Bool),
        ("category", Text),
        ("priority", Text),
        ("before", Time),
        ("before_id", Id),
        ("limit", Int)
    ]
);
endpoint!(
    ADMIN_NOTIFICATION_SUMMARY,
    "SELECT admin.notification_summary()",
    []
);
endpoint!(
    ADMIN_NOTIFICATION_READ,
    "SELECT admin.read_notification($1)",
    id,
    []
);
endpoint!(
    ADMIN_NOTIFICATIONS_READ_ALL,
    "SELECT admin.read_all_notifications()",
    []
);
endpoint!(ALERT_REPORT, "SELECT admin.alert_report($1)", id, []);
endpoint!(ALERT_SETTINGS, "SELECT admin.alert_settings_view()", []);
endpoint!(
    ALERT_SETTINGS_UPDATE,
    "SELECT admin.update_alert_settings($1, $2)",
    [("settings", Json), ("reason", Text)]
);
endpoint!(
    ALERT_RECIPIENT,
    "SELECT admin.set_alert_recipient($1, $2, $3, $4)",
    [
        ("list", Text),
        ("administrator", Id),
        ("member", Bool),
        ("reason", Text)
    ]
);
endpoint!(
    ALERT_PREFERENCES,
    "SELECT admin.update_my_alert_preferences($1, $2, $3)",
    [
        ("email_muted", Json),
        ("informational_email", Bool),
        ("daily_reminder", Bool)
    ]
);
endpoint!(
    SUSPEND,
    "SELECT to_jsonb(admin.suspend_operations($1, $2, $3, $4))",
    [
        ("scope", Text),
        ("network", Text),
        ("provider", Text),
        ("reason", Text)
    ]
);

type Api = Arc<AdminAuth>;

fn read(endpoint: &'static Endpoint) -> MethodRouter<Api> {
    if endpoint.id {
        get(
            move |State(api): State<Api>,
                  headers: HeaderMap,
                  Path(id): Path<String>,
                  RawQuery(query): RawQuery| async move {
                let fields = match query_fields(query.as_deref()) {
                    Some(f) => f,
                    None => return invalid_request(),
                };
                run(&api, &headers, Some(&id), fields, endpoint).await
            },
        )
    } else {
        get(
            move |State(api): State<Api>, headers: HeaderMap, RawQuery(query): RawQuery| async move {
                let fields = match query_fields(query.as_deref()) {
                    Some(f) => f,
                    None => return invalid_request(),
                };
                run(&api, &headers, None, fields, endpoint).await
            },
        )
    }
}

fn write(endpoint: &'static Endpoint) -> MethodRouter<Api> {
    if endpoint.id {
        post(
            move |State(api): State<Api>, Path(id): Path<String>, req: Request| async move {
                let headers = req.headers().clone();
                let fields = match body_fields(req, endpoint).await {
                    Some(f) => f,
                    None => return invalid_request(),
                };
                run(&api, &headers, Some(&id), fields, endpoint).await
            },
        )
    } else {
        post(move |State(api): State<Api>, req: Request| async move {
            let headers = req.headers().clone();
            let fields = match body_fields(req, endpoint).await {
                Some(f) => f,
                None => return invalid_request(),
            };
            run(&api, &headers, None, fields, endpoint).await
        })
    }
}

pub fn routes(api: Api) -> Router {
    let p = |path: &str| format!("/api/v1/admin{path}");
    Router::new()
        .route(&p("/dashboard"), read(&DASHBOARD))
        .route(&p("/configuration"), read(&CONFIGURATION))
        .route(&p("/customers"), read(&CUSTOMERS))
        .route(&p("/customers/{id}"), read(&CUSTOMER))
        .route(&p("/customers/{id}/reveal"), write(&CUSTOMER_REVEAL))
        .route(
            &p("/customers/{id}/restrictions"),
            write(&CUSTOMER_RESTRICT),
        )
        .route(
            &p("/customers/{id}/sessions/end"),
            write(&CUSTOMER_END_SESSIONS),
        )
        .route(&p("/customers/{id}/notes"), write(&CUSTOMER_NOTE))
        .route(&p("/transactions"), read(&TRANSACTIONS))
        .route(&p("/transactions/export"), write(&EXPORT))
        .route(&p("/transactions/{id}"), read(&TRANSACTION))
        .route(&p("/operations"), read(&OPERATIONS))
        .route(&p("/ledger"), read(&LEDGER))
        .route(&p("/ledger/journals"), read(&JOURNALS))
        .route(&p("/ledger/journals/{id}"), read(&JOURNAL))
        .route(&p("/treasury"), read(&TREASURY))
        .route(&p("/revenue"), read(&REVENUE))
        .route(&p("/revenue/recheck"), write(&RECHECK_REVENUE))
        .route(
            &p("/corrections"),
            read(&CORRECTIONS).merge(write(&CORRECTION_REQUEST)),
        )
        .route(
            &p("/corrections/{id}/decision"),
            write(&CORRECTION_DECISION),
        )
        .route(&p("/corrections/{id}/execute"), write(&CORRECTION_EXECUTE))
        .route(&p("/deposits/{id}/screening"), write(&DEPOSIT_SCREENING))
        .route(&p("/deposits/{id}/review"), write(&DEPOSIT_REVIEW))
        .route(&p("/withdrawals/reviews"), read(&WITHDRAWAL_REVIEWS))
        .route(
            &p("/withdrawals/{id}/resolutions"),
            write(&WITHDRAWAL_RESOLUTION),
        )
        .route(
            &p("/withdrawal-resolutions/{id}/decision"),
            write(&WITHDRAWAL_RESOLUTION_DECISION),
        )
        .route(&p("/withdrawals/{id}/rechecks"), write(&WITHDRAWAL_RECHECK))
        .route(
            &p("/payment-orders/{id}/resolutions"),
            write(&PAYMENT_RESOLUTION),
        )
        .route(&p("/payment-indicators"), read(&PAYMENT_INDICATORS))
        .route(
            &p("/payment-orders/{id}/investigation"),
            read(&PAYMENT_INVESTIGATION),
        )
        .route(&p("/payment-orders/{id}/rechecks"), write(&PAYMENT_RECHECK))
        .route(
            &p("/service-notices"),
            read(&SERVICE_NOTICES).merge(write(&SERVICE_NOTICE_PUBLISH)),
        )
        .route(&p("/service-notices/{id}/end"), write(&SERVICE_NOTICE_END))
        .route(
            &p("/payment-resolutions/{id}/decision"),
            write(&PAYMENT_RESOLUTION_DECISION),
        )
        .route(&p("/kyc/manual"), read(&MANUAL_QUEUE))
        .route(&p("/kyc/manual/{id}/evidence"), post(manual_evidence))
        .route(&p("/kyc/manual/{id}/decision"), write(&MANUAL_DECISION))
        .route(&p("/kyc"), read(&KYC_QUEUE))
        .route(&p("/kyc/{id}/decision"), write(&KYC_DECISION))
        .route(&p("/support"), read(&SUPPORT_QUEUE))
        .route(&p("/support/{id}"), read(&SUPPORT_CASE))
        .route(&p("/support/{id}/responses"), write(&SUPPORT_RESPOND))
        .route(&p("/reconciliation"), read(&RECONCILIATION))
        .route(&p("/reconciliation/runs/{id}"), read(&RECONCILIATION_RUN))
        .route(
            &p("/reconciliation/cases/{id}"),
            write(&RECONCILIATION_CASE),
        )
        .route(
            &p("/reconciliation/requests"),
            write(&RECONCILIATION_REQUEST),
        )
        .route(
            &p("/approvals"),
            read(&APPROVALS).merge(write(&APPROVAL_REQUEST)),
        )
        .route(&p("/approvals/{id}/cancel"), write(&APPROVAL_CANCEL))
        .route(&p("/approvals/{id}/decision"), post(decide_approval))
        .route(&p("/providers"), read(&PROVIDERS))
        .route(&p("/jobs/{id}/requeue"), write(&JOB_REQUEUE))
        .route(&p("/deposits/recoveries"), write(&DEPOSIT_RECOVERY))
        .route(&p("/webhooks/{id}/evidence"), read(&WEBHOOK_EVIDENCE))
        .route(
            &p("/webhooks/{id}/evidence/open"),
            post(open_webhook_evidence),
        )
        .route(
            &p("/webhooks/{id}/evidence/hold"),
            write(&WEBHOOK_EVIDENCE_HOLD),
        )
        .route(
            &p("/webhooks/{id}/evidence/release"),
            write(&WEBHOOK_EVIDENCE_RELEASE),
        )
        .route(
            &p("/webhooks/{id}/evidence/delete"),
            write(&WEBHOOK_EVIDENCE_DELETE),
        )
        .route(
            &p("/webhook-evidence/retention"),
            write(&WEBHOOK_EVIDENCE_RETENTION),
        )
        .route(
            &p("/deposits/history/recheck"),
            write(&DEPOSIT_HISTORY_RECHECK),
        )
        .route(&p("/notifications/emails"), read(&EMAILS))
        .route(&p("/inbox"), read(&ADMIN_NOTIFICATIONS))
        .route(&p("/inbox/summary"), read(&ADMIN_NOTIFICATION_SUMMARY))
        .route(&p("/inbox/read-all"), write(&ADMIN_NOTIFICATIONS_READ_ALL))
        .route(&p("/inbox/{id}/read"), write(&ADMIN_NOTIFICATION_READ))
        .route(&p("/reports/{id}"), read(&ALERT_REPORT))
        .route(
            &p("/alert-settings"),
            read(&ALERT_SETTINGS).merge(write(&ALERT_SETTINGS_UPDATE)),
        )
        .route(&p("/alert-settings/recipients"), write(&ALERT_RECIPIENT))
        .route(&p("/alert-settings/mine"), write(&ALERT_PREFERENCES))
        .route(&p("/audit"), read(&AUDIT))
        .route(&p("/administrators"), read(&ADMINISTRATORS))
        .route(&p("/administrators/{id}"), read(&ADMINISTRATOR))
        .route(
            &p("/administrators/{id}/suspend"),
            write(&ADMINISTRATOR_SUSPEND),
        )
        .route(
            &p("/administrators/{id}/sessions/end"),
            write(&ADMINISTRATOR_END_SESSIONS),
        )
        .route(
            &p("/administrators/{id}/roles/remove"),
            write(&ADMINISTRATOR_REMOVE_ROLE),
        )
        .route(&p("/emergency"), read(&SUSPENSIONS).merge(write(&SUSPEND)))
        .route(
            &p("/risk-cases"),
            read(&RISK_CASES).merge(write(&RISK_OPEN)),
        )
        .route(&p("/risk-cases/{id}"), read(&RISK_CASE))
        .route(&p("/risk-cases/{id}/status"), write(&RISK_TRANSITION))
        .route(&p("/risk-cases/{id}/assignment"), write(&RISK_ASSIGN))
        .route(&p("/risk-cases/{id}/notes"), write(&RISK_NOTE))
        .route(&p("/risk-cases/{id}/evidence"), write(&RISK_EVIDENCE))
        .route(
            &p("/access-reviews"),
            read(&ACCESS_REVIEWS).merge(write(&ACCESS_PREPARE)),
        )
        .route(&p("/access-reviews/decisions"), write(&ACCESS_DECIDE))
        .route(&p("/access-reviews/interval"), write(&ACCESS_INTERVAL))
        .with_state(api)
}

/// Query-string fields; a repeated name is ambiguous and refused.
fn query_fields(query: Option<&str>) -> Option<Map<String, Value>> {
    let mut fields = Map::new();
    for pair in query.unwrap_or("").split('&').filter(|p| !p.is_empty()) {
        let (name, value) = pair.split_once('=').unwrap_or((pair, ""));
        let decode = |s: &str| {
            percent_decode_str(&s.replace('+', " "))
                .decode_utf8()
                .ok()
                .map(|c| c.into_owned())
        };
        let (name, value) = (decode(name)?, decode(value)?);
        if value.is_empty() {
            continue;
        }
        if fields.insert(name, Value::String(value)).is_some() {
            return None;
        }
    }
    Some(fields)
}

async fn body_fields(req: Request, endpoint: &Endpoint) -> Option<Map<String, Value>> {
    if endpoint.params.is_empty() {
        return Some(Map::new());
    }
    let mut types = req.headers().get_all(header::CONTENT_TYPE).iter();
    let json = types
        .next()
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(';').next())
        .is_some_and(|v| v.trim().eq_ignore_ascii_case("application/json"));
    if !json || types.next().is_some() {
        return None;
    }
    let bytes = to_bytes(req.into_body(), MAX_BODY).await.ok()?;
    match serde_json::from_slice(&bytes) {
        Ok(Value::Object(fields)) => Some(fields),
        _ => None,
    }
}

fn convert(value: Option<&Value>, kind: Kind) -> Option<Arg> {
    let value = match value {
        None | Some(Value::Null) => {
            return Some(match kind {
                Text | Time => Arg::Text(None),
                Id => Arg::Uuid(None),
                Bool => Arg::Bool(None),
                Int => Arg::Int(None),
                BigInt => Arg::BigInt(None),
                Json => Arg::Json(None),
            });
        }
        Some(v) => v,
    };
    Some(match (kind, value) {
        (Text, Value::String(s)) if s.len() <= MAX_TEXT => Arg::Text(Some(s.clone())),
        (Time, Value::String(s)) if s.len() <= 40 => Arg::Text(Some(s.clone())),
        (Id, Value::String(s)) => Arg::Uuid(Some(Uuid::parse_str(s).ok()?)),
        (Bool, Value::Bool(b)) => Arg::Bool(Some(*b)),
        (Bool, Value::String(s)) => Arg::Bool(Some(match s.as_str() {
            "true" => true,
            "false" => false,
            _ => return None,
        })),
        (Int, Value::Number(n)) => Arg::Int(Some(i32::try_from(n.as_i64()?).ok()?)),
        (Int, Value::String(s)) => Arg::Int(Some(s.parse().ok()?)),
        (BigInt, Value::Number(n)) => Arg::BigInt(Some(n.as_i64()?)),
        (BigInt, Value::String(s)) => Arg::BigInt(Some(s.parse().ok()?)),
        (Json, v @ (Value::Object(_) | Value::Array(_))) => Arg::Json(Some(v.clone())),
        _ => return None,
    })
}

fn arguments(
    id: Option<&str>,
    fields: &Map<String, Value>,
    endpoint: &Endpoint,
) -> Option<Vec<Arg>> {
    if fields
        .keys()
        .any(|name| !endpoint.params.iter().any(|(known, _)| known == name))
    {
        return None;
    }
    let mut args = Vec::with_capacity(endpoint.params.len() + 1);
    if endpoint.id {
        args.push(Arg::Uuid(Some(Uuid::parse_str(id?).ok()?)));
    }
    for (name, kind) in endpoint.params {
        args.push(convert(fields.get(*name), *kind)?);
    }
    Some(args)
}

async fn manual_evidence(
    State(api): State<Api>,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> Response {
    let Ok(id) = Uuid::parse_str(&id) else {
        return invalid_request();
    };
    let Some(digest) = request_digest(&headers) else {
        return unauthenticated();
    };
    let Ok(path) = std::env::var("DEYPAY_KYC_EVIDENCE_KEYS_FILE") else {
        return unavailable();
    };
    let Ok(keys) = std::fs::read_to_string(path).map(zeroize::Zeroizing::new) else {
        return unavailable();
    };
    let record = match call(
        api.pool(),
        &digest,
        false,
        "SELECT admin.manual_kyc_evidence($1)",
        vec![Arg::Uuid(Some(id))],
    )
    .await
    {
        Ok(packet) => packet,
        Err(e) => return failure(&e),
    };
    let Some(data) = crate::compliance::manual::open_evidence(&record, &keys) else {
        return unavailable();
    };
    let mut response = respond(data);
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        header::HeaderValue::from_static("private, no-store"),
    );
    response.headers_mut().insert(
        header::X_CONTENT_TYPE_OPTIONS,
        header::HeaderValue::from_static("nosniff"),
    );
    response
}

/// DEC-061: opens one webhook's sealed evidence with this process's key set
/// and environment. The database audits the request before returning the
/// sealed record. Integrity is checked on the full plaintext; the response
/// carries only the redacted JSON view (personal and secret fields masked, a
/// non-JSON body withheld) and is never cached.
async fn open_webhook_evidence(
    State(api): State<Api>,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> Response {
    use deypay_finops::webhooks::evidence::{EvidenceKeyring, redacted_view};
    let Ok(id) = Uuid::parse_str(&id) else {
        return invalid_request();
    };
    let Some(digest) = request_digest(&headers) else {
        return unauthenticated();
    };
    let Ok(Some(keys)) = EvidenceKeyring::from_env() else {
        return unavailable();
    };
    let record = match call(
        api.pool(),
        &digest,
        false,
        "SELECT admin.open_webhook_evidence($1)",
        vec![Arg::Uuid(Some(id))],
    )
    .await
    {
        Ok(record) => record,
        Err(e) => return failure(&e),
    };
    let text = |name: &str| record.get(name).and_then(Value::as_str).unwrap_or("");
    let mut payload_sha256 = [0u8; 32];
    let sealed = hex::decode(text("sealed")).ok();
    let opened = match (
        hex::decode_to_slice(text("payload_sha256"), &mut payload_sha256),
        sealed,
    ) {
        (Ok(()), Some(sealed)) => keys.open(
            text("key_version"),
            text("key_reference"),
            text("provider"),
            &payload_sha256,
            &sealed,
        ),
        _ => None,
    };
    let Some(plain) = opened else {
        // Wrong or missing key version, or an altered record: never guessed at.
        tracing::error!(webhook = %id, "Webhook evidence could not be opened or failed its integrity check");
        return deypay_shared::errors::error(
            StatusCode::UNPROCESSABLE_ENTITY,
            "EVIDENCE_UNREADABLE",
            "This evidence cannot be opened with the installed keys or failed its integrity check.",
            json!({}),
        );
    };
    let (body, redacted_fields, body_status) = match redacted_view(&plain) {
        Some((body, count)) => (body, count, "REDACTED_VIEW"),
        None => (Value::Null, 0, "WITHHELD_NOT_JSON"),
    };
    drop(plain);
    let mut response = respond(json!({
        "webhook_id": id.to_string(),
        "provider": text("provider"),
        "event_type": text("event_type"),
        "received_at": record.get("received_at"),
        "key_version": text("key_version"),
        "payload_sha256": text("payload_sha256"),
        "byte_length": record.get("byte_length"),
        "integrity": "VERIFIED",
        "body_status": body_status,
        "redacted_fields": redacted_fields,
        "body": body,
    }));
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        header::HeaderValue::from_static("private, no-store"),
    );
    response.headers_mut().insert(
        header::X_CONTENT_TYPE_OPTIONS,
        header::HeaderValue::from_static("nosniff"),
    );
    response
}

fn respond(value: Value) -> Response {
    match value {
        v @ (Value::Object(_) | Value::Array(_)) => json_response(StatusCode::OK, v),
        v => json_response(StatusCode::OK, json!({ "result": v })),
    }
}

async fn run(
    api: &AdminAuth,
    headers: &HeaderMap,
    id: Option<&str>,
    fields: Map<String, Value>,
    endpoint: &Endpoint,
) -> Response {
    let Some(digest) = request_digest(headers) else {
        return unauthenticated();
    };
    let Some(args) = arguments(id, &fields, endpoint) else {
        return invalid_request();
    };
    match call(api.pool(), &digest, false, endpoint.sql, args).await {
        Ok(value) => respond(value),
        Err(e) => failure(&e),
    }
}

/// Decides a dual-control request. A fresh one-time invitation token is
/// prepared with every decision; PostgreSQL stores only its digest and only
/// for ADMIN_PROVISION or ADMIN_RESET, and the link is shown to the approver
/// once, to hand to the administrator through a separate channel.
async fn decide_approval(State(api): State<Api>, Path(id): Path<String>, req: Request) -> Response {
    let headers = req.headers().clone();
    let Some(digest) = request_digest(&headers) else {
        return unauthenticated();
    };
    let Ok(id) = Uuid::parse_str(&id) else {
        return invalid_request();
    };
    const DECISION: Endpoint = Endpoint {
        sql: "",
        id: false,
        params: &[("approve", Bool), ("reason", Text)],
    };
    let Some(fields) = body_fields(req, &DECISION).await else {
        return invalid_request();
    };
    let Some(mut args) = arguments(None, &fields, &DECISION) else {
        return invalid_request();
    };
    let Ok(invitation) = SessionToken::generate() else {
        return unavailable();
    };
    args.insert(0, Arg::Uuid(Some(id)));
    args.push(Arg::Bytes(Some(token_digest(&invitation).to_vec())));
    match call(
        api.pool(),
        &digest,
        false,
        "SELECT admin.decide_approval($1, $2, $3, $4)",
        args,
    )
    .await
    {
        Ok(Value::Object(mut result)) => {
            if result.get("invitation") == Some(&Value::Bool(true)) {
                result.insert(
                    "invitation_link".into(),
                    Value::String(api.invitation_link(&invitation)),
                );
            }
            json_response(StatusCode::OK, Value::Object(result))
        }
        Ok(other) => respond(other),
        Err(e) => failure(&e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn query_fields_refuse_repetition_and_decode_values() {
        let fields = query_fields(Some("q=ada+lovelace&status=ACTIVE&empty=")).unwrap();
        assert_eq!(fields["q"], "ada lovelace");
        assert!(!fields.contains_key("empty"));
        assert!(query_fields(Some("q=a&q=b")).is_none());
        assert!(query_fields(None).unwrap().is_empty());
    }

    #[test]
    fn arguments_follow_the_declared_shape_only() {
        let mut fields = Map::new();
        fields.insert("limit".into(), json!("20"));
        assert_eq!(arguments(None, &fields, &CUSTOMERS).unwrap().len(), 5);
        fields.insert(
            "operator_id".into(),
            json!("00000000-0000-0000-0000-000000000000"),
        );
        assert!(
            arguments(None, &fields, &CUSTOMERS).is_none(),
            "an operator is never accepted from the request"
        );
        let mut decision = Map::new();
        decision.insert("approve".into(), json!("yes"));
        assert!(
            arguments(
                Some(&Uuid::nil().to_string()),
                &decision,
                &CORRECTION_DECISION
            )
            .is_none()
        );
        decision.insert("approve".into(), json!(true));
        assert!(arguments(Some("not-a-uuid"), &decision, &CORRECTION_DECISION).is_none());
        assert_eq!(
            arguments(
                Some(&Uuid::nil().to_string()),
                &decision,
                &CORRECTION_DECISION
            )
            .unwrap()
            .len(),
            3
        );
        let mut lines = Map::new();
        lines.insert("lines".into(), json!("not structured"));
        assert!(arguments(None, &lines, &CORRECTION_REQUEST).is_none());
    }
}
