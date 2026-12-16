//! Transactional email templates for customer notifications (Batch 4).
//!
//! The delivery worker (Batch 3, Brevo) claims rows with
//! `withdrawals.claim_notification_emails`, renders each with [`render`] and
//! reports the outcome with `withdrawals.finish_notification_email`. This
//! module only turns a stored `template_id` and `template_data` into a
//! subject, an HTML body and a plain-text body. It sends nothing and reaches no
//! network. Every value from `template_data` is escaped; links are only ever
//! the configured application origin joined with an `/app/...` path.
use serde_json::Value;

pub mod admin;

/// The environment setting that names the customer application's origin,
/// for example `https://deypay.app`. It is never compiled in.
pub const APP_BASE_URL: &str = "NOTIFICATION_APP_BASE_URL";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Email {
    pub subject: String,
    pub html: String,
    pub text: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TemplateError {
    UnknownTemplate,
    InvalidData,
    InvalidBaseUrl,
}

/// The validated application origin, without a trailing slash.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppOrigin(String);

impl AppOrigin {
    /// Accepts `https://host[:port]` with an optional trailing `/`. Plain
    /// `http` is accepted only for loopback hosts when `local` is true.
    pub fn parse(value: &str, local: bool) -> Result<Self, TemplateError> {
        let value = value.trim().trim_end_matches('/');
        let (scheme, rest) = value
            .split_once("://")
            .ok_or(TemplateError::InvalidBaseUrl)?;
        let host = rest.split(':').next().unwrap_or("");
        let port_ok = match rest.split_once(':') {
            None => true,
            Some((_, port)) => {
                !port.is_empty() && port.len() <= 5 && port.bytes().all(|b| b.is_ascii_digit())
            }
        };
        let host_ok = !host.is_empty()
            && host.len() <= 253
            && host
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'-'))
            && !host.starts_with(['.', '-'])
            && !host.ends_with(['.', '-']);
        let loopback = matches!(host, "localhost" | "127.0.0.1");
        let scheme_ok = scheme == "https" || (local && loopback && scheme == "http");
        if !(host_ok && port_ok && scheme_ok) {
            return Err(TemplateError::InvalidBaseUrl);
        }
        Ok(Self(value.to_owned()))
    }

    pub fn from_env(local: bool) -> Result<Self, TemplateError> {
        Self::parse(
            &std::env::var(APP_BASE_URL).map_err(|_| TemplateError::InvalidBaseUrl)?,
            local,
        )
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// The absolute link for a stored `/app/...` path; anything else falls
    /// back to the activity page.
    fn link(&self, path: Option<&str>) -> String {
        let path = path
            .filter(|p| {
                p.starts_with("/app/")
                    && p.len() <= 205
                    && p.bytes().all(|b| {
                        b.is_ascii_lowercase()
                            || b.is_ascii_digit()
                            || matches!(b, b'/' | b'_' | b'-')
                    })
            })
            .unwrap_or("/app/activity");
        format!("{}{path}", self.0)
    }
}

struct Palette {
    accent: &'static str,
    soft: &'static str,
    label: &'static str,
}

fn palette(tone: &str) -> Palette {
    match tone {
        "positive" => Palette {
            accent: "#13734c",
            soft: "#e2f3ea",
            label: "Completed",
        },
        "caution" => Palette {
            accent: "#8f5a0b",
            soft: "#fbefd9",
            label: "Update",
        },
        "danger" => Palette {
            accent: "#b1213a",
            soft: "#fbe5e9",
            label: "Needs attention",
        },
        _ => Palette {
            accent: "#5a29ee",
            soft: "#f5f2ff",
            label: "Update",
        },
    }
}

/// Escapes text for HTML element content and double-quoted attributes.
pub fn escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            c if c.is_control() && c != '\n' => {}
            c => out.push(c),
        }
    }
    out
}

/// Keeps plain-text and subject values on one line with no control characters.
fn plain(value: &str) -> String {
    value
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect::<String>()
        .trim()
        .to_owned()
}

fn field<'a>(data: &'a Value, name: &str) -> Option<&'a str> {
    data.get(name)
        .and_then(Value::as_str)
        .filter(|v| !v.trim().is_empty())
}

/// Renders one stored notification email.
pub fn render(template_id: &str, data: &Value, origin: &AppOrigin) -> Result<Email, TemplateError> {
    let (eyebrow, closing) = match template_id {
        "transaction_success" => (
            "Transaction",
            "You are receiving this because it concerns a transaction on your DeyPay account.",
        ),
        "transaction_update" => (
            "Transaction update",
            "You are receiving this because it concerns a transaction on your DeyPay account.",
        ),
        "refund" => (
            "Refund",
            "You are receiving this because it concerns a refund on your DeyPay account.",
        ),
        "support" => (
            "Support",
            "You are receiving this because you opened a support case with DeyPay.",
        ),
        "security" => (
            "Security",
            "You are receiving this because it concerns the security of your DeyPay account. If you did not do this, change your password and contact support.",
        ),
        "account" => (
            "Account",
            "You are receiving this because it concerns your DeyPay account and identity verification.",
        ),
        _ => return Err(TemplateError::UnknownTemplate),
    };
    if !data.is_object() {
        return Err(TemplateError::InvalidData);
    }
    let title = field(data, "title").ok_or(TemplateError::InvalidData)?;
    let summary = field(data, "summary").unwrap_or("");
    let tone = field(data, "tone").unwrap_or("neutral");
    let colours = palette(tone);
    let details = data
        .get("include_details")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let amount = match (field(data, "amount"), field(data, "asset")) {
        (Some(amount), Some(asset)) if details => Some(format!("{amount} {asset}")),
        _ => None,
    };
    let mut rows: Vec<(String, String)> = Vec::new();
    if details && let Some(list) = data.get("rows").and_then(Value::as_array) {
        for row in list.iter().take(12) {
            if let Some([label, value]) = row.as_array().map(Vec::as_slice)
                && let (Some(label), Some(value)) = (label.as_str(), value.as_str())
            {
                rows.push((plain(label), plain(value)));
            }
        }
    }
    if let Some(reference) = field(data, "reference") {
        rows.push(("Reference".to_owned(), plain(reference)));
    }
    let link = origin.link(field(data, "action_path"));
    let subject = format!("{} · DeyPay", plain(title));

    let mut text = format!("{}\n\n", plain(title));
    if !summary.is_empty() {
        text.push_str(&format!("{}\n\n", plain(summary)));
    }
    if let Some(amount) = &amount {
        text.push_str(&format!("Amount: {amount}\n"));
    }
    for (label, value) in &rows {
        text.push_str(&format!("{label}: {value}\n"));
    }
    text.push_str(&format!(
        "\nView in DeyPay: {link}\n\n{closing}\nDeyPay will never ask for your password, PIN or verification codes by email.\n"
    ));

    let amount_html = amount
        .map(|a| {
            format!(
                r#"<tr><td style="padding:4px 32px 8px;font-size:28px;line-height:36px;font-weight:600;color:#121019;letter-spacing:-0.01em">{}</td></tr>"#,
                escape(&a)
            )
        })
        .unwrap_or_default();
    let rows_html = if rows.is_empty() {
        String::new()
    } else {
        let cells: String = rows
            .iter()
            .map(|(label, value)| {
                format!(
                    r#"<tr><td style="padding:10px 0;border-top:1px solid #efebe3;font-size:14px;color:#625d6c;width:40%;vertical-align:top">{}</td><td style="padding:10px 0;border-top:1px solid #efebe3;font-size:14px;color:#121019;text-align:right;word-break:break-all">{}</td></tr>"#,
                    escape(label),
                    escape(value)
                )
            })
            .collect();
        format!(
            r#"<tr><td style="padding:8px 32px 8px"><table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="border-collapse:collapse">{cells}</table></td></tr>"#
        )
    };
    let html = format!(
        r#"<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light"><title>{title}</title></head>
<body style="margin:0;padding:0;background:#f6f4ef;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;-webkit-text-size-adjust:100%">
<div style="display:none;max-height:0;overflow:hidden">{preheader}</div>
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background:#f6f4ef"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width:560px">
<tr><td style="padding:0 8px 16px;font-size:18px;font-weight:700;color:#231061;letter-spacing:-0.02em">DeyPay</td></tr>
<tr><td style="background:#ffffff;border-radius:20px;border:1px solid #e5e0d6">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0">
<tr><td style="padding:28px 32px 4px"><span style="display:inline-block;padding:4px 10px;border-radius:999px;background:{soft};color:{accent};font-size:12px;font-weight:600">{eyebrow} · {label}</span></td></tr>
<tr><td style="padding:12px 32px 4px;font-size:20px;line-height:28px;font-weight:600;color:#121019">{title}</td></tr>
<tr><td style="padding:4px 32px 12px;font-size:15px;line-height:22px;color:#423d4d">{summary}</td></tr>
{amount_html}{rows_html}
<tr><td style="padding:16px 32px 28px"><a href="{link}" style="display:inline-block;padding:12px 22px;border-radius:12px;background:#5a29ee;color:#ffffff;font-size:15px;font-weight:600;text-decoration:none">View in DeyPay</a></td></tr>
</table></td></tr>
<tr><td style="padding:16px 8px 0;font-size:12px;line-height:18px;color:#8a8593">{closing} DeyPay will never ask for your password, PIN or verification codes by email.</td></tr>
</table></td></tr></table></body></html>"#,
        title = escape(&plain(title)),
        preheader = escape(&plain(summary)),
        soft = colours.soft,
        accent = colours.accent,
        label = colours.label,
        eyebrow = eyebrow,
        summary = escape(&plain(summary)),
        link = escape(&link),
        closing = closing,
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
        AppOrigin::parse("https://deypay.app/", false).unwrap()
    }

    #[test]
    fn origins_are_https_hosts_only() {
        assert_eq!(origin().as_str(), "https://deypay.app");
        assert!(AppOrigin::parse("http://localhost:3000", true).is_ok());
        for bad in [
            "http://deypay.app",
            "http://localhost:3000",
            "https://deypay.app/path",
            "https://user@deypay.app",
            "javascript:alert(1)",
            "https://",
            "https://deypay.app:x",
        ] {
            assert!(AppOrigin::parse(bad, false).is_err(), "{bad}");
        }
    }

    #[test]
    fn values_are_escaped_and_links_stay_on_the_app() {
        let email = render(
            "transaction_success",
            &json!({
                "title": "<script>x</script>",
                "summary": "a \"quote\" & more",
                "amount": "10.00", "asset": "USDC",
                "rows": [["To", "<b>bob</b>"]],
                "reference": "TX-1",
                "action_path": "https://evil.example/app",
                "tone": "positive",
                "include_details": true
            }),
            &origin(),
        )
        .unwrap();
        assert!(!email.html.contains("<script>"));
        assert!(email.html.contains("&lt;script&gt;"));
        assert!(email.html.contains("&lt;b&gt;bob&lt;/b&gt;"));
        assert!(email.html.contains("https://deypay.app/app/activity"));
        assert!(!email.html.contains("evil.example"));
        assert!(email.text.contains("Amount: 10.00 USDC"));
        assert!(email.subject.ends_with("· DeyPay"));
    }

    #[test]
    fn details_follow_the_receipts_preference() {
        let data = json!({
            "title": "Payment sent", "amount": "10.00", "asset": "USDC",
            "rows": [["To", "bob"]], "action_path": "/app/withdrawals/abc", "include_details": false
        });
        let email = render("transaction_success", &data, &origin()).unwrap();
        assert!(!email.text.contains("10.00"));
        assert!(!email.html.contains("bob"));
        assert!(
            email
                .text
                .contains("https://deypay.app/app/withdrawals/abc")
        );
    }

    #[test]
    fn security_and_account_templates_render_without_secrets() {
        let data = json!({"title": "New sign-in to your account", "summary": "Signed in on Chrome on Windows.",
            "tone": "neutral", "include_details": true, "action_path": "/app/security",
            "rows": [["Time", "10 Dec 2026, 09:00 UTC"], ["Device", "Chrome on Windows"]]});
        let email = render("security", &data, &origin()).unwrap();
        assert_eq!(email.subject, "New sign-in to your account · DeyPay");
        assert!(email.text.contains("https://deypay.app/app/security"));
        assert!(email.text.contains("Device: Chrome on Windows"));
        assert!(email.html.contains("Security · Update"));
        let account = render("account", &json!({"title": "Identity verified"}), &origin()).unwrap();
        assert!(account.text.contains("https://deypay.app/app/activity"));
    }

    #[test]
    fn unknown_templates_and_missing_titles_are_refused() {
        assert_eq!(
            render("marketing", &json!({"title": "x"}), &origin()),
            Err(TemplateError::UnknownTemplate)
        );
        assert_eq!(
            render("refund", &json!({}), &origin()),
            Err(TemplateError::InvalidData)
        );
    }
}
