mod engine;
mod error;
mod functions;
mod types;

#[cfg(test)]
mod tests;

uniffi::setup_scaffolding!();

pub use engine::{FfiVaultEngine, new_engine, new_engine_with_device_type};
pub use error::FfiError;
pub use functions::{
    analyze_vault, assert_passkey_credential, assess_password, build_api_key_item, core_version,
    create_passkey_credential, extract_api_key_note, find_matching_passkeys, generate_passphrase,
    generate_password, generate_totp, generate_totp_now, is_api_key_note, matching_items,
    matching_items_with_mode, search_items, search_items_with_options, uris_match,
    verify_passkey_signature,
};
pub use types::{
    FfiApiKeyFieldSource, FfiApiKeyNote, FfiAssertPasskeyOutcome, FfiAssertPasskeyRequest,
    FfiAssertPasskeyResult, FfiCharClassRule, FfiCipherType, FfiCreatePasskeyOutcome,
    FfiCreatePasskeyRequest, FfiCreatePasskeyResult, FfiExtractedApiKeyField, FfiFieldType,
    FfiFrecencyEntry, FfiKdfConfig, FfiMatchedField, FfiPasskeyAlgorithm,
    FfiPasskeyClientDataInput, FfiPassphraseOptions, FfiPasswordAssessment, FfiPasswordOptions,
    FfiPasswordStrength, FfiReusedPasswordGroup, FfiSearchHit, FfiSearchOptions, FfiSessionTokens,
    FfiSignInOutcome, FfiSyncSummary, FfiTotpCode, FfiTwoFactorChallenge, FfiTwoFactorProvider,
    FfiUriMatchMode, FfiVaultCard, FfiVaultFido2Credential, FfiVaultField, FfiVaultFolder,
    FfiVaultIdentity, FfiVaultItem, FfiVaultLogin, FfiVaultLoginUri, FfiVaultPasskeyEntry,
    FfiVaultPasswordHistory, FfiVaultProfile, FfiVaultSecureNote, FfiVaultStatus,
    FfiWatchtowerItemRef, FfiWatchtowerReport, FfiWeakPasswordFinding, FfiWeakPasswordReason,
    NewFfiApiKeyField, NewFfiApiKeyNote, NewFfiVaultItem,
};
