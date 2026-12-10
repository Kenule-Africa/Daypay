//! RFC 6238 time-based one-time passwords for administrators (DEC-045).
//!
//! Code generation is delegated to `totp-rs`. This module chooses the
//! parameters (HMAC-SHA1, six digits, 30-second steps, one step of tolerated
//! clock drift either side), reports *which* step matched so PostgreSQL can
//! refuse a replayed or older code, and renders the enrollment URI and QR
//! code without any network service.
use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};
use totp_rs::{Algorithm, TOTP};
use zeroize::Zeroizing;

pub const STEP_SECONDS: u64 = 30;
pub const DIGITS: usize = 6;
/// 160-bit secrets, the RFC 4226 recommendation and what authenticator apps expect.
pub const SECRET_BYTES: usize = 20;

pub fn new_secret() -> Result<Zeroizing<Vec<u8>>, &'static str> {
    let mut secret = Zeroizing::new(vec![0u8; SECRET_BYTES]);
    getrandom::getrandom(secret.as_mut_slice()).map_err(|_| "Randomness unavailable")?;
    Ok(secret)
}

fn generator(secret: &[u8]) -> Option<TOTP> {
    TOTP::new(Algorithm::SHA1, DIGITS, 0, STEP_SECONDS, secret.to_vec()).ok()
}

fn equal(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// A well-formed code is exactly six ASCII digits; spaces a person typed
/// between groups are removed first.
pub fn normalize(code: &str) -> Option<Zeroizing<String>> {
    let digits: String = code.chars().filter(|c| *c != ' ').collect();
    let digits = Zeroizing::new(digits);
    (digits.len() == DIGITS && digits.bytes().all(|b| b.is_ascii_digit())).then_some(digits)
}

/// The time step the code belongs to, if it is valid at `now` within one step
/// of drift. Every candidate is compared, in constant time, so timing does
/// not reveal which step matched. PostgreSQL accepts the step only if it is
/// later than the last step accepted for the factor.
pub fn matching_step(secret: &[u8], code: &str, now: u64) -> Option<i64> {
    let code = normalize(code)?;
    let totp = generator(secret)?;
    let current = now / STEP_SECONDS;
    let mut found = None;
    for step in [current.saturating_sub(1), current, current + 1] {
        let expected = Zeroizing::new(totp.generate(step * STEP_SECONDS));
        if equal(expected.as_bytes(), code.as_bytes()) {
            found = Some(step as i64);
        }
    }
    found
}

pub fn base32(secret: &[u8]) -> Option<Zeroizing<String>> {
    generator(secret).map(|t| Zeroizing::new(t.get_secret_base32()))
}

const LABEL: &AsciiSet = &NON_ALPHANUMERIC.remove(b'-').remove(b'.').remove(b'_');

/// The `otpauth://` provisioning URI understood by authenticator apps.
pub fn provisioning_uri(issuer: &str, account: &str, secret: &[u8]) -> Option<Zeroizing<String>> {
    let encoded = base32(secret)?;
    let issuer = utf8_percent_encode(issuer, LABEL).to_string();
    let account = utf8_percent_encode(account, LABEL).to_string();
    Some(Zeroizing::new(format!(
        "otpauth://totp/{issuer}:{account}?secret={}&issuer={issuer}&algorithm=SHA1&digits={DIGITS}&period={STEP_SECONDS}",
        encoded.as_str()
    )))
}

/// A self-contained SVG QR code (black modules on white with a four-module
/// quiet zone), returned to the enrolling browser only and never stored.
pub fn qr_svg(text: &str) -> Option<Zeroizing<String>> {
    use qrcodegen::{QrCode, QrCodeEcc};
    let code = QrCode::encode_text(text, QrCodeEcc::Medium).ok()?;
    let border = 4;
    let size = code.size();
    let dimension = size + border * 2;
    let mut path = String::new();
    for y in 0..size {
        for x in 0..size {
            if code.get_module(x, y) {
                path.push_str(&format!("M{},{}h1v1h-1z", x + border, y + border));
            }
        }
    }
    Some(Zeroizing::new(format!(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {dimension} {dimension}\" shape-rendering=\"crispEdges\"><rect width=\"100%\" height=\"100%\" fill=\"#ffffff\"/><path d=\"{path}\" fill=\"#000000\"/></svg>"
    )))
}

#[cfg(test)]
mod tests {
    use super::*;

    // RFC 6238 Appendix B, SHA-1 seed "12345678901234567890", truncated to six digits.
    const SEED: &[u8] = b"12345678901234567890";

    #[test]
    fn rfc_6238_vectors_match_and_report_their_step() {
        for (time, code) in [
            (59u64, "287082"),
            (1_111_111_109, "081804"),
            (1_234_567_890, "005924"),
            (2_000_000_000, "279037"),
        ] {
            assert_eq!(matching_step(SEED, code, time), Some((time / 30) as i64));
        }
    }

    #[test]
    fn one_step_of_drift_is_tolerated_and_no_more() {
        let code = "081804"; // step 37037036
        let at = 1_111_111_109;
        assert!(matching_step(SEED, code, at + 30).is_some());
        assert!(matching_step(SEED, code, at - 30).is_some());
        assert!(matching_step(SEED, code, at + 90).is_none());
        assert!(matching_step(SEED, code, at - 90).is_none());
    }

    #[test]
    fn malformed_codes_are_refused() {
        for code in ["", "12345", "1234567", "12a456", "０８１８０４"] {
            assert!(matching_step(SEED, code, 1_111_111_109).is_none());
        }
        assert_eq!(
            matching_step(SEED, "081 804", 1_111_111_109),
            Some(37_037_036)
        );
        assert!(matching_step(b"short", "081804", 1_111_111_109).is_none());
    }

    #[test]
    fn enrollment_material_is_well_formed() {
        let secret = new_secret().unwrap();
        assert_eq!(secret.len(), SECRET_BYTES);
        let uri = provisioning_uri("DeyPay Admin", "ops@example.test", &secret).unwrap();
        assert!(uri.starts_with("otpauth://totp/DeyPay%20Admin:ops%40example.test?secret="));
        assert!(uri.ends_with("&issuer=DeyPay%20Admin&algorithm=SHA1&digits=6&period=30"));
        let svg = qr_svg(&uri).unwrap();
        assert!(svg.starts_with("<svg xmlns=\"http://www.w3.org/2000/svg\""));
        assert!(!svg.contains("<script"));
    }
}
