//! Administrative alert emails (DEC-060).
//!
//! The mailer claims rows with `withdrawals.claim_admin_emails` and renders
//! their stored `template_data` here: a subject, the category and priority,
//! a short description, the event time, a reference, the action required
//! and one button to the console page. The button is only a link: the page
//! needs the normal administrative session and nothing can be approved or
//! executed from an email. Every value is escaped; the link is only ever the
//! configured console origin joined with an `/admin/...` path.
use super::{AppOrigin, Email, TemplateError, escape, field, plain};
use serde_json::Value;

/// The environment setting naming the administrative console's origin, for
/// example `https://admin.deypay.app`. It is never compiled in.
pub const ADMIN_BASE_URL: &str = "NOTIFICATION_ADMIN_BASE_URL";

/// The absolute console link for a stored `/admin/...` path; anything else
/// falls back to the notification centre.
fn admin_link(origin: &AppOrigin, path: Option<&str>) -> String {
    let path = path
        .filter(|p| {
            (*p == "/admin" || p.starts_with("/admin/"))
                && p.len() <= 120
                && !p.contains("//")
                && !p.ends_with('/')
                && p.bytes().all(|b| {
                    b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'/' | b'-')
                })
        })
        .unwrap_or("/admin/inbox");
    format!("{}{path}", origin.as_str())
}

struct Look {
    accent: &'static str,
    soft: &'static str,
}

fn look(priority: &str) -> Look {
    match priority {
        "CRITICAL" => Look {
            accent: "#b1213a",
            soft: "#fbe5e9",
        },
        "ACTION" => Look {
            accent: "#8f5a0b",
            soft: "#fbefd9",
        },
        _ => Look {
            accent: "#5a29ee",
            soft: "#f5f2ff",
        },
    }
}

fn limited(value: &str, max: usize) -> String {
    let value = plain(value);
    if value.chars().count() <= max {
        value
    } else {
        value.chars().take(max).collect::<String>() + "…"
    }
}

/// Up to six sections of label/value rows (the weekly report, the daily summary).
fn sections(data: &Value) -> Vec<(String, Vec<(String, String)>)> {
    let Some(list) = data.get("sections").and_then(Value::as_array) else {
        return Vec::new();
    };
    list.iter()
        .take(6)
        .filter_map(|section| {
            let heading = limited(section.get("heading")?.as_str()?, 60);
            let rows = section
                .get("rows")?
                .as_array()?
                .iter()
                .take(20)
                .filter_map(|row| match row.as_array().map(Vec::as_slice) {
                    Some([label, value]) => {
                        Some((limited(label.as_str()?, 60), limited(value.as_str()?, 120)))
                    }
                    _ => None,
                })
                .collect::<Vec<_>>();
            (!rows.is_empty()).then_some((heading, rows))
        })
        .collect()
}

/// Renders one administrative alert email.
pub fn render_admin(data: &Value, origin: &AppOrigin) -> Result<Email, TemplateError> {
    if !data.is_object() {
        return Err(TemplateError::InvalidData);
    }
    let title = limited(field(data, "title").ok_or(TemplateError::InvalidData)?, 140);
    let subject = limited(
        field(data, "subject").ok_or(TemplateError::InvalidData)?,
        160,
    );
    if !subject.starts_with("[DeyPay Admin]") {
        return Err(TemplateError::InvalidData);
    }
    let priority = field(data, "priority").unwrap_or("INFO");
    let priority_label = limited(field(data, "priority_label").unwrap_or("Information"), 30);
    let category = limited(field(data, "category").unwrap_or("Operations"), 40);
    let body = limited(field(data, "body").unwrap_or(""), 600);
    let action = field(data, "action").map(|a| limited(a, 200));
    let button = limited(field(data, "button").unwrap_or("Open the console"), 40);
    let reference = field(data, "reference").map(|r| limited(r, 64));
    let occurred = field(data, "occurred_at").map(|r| limited(r, 60));
    let link = admin_link(origin, field(data, "link"));
    let colours = look(priority);
    let sections = sections(data);

    let mut text = format!("{title}\n{category} · {priority_label}\n\n");
    if !body.is_empty() {
        text.push_str(&format!("{body}\n\n"));
    }
    if let Some(action) = &action {
        text.push_str(&format!("Action required: {action}\n"));
    }
    if let Some(occurred) = &occurred {
        text.push_str(&format!("When: {occurred}\n"));
    }
    if let Some(reference) = &reference {
        text.push_str(&format!("Reference: {reference}\n"));
    }
    for (heading, rows) in &sections {
        text.push_str(&format!("\n{heading}\n"));
        for (label, value) in rows {
            text.push_str(&format!("  {label}: {value}\n"));
        }
    }
    text.push_str(&format!(
        "\n{button}: {link}\n\nSign in to the DeyPay console to act. Nothing can be approved from this email.\nYou receive this because of your administrative role. Manage email preferences under Alert settings.\n"
    ));

    let meta: String = [
        action.as_ref().map(|a| ("Action required", a.clone())),
        occurred.as_ref().map(|o| ("When", o.clone())),
        reference.as_ref().map(|r| ("Reference", r.clone())),
    ]
    .into_iter()
    .flatten()
    .map(|(label, value)| {
        format!(
            r#"<tr><td style="padding:10px 0;border-top:1px solid #efebe3;font-size:13px;color:#625d6c;width:34%;vertical-align:top">{}</td><td style="padding:10px 0;border-top:1px solid #efebe3;font-size:14px;color:#121019;text-align:right">{}</td></tr>"#,
            label,
            escape(&value)
        )
    })
    .collect();
    let sections_html: String = sections
        .iter()
        .map(|(heading, rows)| {
            let cells: String = rows
                .iter()
                .map(|(label, value)| {
                    format!(
                        r#"<tr><td style="padding:7px 0;border-top:1px solid #f1eee8;font-size:13px;color:#625d6c">{}</td><td style="padding:7px 0;border-top:1px solid #f1eee8;font-size:13px;color:#121019;text-align:right">{}</td></tr>"#,
                        escape(label),
                        escape(value)
                    )
                })
                .collect();
            format!(
                r#"<tr><td style="padding:14px 32px 4px;font-size:13px;font-weight:600;color:#231061;text-transform:uppercase;letter-spacing:0.06em">{}</td></tr><tr><td style="padding:0 32px 4px"><table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="border-collapse:collapse">{cells}</table></td></tr>"#,
                escape(heading)
            )
        })
        .collect();
    let html = format!(
        r#"<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light"><title>{title}</title></head>
<body style="margin:0;padding:0;background:#f6f4ef;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;-webkit-text-size-adjust:100%">
<div style="display:none;max-height:0;overflow:hidden">{preheader}</div>
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background:#f6f4ef"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width:600px">
<tr><td style="padding:0 8px 16px;font-size:18px;font-weight:700;color:#231061;letter-spacing:-0.02em">DeyPay <span style="font-weight:500;color:#8a8593">Admin</span></td></tr>
<tr><td style="background:#ffffff;border-radius:20px;border:1px solid #e5e0d6;border-top:4px solid {accent}">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0">
<tr><td style="padding:24px 32px 4px"><span style="display:inline-block;padding:4px 10px;border-radius:999px;background:{soft};color:{accent};font-size:12px;font-weight:600">{priority_label}</span> <span style="font-size:12px;color:#625d6c;padding-left:6px">{category}</span></td></tr>
<tr><td style="padding:12px 32px 4px;font-size:20px;line-height:28px;font-weight:600;color:#121019">{title}</td></tr>
<tr><td style="padding:4px 32px 12px;font-size:15px;line-height:22px;color:#423d4d">{body}</td></tr>
<tr><td style="padding:0 32px 4px"><table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="border-collapse:collapse">{meta}</table></td></tr>
{sections_html}
<tr><td style="padding:20px 32px 28px"><a href="{link}" style="display:inline-block;padding:13px 24px;border-radius:12px;background:#5a29ee;color:#ffffff;font-size:15px;font-weight:600;text-decoration:none">{button}</a></td></tr>
</table></td></tr>
<tr><td style="padding:16px 8px 0;font-size:12px;line-height:18px;color:#8a8593">Sign in to the DeyPay console to act; nothing can be approved from this email. You receive this because of your administrative role. Manage email preferences under Alert settings.</td></tr>
</table></td></tr></table></body></html>"#,
        title = escape(&title),
        preheader = escape(&body),
        accent = colours.accent,
        soft = colours.soft,
        priority_label = escape(&priority_label),
        category = escape(&category),
        body = escape(&body),
        link = escape(&link),
        button = escape(&button),
    );
    Ok(Email {
        subject,
        html,
        text,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn origin() -> AppOrigin {
        AppOrigin::parse("https://admin.deypay.app", false).unwrap()
    }

    fn kyc() -> Value {
        json!({
            "subject": "[DeyPay Admin] New KYC review required",
            "event": "OPENED",
            "title": "New KYC review required",
            "category": "Identity verification",
            "priority": "ACTION",
            "priority_label": "Action required",
            "body": "A customer's identity verification needs a manual review (name mismatch).",
            "action": "Review the verification request.",
            "button": "Review KYC",
            "reference": "1A2B3C4D",
            "link": "/admin/kyc",
            "occurred_at": "16 Dec 2026, 09:00 (Africa/Lagos)"
        })
    }

    #[test]
    fn an_action_email_has_every_required_part_and_one_console_button() {
        let email = render_admin(&kyc(), &origin()).unwrap();
        assert_eq!(email.subject, "[DeyPay Admin] New KYC review required");
        for part in [
            "Identity verification",
            "Action required",
            "Review the verification request.",
            "16 Dec 2026, 09:00 (Africa/Lagos)",
            "1A2B3C4D",
            "Review KYC",
            "https://admin.deypay.app/admin/kyc",
        ] {
            assert!(email.html.contains(&escape(part)), "{part}");
        }
        assert!(
            email
                .text
                .contains("Review KYC: https://admin.deypay.app/admin/kyc")
        );
        assert!(
            email
                .text
                .contains("Nothing can be approved from this email.")
        );
        assert_eq!(email.html.matches("<a href=").count(), 1);
    }

    #[test]
    fn links_stay_on_the_console_and_values_are_escaped() {
        let mut data = kyc();
        data["link"] = json!("https://evil.example/admin");
        data["title"] = json!("<img src=x onerror=alert(1)>");
        let email = render_admin(&data, &origin()).unwrap();
        assert!(email.html.contains("https://admin.deypay.app/admin/inbox"));
        assert!(!email.html.contains("evil.example"));
        assert!(!email.html.contains("<img"));
        for bad in [
            "/app/activity",
            "/admin/../app",
            "/admin//x",
            "/admin/kyc?x=1",
        ] {
            assert_eq!(
                admin_link(&origin(), Some(bad)),
                "https://admin.deypay.app/admin/inbox",
                "{bad}"
            );
        }
        assert_eq!(
            admin_link(
                &origin(),
                Some("/admin/support/0f8fad5b-d9cb-469f-a165-70867728950e")
            ),
            "https://admin.deypay.app/admin/support/0f8fad5b-d9cb-469f-a165-70867728950e"
        );
    }

    #[test]
    fn reports_render_their_sections_and_subjects_must_be_marked() {
        let mut data = kyc();
        data["sections"] = json!([
            {"heading": "Infrastructure", "rows": [["API availability", "UNKNOWN"], ["Database", "HEALTHY"]]},
            {"heading": "Empty", "rows": []},
            {"heading": "Bad", "rows": [[1, 2]]}
        ]);
        let email = render_admin(&data, &origin()).unwrap();
        assert!(email.html.contains("Infrastructure"));
        assert!(email.text.contains("  API availability: UNKNOWN"));
        assert!(!email.html.contains("Empty"));
        data["subject"] = json!("Something else");
        assert_eq!(
            render_admin(&data, &origin()),
            Err(TemplateError::InvalidData)
        );
        assert_eq!(
            render_admin(&json!({"subject": "[DeyPay Admin] x"}), &origin()),
            Err(TemplateError::InvalidData)
        );
    }
}
