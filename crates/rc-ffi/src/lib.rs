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
    analyze_vault, assess_password, build_api_key_item, core_version, extract_api_key_note,
    generate_passphrase, generate_password, generate_totp, generate_totp_now, is_api_key_note,
    matching_items, matching_items_with_mode, search_items, search_items_with_options, uris_match,
};
pub use types::{
    FfiApiKeyFieldSource, FfiApiKeyNote, FfiCharClassRule, FfiCipherType, FfiExtractedApiKeyField,
    FfiFieldType, FfiFrecencyEntry, FfiKdfConfig, FfiMatchedField, FfiPassphraseOptions,
    FfiPasswordAssessment, FfiPasswordOptions, FfiPasswordStrength, FfiReusedPasswordGroup,
    FfiSearchHit, FfiSearchOptions, FfiSessionTokens, FfiSignInOutcome, FfiSyncSummary,
    FfiTotpCode, FfiTwoFactorChallenge, FfiTwoFactorProvider, FfiUriMatchMode, FfiVaultCard,
    FfiVaultFido2Credential, FfiVaultField, FfiVaultFolder, FfiVaultIdentity, FfiVaultItem,
    FfiVaultLogin, FfiVaultLoginUri, FfiVaultPasswordHistory, FfiVaultProfile, FfiVaultSecureNote,
    FfiVaultStatus, FfiWatchtowerItemRef, FfiWatchtowerReport, FfiWeakPasswordFinding,
    FfiWeakPasswordReason, NewFfiApiKeyField, NewFfiApiKeyNote, NewFfiVaultItem,
};
