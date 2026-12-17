//! OnSwitch payments (Batch 2), from `openapi.json` and `api-reference/*`:
//! on-ramp, off-ramp and swap quotes and initiation, payment status and
//! history, the institution directory and account lookup, provider
//! beneficiaries and the revenue wallet's own record and balance.
//!
//! Developer fees (confirmed by OnSwitch, 2026-12-09) are paid in real time
//! to `developer_recipient`; there is no accumulated balance, so this adapter
//! never calls the developer-fee balance or withdrawal endpoints. A swap
//! carries no developer fee and none is ever sent with one.
//!
//! Amounts are written and read as exact decimal text: a JSON number is taken
//! from the raw answer, never through a float.
use super::{
    Envelope, OnSwitch, Payload, graphic, invalid, not_sent_invalid, parse, plain, wallet_id_ok,
};
use crate::contracts::operations::{Delivery, ProviderError, ProviderErrorKind};
use crate::contracts::payments::{
    Amount, BankAccount, BeneficiaryRequirement, Deposit, DeveloperFee, FeeLine, FiatRoute,
    InitiateRequest, Institution, PaymentProvider, PaymentRecord, ProviderBeneficiary, Quote,
    QuoteFee, QuoteRequest, ResolvedAccount, WalletRecord, is_decimal,
};
use crate::contracts::transfer::Evidenced;
use crate::onswitch::http::RequestKind;
use serde::{Deserialize, Deserializer};
use serde_json::value::RawValue;
use std::collections::BTreeMap;
use uuid::Uuid;

/// An exact decimal from a JSON number or numeric string.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Dec(String);

impl<'de> Deserialize<'de> for Dec {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = Box::<RawValue>::deserialize(deserializer)?;
        let text = raw.get().trim();
        let text = text
            .strip_prefix('"')
            .and_then(|inner| inner.strip_suffix('"'))
            .unwrap_or(text);
        if is_decimal(text) {
            Ok(Dec(text.to_owned()))
        } else {
            Err(serde::de::Error::custom("not a plain non-negative decimal"))
        }
    }
}

#[derive(Deserialize)]
struct AmountData {
    amount: Dec,
    currency: String,
    #[serde(default)]
    network: Option<String>,
}

impl AmountData {
    fn into_amount(self) -> Option<Amount> {
        graphic(&self.currency, 16).then_some(())?;
        Some(Amount {
            amount: self.amount.0,
            currency: self.currency.to_ascii_uppercase(),
            network: self.network.filter(|network| graphic(network, 32)),
        })
    }
}

#[derive(Deserialize)]
struct QuoteFeeData {
    #[serde(default)]
    total: Option<Dec>,
    #[serde(default)]
    developer: Option<Dec>,
    #[serde(default)]
    currency: Option<String>,
}

#[derive(Deserialize)]
struct DeveloperFeeData {
    amount: Dec,
    currency: String,
    #[serde(default)]
    network: Option<String>,
    #[serde(default)]
    recipient: Option<String>,
}

impl DeveloperFeeData {
    fn into_line(self) -> Option<FeeLine> {
        graphic(&self.currency, 16).then_some(())?;
        Some(FeeLine {
            amount: self.amount.0,
            currency: self.currency.to_ascii_uppercase(),
            network: self.network.filter(|network| graphic(network, 32)),
            recipient: self.recipient.filter(|address| graphic(address, 128)),
        })
    }
}

#[derive(Deserialize)]
struct QuoteData {
    #[serde(default)]
    rate: Option<Dec>,
    #[serde(default)]
    expiry: Option<String>,
    #[serde(default)]
    fee: Option<QuoteFeeData>,
    source: AmountData,
    destination: AmountData,
    #[serde(default)]
    developer_fee: Option<DeveloperFeeData>,
}

impl QuoteData {
    fn into_quote(self) -> Option<Quote> {
        let rate = self.rate?.0;
        let (fee, summary_fee) = match self.fee {
            Some(fee) => {
                let currency = fee
                    .currency
                    .filter(|c| graphic(c, 16))
                    .map(|c| c.to_ascii_uppercase());
                let total = fee
                    .total
                    .zip(currency.clone())
                    .map(|(total, currency)| QuoteFee {
                        total: total.0,
                        currency,
                    });
                let developer = fee
                    .developer
                    .filter(|amount| amount.0.bytes().any(|b| matches!(b, b'1'..=b'9')))
                    .zip(currency)
                    .map(|(amount, currency)| FeeLine {
                        amount: amount.0,
                        currency,
                        network: None,
                        recipient: None,
                    });
                (total, developer)
            }
            None => (None, None),
        };
        let developer_fee = match self.developer_fee {
            Some(line) => Some(line.into_line()?),
            None => summary_fee,
        };
        Some(Quote {
            rate,
            expires_at: self.expiry.filter(|time| graphic(time, 40)),
            source: self.source.into_amount()?,
            destination: self.destination.into_amount()?,
            fee,
            developer_fee,
        })
    }
}

#[derive(Deserialize)]
struct DepositData {
    amount: Dec,
    #[serde(default)]
    address: Option<String>,
    #[serde(default)]
    asset: Option<String>,
    #[serde(default)]
    expires_at: Option<String>,
    #[serde(default)]
    account_number: Option<String>,
    #[serde(default)]
    account_name: Option<String>,
    #[serde(default)]
    bank_code: Option<String>,
    #[serde(default)]
    bank_name: Option<String>,
}

#[derive(Deserialize, Default)]
struct MetaData {
    #[serde(default)]
    hash: Option<String>,
    #[serde(default)]
    explorer_url: Option<String>,
    #[serde(default)]
    session_id: Option<String>,
}

#[derive(Deserialize)]
struct PaymentData {
    reference: String,
    status: String,
    #[serde(rename = "type", default)]
    kind: Option<String>,
    #[serde(default)]
    rate: Option<Dec>,
    #[serde(default)]
    source: Option<AmountData>,
    #[serde(default)]
    destination: Option<AmountData>,
    #[serde(default)]
    developer_fee: Option<DeveloperFeeData>,
    /// A swap states its fees as `fee {total, platform, developer, currency}`.
    #[serde(default)]
    fee: Option<QuoteFeeData>,
    #[serde(default)]
    deposit: Option<DepositData>,
    #[serde(default)]
    meta: Option<MetaData>,
}

/// The `data` of a `POST /payment/confirm` answer.
#[derive(Deserialize)]
struct ConfirmData {
    reference: String,
    status: String,
}

impl PaymentData {
    fn into_record(self) -> Option<PaymentRecord> {
        Uuid::try_parse(&self.reference).ok()?;
        let status = super::status_label(&self.status)?;
        let meta = self.meta.unwrap_or_default();
        Some(PaymentRecord {
            reference: self.reference.to_ascii_lowercase(),
            status,
            kind: self
                .kind
                .filter(|kind| graphic(kind, 16))
                .map(|kind| kind.to_ascii_uppercase())
                .unwrap_or_default(),
            rate: self.rate.map(|rate| rate.0),
            source: self.source.and_then(AmountData::into_amount),
            destination: self.destination.and_then(AmountData::into_amount),
            // The fee object when present; otherwise a swap's summary
            // `fee.developer`, kept even at zero so a fee the provider did
            // not apply is told apart from one it did not state.
            developer_fee: match self.developer_fee {
                Some(line) => line.into_line(),
                None => self.fee.and_then(|fee| {
                    let currency = fee.currency.filter(|c| graphic(c, 16))?;
                    Some(FeeLine {
                        amount: fee.developer?.0,
                        currency: currency.to_ascii_uppercase(),
                        network: None,
                        recipient: None,
                    })
                }),
            },
            deposit: self.deposit.map(|deposit| Deposit {
                amount: deposit.amount.0,
                address: deposit.address.filter(|text| graphic(text, 128)),
                asset: deposit
                    .asset
                    .filter(|text| graphic(text, 64))
                    .map(|text| text.to_ascii_lowercase()),
                expires_at: deposit.expires_at.filter(|text| graphic(text, 40)),
                account_number: deposit.account_number.filter(|text| graphic(text, 32)),
                account_name: deposit.account_name.filter(|text| plain(text, 128)),
                bank_code: deposit.bank_code.filter(|text| graphic(text, 32)),
                bank_name: deposit.bank_name.filter(|text| plain(text, 128)),
            }),
            hash: meta.hash.filter(|hash| graphic(hash, 128)),
            explorer_url: meta
                .explorer_url
                .filter(|url| graphic(url, 512) && url.starts_with("https://")),
            session_id: meta.session_id.filter(|session| nip_session(session)),
        })
    }
}

/// A NIP session reference: digits only (30 in the documented example),
/// so nothing else from `meta` can reach a receipt.
fn nip_session(text: &str) -> bool {
    (12..=64).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_digit())
}

#[derive(Deserialize)]
struct HistoryPage {
    data: Vec<HistoryItem>,
    page: u32,
    pages: u32,
}

#[derive(Deserialize)]
struct HistoryItem {
    #[serde(default)]
    reference: Option<String>,
}

#[derive(Deserialize)]
struct InstitutionData {
    code: String,
    name: String,
}

#[derive(Deserialize)]
struct LookupData {
    #[serde(default)]
    account_number: Option<String>,
    #[serde(default)]
    account_name: Option<String>,
}

#[derive(Deserialize)]
struct WalletData {
    id: String,
    #[serde(default)]
    address: BTreeMap<String, String>,
}

#[derive(Deserialize)]
struct BalanceData {
    #[serde(default)]
    breakdown: Vec<Box<RawValue>>,
}

#[derive(Deserialize)]
struct BalanceLine {
    id: String,
    balance: Dec,
}

#[derive(Deserialize)]
struct RequirementData {
    path: String,
    regex: String,
    required: bool,
}

#[derive(Deserialize)]
struct CreatedData {
    id: String,
}

#[derive(Deserialize)]
struct BeneficiaryPage {
    data: Vec<BeneficiaryData>,
}

#[derive(Deserialize)]
struct BeneficiaryData {
    id: String,
    name: String,
    category: String,
}

// ---------------------------------------------------------------------------
// Request bodies: every value is checked before anything is sent.
// ---------------------------------------------------------------------------

/// A JSON object written exactly: strings escaped by serde_json, decimals
/// written as JSON numbers from DEYPAY's own text.
#[derive(Default)]
struct Body(BTreeMap<&'static str, Box<RawValue>>);

impl Body {
    fn text(mut self, key: &'static str, value: &str) -> Result<Self, ProviderError> {
        let json = serde_json::to_string(value).map_err(|_| not_sent_invalid())?;
        self.0.insert(
            key,
            RawValue::from_string(json).map_err(|_| not_sent_invalid())?,
        );
        Ok(self)
    }

    fn number(mut self, key: &'static str, value: &str) -> Result<Self, ProviderError> {
        if !is_decimal(value) {
            return Err(not_sent_invalid());
        }
        self.0.insert(
            key,
            RawValue::from_string(value.to_owned()).map_err(|_| not_sent_invalid())?,
        );
        Ok(self)
    }

    fn flag(mut self, key: &'static str, value: bool) -> Result<Self, ProviderError> {
        self.0.insert(
            key,
            RawValue::from_string(value.to_string()).map_err(|_| not_sent_invalid())?,
        );
        Ok(self)
    }

    fn object(mut self, key: &'static str, value: Body) -> Result<Self, ProviderError> {
        self.0.insert(
            key,
            RawValue::from_string(value.finish()?).map_err(|_| not_sent_invalid())?,
        );
        Ok(self)
    }

    fn finish(self) -> Result<String, ProviderError> {
        serde_json::to_string(&self.0).map_err(|_| not_sent_invalid())
    }
}

fn asset_code_ok(code: &str) -> bool {
    !code.is_empty()
        && code.len() <= 64
        && code
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b':')
}

fn address_ok(address: &str) -> bool {
    !address.is_empty()
        && address.len() <= 128
        && address.bytes().all(|b| b.is_ascii_alphanumeric())
}

fn code_ok(code: &str, max: usize) -> bool {
    !code.is_empty()
        && code.len() <= max
        && code
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn name_ok(name: &str) -> bool {
    plain(name, 128) && name.trim() == name
}

fn fiat(body: Body, route: &FiatRoute) -> Result<Body, ProviderError> {
    if !(code_ok(&route.country, 2) && code_ok(&route.currency, 3) && code_ok(&route.channel, 16)) {
        return Err(not_sent_invalid());
    }
    body.text("country", &route.country)?
        .text("currency", &route.currency)?
        .text("channel", &route.channel)
}

fn developer(body: Body, fee: Option<&DeveloperFee>) -> Result<Body, ProviderError> {
    match fee {
        None => Ok(body),
        Some(fee) => {
            if !address_ok(&fee.recipient) {
                return Err(not_sent_invalid());
            }
            body.number("developer_fee", &fee.percent)?
                .text("developer_recipient", &fee.recipient)
        }
    }
}

fn bank_account(account: &BankAccount) -> Result<Body, ProviderError> {
    let valid = matches!(account.holder_type.as_str(), "INDIVIDUAL" | "BUSINESS")
        && name_ok(&account.holder_name)
        && account.account_number.len() == 10
        && account.account_number.bytes().all(|b| b.is_ascii_digit())
        && code_ok(&account.bank_code, 32);
    if !valid {
        return Err(not_sent_invalid());
    }
    Body::default()
        .text("holder_type", &account.holder_type)?
        .text("holder_name", &account.holder_name)?
        .text("account_number", &account.account_number)?
        .text("bank_code", &account.bank_code)
}

fn quote_body(request: &QuoteRequest) -> Result<(&'static str, String), ProviderError> {
    match request {
        QuoteRequest::Onramp {
            fiat: route,
            asset,
            amount,
            exact_output,
            developer_fee,
        }
        | QuoteRequest::Offramp {
            fiat: route,
            asset,
            amount,
            exact_output,
            developer_fee,
        } => {
            if !asset_code_ok(asset) {
                return Err(not_sent_invalid());
            }
            let path = if matches!(request, QuoteRequest::Onramp { .. }) {
                "/onramp/quote"
            } else {
                "/offramp/quote"
            };
            let body = fiat(Body::default(), route)?
                .number("amount", amount)?
                .text("asset", asset)?
                .flag("exact_output", *exact_output)?;
            Ok((path, developer(body, developer_fee.as_ref())?.finish()?))
        }
        QuoteRequest::Swap {
            from_asset,
            to_asset,
            amount,
            exact_output,
        } => {
            if !asset_code_ok(from_asset) || !asset_code_ok(to_asset) || from_asset == to_asset {
                return Err(not_sent_invalid());
            }
            // The swap quote contract has no developer fee field: none is
            // sent here; the initiation carries it (DEC-058).
            let body = Body::default()
                .number("amount", amount)?
                .text("from_asset", from_asset)?
                .text("to_asset", to_asset)?
                .flag("exact_output", *exact_output)?;
            Ok(("/swap/quote", body.finish()?))
        }
    }
}

/// DEYPAY's webhook address, when configured (DEC-059): the provider then
/// reports this payment's status changes to the verified webhook endpoint.
fn callback(body: Body, url: Option<&reqwest::Url>) -> Result<Body, ProviderError> {
    match url {
        None => Ok(body),
        Some(url) => body.text("callback_url", url.as_str()),
    }
}

fn initiate_body(
    request: &InitiateRequest,
    callback_url: Option<&reqwest::Url>,
) -> Result<(&'static str, String), ProviderError> {
    let reference = request.reference().to_string();
    match request {
        InitiateRequest::Onramp {
            fiat: route,
            asset,
            amount,
            exact_output,
            holder_name,
            wallet_address,
            developer_fee,
            ..
        } => {
            if !asset_code_ok(asset) || !address_ok(wallet_address) || !name_ok(holder_name) {
                return Err(not_sent_invalid());
            }
            let beneficiary = Body::default()
                .text("holder_type", "INDIVIDUAL")?
                .text("holder_name", holder_name)?
                .text("wallet_address", wallet_address)?;
            let body = fiat(Body::default(), route)?
                .number("amount", amount)?
                .text("asset", asset)?
                .flag("exact_output", *exact_output)?
                .object("beneficiary", beneficiary)?
                .text("reference", &reference)?;
            let body = callback(body, callback_url)?;
            Ok((
                "/onramp/initiate",
                developer(body, developer_fee.as_ref())?.finish()?,
            ))
        }
        InitiateRequest::Offramp {
            fiat: route,
            asset,
            amount,
            exact_output,
            beneficiary,
            sender_name,
            refund_address,
            developer_fee,
            ..
        } => {
            if !asset_code_ok(asset) || !address_ok(refund_address) {
                return Err(not_sent_invalid());
            }
            let mut body = fiat(Body::default(), route)?
                .number("amount", amount)?
                .text("asset", asset)?
                .flag("exact_output", *exact_output)?
                .object("beneficiary", bank_account(beneficiary)?)?
                .text("refund_address", refund_address)?
                .text("reference", &reference)?;
            if let Some(sender) = sender_name {
                if !name_ok(sender) {
                    return Err(not_sent_invalid());
                }
                body = body.text("sender_name", sender)?;
            }
            let body = callback(body, callback_url)?;
            Ok((
                "/offramp/initiate",
                developer(body, developer_fee.as_ref())?.finish()?,
            ))
        }
        InitiateRequest::Swap {
            from_asset,
            to_asset,
            amount,
            exact_output,
            wallet_address,
            refund_address,
            developer_fee,
            ..
        } => {
            if !asset_code_ok(from_asset)
                || !asset_code_ok(to_asset)
                || from_asset == to_asset
                || !address_ok(wallet_address)
                || !address_ok(refund_address)
            {
                return Err(not_sent_invalid());
            }
            let body = Body::default()
                .number("amount", amount)?
                .text("from_asset", from_asset)?
                .text("to_asset", to_asset)?
                .flag("exact_output", *exact_output)?
                .object(
                    "beneficiary",
                    Body::default().text("wallet_address", wallet_address)?,
                )?
                .text("refund_address", refund_address)?
                .text("reference", &reference)?;
            let body = callback(body, callback_url)?;
            Ok((
                "/swap/initiate",
                developer(body, developer_fee.as_ref())?.finish()?,
            ))
        }
    }
}

impl PaymentProvider for OnSwitch {
    /// `POST /onramp/quote`, `/offramp/quote` or `/swap/quote`. A quote
    /// changes nothing at the provider.
    async fn quote(&self, request: &QuoteRequest) -> Result<Evidenced<Quote>, ProviderError> {
        let (path, body) = quote_body(request)?;
        let response = self
            .http
            .send_text(
                reqwest::Method::POST,
                path,
                &[],
                Some(body),
                RequestKind::Read,
            )
            .await?;
        let Payload::Present(data) = parse::<QuoteData>(&response)? else {
            return Err(invalid(&response));
        };
        let quote = data.into_quote().ok_or_else(|| invalid(&response))?;
        Ok(Evidenced {
            value: quote,
            sha256: response.sha256,
        })
    }

    /// `POST /onramp/initiate`, `/offramp/initiate` or `/swap/initiate` with
    /// DEYPAY's reference. Sent once: only an explicit refusal proves that
    /// nothing was created; anything else is resolved by reference.
    async fn initiate(
        &self,
        request: &InitiateRequest,
    ) -> Result<Evidenced<PaymentRecord>, ProviderError> {
        let (path, body) = initiate_body(request, self.payment_callback.as_ref())?;
        let response = self
            .http
            .send_text(
                reqwest::Method::POST,
                path,
                &[],
                Some(body),
                RequestKind::StateChanging,
            )
            .await?;
        if let Some(failure) = response.failure(RequestKind::StateChanging) {
            return Err(failure);
        }
        let uncertain = ProviderError::new(ProviderErrorKind::InvalidResponse, Delivery::Uncertain)
            .with_status(response.status.as_u16());
        let envelope: Envelope<PaymentData> =
            serde_json::from_slice(&response.body).map_err(|_| uncertain)?;
        if !envelope.success {
            return Err(
                ProviderError::new(ProviderErrorKind::Rejected, Delivery::Uncertain)
                    .with_status(response.status.as_u16()),
            );
        }
        let record = envelope
            .data
            .flatten()
            .and_then(PaymentData::into_record)
            .filter(|record| record.reference == request.reference().to_string())
            .ok_or(uncertain)?;
        Ok(Evidenced {
            value: record,
            sha256: response.sha256,
        })
    }

    /// `GET /payment/status?reference=`. `data: null` means the provider does
    /// not know the reference.
    async fn payment(
        &self,
        reference: Uuid,
    ) -> Result<Evidenced<Option<PaymentRecord>>, ProviderError> {
        let reference = reference.to_string();
        let response = self
            .http
            .get("/payment/status", &[("reference", reference.as_str())])
            .await?;
        let value = match parse::<PaymentData>(&response)? {
            Payload::Present(data) => Some(
                data.into_record()
                    .filter(|record| record.reference == reference)
                    .ok_or_else(|| invalid(&response))?,
            ),
            Payload::Null => None,
            Payload::Missing => return Err(invalid(&response)),
        };
        Ok(Evidenced {
            value,
            sha256: response.sha256,
        })
    }

    /// `POST /payment/confirm {reference}` (`api-reference/payment/confirm-deposit.md`):
    /// asks the provider to look for the customer's transfer now (DEC-059).
    /// State-changing and never repeated after an unknown outcome. The answer
    /// is the provider's stated status only: an acknowledgement, even
    /// PROCESSING, is never evidence that the customer's money arrived. While
    /// DEYPAY's key is rate-limited nothing is sent.
    async fn confirm_payment(&self, reference: Uuid) -> Result<Evidenced<String>, ProviderError> {
        if let Some(left) = self.http.read_pause() {
            let mut error = ProviderError::new(ProviderErrorKind::RateLimited, Delivery::NotSent);
            error.retry_after_seconds =
                Some(u32::try_from(left.as_millis().div_ceil(1000)).unwrap_or(u32::MAX));
            return Err(error);
        }
        let reference = reference.to_string();
        let body = Body::default().text("reference", &reference)?.finish()?;
        let response = self
            .http
            .send_text(
                reqwest::Method::POST,
                "/payment/confirm",
                &[],
                Some(body),
                RequestKind::StateChanging,
            )
            .await?;
        if let Some(failure) = response.failure(RequestKind::StateChanging) {
            return Err(failure);
        }
        let uncertain = ProviderError::new(ProviderErrorKind::InvalidResponse, Delivery::Uncertain)
            .with_status(response.status.as_u16());
        let envelope: Envelope<ConfirmData> =
            serde_json::from_slice(&response.body).map_err(|_| uncertain)?;
        if !envelope.success {
            return Err(
                ProviderError::new(ProviderErrorKind::Rejected, Delivery::Uncertain)
                    .with_status(response.status.as_u16()),
            );
        }
        let status = envelope
            .data
            .flatten()
            .filter(|data| data.reference.eq_ignore_ascii_case(&reference))
            .and_then(|data| super::status_label(&data.status))
            .ok_or(uncertain)?;
        Ok(Evidenced {
            value: status,
            sha256: response.sha256,
        })
    }

    /// `GET /payment/history?page=&limit=100`: the references on one page.
    async fn payment_history(
        &self,
        page: u32,
    ) -> Result<Evidenced<(Vec<String>, bool)>, ProviderError> {
        if page == 0 {
            return Err(not_sent_invalid());
        }
        let page_text = page.to_string();
        let response = self
            .http
            .get(
                "/payment/history",
                &[("page", page_text.as_str()), ("limit", "100")],
            )
            .await?;
        let Payload::Present(history) = parse::<HistoryPage>(&response)? else {
            return Err(invalid(&response));
        };
        if history.page != page {
            return Err(invalid(&response));
        }
        let references = history
            .data
            .into_iter()
            .filter_map(|item| item.reference)
            .filter(|reference| Uuid::try_parse(reference).is_ok())
            .map(|reference| reference.to_ascii_lowercase())
            .collect();
        Ok(Evidenced {
            value: (references, history.page < history.pages),
            sha256: response.sha256,
        })
    }

    /// `GET /institution?country=&currency=&channel=BANK`.
    async fn institutions(
        &self,
        country: &str,
    ) -> Result<Evidenced<Vec<Institution>>, ProviderError> {
        if country != "NG" {
            return Err(not_sent_invalid());
        }
        let response = self
            .http
            .get(
                "/institution",
                &[("country", "NG"), ("currency", "NGN"), ("channel", "BANK")],
            )
            .await?;
        let Payload::Present(list) = parse::<Vec<InstitutionData>>(&response)? else {
            return Err(invalid(&response));
        };
        let institutions = list
            .into_iter()
            .filter(|item| code_ok(&item.code, 32) && plain(&item.name, 128))
            .map(|item| Institution {
                code: item.code,
                name: item.name.trim().to_owned(),
            })
            .collect();
        Ok(Evidenced {
            value: institutions,
            sha256: response.sha256,
        })
    }

    /// `POST /institution/lookup` (`country`, `beneficiary.account_number`,
    /// `beneficiary.bank_code`). A lookup changes nothing.
    async fn resolve_account(
        &self,
        country: &str,
        bank_code: &str,
        account_number: &str,
    ) -> Result<Evidenced<Option<ResolvedAccount>>, ProviderError> {
        let valid = country == "NG"
            && code_ok(bank_code, 32)
            && account_number.len() == 10
            && account_number.bytes().all(|b| b.is_ascii_digit());
        if !valid {
            return Err(not_sent_invalid());
        }
        let beneficiary = Body::default()
            .text("account_number", account_number)?
            .text("bank_code", bank_code)?;
        let body = Body::default()
            .text("country", country)?
            .object("beneficiary", beneficiary)?
            .finish()?;
        let response = self
            .http
            .send_text(
                reqwest::Method::POST,
                "/institution/lookup",
                &[],
                Some(body),
                RequestKind::Read,
            )
            .await?;
        let value = match parse::<LookupData>(&response) {
            Ok(Payload::Present(data)) => {
                let number = data
                    .account_number
                    .unwrap_or_else(|| account_number.to_owned());
                data.account_name
                    .map(|name| name.trim().to_owned())
                    .filter(|name| plain(name, 128) && number == account_number)
                    .map(|account_name| ResolvedAccount {
                        account_number: number,
                        account_name,
                    })
            }
            Ok(Payload::Null) => None,
            Ok(Payload::Missing) => return Err(invalid(&response)),
            // The provider refuses an account it cannot verify.
            Err(error)
                if matches!(
                    error.kind,
                    ProviderErrorKind::InvalidRequest
                        | ProviderErrorKind::NotFound
                        | ProviderErrorKind::Rejected
                ) =>
            {
                None
            }
            Err(error) => return Err(error),
        };
        Ok(Evidenced {
            value,
            sha256: response.sha256,
        })
    }

    /// `GET /wallet/{wallet_id}`: the wallet and its address per network.
    async fn wallet(&self, wallet: &str) -> Result<Evidenced<WalletRecord>, ProviderError> {
        if !wallet_id_ok(wallet) {
            return Err(not_sent_invalid());
        }
        let response = self.http.get(&format!("/wallet/{wallet}"), &[]).await?;
        let Payload::Present(data) = parse::<WalletData>(&response)? else {
            return Err(invalid(&response));
        };
        if data.id != wallet {
            return Err(invalid(&response));
        }
        let addresses = data
            .address
            .into_iter()
            .filter(|(network, address)| code_ok(network, 32) && graphic(address, 128))
            .collect();
        Ok(Evidenced {
            value: WalletRecord {
                id: data.id,
                addresses,
            },
            sha256: response.sha256,
        })
    }

    /// `GET /wallet/{wallet_id}/balance`, exact per asset id.
    async fn wallet_balance(
        &self,
        wallet: &str,
    ) -> Result<Evidenced<Vec<(String, String)>>, ProviderError> {
        if !wallet_id_ok(wallet) {
            return Err(not_sent_invalid());
        }
        let response = self
            .http
            .get(&format!("/wallet/{wallet}/balance"), &[])
            .await?;
        let Payload::Present(data) = parse::<BalanceData>(&response)? else {
            return Err(invalid(&response));
        };
        let balances = data
            .breakdown
            .into_iter()
            // A malformed sibling cannot erase a usable route. The database
            // checks the returned set against all active recipients.
            .filter_map(|line| serde_json::from_str::<BalanceLine>(line.get()).ok())
            .filter(|line| asset_code_ok(&line.id))
            .map(|line| (line.id, line.balance.0))
            .collect();
        Ok(Evidenced {
            value: balances,
            sha256: response.sha256,
        })
    }
}

/// Provider beneficiaries (`/beneficiary/*`). DEYPAY keeps its own
/// provider-independent beneficiary records and sends the verified bank
/// details inline with each off-ramp, so V1 flows do not depend on these;
/// they are available behind the adapter for a future approved use.
impl OnSwitch {
    /// `GET /beneficiary/requirement?direction=&country=`.
    pub async fn beneficiary_requirements(
        &self,
        direction: &str,
        country: &str,
    ) -> Result<Evidenced<Vec<BeneficiaryRequirement>>, ProviderError> {
        if !matches!(direction, "ONRAMP" | "OFFRAMP") || !code_ok(country, 2) {
            return Err(not_sent_invalid());
        }
        let response = self
            .http
            .get(
                "/beneficiary/requirement",
                &[("direction", direction), ("country", country)],
            )
            .await?;
        let Payload::Present(list) = parse::<Vec<RequirementData>>(&response)? else {
            return Err(invalid(&response));
        };
        let value = list
            .into_iter()
            .filter(|item| graphic(&item.path, 64) && plain(&item.regex, 256))
            .map(|item| BeneficiaryRequirement {
                path: item.path,
                pattern: item.regex,
                required: item.required,
            })
            .collect();
        Ok(Evidenced {
            value,
            sha256: response.sha256,
        })
    }

    /// `POST /beneficiary/create` for a Nigerian bank account.
    pub async fn create_beneficiary(
        &self,
        country: &str,
        account: &BankAccount,
    ) -> Result<Evidenced<String>, ProviderError> {
        if country != "NG" {
            return Err(not_sent_invalid());
        }
        let body = Body::default()
            .text("direction", "OFFRAMP")?
            .text("country", country)?
            .text("currency", "NGN")?
            .text("channel", "BANK")?
            .object("beneficiary", bank_account(account)?)?
            .finish()?;
        let response = self
            .http
            .send_text(
                reqwest::Method::POST,
                "/beneficiary/create",
                &[],
                Some(body),
                RequestKind::StateChanging,
            )
            .await?;
        if let Some(failure) = response.failure(RequestKind::StateChanging) {
            return Err(failure);
        }
        let envelope: Envelope<CreatedData> =
            serde_json::from_slice(&response.body).map_err(|_| {
                ProviderError::new(ProviderErrorKind::InvalidResponse, Delivery::Uncertain)
            })?;
        let id = envelope
            .data
            .flatten()
            .filter(|_| envelope.success)
            .map(|data| data.id)
            .filter(|id| wallet_id_ok(id))
            .ok_or(ProviderError::new(
                ProviderErrorKind::InvalidResponse,
                Delivery::Uncertain,
            ))?;
        Ok(Evidenced {
            value: id,
            sha256: response.sha256,
        })
    }

    /// `GET /beneficiary/fetch?country=&page=`.
    pub async fn beneficiaries(
        &self,
        country: &str,
        page: u32,
    ) -> Result<Evidenced<Vec<ProviderBeneficiary>>, ProviderError> {
        if !code_ok(country, 2) || page == 0 {
            return Err(not_sent_invalid());
        }
        let page_text = page.to_string();
        let response = self
            .http
            .get(
                "/beneficiary/fetch",
                &[("country", country), ("page", page_text.as_str())],
            )
            .await?;
        let Payload::Present(list) = parse::<BeneficiaryPage>(&response)? else {
            return Err(invalid(&response));
        };
        let value = list
            .data
            .into_iter()
            .filter(|item| {
                wallet_id_ok(&item.id) && plain(&item.name, 128) && graphic(&item.category, 16)
            })
            .map(|item| ProviderBeneficiary {
                id: item.id,
                name: item.name,
                category: item.category,
            })
            .collect();
        Ok(Evidenced {
            value,
            sha256: response.sha256,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::onswitch::ServiceKey;
    use crate::onswitch::http::tests::{answer, serve_once};

    fn client(origin: reqwest::Url) -> OnSwitch {
        OnSwitch::on_loopback(
            origin,
            &ServiceKey::new(String::from("test-service-key")).unwrap(),
        )
    }

    fn ng() -> FiatRoute {
        FiatRoute {
            country: "NG".into(),
            currency: "NGN".into(),
            channel: "BANK".into(),
        }
    }

    fn fee() -> DeveloperFee {
        DeveloperFee {
            percent: "0.5".into(),
            recipient: "9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin".into(),
        }
    }

    const REFERENCE: Uuid = Uuid::from_u128(0x5d2c_0000_4000_8000_0000_0000_0000_0042);

    fn body_of(request: &str) -> serde_json::Value {
        serde_json::from_str(request.split("\r\n\r\n").nth(1).unwrap()).unwrap()
    }

    #[test]
    fn fifty_basis_points_are_sent_as_half_a_percent_and_swaps_carry_it_at_initiation() {
        let (path, body) = quote_body(&QuoteRequest::Onramp {
            fiat: ng(),
            asset: "solana:usdc".into(),
            amount: "150050".into(),
            exact_output: false,
            developer_fee: Some(fee()),
        })
        .unwrap();
        assert_eq!(path, "/onramp/quote");
        assert!(body.contains(r#""developer_fee":0.5"#), "{body}");
        assert!(body.contains(r#""amount":150050"#), "{body}");
        assert!(
            body.contains(
                r#""developer_recipient":"9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin""#
            )
        );
        let (path, body) = quote_body(&QuoteRequest::Swap {
            from_asset: "polygon:usdc".into(),
            to_asset: "polygon:usdt".into(),
            amount: "25.5".into(),
            exact_output: false,
        })
        .unwrap();
        assert_eq!(path, "/swap/quote");
        assert!(!body.contains("developer"), "{body}");
        let (path, body) = initiate_body(
            &InitiateRequest::Swap {
                reference: REFERENCE,
                from_asset: "polygon:usdc".into(),
                to_asset: "polygon:usdt".into(),
                amount: "25.5".into(),
                exact_output: false,
                wallet_address: "0xabc0000000000000000000000000000000000001".into(),
                refund_address: "0xabc0000000000000000000000000000000000002".into(),
                developer_fee: None,
            },
            None,
        )
        .unwrap();
        assert_eq!(path, "/swap/initiate");
        assert!(!body.contains("developer"), "{body}");
        assert!(!body.contains("callback_url"), "{body}");
        assert!(body.contains(&REFERENCE.to_string()));
        let callback_url =
            reqwest::Url::parse("https://deypay.app/api/v1/webhooks/onswitch").unwrap();
        let (_, body) = initiate_body(
            &InitiateRequest::Swap {
                reference: REFERENCE,
                from_asset: "solana:usdc".into(),
                to_asset: "solana:usdt".into(),
                amount: "25.5".into(),
                exact_output: false,
                wallet_address: "9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin".into(),
                refund_address: "Fh5k1pVqC9VY9Ht3mLsSRnVwZo7y8ymMv1WvJZ4xs5Hj".into(),
                developer_fee: Some(fee()),
            },
            Some(&callback_url),
        )
        .unwrap();
        let sent: serde_json::Value = serde_json::from_str(&body).unwrap();
        assert_eq!(
            sent["callback_url"],
            "https://deypay.app/api/v1/webhooks/onswitch"
        );
        assert_eq!(sent["developer_fee"], serde_json::json!(0.5));
        assert_eq!(
            sent["developer_recipient"],
            "9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin"
        );
    }

    #[test]
    fn a_swap_answer_reports_its_developer_fee_from_the_fee_summary() {
        let data: PaymentData = serde_json::from_str(&format!(
            r#"{{"status":"AWAITING_DEPOSIT","type":"SWAP","reference":"{REFERENCE}","rate":1,"fee":{{"total":0.5,"platform":0.45,"developer":0.05,"currency":"USDC"}},"source":{{"amount":100,"currency":"USDC"}},"destination":{{"amount":99.5,"currency":"USDT"}},"deposit":{{"amount":100,"address":"0x8F3aC91d2B741E59f064E9053a4d2E8F1c0b6D93","asset":"base:usdc","note":["x"]}}}}"#
        ))
        .unwrap();
        let fee = data.into_record().unwrap().developer_fee.unwrap();
        assert_eq!(
            (fee.amount.as_str(), fee.currency.as_str()),
            ("0.05", "USDC")
        );
        // A zero developer fee is kept: the provider stated it did not apply one.
        let data: PaymentData = serde_json::from_str(&format!(
            r#"{{"status":"AWAITING_DEPOSIT","reference":"{REFERENCE}","fee":{{"total":0.45,"platform":0.45,"developer":0,"currency":"USDC"}}}}"#
        ))
        .unwrap();
        assert_eq!(
            data.into_record().unwrap().developer_fee.unwrap().amount,
            "0"
        );
        // No fee at all states nothing.
        let data: PaymentData = serde_json::from_str(&format!(
            r#"{{"status":"AWAITING_DEPOSIT","reference":"{REFERENCE}"}}"#
        ))
        .unwrap();
        assert!(data.into_record().unwrap().developer_fee.is_none());
    }

    #[test]
    fn a_bank_payout_keeps_only_a_well_formed_nip_session_reference() {
        let read = |meta: &str| {
            let data: PaymentData = serde_json::from_str(&format!(
                r#"{{"status":"COMPLETED","type":"OFFRAMP","reference":"{REFERENCE}","meta":{meta}}}"#
            ))
            .unwrap();
            data.into_record().unwrap().session_id
        };
        assert_eq!(
            read(r#"{"session_id":"184729305611082934715600428391"}"#).as_deref(),
            Some("184729305611082934715600428391")
        );
        // Not yet available, or not a session reference: nothing is kept.
        for meta in [
            "{}",
            r#"{"session_id":null}"#,
            r#"{"session_id":"S1"}"#,
            r#"{"session_id":"1847 2930 5611"}"#,
            r#"{"session_id":"<script>1234567890123</script>"}"#,
        ] {
            assert_eq!(read(meta), None, "{meta}");
        }
    }

    #[test]
    fn unsafe_values_are_never_sent() {
        for amount in ["", "-1", "1e3", "0x10", "1,000"] {
            assert!(
                quote_body(&QuoteRequest::Offramp {
                    fiat: ng(),
                    asset: "solana:usdt".into(),
                    amount: amount.into(),
                    exact_output: false,
                    developer_fee: None,
                })
                .is_err()
            );
        }
        let bad_recipient = DeveloperFee {
            percent: "0.5".into(),
            recipient: "x\"}".into(),
        };
        assert!(
            quote_body(&QuoteRequest::Onramp {
                fiat: ng(),
                asset: "solana:usdc".into(),
                amount: "100".into(),
                exact_output: false,
                developer_fee: Some(bad_recipient),
            })
            .is_err()
        );
        let account = BankAccount {
            holder_type: "INDIVIDUAL".into(),
            holder_name: "Ada Obi".into(),
            account_number: "12345".into(),
            bank_code: "058".into(),
        };
        assert!(bank_account(&account).is_err());
    }

    #[tokio::test]
    async fn quotes_keep_exact_decimals_and_the_developer_fee() {
        let (origin, server) = serve_once(Some(answer(
            "200 OK",
            r#"{"success":true,"message":"ok","timestamp":"2026-04-18T14:22:08.631Z","data":{"rate":1500.5,"expiry":"2026-04-18T14:27:15.000Z","settlement":"Instant","channel":"BANK","fee":{"total":5,"platform":4.5,"developer":0.5,"currency":"USDC"},"fee_inclusive":true,"source":{"amount":150050,"currency":"NGN"},"destination":{"amount":99.123456,"currency":"USDC"}}}"#,
        )));
        let quote = client(origin)
            .quote(&QuoteRequest::Onramp {
                fiat: ng(),
                asset: "solana:usdc".into(),
                amount: "150050".into(),
                exact_output: false,
                developer_fee: Some(fee()),
            })
            .await
            .unwrap()
            .value;
        let request = server.join().unwrap();
        assert!(request.starts_with("POST /onramp/quote "), "{request}");
        assert_eq!(body_of(&request)["developer_fee"], serde_json::json!(0.5));
        assert_eq!(quote.rate, "1500.5");
        assert_eq!(quote.destination.amount, "99.123456");
        assert_eq!(quote.developer_fee.unwrap().amount, "0.5");
        let json = serde_json::to_value(Quote {
            developer_fee: None,
            ..quote
        })
        .unwrap();
        assert_eq!(json["expires_at"], "2026-04-18T14:27:15.000Z");
        assert_eq!(json["source"]["amount"], "150050");
    }

    #[tokio::test]
    async fn initiation_answers_bind_to_the_reference() {
        let record = format!(
            r#"{{"success":true,"message":"ok","timestamp":"2026-04-18T14:22:08.631Z","data":{{"status":"AWAITING_DEPOSIT","type":"OFFRAMP","reference":"{REFERENCE}","beneficiary":"x","rate":1500.5,"developer_fee":{{"amount":0.5,"amount_usd":0.5,"currency":"USDT","network":"SOLANA","recipient":"9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin"}},"source":{{"amount":100,"amount_usd":100,"network":"SOLANA","currency":"USDT"}},"destination":{{"amount":149300,"amount_usd":99.5,"network":"NG","currency":"NGN"}},"deposit":{{"amount":100.5,"address":"Fh5k1pVqC9VY9Ht3mLsSRnVwZo7y8ymMv1WvJZ4xs5Hj","asset":"solana:usdt"}},"meta":{{}},"created_at":"x","updated_at":"x"}}}}"#
        );
        let (origin, server) = serve_once(Some(answer("200 OK", &record)));
        let request = InitiateRequest::Offramp {
            reference: REFERENCE,
            fiat: ng(),
            asset: "solana:usdt".into(),
            amount: "100".into(),
            exact_output: false,
            beneficiary: BankAccount {
                holder_type: "INDIVIDUAL".into(),
                holder_name: "Ada Obi".into(),
                account_number: "0123456789".into(),
                bank_code: "058".into(),
            },
            sender_name: None,
            refund_address: "Fh5k1pVqC9VY9Ht3mLsSRnVwZo7y8ymMv1WvJZ4xs5Hk".into(),
            developer_fee: Some(fee()),
        };
        let paid = client(origin).initiate(&request).await.unwrap().value;
        let sent = body_of(&server.join().unwrap());
        assert_eq!(sent["reference"], REFERENCE.to_string());
        assert_eq!(sent["developer_fee"], serde_json::json!(0.5));
        assert_eq!(sent["beneficiary"]["account_number"], "0123456789");
        let deposit = paid.deposit.unwrap();
        assert_eq!(deposit.amount, "100.5");
        assert_eq!(paid.developer_fee.unwrap().currency, "USDT");
        // An answer about another reference is not this payment's evidence.
        let other = record.replace(&REFERENCE.to_string(), &Uuid::nil().to_string());
        let (origin, server) = serve_once(Some(answer("200 OK", &other)));
        let error = client(origin).initiate(&request).await.unwrap_err();
        server.join().unwrap();
        assert_eq!(error.delivery, Delivery::Uncertain);
        // An explicit refusal proves nothing was created.
        let (origin, server) = serve_once(Some(answer("400 Bad Request", r#"{"success":false}"#)));
        let error = client(origin).initiate(&request).await.unwrap_err();
        server.join().unwrap();
        assert_eq!(error.delivery, Delivery::Answered);
    }

    #[tokio::test]
    async fn initiations_carry_the_configured_callback() {
        let record = format!(
            r#"{{"success":true,"message":"ok","timestamp":"x","data":{{"status":"AWAITING_DEPOSIT","type":"SWAP","reference":"{REFERENCE}","meta":{{}}}}}}"#
        );
        let (origin, server) = serve_once(Some(answer("200 OK", &record)));
        let request = InitiateRequest::Swap {
            reference: REFERENCE,
            from_asset: "polygon:usdc".into(),
            to_asset: "polygon:usdt".into(),
            amount: "25.5".into(),
            exact_output: false,
            wallet_address: "0xabc0000000000000000000000000000000000001".into(),
            refund_address: "0xabc0000000000000000000000000000000000002".into(),
            developer_fee: None,
        };
        let _ = client(origin)
            .with_payment_callback("https://deypay.app/api/v1/webhooks/onswitch")
            .initiate(&request)
            .await;
        let sent = body_of(&server.join().unwrap());
        assert_eq!(
            sent["callback_url"],
            "https://deypay.app/api/v1/webhooks/onswitch"
        );
    }

    #[tokio::test]
    async fn a_confirmation_is_the_providers_stated_status_only() {
        let confirmed = format!(
            r#"{{"success":true,"status":200,"message":"Payment confirmed successfully","timestamp":"2026-04-18T14:22:08.631Z","data":{{"reference":"{REFERENCE}","status":"PROCESSING"}}}}"#
        );
        let (origin, server) = serve_once(Some(answer("200 OK", &confirmed)));
        let answer_value = client(origin).confirm_payment(REFERENCE).await.unwrap();
        let request = server.join().unwrap();
        assert!(request.starts_with("POST /payment/confirm "), "{request}");
        assert_eq!(
            body_of(&request),
            serde_json::json!({ "reference": REFERENCE.to_string() })
        );
        assert_eq!(answer_value.value, "PROCESSING");
        // An answer about another reference is not this payment's evidence.
        let other = confirmed.replace(&REFERENCE.to_string(), &Uuid::nil().to_string());
        let (origin, server) = serve_once(Some(answer("200 OK", &other)));
        let error = client(origin).confirm_payment(REFERENCE).await.unwrap_err();
        server.join().unwrap();
        assert_eq!(error.delivery, Delivery::Uncertain);
        // A server failure leaves the outcome unknown: never resent.
        let (origin, server) = serve_once(Some(answer("502 Bad Gateway", "{}")));
        let error = client(origin).confirm_payment(REFERENCE).await.unwrap_err();
        server.join().unwrap();
        assert_eq!(error.delivery, Delivery::Uncertain);
        // An explicit refusal is an answer.
        let (origin, server) = serve_once(Some(answer(
            "400 Bad Request",
            r#"{"success":false,"message":"x","timestamp":"x","data":null}"#,
        )));
        let error = client(origin).confirm_payment(REFERENCE).await.unwrap_err();
        server.join().unwrap();
        assert_eq!(
            (error.kind, error.delivery),
            (ProviderErrorKind::InvalidRequest, Delivery::Answered)
        );
    }

    #[tokio::test]
    async fn history_pages_report_references_and_whether_more_exist() {
        let page = format!(
            r#"{{"success":true,"message":"ok","timestamp":"x","data":{{"data":[{{"reference":"{REFERENCE}","status":"COMPLETED"}},{{"reference":"not-a-uuid"}}],"page":1,"limit":100,"total":150,"pages":2}}}}"#
        );
        let (origin, server) = serve_once(Some(answer("200 OK", &page)));
        let (references, more) = client(origin).payment_history(1).await.unwrap().value;
        assert!(
            server
                .join()
                .unwrap()
                .starts_with("GET /payment/history?page=1&limit=100 ")
        );
        assert_eq!(references, vec![REFERENCE.to_string()]);
        assert!(more);
    }

    #[tokio::test]
    async fn corporate_balance_preserves_valid_lines_without_filling_gaps() {
        let body = r#"{"success":true,"data":{"breakdown":[
            {"id":"polygon:usdc","balance":0},
            {"id":"solana:usdc","balance":null},
            {"id":"solana:usdt","balance":"1.235678"}
        ]}}"#;
        let (origin, server) = serve_once(Some(answer("200 OK", body)));
        let result = client(origin)
            .wallet_balance("aaaaaaaaaaaaaaaaaaaaaaaa")
            .await
            .unwrap();
        server.join().unwrap();
        assert_eq!(
            result.value,
            vec![
                ("polygon:usdc".into(), "0".into()),
                ("solana:usdt".into(), "1.235678".into())
            ]
        );
    }

    /// OnSwitch's actual production answer (2026-12-09): `code` and `name`
    /// only, no country per entry, codes of 3, 5 and 6 characters with
    /// leading zeros, and two codes each returned for several institutions.
    #[tokio::test]
    async fn the_actual_directory_is_read_exactly_as_issued() {
        let body =
            include_str!("../../../../tests/fixtures/onswitch/institutions-ng-2026-12-09.json");
        let (origin, server) = serve_once(Some(answer("200 OK", body)));
        let list = client(origin).institutions("NG").await.unwrap().value;
        assert!(
            server
                .join()
                .unwrap()
                .starts_with("GET /institution?country=NG&currency=NGN&channel=BANK ")
        );
        assert_eq!(list.len(), 367);
        let codes: std::collections::BTreeSet<&str> =
            list.iter().map(|i| i.code.as_str()).collect();
        assert_eq!(codes.len(), 364);
        let named = |code: &str| -> Vec<&str> {
            list.iter()
                .filter(|i| i.code == code)
                .map(|i| i.name.as_str())
                .collect()
        };
        assert_eq!(named("000013"), ["Guaranty Trust Bank"]);
        assert_eq!(named("090267"), ["Kuda Microfinance Bank"]);
        assert_eq!(
            named("090567"),
            [
                "OK Microfinance Bank",
                "Flutterwave Microfinance Bank",
                "Orokam Microfinance Bank"
            ]
        );
        assert_eq!(named("100010"), ["Teasy International", "Teasy Mobile"]);
        for length in [3, 5, 6] {
            assert!(list.iter().any(|i| i.code.len() == length));
        }
        // The adapter reports duplicates as returned; deciding what a
        // conflicting code means is left to the directory refresh.
        assert!(named("13").is_empty() && named("58").is_empty());
        // A country field, if one is ever added, changes nothing.
        let (origin, server) = serve_once(Some(answer(
            "200 OK",
            r#"{"success":true,"data":[{"code":"000014","name":"Access Bank","country":"NG"}]}"#,
        )));
        let list = client(origin).institutions("NG").await.unwrap().value;
        server.join().unwrap();
        assert_eq!(list[0].code, "000014");
    }

    #[test]
    fn the_inactive_developer_fee_endpoints_are_never_called() {
        let forbidden = concat!("/develop", "er/");
        for source in [
            include_str!("payments.rs"),
            include_str!("mod.rs"),
            include_str!("http.rs"),
        ] {
            assert!(!source.contains(forbidden));
        }
    }
}
