//! Sealed identity evidence. Only the admin workload receives the opening keys.
use super::verification::{Api, respond_view, unavailable_response, view};
use crate::customers::routes::error;
use axum::{
    body::to_bytes,
    extract::{Request, State},
    http::StatusCode,
    response::Response,
};
use base64::{Engine, engine::general_purpose::STANDARD};
use crypto_box::{PublicKey, SecretKey, aead::OsRng};
use deypay_auth::authorization::browser::AuthenticatedCustomer;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::io::Cursor;
use tokio::sync::Semaphore;
use uuid::Uuid;
use zeroize::Zeroizing;

const PHOTO_LIMIT: usize = 768 * 1024;
static PROCESSING: Semaphore = Semaphore::const_new(2);

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Submission {
    legal_name: String,
    date_of_birth: String,
    residential_address: String,
    country: String,
    document_type: String,
    document: String,
    selfie: String,
}

fn valid_dob(date: &str, latest: &str) -> bool {
    let b = date.as_bytes();
    if b.len() != 10
        || latest.len() != 10
        || !b.iter().enumerate().all(|(i, c)| match i {
            4 | 7 => *c == b'-',
            _ => c.is_ascii_digit(),
        })
        || date > latest
    {
        return false;
    }
    let year: u32 = date[..4].parse().unwrap_or_default();
    let month: u32 = date[5..7].parse().unwrap_or_default();
    let day: u32 = date[8..].parse().unwrap_or_default();
    let max = match month {
        2 if year.is_multiple_of(400) || (year.is_multiple_of(4) && !year.is_multiple_of(100)) => {
            29
        }
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        _ => 0,
    };
    year > 0 && (1..=max).contains(&day)
}

fn photo(encoded: &str) -> Option<String> {
    if encoded.len() > PHOTO_LIMIT.div_ceil(3) * 4 {
        return None;
    }
    let bytes = Zeroizing::new(STANDARD.decode(encoded).ok()?);
    let decoder =
        image::ImageReader::with_format(Cursor::new(bytes.as_slice()), image::ImageFormat::Jpeg);
    let (w, h) = decoder.into_dimensions().ok()?;
    if w == 0 || h == 0 || u64::from(w) * u64::from(h) > 8_000_000 {
        return None;
    }
    let pixels = image::load_from_memory_with_format(&bytes, image::ImageFormat::Jpeg)
        .ok()?
        .into_rgb8();
    let mut clean = Zeroizing::new(Vec::new());
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut *clean, 88)
        .encode_image(&pixels)
        .ok()?;
    (clean.len() <= PHOTO_LIMIT).then(|| STANDARD.encode(clean.as_slice()))
}

/// Why a submission was refused: the one field to correct (DEC-057), or
/// `Unavailable` when the policy or sealing key is unusable (not the
/// customer's fault). The field names are the request's own.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Refusal {
    Field(&'static str),
    Unavailable,
}

fn seal(
    bytes: &[u8],
    policy: &Value,
    case: Uuid,
    customer: Uuid,
) -> Result<(Vec<u8>, String), Refusal> {
    let mut form: Submission =
        serde_json::from_slice(bytes).map_err(|_| Refusal::Field("request"))?;
    let valid_text = |s: &str, max: usize| {
        (2..=max).contains(&s.trim().chars().count()) && !s.chars().any(char::is_control)
    };
    let latest = policy["latest_birth_date"]
        .as_str()
        .ok_or(Refusal::Unavailable)?;
    let types = policy["document_types"]
        .as_array()
        .ok_or(Refusal::Unavailable)?;
    if !valid_text(&form.legal_name, 160) {
        return Err(Refusal::Field("legal_name"));
    }
    if !valid_dob(&form.date_of_birth, latest) {
        return Err(Refusal::Field("date_of_birth"));
    }
    if !valid_text(&form.residential_address, 500) {
        return Err(Refusal::Field("residential_address"));
    }
    if form.country.len() != 2 || !form.country.bytes().all(|c| c.is_ascii_uppercase()) {
        return Err(Refusal::Field("country"));
    }
    if !types
        .iter()
        .any(|v| v.as_str() == Some(form.document_type.as_str()))
    {
        return Err(Refusal::Field("document_type"));
    }
    form.document = photo(&form.document).ok_or(Refusal::Field("document"))?;
    form.selfie = photo(&form.selfie).ok_or(Refusal::Field("selfie"))?;
    let kind = form.document_type.clone();
    let key = policy["public_key"]
        .as_str()
        .and_then(|k| hex::decode(k).ok())
        .and_then(|k| PublicKey::from_slice(&k).ok())
        .ok_or(Refusal::Unavailable)?;
    let plain = Zeroizing::new(
        serde_json::to_vec(
            &json!({"case_id":case.to_string(),"customer":customer.to_string(),"submission":form}),
        )
        .map_err(|_| Refusal::Unavailable)?,
    );
    let packet = key
        .seal(&mut OsRng, &plain)
        .map_err(|_| Refusal::Unavailable)?;
    Ok((packet, kind))
}

/// 422 naming the field to correct; nothing about the photo's content is echoed.
fn invalid(field: &str) -> Response {
    error(
        StatusCode::UNPROCESSABLE_ENTITY,
        "INVALID_MANUAL_KYC",
        "Check your identity details and upload two readable JPEG photos under 768 KiB each.",
        json!({ "field": field }),
    )
}

pub(super) async fn submit(
    State(api): Api,
    customer: AuthenticatedCustomer,
    req: Request,
) -> Response {
    let id = customer.id();
    let policy = match sqlx::query_scalar::<_, Value>("SELECT kyc.manual_status($1)")
        .bind(id)
        .fetch_one(&api.pool)
        .await
    {
        Ok(p) if p["eligible"] == true => p,
        Ok(p) if matches!(p["status"].as_str(), Some("SUBMITTED" | "MANUAL_REVIEW")) => {
            return respond_view(view(&api.pool, id).await, StatusCode::OK);
        }
        _ => return unavailable_response(),
    };
    let Some(policy_id) = policy["policy_id"]
        .as_str()
        .and_then(|s| Uuid::parse_str(s).ok())
    else {
        return unavailable_response();
    };
    let Ok(permit) = PROCESSING.try_acquire() else {
        return error(
            StatusCode::TOO_MANY_REQUESTS,
            "KYC_BUSY",
            "Please try again shortly.",
            json!({}),
        );
    };
    let Ok(bytes) = to_bytes(req.into_body(), 2_200_000).await else {
        return invalid("request");
    };
    let mut random = [0u8; 16];
    if getrandom::getrandom(&mut random).is_err() {
        return unavailable_response();
    }
    let case = uuid::Builder::from_random_bytes(random).into_uuid();
    let (packet, kind) = match tokio::task::spawn_blocking(move || {
        let _permit = permit;
        seal(&bytes, &policy, case, id)
    })
    .await
    {
        Ok(Ok(sealed)) => sealed,
        Ok(Err(Refusal::Field(field))) => return invalid(field),
        Ok(Err(Refusal::Unavailable)) | Err(_) => return unavailable_response(),
    };
    match sqlx::query_scalar::<_, Uuid>("SELECT kyc.manual_submit($1,$2,$3,$4,$5)")
        .bind(id)
        .bind(case)
        .bind(policy_id)
        .bind(kind)
        .bind(packet)
        .fetch_one(&api.pool)
        .await
    {
        Ok(_) => respond_view(view(&api.pool, id).await, StatusCode::ACCEPTED),
        Err(sqlx::Error::Database(e)) if e.code().as_deref() == Some("KY429") => error(
            StatusCode::TOO_MANY_REQUESTS,
            "KYC_RATE_LIMITED",
            "Try again tomorrow.",
            json!({}),
        ),
        _ => unavailable_response(),
    }
}

pub(crate) fn open_evidence(record: &Value, keys: &str) -> Option<Value> {
    let public = record["public_key"].as_str()?;
    let cipher = STANDARD
        .decode(record["packet"].as_str()?.replace('\n', ""))
        .ok()?;
    for version in keys.trim().split(',') {
        let raw = Zeroizing::new(hex::decode(version.trim()).ok()?);
        let secret = SecretKey::from_slice(&raw).ok()?;
        if hex::encode(secret.public_key().as_bytes()) != public {
            continue;
        }
        let plain = Zeroizing::new(secret.unseal(&cipher).ok()?);
        let mut packet: Value = serde_json::from_slice(&plain).ok()?;
        if packet["case_id"] != record["case_id"] || packet["customer"] != record["customer"] {
            return None;
        }
        return Some(packet["submission"].take());
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn evidence_requires_the_right_key_customer_and_case() {
        let secret = SecretKey::generate(&mut OsRng);
        let key = hex::encode(secret.to_bytes());
        let public = hex::encode(secret.public_key().as_bytes());
        let policy = json!({"public_key":public,"latest_birth_date":"2008-12-14","document_types":["PASSPORT"]});
        let mut bytes = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut bytes)
            .encode_image(&image::RgbImage::new(32, 32))
            .unwrap();
        let photo = STANDARD.encode(bytes);
        let mut form = json!({"legal_name":"Test Applicant","date_of_birth":"2000-01-01","country":"NG",
            "residential_address":"Test address","document_type":"PASSPORT","document":photo,"selfie":photo});
        let id = Uuid::from_u128(10);
        let user = Uuid::from_u128(20);
        let (packet, _) = seal(&serde_json::to_vec(&form).unwrap(), &policy, id, user).unwrap();
        let mut record = json!({"public_key":public,"case_id":id.to_string(),"customer":user.to_string(),"packet":STANDARD.encode(&packet)});
        assert_eq!(
            open_evidence(&record, &key).unwrap()["legal_name"],
            "Test Applicant"
        );
        assert!(open_evidence(&record, &"01".repeat(32)).is_none());
        record["case_id"] = json!(user.to_string());
        assert!(open_evidence(&record, &key).is_none());
        form["document"] = json!("bm90LWEtanBlZw==");
        assert_eq!(
            seal(&serde_json::to_vec(&form).unwrap(), &policy, id, user).unwrap_err(),
            Refusal::Field("document")
        );
    }

    #[test]
    fn a_refusal_names_the_field_to_correct() {
        let secret = SecretKey::generate(&mut OsRng);
        let public = hex::encode(secret.public_key().as_bytes());
        let policy = json!({"public_key":public,"latest_birth_date":"2008-12-14","document_types":["PASSPORT"]});
        let mut bytes = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut bytes)
            .encode_image(&image::RgbImage::new(32, 32))
            .unwrap();
        let photo = STANDARD.encode(bytes);
        let good = json!({"legal_name":"Test Applicant","date_of_birth":"2000-01-01","country":"NG",
            "residential_address":"Test address","document_type":"PASSPORT","document":photo,"selfie":photo});
        let id = Uuid::from_u128(10);
        let refusal = |field: &str, value: Value| {
            let mut form = good.clone();
            form[field] = value;
            seal(&serde_json::to_vec(&form).unwrap(), &policy, id, id).unwrap_err()
        };
        assert_eq!(
            refusal("legal_name", json!("A")),
            Refusal::Field("legal_name")
        );
        assert_eq!(
            refusal("date_of_birth", json!("2010-01-01")),
            Refusal::Field("date_of_birth")
        );
        assert_eq!(
            refusal("residential_address", json!(" ")),
            Refusal::Field("residential_address")
        );
        assert_eq!(refusal("country", json!("ng")), Refusal::Field("country"));
        assert_eq!(
            refusal("document_type", json!("DRIVERS_LICENSE")),
            Refusal::Field("document_type")
        );
        assert_eq!(
            refusal("selfie", json!("bm90LWEtanBlZw==")),
            Refusal::Field("selfie")
        );
        assert_eq!(
            seal(b"{}", &policy, id, id).unwrap_err(),
            Refusal::Field("request")
        );
        let broken = json!({"latest_birth_date":"2008-12-14","document_types":["PASSPORT"],"public_key":"zz"});
        assert_eq!(
            seal(&serde_json::to_vec(&good).unwrap(), &broken, id, id).unwrap_err(),
            Refusal::Unavailable
        );
    }

    #[test]
    fn date_of_birth_must_be_real_and_meet_the_policy_cutoff() {
        assert!(valid_dob("2008-02-29", "2008-02-29"));
        for date in [
            "2008-03-01",
            "2007-02-29",
            "2008-00-15",
            "2008-02-00",
            "2008-0x-01",
        ] {
            assert!(!valid_dob(date, "2008-02-29"));
        }
    }
}
