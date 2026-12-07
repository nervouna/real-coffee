use rc_core::api::ServerUrl;
use rc_core::crypto::{
    EncString, KdfConfig, UserKey, derive_master_key, derive_master_password_hash,
    stretch_master_key,
};
use rc_core::secret::SecretString;
use serde::Serialize;
use std::error::Error;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SendVerificationEmailRequest {
    email: String,
    name: String,
    receive_marketing_emails: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AsymmetricKeysRequest {
    public_key: String,
    encrypted_private_key: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RegisterFinishRequest {
    email: String,
    name: String,
    master_password_hash: String,
    master_password_hint: Option<String>,
    email_verification_token: String,
    user_symmetric_key: String,
    user_asymmetric_keys: AsymmetricKeysRequest,
    kdf: u8,
    kdf_iterations: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    kdf_memory: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    kdf_parallelism: Option<u32>,
}

pub async fn register_user(
    base_url: &ServerUrl,
    http: &reqwest::Client,
    email: &str,
    name: &str,
    password: &SecretString,
    kdf: KdfConfig,
    rsa_keypair: Option<(&str, &[u8])>,
) -> Result<SecretString, Box<dyn Error>> {
    let (public_key, private_key) =
        rsa_keypair.unwrap_or(("AAAA", b"e2e-rsa-private-key-placeholder".as_slice()));
    let master_key = derive_master_key(password, email, kdf)?;
    let password_hash = derive_master_password_hash(&master_key, password);
    let stretched = stretch_master_key(&master_key)?;
    let user_key = UserKey::generate()?;
    let wrapped_user_key = user_key.encrypt(&stretched)?.to_string();
    let wrapped_priv_key =
        EncString::encrypt(private_key, user_key.as_symmetric_key())?.to_string();

    let send_verif_url = base_url.endpoint(&[
        "identity",
        "accounts",
        "register",
        "send-verification-email",
    ])?;
    let verif_resp = http
        .post(send_verif_url)
        .json(&SendVerificationEmailRequest {
            email: email.to_owned(),
            name: name.to_owned(),
            receive_marketing_emails: false,
        })
        .send()
        .await?;
    assert!(
        verif_resp.status().is_success(),
        "send-verification-email failed with {}",
        verif_resp.status()
    );
    let raw_verif = verif_resp.text().await?;
    let verification_token = serde_json::from_str::<String>(&raw_verif)
        .unwrap_or_else(|_| raw_verif.trim().trim_matches('"').to_owned());

    let (kdf_type, kdf_iterations, kdf_memory, kdf_parallelism) = match kdf {
        KdfConfig::Pbkdf2 { iterations } => (KdfConfig::PBKDF2_TYPE, iterations, None, None),
        KdfConfig::Argon2id {
            iterations,
            memory_mb,
            parallelism,
        } => (
            KdfConfig::ARGON2ID_TYPE,
            iterations,
            Some(memory_mb),
            Some(parallelism),
        ),
    };

    let finish_url = base_url.endpoint(&["identity", "accounts", "register", "finish"])?;
    let finish_resp = http
        .post(finish_url)
        .json(&RegisterFinishRequest {
            email: email.to_owned(),
            name: name.to_owned(),
            master_password_hash: password_hash.expose_secret().to_owned(),
            master_password_hint: None,
            email_verification_token: verification_token,
            user_symmetric_key: wrapped_user_key,
            user_asymmetric_keys: AsymmetricKeysRequest {
                public_key: public_key.to_owned(),
                encrypted_private_key: wrapped_priv_key,
            },
            kdf: kdf_type,
            kdf_iterations,
            kdf_memory,
            kdf_parallelism,
        })
        .send()
        .await?;
    let finish_status = finish_resp.status();
    let finish_body = finish_resp.text().await.unwrap_or_default();
    assert!(
        finish_status.is_success(),
        "register/finish failed with {finish_status}: {finish_body}"
    );

    Ok(password_hash)
}
