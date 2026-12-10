mod support;

use rc_core::api::{DeviceType, ServerUrl, VaultwardenClient};
use rc_core::crypto::KdfConfig;
use rc_core::model::{NewVaultItem, VaultLogin, VaultLoginUri};
use rc_core::secret::SecretString;
use rc_core::storage::VaultStorage;
use rc_core::vault::{DeviceInfo, SignInOutcome, VaultEngine};
use std::error::Error;
use support::register_user;

type TestResult<T = ()> = Result<T, Box<dyn Error>>;

fn required_env(name: &str) -> TestResult<String> {
    std::env::var(name).map_err(|_| format!("{name} is not set").into())
}

#[tokio::test]
#[ignore = "requires live local Vaultwarden container; run ./scripts/test-e2e.sh --apple"]
async fn seeds_apple_e2e_account_with_one_login() -> TestResult {
    let base_url = ServerUrl::parse_loopback_http(&required_env("RC_VW_URL")?)?;
    let email = required_env("RC_APPLE_E2E_EMAIL")?;
    let write_email = required_env("RC_APPLE_E2E_WRITE_EMAIL")?;
    let password = SecretString::new(required_env("RC_APPLE_E2E_PASSWORD")?);
    let http = reqwest::Client::new();
    let kdf = KdfConfig::Pbkdf2 {
        iterations: 600_000,
    };

    register_user(
        &base_url,
        &http,
        &email,
        "Apple E2E User",
        &password,
        kdf,
        None,
    )
    .await?;

    register_user(
        &base_url,
        &http,
        &write_email,
        "Apple E2E Write User",
        &password,
        kdf,
        None,
    )
    .await?;

    let dir = std::env::temp_dir().join(format!("rc-apple-seed-{}", std::process::id()));
    std::fs::create_dir_all(&dir)?;
    let outcome = async {
        let storage = VaultStorage::open(dir.join("seed.sqlite"))?;
        let engine = VaultEngine::new(storage, VaultwardenClient::new(base_url.clone())?)?;
        let device = DeviceInfo::new(
            DeviceType::MAC_OS_DESKTOP,
            format!("rc-apple-seed-{}", std::process::id()),
            "real-coffee-apple-seed",
        );
        let signed_in = engine.sign_in(&email, &password, &device, None).await?;
        assert_eq!(signed_in, SignInOutcome::Unlocked);
        let item = NewVaultItem::login(
            "Apple E2E Login",
            VaultLogin {
                username: Some("apple-e2e-user".to_owned()),
                password: None,
                totp: None,
                uris: vec![VaultLoginUri {
                    uri: Some("https://apple-e2e.example.test".to_owned()),
                    match_type: None,
                }],
                password_revision_date: None,
                fido2_credentials: Vec::new(),
            },
        );
        engine.create_item(&item, None).await?;
        TestResult::Ok(())
    }
    .await;
    let _ = std::fs::remove_dir_all(&dir);
    outcome
}
