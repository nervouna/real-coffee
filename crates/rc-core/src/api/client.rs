use crate::api::models::{
    AuthSession, LoginOutcome, LoginRequest, TwoFactorChallenge, TwoFactorProvider,
};
use crate::api::url::ServerUrl;
use crate::crypto::{KdfConfig, normalize_email};
use crate::error::CoreError;
use crate::model::{Cipher, CipherRequest, Folder, FolderRequest, SyncResponse};
use crate::secret::SecretString;
use reqwest::StatusCode;
use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
use reqwest::redirect::Policy;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;
use std::fmt;
use std::sync::OnceLock;
use std::time::Duration;

const DEFAULT_TIMEOUT: Duration = Duration::from_secs(30);
const REVISION_DATE_TIMEOUT: Duration = Duration::from_secs(3);
const USER_AGENT: &str = concat!("real-coffee/", env!("CARGO_PKG_VERSION"));
pub(crate) const BITWARDEN_CLIENT_VERSION: &str = "2026.11.1";
const CLIENT_VERSION_HEADER: &str = "bitwarden-client-version";

#[derive(Clone)]
pub struct VaultwardenClient {
    base_url: ServerUrl,
    http: reqwest::Client,
    trash_http: OnceLock<Result<reqwest::Client, CoreError>>,
}

impl fmt::Debug for VaultwardenClient {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VaultwardenClient")
            .field("base_url", &self.base_url)
            .finish_non_exhaustive()
    }
}

impl VaultwardenClient {
    pub fn new(base_url: ServerUrl) -> Result<Self, CoreError> {
        let http = Self::http_builder()
            .build()
            .map_err(|err| CoreError::Network(format!("failed to build HTTP client: {err}")))?;
        Ok(Self {
            base_url,
            http,
            trash_http: OnceLock::new(),
        })
    }

    fn http_builder() -> reqwest::ClientBuilder {
        let mut headers = HeaderMap::new();
        headers.insert(
            HeaderName::from_static(CLIENT_VERSION_HEADER),
            HeaderValue::from_static(BITWARDEN_CLIENT_VERSION),
        );
        reqwest::Client::builder()
            .redirect(Policy::none())
            .timeout(DEFAULT_TIMEOUT)
            .user_agent(USER_AGENT)
            .default_headers(headers)
    }

    #[must_use]
    pub fn base_url(&self) -> &ServerUrl {
        &self.base_url
    }

    pub async fn prelogin(&self, email: &str) -> Result<KdfConfig, CoreError> {
        let normalized_email = normalize_non_empty(email, "email")?;
        let url = self
            .base_url
            .endpoint(&["identity", "accounts", "prelogin"])?;
        let body = PreloginRequest {
            email: normalized_email,
        };
        let response = self
            .http
            .post(url)
            .json(&body)
            .send()
            .await
            .map_err(map_transport_error)?;

        let prelogin: PreloginResponse = decode_json_response(response, false).await?;
        KdfConfig::from_prelogin(
            prelogin.kdf,
            prelogin.kdf_iterations,
            prelogin.kdf_memory,
            prelogin.kdf_parallelism,
        )
    }

    pub async fn login(&self, request: &LoginRequest) -> Result<LoginOutcome, CoreError> {
        let email = normalize_non_empty(&request.email, "email")?;
        if request.master_password_hash.is_empty() {
            return Err(CoreError::InvalidInput(
                "master password hash cannot be empty".to_owned(),
            ));
        }
        let device_identifier = validate_non_empty(&request.device_identifier, "deviceIdentifier")?;
        let device_name = validate_non_empty(&request.device_name, "deviceName")?;

        let device_type = request.device_type.as_u8().to_string();
        let mut form = vec![
            ("grant_type", "password".to_owned()),
            ("username", email),
            (
                "password",
                request.master_password_hash.expose_secret().to_owned(),
            ),
            ("scope", "api offline_access".to_owned()),
            ("client_id", "desktop".to_owned()),
            ("deviceType", device_type),
            ("deviceIdentifier", device_identifier.to_owned()),
            ("deviceName", device_name.to_owned()),
        ];

        if let Some(two_factor) = &request.two_factor {
            if two_factor.token.is_empty() {
                return Err(CoreError::InvalidInput(
                    "two-factor token cannot be empty".to_owned(),
                ));
            }
            form.push(("twoFactorProvider", two_factor.provider.code().to_string()));
            form.push((
                "twoFactorToken",
                two_factor.token.expose_secret().to_owned(),
            ));
            if two_factor.remember {
                form.push(("twoFactorRemember", "1".to_owned()));
            }
        }

        let url = self.base_url.endpoint(&["identity", "connect", "token"])?;
        let response = self
            .http
            .post(url)
            .form(&form)
            .send()
            .await
            .map_err(map_transport_error)?;

        let status = response.status();
        let bytes = response.bytes().await.map_err(map_transport_error)?;

        if status.is_success() {
            let wire: TokenResponseWire = serde_json::from_slice(&bytes).map_err(|err| {
                CoreError::Serialization(format!("invalid token response: {err}"))
            })?;
            return Ok(LoginOutcome::Authenticated(wire.into_session()?));
        }

        if status == StatusCode::BAD_REQUEST
            && let Some(challenge) = parse_two_factor_challenge(&bytes)
        {
            return Ok(LoginOutcome::TwoFactorRequired(challenge));
        }

        Err(map_error_status(status, &bytes, true))
    }

    pub async fn refresh_token(
        &self,
        refresh_token: &SecretString,
    ) -> Result<AuthSession, CoreError> {
        if refresh_token.is_empty() {
            return Err(CoreError::InvalidInput(
                "refresh token cannot be empty".to_owned(),
            ));
        }

        let form = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refresh_token.expose_secret()),
        ];
        let url = self.base_url.endpoint(&["identity", "connect", "token"])?;
        let response = self
            .http
            .post(url)
            .form(&form)
            .send()
            .await
            .map_err(map_transport_error)?;

        let wire: TokenResponseWire = decode_json_response(response, true).await?;
        wire.into_session()
    }

    pub async fn sync(&self, access_token: &SecretString) -> Result<SyncResponse, CoreError> {
        let token = validate_access_token(access_token)?;
        let url = self.base_url.endpoint(&["api", "sync"])?;
        let response = self
            .http
            .get(url)
            .bearer_auth(token)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_json_response(response, false).await
    }

    pub async fn revision_date(&self, access_token: &SecretString) -> Result<i64, CoreError> {
        let token = validate_access_token(access_token)?;
        let url = self
            .base_url
            .endpoint(&["api", "accounts", "revision-date"])?;
        let response = self
            .http
            .get(url)
            .bearer_auth(token)
            .timeout(REVISION_DATE_TIMEOUT)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_json_response(response, false).await
    }

    pub async fn create_cipher(
        &self,
        access_token: &SecretString,
        cipher: &CipherRequest,
    ) -> Result<Cipher, CoreError> {
        let token = validate_access_token(access_token)?;
        let url = self.base_url.endpoint(&["api", "ciphers"])?;
        let response = self
            .http
            .post(url)
            .bearer_auth(token)
            .json(cipher)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_json_response(response, false).await
    }

    pub async fn update_cipher(
        &self,
        access_token: &SecretString,
        cipher_id: &str,
        cipher: &CipherRequest,
    ) -> Result<Cipher, CoreError> {
        let token = validate_access_token(access_token)?;
        let id = validate_non_empty(cipher_id, "cipher_id")?;
        let url = self.base_url.endpoint(&["api", "ciphers", id])?;
        let response = self
            .http
            .put(url)
            .bearer_auth(token)
            .json(cipher)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_json_response(response, false).await
    }

    pub async fn soft_delete_cipher(
        &self,
        access_token: &SecretString,
        cipher_id: &str,
    ) -> Result<(), CoreError> {
        let token = validate_access_token(access_token)?;
        let id = validate_non_empty(cipher_id, "cipher_id")?;
        let url = self.base_url.endpoint(&["api", "ciphers", id, "delete"])?;
        let response = self
            .http
            .put(url)
            .bearer_auth(token)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_empty_response(response).await
    }

    pub async fn restore_cipher(
        &self,
        access_token: &SecretString,
        cipher_id: &str,
    ) -> Result<Option<Cipher>, CoreError> {
        let token = validate_access_token(access_token)?;
        let id = validate_non_empty(cipher_id, "cipher_id")?;
        let url = self.base_url.endpoint(&["api", "ciphers", id, "restore"])?;
        let response = self
            .http
            .put(url)
            .bearer_auth(token)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_optional_json_response(response).await
    }

    pub async fn delete_cipher(
        &self,
        access_token: &SecretString,
        cipher_id: &str,
    ) -> Result<(), CoreError> {
        let token = validate_access_token(access_token)?;
        let id = validate_non_empty(cipher_id, "cipher_id")?;
        let url = self.base_url.endpoint(&["api", "ciphers", id])?;
        let response = self
            .http
            .delete(url)
            .bearer_auth(token)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_empty_response(response).await
    }

    async fn trash_request(
        &self,
        method: reqwest::Method,
        access_token: &SecretString,
        segments: &[&str],
    ) -> Result<reqwest::Response, CoreError> {
        let http = self.trash_http.get_or_init(|| {
            Self::http_builder()
                .retry(reqwest::retry::never())
                .build()
                .map_err(map_transport_error)
        });
        let token = validate_access_token(access_token)?;
        let url = self.base_url.endpoint(segments)?;
        let response = http
            .as_ref()
            .map_err(Clone::clone)?
            .request(method, url)
            .bearer_auth(token)
            .header(reqwest::header::CACHE_CONTROL, "no-cache, no-store")
            .send()
            .await
            .map_err(map_transport_error)?;
        if !response.status().is_success() {
            return Err(CoreError::Api {
                status: response.status().as_u16(),
                message: "trash request rejected".to_owned(),
            });
        }
        Ok(response)
    }

    async fn read_trash<T: DeserializeOwned>(
        &self,
        access_token: &SecretString,
        segments: &[&str],
    ) -> Result<T, CoreError> {
        let response = self
            .trash_request(reqwest::Method::GET, access_token, segments)
            .await?;
        if response.status() != StatusCode::OK {
            return Err(CoreError::Conflict("unexpected trash response".to_owned()));
        }
        let bytes = response.bytes().await.map_err(map_transport_error)?;
        serde_json::from_slice(&bytes)
            .map_err(|_| CoreError::Serialization("invalid trash response".to_owned()))
    }

    pub(crate) async fn sync_trash(
        &self,
        access_token: &SecretString,
    ) -> Result<SyncResponse, CoreError> {
        match self.read_trash(access_token, &["api", "sync"]).await {
            Err(CoreError::Api {
                status: 401 | 403, ..
            }) => Err(CoreError::Auth("trash refresh rejected".to_owned())),
            result => result,
        }
    }

    pub(crate) async fn read_trash_cipher(
        &self,
        access_token: &SecretString,
        id: &str,
    ) -> Result<Cipher, CoreError> {
        self.read_trash(access_token, &["api", "ciphers", id]).await
    }

    pub(crate) async fn delete_trash_cipher(
        &self,
        access_token: &SecretString,
        id: &str,
    ) -> Result<(), CoreError> {
        let response = self
            .trash_request(
                reqwest::Method::DELETE,
                access_token,
                &["api", "ciphers", id],
            )
            .await?;
        if !matches!(response.status(), StatusCode::OK | StatusCode::NO_CONTENT) {
            return Err(CoreError::Network("unconfirmed trash deletion".to_owned()));
        }
        let bytes = response.bytes().await.map_err(map_transport_error)?;
        if !bytes.iter().all(u8::is_ascii_whitespace) {
            return Err(CoreError::Serialization(
                "unexpected trash deletion response".to_owned(),
            ));
        }
        Ok(())
    }

    pub async fn create_folder(
        &self,
        access_token: &SecretString,
        folder: &FolderRequest,
    ) -> Result<Folder, CoreError> {
        let token = validate_access_token(access_token)?;
        let url = self.base_url.endpoint(&["api", "folders"])?;
        let response = self
            .http
            .post(url)
            .bearer_auth(token)
            .json(folder)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_json_response(response, false).await
    }

    pub(crate) async fn get_folder(
        &self,
        access_token: &SecretString,
        folder_id: &str,
    ) -> Result<Folder, CoreError> {
        let token = validate_access_token(access_token)?;
        let id = validate_non_empty(folder_id, "folder_id")?;
        let url = self.base_url.endpoint(&["api", "folders", id])?;
        let response = self
            .http
            .get(url)
            .bearer_auth(token)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_json_response(response, false).await
    }

    pub async fn update_folder(
        &self,
        access_token: &SecretString,
        folder_id: &str,
        folder: &FolderRequest,
    ) -> Result<Folder, CoreError> {
        let token = validate_access_token(access_token)?;
        let id = validate_non_empty(folder_id, "folder_id")?;
        let url = self.base_url.endpoint(&["api", "folders", id])?;
        let response = self
            .http
            .put(url)
            .bearer_auth(token)
            .json(folder)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_json_response(response, false).await
    }

    pub async fn delete_folder(
        &self,
        access_token: &SecretString,
        folder_id: &str,
    ) -> Result<(), CoreError> {
        let token = validate_access_token(access_token)?;
        let id = validate_non_empty(folder_id, "folder_id")?;
        let url = self.base_url.endpoint(&["api", "folders", id])?;
        let response = self
            .http
            .delete(url)
            .bearer_auth(token)
            .send()
            .await
            .map_err(map_transport_error)?;
        decode_empty_response(response).await
    }
}

#[derive(Serialize)]
struct PreloginRequest {
    email: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PreloginResponse {
    #[serde(alias = "Kdf")]
    kdf: u8,
    #[serde(alias = "KdfIterations")]
    kdf_iterations: u32,
    #[serde(default, alias = "KdfMemory")]
    kdf_memory: Option<u32>,
    #[serde(default, alias = "KdfParallelism")]
    kdf_parallelism: Option<u32>,
}

#[derive(Deserialize)]
struct TokenResponseWire {
    access_token: String,
    token_type: String,
    expires_in: u64,
    #[serde(default)]
    refresh_token: Option<String>,
    #[serde(default, alias = "Key", alias = "key")]
    encrypted_user_key: Option<String>,
    #[serde(default, alias = "PrivateKey", alias = "privateKey")]
    private_key: Option<String>,
    #[serde(default, alias = "TwoFactorToken", alias = "twoFactorToken")]
    two_factor_token: Option<String>,
    #[serde(default, alias = "Kdf", alias = "kdf")]
    kdf: Option<u8>,
    #[serde(default, alias = "KdfIterations", alias = "kdfIterations")]
    kdf_iterations: Option<u32>,
    #[serde(default, alias = "KdfMemory", alias = "kdfMemory")]
    kdf_memory: Option<u32>,
    #[serde(default, alias = "KdfParallelism", alias = "kdfParallelism")]
    kdf_parallelism: Option<u32>,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

impl TokenResponseWire {
    fn into_session(self) -> Result<AuthSession, CoreError> {
        if self.access_token.is_empty() {
            return Err(CoreError::Serialization(
                "token response missing access_token".to_owned(),
            ));
        }

        let kdf = match (self.kdf, self.kdf_iterations) {
            (Some(kdf_type), Some(iterations)) => Some(KdfConfig::from_prelogin(
                kdf_type,
                iterations,
                self.kdf_memory,
                self.kdf_parallelism,
            )?),
            _ => None,
        };

        Ok(AuthSession {
            access_token: SecretString::from(self.access_token),
            token_type: self.token_type,
            expires_in: self.expires_in,
            refresh_token: self.refresh_token.map(SecretString::from),
            encrypted_user_key: self.encrypted_user_key,
            private_key: self.private_key,
            two_factor_token: self.two_factor_token.map(SecretString::from),
            kdf,
            extra: self.extra,
        })
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum ProviderCodeWire {
    Int(u8),
    Str(String),
}

impl ProviderCodeWire {
    fn to_provider(&self) -> Option<TwoFactorProvider> {
        match self {
            Self::Int(code) => Some(TwoFactorProvider::from_code(*code)),
            Self::Str(text) => text.parse::<u8>().ok().map(TwoFactorProvider::from_code),
        }
    }
}

#[derive(Deserialize)]
struct TwoFactorChallengeWire {
    #[serde(default, alias = "TwoFactorProviders", alias = "twoFactorProviders")]
    providers: Option<Vec<ProviderCodeWire>>,
    #[serde(default, alias = "TwoFactorProviders2", alias = "twoFactorProviders2")]
    provider_data: BTreeMap<String, Value>,
    #[serde(default)]
    error: Option<String>,
    #[serde(default)]
    error_description: Option<String>,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

fn parse_two_factor_challenge(bytes: &[u8]) -> Option<TwoFactorChallenge> {
    let wire: TwoFactorChallengeWire = serde_json::from_slice(bytes).ok()?;
    let raw_providers = wire.providers?;
    let providers: Vec<TwoFactorProvider> = raw_providers
        .iter()
        .filter_map(ProviderCodeWire::to_provider)
        .collect();
    if providers.is_empty() {
        return None;
    }

    Some(TwoFactorChallenge {
        providers,
        provider_data: wire.provider_data,
        error: wire.error,
        error_description: wire.error_description,
        extra: wire.extra,
    })
}

fn normalize_non_empty(value: &str, field: &str) -> Result<String, CoreError> {
    let normalized = normalize_email(value);
    if normalized.is_empty() {
        return Err(CoreError::InvalidInput(format!("{field} cannot be empty")));
    }
    Ok(normalized)
}

fn validate_non_empty<'a>(value: &'a str, field: &str) -> Result<&'a str, CoreError> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(CoreError::InvalidInput(format!("{field} cannot be empty")));
    }
    Ok(trimmed)
}

fn validate_access_token(token: &SecretString) -> Result<&str, CoreError> {
    if token.is_empty() {
        return Err(CoreError::InvalidInput(
            "access token cannot be empty".to_owned(),
        ));
    }
    Ok(token.expose_secret())
}

fn map_transport_error(err: reqwest::Error) -> CoreError {
    CoreError::Network(err.without_url().to_string())
}

async fn decode_json_response<T: DeserializeOwned>(
    response: reqwest::Response,
    oauth_endpoint: bool,
) -> Result<T, CoreError> {
    let status = response.status();
    let bytes = response.bytes().await.map_err(map_transport_error)?;
    if !status.is_success() {
        return Err(map_error_status(status, &bytes, oauth_endpoint));
    }
    serde_json::from_slice(&bytes)
        .map_err(|err| CoreError::Serialization(format!("invalid JSON response: {err}")))
}

async fn decode_optional_json_response<T: DeserializeOwned>(
    response: reqwest::Response,
) -> Result<Option<T>, CoreError> {
    let status = response.status();
    let bytes = response.bytes().await.map_err(map_transport_error)?;
    if !status.is_success() {
        return Err(map_error_status(status, &bytes, false));
    }
    if bytes.iter().all(u8::is_ascii_whitespace) {
        return Ok(None);
    }
    serde_json::from_slice(&bytes)
        .map(Some)
        .map_err(|err| CoreError::Serialization(format!("invalid JSON response: {err}")))
}

async fn decode_empty_response(response: reqwest::Response) -> Result<(), CoreError> {
    let status = response.status();
    if status.is_success() {
        return Ok(());
    }
    let bytes = response.bytes().await.map_err(map_transport_error)?;
    Err(map_error_status(status, &bytes, false))
}

fn map_error_status(status: StatusCode, bytes: &[u8], oauth_endpoint: bool) -> CoreError {
    let message = extract_error_message(bytes, status);
    if status == StatusCode::UNAUTHORIZED
        || status == StatusCode::FORBIDDEN
        || (oauth_endpoint && status == StatusCode::BAD_REQUEST)
    {
        return CoreError::Auth(message);
    }
    CoreError::Api {
        status: status.as_u16(),
        message,
    }
}

fn extract_error_message(bytes: &[u8], status: StatusCode) -> String {
    if let Ok(value) = serde_json::from_slice::<Value>(bytes)
        && let Some(msg) = extract_json_error_message(&value)
    {
        return msg;
    }

    if let Ok(text) = std::str::from_utf8(bytes) {
        let trimmed = text.trim();
        if !trimmed.is_empty() {
            return trimmed.chars().take(256).collect();
        }
    }

    format!("HTTP {}", status.as_u16())
}

fn extract_json_error_message(value: &Value) -> Option<String> {
    for key in ["error_description", "Message", "message"] {
        if let Some(text) = non_empty_str(value.get(key)) {
            return Some(text.to_owned());
        }
    }

    if let Some(error_model) = value.get("ErrorModel").or_else(|| value.get("errorModel")) {
        for key in ["Message", "message"] {
            if let Some(text) = non_empty_str(error_model.get(key)) {
                return Some(text.to_owned());
            }
        }
    }

    if let Some(validation_errors) = value
        .get("ValidationErrors")
        .or_else(|| value.get("validationErrors"))
        .and_then(Value::as_object)
    {
        for items in validation_errors.values() {
            if let Some(arr) = items.as_array() {
                for item in arr {
                    if let Some(text) = non_empty_str(Some(item)) {
                        return Some(text.to_owned());
                    }
                }
            }
        }
    }

    non_empty_str(value.get("error")).map(str::to_owned)
}

fn non_empty_str(value: Option<&Value>) -> Option<&str> {
    value
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}
