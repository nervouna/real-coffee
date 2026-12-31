mod engine;
mod error;
mod functions;
mod types;

#[cfg(test)]
mod tests;

uniffi::setup_scaffolding!();

pub use engine::{
    FfiTrashAuthorization, FfiTrashCancellation, FfiVaultEngine, new_engine,
    new_engine_with_device_type,
};
pub use error::FfiError;
pub use functions::{
    analyze_dotenv, analyze_vault, api_credential_expires_name, api_credential_marker_name,
    api_credential_marker_value, assert_passkey_credential, assess_password, classify_item_change,
    core_version, create_passkey_credential, find_matching_passkeys, generate_passphrase,
    generate_password, generate_ssh_key, generate_totp, generate_totp_now, import_ssh_key,
    matching_items, matching_items_with_mode, new_api_credential_item, search_items,
    search_items_with_options, uris_match, verify_passkey_signature,
};
pub use types::{
    FfiAssertPasskeyOutcome, FfiAssertPasskeyRequest, FfiAssertPasskeyResult, FfiCharClassRule,
    FfiCipherType, FfiCreatePasskeyOutcome, FfiCreatePasskeyRequest, FfiCreatePasskeyResult,
    FfiDotenvAnalysis, FfiDotenvDiagnostic, FfiDotenvDiagnosticKind, FfiDotenvKind,
    FfiDotenvOccurrence, FfiExpiringCredential, FfiFieldType, FfiFrecencyEntry, FfiItemChange,
    FfiKdfConfig, FfiMatchedField, FfiPasskeyAlgorithm, FfiPasskeyClientDataInput,
    FfiPassphraseOptions, FfiPasswordAssessment, FfiPasswordOptions, FfiPasswordStrength,
    FfiReusedPasswordGroup, FfiSearchHit, FfiSearchOptions, FfiSessionTokens, FfiSignInOutcome,
    FfiSshKeyMaterial, FfiSyncIfChangedOutcome, FfiSyncSummary, FfiTotpCode, FfiTrashOutcome,
    FfiTwoFactorChallenge, FfiTwoFactorProvider, FfiUriMatchMode, FfiUtf8Range, FfiVaultCard,
    FfiVaultFido2Credential, FfiVaultField, FfiVaultFolder, FfiVaultIdentity, FfiVaultItem,
    FfiVaultLogin, FfiVaultLoginUri, FfiVaultPasskeyEntry, FfiVaultPasswordHistory,
    FfiVaultProfile, FfiVaultSecureNote, FfiVaultSshKey, FfiVaultStatus, FfiWatchtowerItemRef,
    FfiWatchtowerReport, FfiWeakPasswordFinding, FfiWeakPasswordReason, NewFfiVaultItem,
};
