use crate::sessions::postgres::SessionToken;
use axum::http::{HeaderMap, HeaderValue, Method, Uri, header};

const COOKIE: &str = "__Host-deypay_session";
const COOKIE_ATTRIBUTES: &str = "Path=/; Secure; HttpOnly; SameSite=Lax";

/// Exact HTTPS origin supplied by trusted deployment configuration. Request
/// Host, Forwarded and customer-supplied identity headers are never used.
pub struct BrowserOrigin(HeaderValue);

impl BrowserOrigin {
    pub fn parse(value: &str) -> Option<Self> {
        let uri: Uri = value.parse().ok()?;
        let authority = uri.authority()?;
        if uri.scheme_str() != Some("https")
            || authority.host().is_empty()
            || authority.as_str().contains('@')
            || value != format!("https://{authority}")
        {
            return None;
        }
        Some(Self(HeaderValue::from_str(value).ok()?))
    }

    pub fn permits(&self, method: &Method, headers: &HeaderMap) -> bool {
        if matches!(*method, Method::GET | Method::HEAD | Method::OPTIONS) {
            return true;
        }
        let mut origins = headers.get_all(header::ORIGIN).iter();
        origins.next() == Some(&self.0) && origins.next().is_none()
    }
}

/// Reject ambiguous cookies even when supplied in separate Cookie fields.
pub fn request_token(headers: &HeaderMap) -> Result<Option<SessionToken>, &'static str> {
    let mut token = None;
    for field in headers.get_all(header::COOKIE) {
        for item in field.to_str().map_err(|_| "Invalid session")?.split(';') {
            let item = item.trim();
            if item == COOKIE {
                return Err("Invalid session");
            }
            if let Some((COOKIE, value)) = item.split_once('=') {
                if token.is_some() {
                    return Err("Invalid session");
                }
                token = Some(SessionToken::from_cookie(value).ok_or("Invalid session")?);
            }
        }
    }
    Ok(token)
}

pub fn session_cookie(token: &SessionToken) -> HeaderValue {
    let mut value = HeaderValue::from_str(&format!(
        "{COOKIE}={}; {COOKIE_ATTRIBUTES}",
        token.cookie_value().as_str()
    ))
    .expect("session token uses lowercase hex");
    value.set_sensitive(true);
    value
}

/// A remembered session's cookie (DEC-040): the browser keeps it for
/// `max_age` seconds, bounded by the session's own absolute deadline, which
/// PostgreSQL enforces regardless of the cookie.
pub fn persistent_session_cookie(token: &SessionToken, max_age: i64) -> HeaderValue {
    let mut value = HeaderValue::from_str(&format!(
        "{COOKIE}={}; {COOKIE_ATTRIBUTES}; Max-Age={}",
        token.cookie_value().as_str(),
        max_age.clamp(1, 31_536_000)
    ))
    .expect("session token uses lowercase hex");
    value.set_sensitive(true);
    value
}

/// A coarse description of the browser for the customer's own session list,
/// such as "Chrome on Windows". It is self-reported by the browser, so it is
/// never used as security evidence and never names a version or build.
pub fn device_label(headers: &HeaderMap) -> Option<String> {
    let agent = headers.get(header::USER_AGENT)?.to_str().ok()?;
    let has = |needle: &str| agent.contains(needle);
    let browser = if has("Edg/") {
        "Edge"
    } else if has("OPR/") || has("Opera") {
        "Opera"
    } else if has("Firefox/") || has("FxiOS/") {
        "Firefox"
    } else if has("SamsungBrowser/") {
        "Samsung Internet"
    } else if has("Chrome/") || has("CriOS/") {
        "Chrome"
    } else if has("Safari/") {
        "Safari"
    } else {
        "Browser"
    };
    let system = if has("iPhone") || has("iPad") || has("iPod") {
        "iOS"
    } else if has("Android") {
        "Android"
    } else if has("Windows") {
        "Windows"
    } else if has("Mac OS X") || has("Macintosh") {
        "macOS"
    } else if has("CrOS") {
        "ChromeOS"
    } else if has("Linux") {
        "Linux"
    } else {
        return Some(browser.to_owned());
    };
    Some(format!("{browser} on {system}"))
}

pub fn expired_session_cookie() -> HeaderValue {
    let mut value = HeaderValue::from_str(&format!("{COOKIE}=; {COOKIE_ATTRIBUTES}; Max-Age=0"))
        .expect("static cookie attributes");
    value.set_sensitive(true);
    value
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn state_changes_require_one_exact_configured_origin() {
        let origin = BrowserOrigin::parse("https://app.example.test").unwrap();
        let mut headers = HeaderMap::new();
        assert!(origin.permits(&Method::GET, &headers));
        assert!(!origin.permits(&Method::POST, &headers));
        for invalid in [
            "null",
            "https://app.example.test.other",
            "https://other.test",
        ] {
            headers.insert(header::ORIGIN, HeaderValue::from_static(invalid));
            assert!(!origin.permits(&Method::POST, &headers));
        }
        headers.insert(
            header::ORIGIN,
            HeaderValue::from_static("https://app.example.test"),
        );
        assert!(origin.permits(&Method::PATCH, &headers));
        headers.append(
            header::ORIGIN,
            HeaderValue::from_static("https://app.example.test"),
        );
        assert!(!origin.permits(&Method::DELETE, &headers));
        for invalid in [
            "http://app.example.test",
            "https://user@app.example.test",
            "https://app.example.test/path",
        ] {
            assert!(BrowserOrigin::parse(invalid).is_none());
        }
    }

    #[test]
    fn device_labels_are_coarse_and_persistent_cookies_carry_a_bounded_lifetime() {
        let mut headers = HeaderMap::new();
        assert_eq!(device_label(&headers), None);
        for (agent, label) in [
            (
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
                "Chrome on Windows",
            ),
            (
                "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                "Safari on iOS",
            ),
            (
                "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36 EdgA/120 Edg/120",
                "Edge on Android",
            ),
            ("curl/8.0", "Browser"),
        ] {
            headers.insert(header::USER_AGENT, HeaderValue::from_static(agent));
            assert_eq!(device_label(&headers).as_deref(), Some(label));
        }
        let token = SessionToken::generate().unwrap();
        let cookie = persistent_session_cookie(&token, 2_592_000);
        assert!(cookie.is_sensitive());
        assert!(cookie.to_str().unwrap().ends_with("; Max-Age=2592000"));
        assert!(
            persistent_session_cookie(&token, 0)
                .to_str()
                .unwrap()
                .ends_with("; Max-Age=1")
        );
    }

    #[test]
    fn only_one_well_formed_host_cookie_is_accepted() {
        let token = SessionToken::generate().unwrap();
        let set_cookie = session_cookie(&token);
        assert!(set_cookie.is_sensitive());
        let (pair, attrs) = set_cookie.to_str().unwrap().split_once("; ").unwrap();
        assert_eq!(attrs, "Path=/; Secure; HttpOnly; SameSite=Lax");
        let mut headers = HeaderMap::new();
        assert!(request_token(&headers).unwrap().is_none());
        headers.append(header::COOKIE, HeaderValue::from_str(pair).unwrap());
        assert!(request_token(&headers).unwrap().unwrap().digest() == token.digest());
        headers.append(header::COOKIE, HeaderValue::from_str(pair).unwrap());
        assert!(request_token(&headers).is_err());
        headers.insert(
            header::COOKIE,
            HeaderValue::from_static("__Host-deypay_session=bad"),
        );
        assert!(request_token(&headers).is_err());
    }
}
