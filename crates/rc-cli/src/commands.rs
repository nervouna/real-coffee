use crate::args::{CliCommand, CliError, PasswordSource, TwoFactorSource, usage_text};
use rc_core::api::{DeviceType, ServerUrl, TwoFactorAuth, VaultwardenClient};
use rc_core::crypto::{KdfConfig, normalize_email};
use rc_core::error::CoreError;
use rc_core::model::{CipherType, VaultFieldValue, VaultItem};
use rc_core::search::{SearchQuery, search_items};
use rc_core::secret::SecretString;
use rc_core::storage::VaultStorage;
use rc_core::totp::generate_totp_now;
use rc_core::vault::{DeviceInfo, SignInOutcome, VaultEngine, VaultStatus};
use serde::{Deserialize, Serialize};
use std::fmt::Write as _;
use std::fs;
use std::io::{self, BufRead, IsTerminal};
use std::path::{Path, PathBuf};

const REDACTED: &str = "[REDACTED]";
const CONFIG_FILE_NAME: &str = "config.json";
const DB_FILE_NAME: &str = "vault.sqlite";
const DEFAULT_PASSWORD_ENV: &str = "RC_MASTER_PASSWORD";

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CliConfig {
    server_url: String,
    device_identifier: String,
}

#[derive(Serialize)]
struct StatusOutput {
    status: &'static str,
    data_dir: String,
    server_url: Option<String>,
    email: Option<String>,
    kdf: Option<String>,
    last_sync_at_ms: Option<i64>,
    ciphers: usize,
    folders: usize,
}

#[derive(Serialize)]
struct SyncResultOutput {
    status: &'static str,
    signed_in: bool,
    email: String,
    server_url: String,
    ciphers: usize,
    folders: usize,
    collections: usize,
    synced_at_ms: i64,
}

#[derive(Serialize)]
struct LockOutput {
    status: &'static str,
    data_dir: String,
}

#[derive(Serialize)]
struct SearchOutput {
    revealed: bool,
    count: usize,
    items: Vec<SearchItemOutput>,
}

#[derive(Serialize)]
struct SearchItemOutput {
    id: String,
    #[serde(rename = "type")]
    item_type: &'static str,
    name: String,
    favorite: bool,
    deleted: bool,
    username: Option<String>,
    uris: Vec<String>,
    passkey_count: usize,
    password: Option<String>,
    totp: Option<String>,
    notes: Option<String>,
    fields: Vec<FieldOutput>,
    card: Option<CardOutput>,
    identity: Option<IdentityOutput>,
}

#[derive(Serialize)]
struct FieldOutput {
    name: Option<String>,
    kind: &'static str,
    value: Option<String>,
}

#[derive(Serialize)]
struct CardOutput {
    cardholder_name: Option<String>,
    brand: Option<String>,
    number: Option<String>,
    exp_month: Option<String>,
    exp_year: Option<String>,
    code: Option<String>,
}

#[derive(Serialize)]
struct IdentityOutput {
    first_name: Option<String>,
    last_name: Option<String>,
    email: Option<String>,
    username: Option<String>,
    ssn: Option<String>,
    passport_number: Option<String>,
    license_number: Option<String>,
}

#[derive(Serialize)]
struct TotpOutput {
    revealed: bool,
    item_id: String,
    item_name: String,
    code: String,
    period_seconds: u64,
    remaining_seconds: u64,
}

pub fn execute(command: CliCommand) -> Result<String, CliError> {
    match command {
        CliCommand::Version => Ok(format!("rc-cli {}", rc_core::version())),
        CliCommand::Help => Ok(usage_text().trim_end_matches('\n').to_owned()),
        CliCommand::Status { data_dir } => run_status(&data_dir),
        CliCommand::Login {
            data_dir,
            server,
            email,
            password,
            totp,
            remember,
        } => run_login(
            &data_dir,
            &server,
            &email,
            &password,
            totp.as_ref(),
            remember,
        ),
        CliCommand::Sync {
            data_dir,
            password,
            totp,
            remember,
        } => run_sync(&data_dir, &password, totp.as_ref(), remember),
        CliCommand::Search {
            data_dir,
            query,
            context_url,
            include_deleted,
            reveal,
            password,
        } => run_search(
            &data_dir,
            &query,
            context_url.as_deref(),
            include_deleted,
            reveal,
            &password,
        ),
        CliCommand::Totp {
            data_dir,
            target,
            reveal,
            password,
        } => run_totp(&data_dir, &target, reveal, &password),
        CliCommand::Lock { data_dir } => run_lock(&data_dir),
    }
}

fn config_path(data_dir: &Path) -> PathBuf {
    data_dir.join(CONFIG_FILE_NAME)
}

fn db_path(data_dir: &Path) -> PathBuf {
    data_dir.join(DB_FILE_NAME)
}

fn read_config(data_dir: &Path) -> Result<Option<CliConfig>, CliError> {
    let path = config_path(data_dir);
    if !path.exists() {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path)
        .map_err(|err| CliError::Runtime(format!("failed to read config: {err}")))?;
    let cfg: CliConfig = serde_json::from_str(&raw)
        .map_err(|err| CliError::Runtime(format!("invalid config JSON: {err}")))?;
    Ok(Some(cfg))
}

fn write_config(data_dir: &Path, cfg: &CliConfig) -> Result<(), CliError> {
    let raw = serde_json::to_string_pretty(cfg)
        .map_err(|err| CliError::Runtime(format!("failed to encode config: {err}")))?;
    fs::write(config_path(data_dir), format!("{raw}\n"))
        .map_err(|err| CliError::Runtime(format!("failed to write config: {err}")))
}

fn generate_device_id() -> Result<String, CliError> {
    let mut bytes = [0_u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|err| CliError::Runtime(format!("CSPRNG failure: {err}")))?;
    let mut hex = String::with_capacity(32);
    for byte in bytes {
        let _ = write!(hex, "{byte:02x}");
    }
    Ok(hex)
}

fn device_info(device_identifier: &str) -> DeviceInfo {
    DeviceInfo::new(
        DeviceType::MAC_OS_DESKTOP,
        device_identifier,
        concat!("rc-cli/", env!("CARGO_PKG_VERSION")),
    )
}

fn read_password(source: &PasswordSource) -> Result<SecretString, CliError> {
    match source {
        PasswordSource::Env(var_name) => read_secret_from_env(var_name),
        PasswordSource::Stdin => read_secret_from_stdin(),
        PasswordSource::Auto => {
            if let Ok(val) = std::env::var(DEFAULT_PASSWORD_ENV)
                && !val.is_empty()
            {
                return Ok(SecretString::from(val));
            }
            if !io::stdin().is_terminal() {
                return read_secret_from_stdin();
            }
            Err(CliError::Usage(format!(
                "master password required: pass --password-env <VAR>, set {DEFAULT_PASSWORD_ENV}, or pass --password-stdin"
            )))
        }
    }
}

fn read_secret_from_env(var_name: &str) -> Result<SecretString, CliError> {
    let val = std::env::var(var_name)
        .map_err(|_| CliError::Runtime(format!("environment variable {var_name} is not set")))?;
    if val.is_empty() {
        return Err(CliError::Runtime(format!(
            "environment variable {var_name} cannot be empty"
        )));
    }
    Ok(SecretString::from(val))
}

fn read_secret_from_stdin() -> Result<SecretString, CliError> {
    let mut line = String::new();
    let read = io::stdin().lock().read_line(&mut line).map_err(|err| {
        CliError::Runtime(format!("failed to read master password from stdin: {err}"))
    })?;
    if read == 0 {
        return Err(CliError::Runtime(
            "master password stdin stream was empty".to_owned(),
        ));
    }
    while line.ends_with(['\n', '\r']) {
        line.pop();
    }
    if line.is_empty() {
        return Err(CliError::Runtime(
            "master password from stdin cannot be empty".to_owned(),
        ));
    }
    Ok(SecretString::from(line))
}

fn read_two_factor(
    totp: Option<&TwoFactorSource>,
    remember: bool,
) -> Result<Option<TwoFactorAuth>, CliError> {
    let Some(src) = totp else {
        return Ok(None);
    };
    let secret = match src {
        TwoFactorSource::Code(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return Err(CliError::Usage("TOTP code cannot be empty".to_owned()));
            }
            SecretString::new(trimmed)
        }
        TwoFactorSource::Env(var_name) => read_secret_from_env(var_name)?,
    };
    Ok(Some(TwoFactorAuth::totp(secret, remember)))
}

fn status_label(status: VaultStatus) -> &'static str {
    match status {
        VaultStatus::SignedOut => "signed_out",
        VaultStatus::Locked => "locked",
        VaultStatus::Unlocked => "unlocked",
    }
}

fn format_kdf(kdf: KdfConfig) -> String {
    match kdf {
        KdfConfig::Pbkdf2 { iterations } => format!("pbkdf2(iterations={iterations})"),
        KdfConfig::Argon2id {
            iterations,
            memory_mb,
            parallelism,
        } => format!(
            "argon2id(iterations={iterations},memory_mb={memory_mb},parallelism={parallelism})"
        ),
    }
}

fn serialize_json<T: Serialize>(value: &T) -> Result<String, CliError> {
    serde_json::to_string_pretty(value)
        .map_err(|err| CliError::Runtime(format!("failed to format JSON output: {err}")))
}

fn offline_client(data_dir: &Path) -> Result<VaultwardenClient, CliError> {
    let url = if let Some(cfg) = read_config(data_dir)? {
        ServerUrl::parse_loopback_http(&cfg.server_url)?
    } else {
        ServerUrl::parse("https://vault.invalid")?
    };
    Ok(VaultwardenClient::new(url)?)
}

fn run_async<T, F>(future: F) -> Result<T, CliError>
where
    F: std::future::Future<Output = Result<T, CliError>>,
{
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|err| CliError::Runtime(format!("failed to start async runtime: {err}")))?;
    runtime.block_on(future)
}

fn run_status(data_dir: &Path) -> Result<String, CliError> {
    let cfg = read_config(data_dir)?;
    let server_url = cfg.map(|c| c.server_url);
    let sqlite_path = db_path(data_dir);
    if !sqlite_path.exists() {
        return serialize_json(&StatusOutput {
            status: "signed_out",
            data_dir: data_dir.display().to_string(),
            server_url,
            email: None,
            kdf: None,
            last_sync_at_ms: None,
            ciphers: 0,
            folders: 0,
        });
    }

    let storage = VaultStorage::open(&sqlite_path)?;
    let account = storage.load_account()?;
    let last_sync_at_ms = storage.last_sync_at_ms()?;
    let ciphers = storage.list_ciphers()?.len();
    let folders = storage.list_folders()?.len();
    let client = offline_client(data_dir)?;
    let engine = VaultEngine::new(storage, client)?;

    serialize_json(&StatusOutput {
        status: status_label(engine.status()),
        data_dir: data_dir.display().to_string(),
        server_url,
        email: account.as_ref().map(|a| a.email.clone()),
        kdf: account.as_ref().map(|a| format_kdf(a.kdf)),
        last_sync_at_ms,
        ciphers,
        folders,
    })
}

fn run_login(
    data_dir: &Path,
    server: &str,
    email: &str,
    password_source: &PasswordSource,
    totp: Option<&TwoFactorSource>,
    remember: bool,
) -> Result<String, CliError> {
    let server_url = ServerUrl::parse_loopback_http(server)?;
    let normalized_email = normalize_email(email);
    if normalized_email.is_empty() {
        return Err(CliError::Usage("email cannot be empty".to_owned()));
    }
    let password = read_password(password_source)?;
    let two_factor = read_two_factor(totp, remember)?;

    fs::create_dir_all(data_dir)
        .map_err(|err| CliError::Runtime(format!("failed to create data-dir: {err}")))?;
    let existing_cfg = read_config(data_dir)?;
    let device_identifier = match existing_cfg.as_ref() {
        Some(cfg) if !cfg.device_identifier.is_empty() => cfg.device_identifier.clone(),
        _ => generate_device_id()?,
    };
    let cfg = CliConfig {
        server_url: server_url.as_str().to_owned(),
        device_identifier,
    };

    let storage = VaultStorage::open(db_path(data_dir))?;
    let client = VaultwardenClient::new(server_url)?;
    let engine = VaultEngine::new(storage, client)?;
    let device = device_info(&cfg.device_identifier);

    let summary = run_async(async {
        match engine
            .sign_in(&normalized_email, &password, &device, two_factor)
            .await?
        {
            SignInOutcome::TwoFactorRequired(challenge) => {
                return Err(CliError::Runtime(format!(
                    "two-factor authentication required (totp supported: {}); pass --totp or --totp-env",
                    challenge.supports_totp()
                )));
            }
            SignInOutcome::Unlocked => {}
        }
        write_config(data_dir, &cfg)?;
        let summary = engine.sync().await?;
        engine.lock()?;
        Ok(summary)
    })?;

    serialize_json(&SyncResultOutput {
        status: status_label(engine.status()),
        signed_in: true,
        email: normalized_email,
        server_url: cfg.server_url,
        ciphers: summary.ciphers,
        folders: summary.folders,
        collections: summary.collections,
        synced_at_ms: summary.synced_at_ms,
    })
}

fn run_sync(
    data_dir: &Path,
    password_source: &PasswordSource,
    totp: Option<&TwoFactorSource>,
    remember: bool,
) -> Result<String, CliError> {
    let cfg = read_config(data_dir)?
        .ok_or_else(|| CliError::Runtime("no server configured; run login first".to_owned()))?;
    let sqlite_path = db_path(data_dir);
    if !sqlite_path.exists() {
        return Err(CliError::Runtime(
            "vault is signed out; run login first".to_owned(),
        ));
    }
    let storage = VaultStorage::open(&sqlite_path)?;
    let account = storage
        .load_account()?
        .ok_or_else(|| CliError::Runtime("vault is signed out; run login first".to_owned()))?;

    let password = read_password(password_source)?;
    let two_factor = read_two_factor(totp, remember)?;
    let server_url = ServerUrl::parse_loopback_http(&cfg.server_url)?;
    let client = VaultwardenClient::new(server_url)?;
    let engine = VaultEngine::new(storage, client)?;
    let device = device_info(&cfg.device_identifier);

    let summary = run_async(async {
        match engine
            .sign_in(&account.email, &password, &device, two_factor)
            .await?
        {
            SignInOutcome::TwoFactorRequired(challenge) => {
                return Err(CliError::Runtime(format!(
                    "two-factor authentication required (totp supported: {}); pass --totp or --totp-env",
                    challenge.supports_totp()
                )));
            }
            SignInOutcome::Unlocked => {}
        }
        let summary = engine.sync().await?;
        engine.lock()?;
        Ok(summary)
    })?;

    serialize_json(&SyncResultOutput {
        status: status_label(engine.status()),
        signed_in: true,
        email: account.email,
        server_url: cfg.server_url,
        ciphers: summary.ciphers,
        folders: summary.folders,
        collections: summary.collections,
        synced_at_ms: summary.synced_at_ms,
    })
}

fn open_unlocked_engine(
    data_dir: &Path,
    password_source: &PasswordSource,
) -> Result<VaultEngine, CliError> {
    let sqlite_path = db_path(data_dir);
    if !sqlite_path.exists() {
        return Err(CliError::Runtime("vault is signed out".to_owned()));
    }
    let storage = VaultStorage::open(&sqlite_path)?;
    if storage.load_account()?.is_none() {
        return Err(CliError::Runtime("vault is signed out".to_owned()));
    }
    let password = read_password(password_source)?;
    let client = offline_client(data_dir)?;
    let engine = VaultEngine::new(storage, client)?;
    engine.unlock_with_password(&password)?;
    Ok(engine)
}

fn run_search(
    data_dir: &Path,
    query: &str,
    context_url: Option<&str>,
    include_deleted: bool,
    reveal: bool,
    password_source: &PasswordSource,
) -> Result<String, CliError> {
    let engine = open_unlocked_engine(data_dir, password_source)?;
    let items = if include_deleted {
        engine.list_all_items()?
    } else {
        engine.list_items()?
    };
    let folders = engine.list_folders()?;
    engine.lock()?;

    let hits = search_items(
        &items,
        &SearchQuery {
            query,
            context_url,
            folders: &folders,
            include_deleted,
            ..Default::default()
        },
    );

    let out_items: Vec<SearchItemOutput> = hits
        .into_iter()
        .map(|hit| format_search_item(hit.item, reveal))
        .collect();

    serialize_json(&SearchOutput {
        revealed: reveal,
        count: out_items.len(),
        items: out_items,
    })
}

fn run_totp(
    data_dir: &Path,
    target: &str,
    reveal: bool,
    password_source: &PasswordSource,
) -> Result<String, CliError> {
    let engine = open_unlocked_engine(data_dir, password_source)?;
    let item = resolve_totp_item(&engine, target)?;
    engine.lock()?;

    let secret = item
        .login
        .as_ref()
        .and_then(|l| l.totp.as_ref())
        .ok_or_else(|| CliError::Runtime(format!("item {} has no TOTP configured", item.id)))?;
    let otp = generate_totp_now(secret)?;

    serialize_json(&TotpOutput {
        revealed: reveal,
        item_id: item.id,
        item_name: item.name,
        code: if reveal {
            otp.code.expose_secret().to_owned()
        } else {
            REDACTED.to_owned()
        },
        period_seconds: otp.period_seconds,
        remaining_seconds: otp.remaining_seconds,
    })
}

fn resolve_totp_item(engine: &VaultEngine, target: &str) -> Result<VaultItem, CliError> {
    match engine.get_item(target) {
        Ok(item) => return Ok(item),
        Err(CoreError::NotFound(_)) => {}
        Err(err) => return Err(err.into()),
    }

    let items = engine.list_items()?;
    let folders = engine.list_folders()?;
    let hits = search_items(
        &items,
        &SearchQuery {
            query: target,
            folders: &folders,
            ..Default::default()
        },
    );
    hits.into_iter()
        .map(|h| h.item.clone())
        .find(|item| {
            item.login
                .as_ref()
                .and_then(|l| l.totp.as_ref())
                .is_some_and(|t| !t.is_empty())
        })
        .ok_or_else(|| CliError::Runtime(format!("no TOTP item matching '{target}'")))
}

fn run_lock(data_dir: &Path) -> Result<String, CliError> {
    let sqlite_path = db_path(data_dir);
    if !sqlite_path.exists() {
        return Err(CliError::Runtime("vault is signed out".to_owned()));
    }
    let storage = VaultStorage::open(&sqlite_path)?;
    if storage.load_account()?.is_none() {
        return Err(CliError::Runtime("vault is signed out".to_owned()));
    }
    let client = offline_client(data_dir)?;
    let engine = VaultEngine::new(storage, client)?;
    engine.lock()?;

    serialize_json(&LockOutput {
        status: status_label(engine.status()),
        data_dir: data_dir.display().to_string(),
    })
}

fn item_type_label(cipher_type: CipherType) -> &'static str {
    match cipher_type {
        CipherType::LOGIN => "login",
        CipherType::SECURE_NOTE => "secure_note",
        CipherType::CARD => "card",
        CipherType::IDENTITY => "identity",
        CipherType::SSH_KEY => "ssh_key",
        _ => "other",
    }
}

fn maybe_secret_str(secret: Option<&SecretString>, reveal: bool) -> Option<String> {
    secret.map(|val| {
        if reveal {
            val.expose_secret().to_owned()
        } else {
            REDACTED.to_owned()
        }
    })
}

const CREDENTIAL_KEY_EXACT: &[&str] = &[
    "credential",
    "apikey",
    "apitoken",
    "secretkey",
    "accesskey",
    "accesstoken",
    "authtoken",
    "bearertoken",
    "clientsecret",
    "privatekey",
    "signingsecret",
    "webhooksecret",
    "token",
    "secret",
    "key",
    "pat",
    "personalaccesstoken",
    "password",
    "passwd",
    "secretaccesskey",
    "refreshkey",
    "refreshtoken",
    "encryptionkey",
];

const CREDENTIAL_KEY_SUFFIXES: &[&str] = &[
    "apikey",
    "apitoken",
    "secretkey",
    "accesstoken",
    "authtoken",
    "bearertoken",
    "clientsecret",
    "privatekey",
    "signingsecret",
    "webhooksecret",
    "token",
    "secret",
    "credential",
];

fn normalize_key_name(name: &str) -> String {
    name.trim()
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

fn is_credential_field_name(name: &str) -> bool {
    let norm = normalize_key_name(name);
    if norm.is_empty() {
        return false;
    }
    if CREDENTIAL_KEY_EXACT.contains(&norm.as_str()) {
        return true;
    }
    CREDENTIAL_KEY_SUFFIXES
        .iter()
        .any(|suffix| norm.ends_with(suffix))
}

fn format_search_item(item: &VaultItem, reveal: bool) -> SearchItemOutput {
    let login = item.login.as_ref();
    let username = login.and_then(|l| l.username.clone());
    let uris = login.map_or_else(Vec::new, |l| {
        l.uris.iter().filter_map(|u| u.uri.clone()).collect()
    });
    let passkey_count = login.map_or(0, |l| l.fido2_credentials.len());
    let password = maybe_secret_str(login.and_then(|l| l.password.as_ref()), reveal);
    let totp = maybe_secret_str(login.and_then(|l| l.totp.as_ref()), reveal);
    let notes = maybe_secret_str(item.notes.as_ref(), reveal);

    let fields = item
        .fields
        .iter()
        .map(|field| {
            let (kind, value) = match &field.value {
                VaultFieldValue::Text(v) => {
                    let secret_name = field.name.as_deref().is_some_and(is_credential_field_name);
                    if secret_name && !reveal && v.is_some() {
                        ("text", Some(REDACTED.to_owned()))
                    } else {
                        ("text", v.clone())
                    }
                }
                VaultFieldValue::Hidden(v) => ("hidden", maybe_secret_str(v.as_ref(), reveal)),
                VaultFieldValue::Boolean(v) => ("boolean", v.clone()),
                VaultFieldValue::Linked(v) => ("linked", v.clone()),
                VaultFieldValue::Other { value: v, .. } => {
                    ("other", maybe_secret_str(v.as_ref(), reveal))
                }
            };
            FieldOutput {
                name: field.name.clone(),
                kind,
                value,
            }
        })
        .collect();

    let card = item.card.as_ref().map(|c| CardOutput {
        cardholder_name: c.cardholder_name.clone(),
        brand: c.brand.clone(),
        number: maybe_secret_str(c.number.as_ref(), reveal),
        exp_month: c.exp_month.clone(),
        exp_year: c.exp_year.clone(),
        code: maybe_secret_str(c.code.as_ref(), reveal),
    });

    let identity = item.identity.as_ref().map(|id| IdentityOutput {
        first_name: id.first_name.clone(),
        last_name: id.last_name.clone(),
        email: id.email.clone(),
        username: id.username.clone(),
        ssn: maybe_secret_str(id.ssn.as_ref(), reveal),
        passport_number: maybe_secret_str(id.passport_number.as_ref(), reveal),
        license_number: maybe_secret_str(id.license_number.as_ref(), reveal),
    });

    SearchItemOutput {
        id: item.id.clone(),
        item_type: item_type_label(item.cipher_type),
        name: item.name.clone(),
        favorite: item.favorite,
        deleted: item.deleted_date.is_some(),
        username,
        uris,
        passkey_count,
        password,
        totp,
        notes,
        fields,
        card,
        identity,
    }
}
