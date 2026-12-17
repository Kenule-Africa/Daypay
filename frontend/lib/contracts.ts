// Response shapes of the implemented DeyPay APIs (API specification §§13–16,
// backend deypay-api profile.rs, login/controls.rs and legal.rs).

export type AccountStatus =
  | "registered"
  | "contact_unverified"
  | "contact_verified"
  | "kyc_required"
  | "kyc_pending"
  | "kyc_approved"
  | "kyc_rejected"
  | "restricted"
  | "suspended"
  | "closed";

export type ProfileImage = {
  version: string;
  content_type: "image/jpeg";
  width: number;
  height: number;
  updated_at: string;
};

export type Profile = {
  id: string;
  username: string;
  first_name: string;
  last_name: string;
  email: string;
  email_verified: boolean;
  phone: string;
  phone_verified: boolean;
  country_code: string;
  account_status: AccountStatus;
  names_editable: boolean;
  profile_image: ProfileImage | null;
  created_at: string;
  updated_at: string;
};

export type Preferences = {
  phone_discoverable: boolean;
  email_notifications: boolean;
  push_notifications: boolean;
  marketing_consent: boolean;
  updated_at: string | null;
};

export type PreferenceKey = Exclude<keyof Preferences, "updated_at">;

export type Session = {
  session_id: string;
  is_current: boolean;
  created_at: string;
  expires_at: string;
  /** Latest request on this session. */
  last_active_at?: string;
  /** Signed in with "Keep me signed in". */
  remembered?: boolean;
  /** Browser and system, as recorded at sign-in ("Chrome on Windows"). */
  device?: string | null;
};

/** GET /api/v1/auth/activity: the last 90 days of sign-in and security events. */
export type SecurityEvent = {
  occurred_at: string;
  activity: "sign_in" | "sign_in_failed" | "password_changed" | "password_change_failed" | "password_reset" | "session_ended" | "other";
  detail: "signed_out" | "revoked" | "password_changed" | "password_reset" | "account_changed" | "ended" | null;
  device: string | null;
  is_current: boolean;
};

export type LegalDocument = {
  document_id: string;
  title: string;
  version: string;
  sha256: string;
  status: "sandbox_draft" | "published";
  url: string;
};

export type LegalIndex = { scope: string; documents: LegalDocument[] };

export const TERMS_ID = "DEP-LEG-001";
export const PRIVACY_ID = "DEP-LEG-002";
export const CONSENT_WORDING_ID = "DEP-LEG-003";

export type ApiErrorBody = {
  error?: {
    code?: string;
    message?: string;
    /** `field`: the one field a refusal names, e.g. manual KYC (DEC-057). */
    /** `limit_usd`: the provider's payout bound for the corridor (DEC-058). */
    details?: {
      reason?: string;
      fields?: string[];
      field?: string;
      attempts_remaining?: number;
      locked_until?: string;
      limit_usd?: string | null;
    };
  };
};

// Transaction PIN (DEC-055), served by the isolated verifier.
export type TransactionPinStatus = { configured: boolean; locked_until: string | null };

// Wallet APIs (API §§18–19, backend deypay-api wallets.rs). Amounts are exact
// decimal strings from the DeyPay ledger; they are never computed here.
export type WalletStatus = "provisioning" | "active" | "restricted" | "suspended" | "closed";

export type WalletRestriction =
  | "wallet_provisioning"
  | "wallet_restricted"
  | "wallet_suspended"
  | "wallet_closed"
  | "account_restricted"
  | "kyc_required"
  | "asset_unavailable"
  | "asset_on_hold"
  | "financial_activity_not_enabled";

export type WalletBalance = { available: string; reserved: string; total: string };

export type Wallet = {
  id: string;
  asset: string;
  asset_name: string;
  status: WalletStatus;
  /** Null only while the wallet's ledger accounts are being opened. */
  balance: WalletBalance | null;
  ngn_rate?: string | null;
  restrictions: WalletRestriction[];
  /** What the customer can start now (DEC-059): eligibility, activations, routes and suspensions. */
  capabilities: {
    deposit: boolean;
    send: boolean;
    withdraw: boolean;
    add_money: boolean;
    cash_out: boolean;
    pay_anyone: boolean;
    convert: boolean;
  };
  created_at: string;
  updated_at: string;
};

export type AddressStatus = "active" | "pending" | "not_requested" | "unavailable";

export type WalletNetwork = {
  network: string;
  name: string;
  chain_family: "evm" | "solana";
  token_contract: string;
  token_decimals: number;
  memo_required: boolean;
  required_confirmations: number | null;
  deposit: {
    available: boolean;
    address_status: AddressStatus;
    address: { address: string; memo: string | null } | null;
  };
  withdrawal: { available: boolean };
};

export type WalletDetail = Wallet & { networks: WalletNetwork[] };

// Internal transfer APIs (API §§16.2, 20, 28; backend deypay-api transfers.rs).
// Amounts are exact decimal strings at the asset's accounting precision.
export type Recipient = {
  recipient_id: string;
  username: string;
  display_name: string | null;
  can_receive: boolean;
};

export type TransferChallenge = {
  challenge_id: string;
  operation_type: "internal_transfer";
  expires_at: string;
  verification_method: "confirmation";
  terms: {
    recipient: { id: string; username: string | null; display_name: string | null };
    asset: string;
    amount: string;
    fee: string;
    total: string | null;
    description: string | null;
  };
};

export type TransferProof = { authorization_token: string; expires_at: string };

export type TransactionStatus =
  | "created"
  | "awaiting_authorization"
  | "pending"
  | "processing"
  | "completed"
  | "failed"
  | "cancelled"
  | "under_review"
  | "pending_reconciliation"
  | "reversed"
  | "refunded";

export type Counterparty = { id: string; username: string | null; display_name: string | null };

export type TransferResult = {
  transaction_id: string;
  reference: string;
  type: "internal_transfer";
  status: TransactionStatus;
  asset: string;
  amount: string;
  fee: string;
  description: string | null;
  recipient: Counterparty;
  created_at: string;
  completed_at: string | null;
};

export type Transaction = {
  id: string;
  reference: string;
  type: "internal_transfer";
  status: TransactionStatus;
  direction: "debit" | "credit";
  source_asset: string;
  source_amount: string;
  destination_asset: string;
  destination_amount: string;
  fee: string;
  description: string | null;
  counterparty: Counterparty;
  created_at: string;
  completed_at: string | null;
};

// Deposit APIs (API §§19.6–19.7, 38; backend deypay-api deposits.rs). A
// deposit is never part of a balance until it is credited; balances come only
// from the wallet APIs.
export type DepositStage =
  | "detected"
  | "confirming"
  | "checking"
  | "credited"
  | "under_review"
  | "failed"
  | "reversed";

export type Deposit = {
  id: string;
  reference: string;
  type: "deposit";
  status: TransactionStatus;
  stage: DepositStage;
  asset: string;
  /** Exact decimal string; null only while an unrepresentable amount is under review. */
  amount: string | null;
  network: string;
  network_name: string;
  chain_family: "evm" | "solana";
  transaction_hash: string;
  address: string;
  memo: string | null;
  confirmations: number | null;
  required_confirmations: number | null;
  detected_at: string;
  credited_at: string | null;
  updated_at: string;
};

// Withdrawal and activity APIs (API §§21, 26; backend deypay-api
// withdrawals.rs). A withdrawal is executed by the provider only after its
// funds are reserved; its stage never claims completion before the network
// has finalised the transfer.
// DEC-062: `confirming` awaits the network; `recovering` and `delayed` are
// being resolved automatically (never sent twice); `under_review` is a hold.
export type WithdrawalStage =
  | "pending"
  | "processing"
  | "confirming"
  | "recovering"
  | "delayed"
  | "under_review"
  | "completed"
  | "failed"
  | "cancelled";

export type WithdrawalQuote = {
  quote_id: string;
  challenge_id: string;
  operation_type: "withdrawal";
  expires_at: string;
  verification_method: "confirmation";
  terms: {
    asset: string;
    network: string;
    network_name: string;
    chain_family: "evm" | "solana";
    destination_address: string;
    amount: string;
    network_fee: string;
    service_fee: string;
    total: string;
    receive: string;
    available: string;
  };
};

export type WithdrawalProof = { authorization_token: string; expires_at: string };

/**
 * An on-chain transfer to another DeyPay customer (POST
 * /api/v1/transfers/internal/quotes): the server picks the route the sender's
 * custodial holdings cover and quotes its actual fees. It is confirmed and
 * submitted through the withdrawal endpoints.
 */
export type InternalTransferQuote = {
  quote_id: string;
  challenge_id: string;
  operation_type: "internal_transfer";
  expires_at: string;
  verification_method: "confirmation";
  terms: {
    asset: string;
    network: string;
    network_name: string;
    chain_family: "evm" | "solana";
    recipient_username: string;
    amount: string;
    network_fee: string;
    service_fee: string;
    total: string;
    receive: string;
    available: string;
  };
};

/** Per network: when the custodial balance was last read from the chain. Never a balance. */
export type CustodyStatus = {
  asset: string;
  network: string;
  observed_at: string | null;
  synchronized: boolean;
  under_review: boolean;
};

export type Withdrawal = {
  id: string;
  reference: string;
  type: "withdrawal" | "internal_transfer";
  /** The recipient's username for an internal transfer. */
  recipient_username: string | null;
  stage: WithdrawalStage;
  asset: string;
  network: string;
  network_name: string;
  chain_family: "evm" | "solana";
  destination_address: string;
  amount: string;
  network_fee: string;
  service_fee: string;
  total: string;
  /** Present once the provider has broadcast the transfer. */
  transaction_hash: string | null;
  explorer_url: string | null;
  failure_code: "NOT_EXECUTED" | "CANCELLED" | null;
  cancellable: boolean;
  created_at: string;
  submitted_at: string | null;
  completed_at: string | null;
  updated_at: string;
};

/**
 * internal_transfer: sent on chain to a DeyPay user; incoming_transfer: on its
 * way to you, not yet credited; internal_receipt: credited from a DeyPay user;
 * ledger_transfer: an earlier ledger-only transfer.
 */
export type ActivityType =
  | "deposit"
  | "withdrawal"
  | "internal_transfer"
  | "incoming_transfer"
  | "internal_receipt"
  | "ledger_transfer"
  | "onramp"
  | "offramp"
  | "pay_anyone"
  | "conversion";

/** One entry of the unified history; statuses are customer-facing stages. */
export type ActivityItem = {
  id: string;
  type: ActivityType;
  /** `swap` is a conversion between the customer's own stablecoins. */
  direction: "in" | "out" | "swap";
  reference: string;
  status: string;
  asset: string;
  network: string | null;
  amount: string;
  fee: string;
  /** A withdrawal's recipient address or an internal transfer's other username. */
  counterparty: string | null;
  transaction_hash: string | null;
  occurred_at: string;
  /** The recipient bank's institution code for bank payments and cash-outs, exactly as stored. */
  bank_code?: string | null;
  /** A bank payment's verified account holder (DEC-057); null when no record holds it. */
  counterparty_name?: string | null;
  /** `self`: the customer's own account (a cash out); `third_party`: someone else's. */
  counterparty_relationship?: "self" | "third_party" | null;
  /** The naira leg, exact: paid out for a bank payment, paid in for an on-ramp. */
  fiat_amount?: string | null;
  fiat_currency?: string | null;
};

export type ActivityCursor = { before: string; before_id: string };

// In-app notifications (GET /api/v1/notifications). Built only from durable
// transaction and support events; never a promise of an outcome.
export type NotificationTone = "positive" | "neutral" | "caution" | "danger";

export type AppNotification = {
  id: string;
  type: string;
  category: "payment_activity" | "status_update" | "refund" | "support";
  tone: NotificationTone;
  title: string;
  body: string;
  /** An in-app path under /app, or null. */
  link: string | null;
  reference: string | null;
  required: boolean;
  email_status: string | null;
  created_at: string;
  read_at: string | null;
};

export type NotificationPreferences = {
  payment_activity: boolean;
  receipts: boolean;
  status_updates: boolean;
  market_updates: boolean;
  product_news: boolean;
  /** The account-wide email switch from Preferences. */
  email_notifications: boolean;
  marketing_consent: boolean;
  marketing_effective: { market_updates: boolean; product_news: boolean };
  updated_at: string | null;
};

// Payment requests and links (/api/v1/payment-links). Paid only by an
// ordinary confirmed internal transfer; the status is derived from it.
export type PaymentRequestStatus = "open" | "processing" | "paid" | "cancelled" | "expired";

export type PaymentRequest = {
  id: string;
  token: string;
  path: string;
  asset: "USDC" | "USDT";
  amount: string | null;
  description: string | null;
  status: PaymentRequestStatus;
  transaction_reference: string | null;
  expires_at: string;
  created_at: string;
  requester: { username: string | null };
};

/** What anyone holding a link sees (GET /api/v1/public/payment-links/{token}). */
export type PublicPaymentRequest = {
  requester: { username: string | null };
  asset: "USDC" | "USDT";
  amount: string | null;
  description: string | null;
  status: "open" | "paid" | "cancelled" | "expired";
  expires_at: string;
};

// Support cases (/api/v1/support/tickets).
export type SupportCategory =
  | "deposit_not_received"
  | "withdrawal_problem"
  | "bank_payment_problem"
  | "conversion_problem"
  | "pending_transaction"
  | "failed_transaction"
  | "refund_not_received"
  | "incorrect_payment_details"
  | "account_security"
  | "general";

export type SupportStatus = "open" | "in_progress" | "awaiting_customer" | "resolved" | "closed";

export type SupportMessage = { id: string; author: "customer" | "support"; body: string; created_at: string };

export type SupportCase = {
  id: string;
  reference: string;
  category: SupportCategory;
  subject: string;
  status: SupportStatus;
  priority: "normal" | "high";
  transaction_reference: string | null;
  created_at: string;
  updated_at: string;
  messages?: SupportMessage[];
};

// Automatic wallet onboarding (GET /api/v1/wallets/setup). Every stage comes
// from persisted provisioning state; the interface never infers progress
// from time.
export type WalletSetupStage =
  | "unavailable"
  | "account"
  | "wallet"
  | "addresses"
  | "retrying"
  | "attention"
  | "ready";

export type WalletSetup = {
  stage: WalletSetupStage;
  required_routes: number;
  ready_routes: number;
  /** Whether the customer may see the addresses now (KYC and deposit gates). */
  addresses_visible: boolean;
  /** When a failed route is retried automatically (UTC). */
  retry_at: string | null;
};

// NGN payments and conversion (Batch 2; backend deypay-core payments/orders.rs).
// Amounts are exact decimal strings; NGN has 2 decimals, USDC and USDT 6.
export type PaymentKind = "conversion" | "onramp" | "offramp" | "bank_payment";

/** One side of a payment: a stablecoin on a network, or NGN (network null). */
export type PaymentLeg = { currency: string; network: string | null; amount: string };

export type PaymentFee = {
  rate_bps: number;
  amount: string | null;
  currency: string | null;
  /** DEC-058: the DeyPay fee is inside the quoted amounts, never added to the total. Quotes only. */
  included?: boolean;
  /** DEC-058: the amount is the policy's expectation; the provider confirms it before anything moves. */
  estimated?: boolean;
};

export type PaymentQuote = {
  quote_id: string;
  /** Null for an on-ramp, which debits nothing and needs no confirmation. */
  challenge_id: string | null;
  operation_type: PaymentKind;
  expires_at: string;
  /** The API's clock when the quote was issued (DEC-057). */
  server_time?: string;
  verification_method: "confirmation" | "none";
  terms: {
    source: PaymentLeg;
    destination: PaymentLeg;
    exact_output: boolean;
    rate: string;
    fee: PaymentFee;
    provider_fee: string;
    /** The most the network cost of funding the payment can be; the actual cost is charged. */
    execution_cost: string;
    total_debit: string;
    /** DEC-058: the payment partner's per-payment band in USD, as last confirmed. */
    provider_limits?: { min_usd: string | null; max_usd: string | null } | null;
    /** DEC-058: the partner's own settlement estimate, e.g. "30-120 seconds". */
    settlement_estimate?: string | null;
    beneficiary: {
      id: string;
      bank_code: string | null;
      bank_name: string;
      account_number_masked: string;
      account_name: string;
    } | null;
  };
};

export type PaymentStage =
  | "pending"
  | "awaiting_payment"
  | "processing"
  | "finalizing"
  | "under_review"
  | "completed"
  | "failed"
  | "cancelled"
  | "expired";

export type PaymentInstructions = {
  account_number: string;
  account_name: string;
  bank_name: string;
  bank_code: string | null;
  amount_minor: string;
  currency: "NGN";
  precision: number;
};

export type PaymentOrder = {
  id: string;
  reference: string;
  type: PaymentKind;
  status: PaymentStage;
  source: PaymentLeg;
  destination: PaymentLeg;
  delivered_amount: string | null;
  rate: string | null;
  fee: PaymentFee;
  execution_cost: string | null;
  actual_execution_cost: string | null;
  total_debit: string | null;
  beneficiary: { bank_code: string | null; bank_name: string; account_number_masked: string; account_name: string } | null;
  payment_instructions: PaymentInstructions | null;
  instructions_expire_at: string | null;
  transaction_hash: string | null;
  explorer_url: string | null;
  /** Cash Out and Pay: the bank's NIP session reference, once the payment partner states it (detail only). */
  bank_session_id?: string | null;
  credited: boolean | null;
  /** The payment partner's own status, kept apart from DeyPay's `status`. */
  provider_status: string | null;
  /** On-ramp and conversion once the partner reports completion. */
  settlement_status: SettlementStatus | null;
  refund: PaymentRefund | null;
  failure_code: string | null;
  created_at: string;
  completed_at: string | null;
  updated_at: string;
  /** On-ramps only (DEC-059): the customer's report and DeyPay's checks. Never evidence of payment. */
  verification?: PaymentVerification | null;
};

/** Whether delivered stablecoins have been credited by the deposit pipeline. */
export type SettlementStatus = "awaiting_credit" | "delayed" | "credited";

/** Whether funds a failed payment spent have come back to the customer's wallet. */
export type RefundStatus =
  | "not_required"
  | "expected"
  | "detected"
  | "verifying"
  | "credited"
  | "partial"
  | "under_investigation"
  | "resolved";

export type PaymentRefund = {
  status: RefundStatus;
  expected_amount: string | null;
  credited_amount: string | null;
};

export type Bank = { code: string; name: string };

export type VerifiedAccount = {
  lookup_id: string;
  bank_code: string;
  bank_name: string;
  account_number_masked: string;
  account_name: string;
  verification_status: "verified";
};

export type Beneficiary = {
  id: string;
  type: "bank";
  /** `self`: the account name matches the customer's own; only these can receive a cash out. */
  relationship: "self" | "third_party";
  bank_code: string;
  bank_name: string;
  account_number_masked: string;
  account_name: string;
  holder_type: "individual" | "business";
  display_label: string | null;
  verified_at: string;
  verification_current: boolean;
  created_at: string;
  /** False for a recipient verified for one payment only: never listed among saved accounts (DEC-061). */
  saved?: boolean;
};

/** An operator's customer-facing notice about a paused or degraded service (DEC-059). */
export type ServiceNotice = {
  id: string;
  scope: "all" | "external_withdrawal" | "internal_transfer" | "onramp" | "offramp" | "pay_anyone" | "conversion";
  provider: string | null;
  severity: "maintenance" | "degraded" | "outage";
  title: string;
  message: string;
  published_at: string;
};

/** An on-ramp's verification progress (DEC-059). Only the order status is evidence of payment. */
export type PaymentVerification = {
  declared_at: string | null;
  confirmation_status: "queued" | "dispatched" | "acknowledged" | "refused" | "uncertain" | "not_eligible" | null;
  confirmation_provider_status: string | null;
  confirmation_answered_at: string | null;
  reason: string | null;
  last_checked_at: string | null;
  delayed: boolean;
  under_investigation: boolean;
  watch_until: string | null;
  issue: { case_reference: string; status: string | null; reported_at: string | null } | null;
};
