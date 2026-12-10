mod support;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use rc_core::api::{DeviceType, ServerUrl, VaultwardenClient};
use rc_core::crypto::KdfConfig;
use rc_core::model::{
    NewVaultItem, VaultCard, VaultField, VaultFieldValue, VaultIdentity, VaultItem, VaultLogin,
    VaultLoginUri, VaultSshKey,
};
use rc_core::secret::SecretString;
use rc_core::storage::VaultStorage;
use rc_core::vault::{DeviceInfo, SignInOutcome, VaultEngine};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::collections::HashSet;
use std::error::Error;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};
use support::register_user;

type TestResult<T = ()> = Result<T, Box<dyn Error>>;

const PASSWORD_ENV: &str = "RC_INTEROP_MASTER_PASSWORD";
const INITIAL_PASSWORD: &str = "Interop-Initial-Password-1";
const ROTATED_PASSWORD: &str = "Interop-Rotated-Password-2";
const FOLDER_NAME: &str = "Interop folder — 文件夹 Ordner";
const ATTACHMENT_NAME: &str = "interop-attachment.txt";
const CLI_WORDS: &[&str] = &[
    "config",
    "server",
    "login",
    "sync",
    "create",
    "get",
    "edit",
    "list",
    "item",
    "items",
    "folder",
    "attachment",
];

const TOP_LEVEL_KEYS: &[&str] = &[
    "object",
    "id",
    "organizationId",
    "folderId",
    "type",
    "reprompt",
    "name",
    "notes",
    "favorite",
    "fields",
    "login",
    "secureNote",
    "card",
    "identity",
    "sshKey",
    "collectionIds",
    "revisionDate",
    "creationDate",
    "deletedDate",
    "passwordHistory",
    "key",
];
const LOGIN_KEYS: &[&str] = &[
    "username",
    "password",
    "totp",
    "uris",
    "passwordRevisionDate",
    "fido2Credentials",
];
const URI_KEYS: &[&str] = &["uri", "match"];
const FIELD_KEYS: &[&str] = &["name", "value", "type", "linkedId"];
const HISTORY_KEYS: &[&str] = &["password", "lastUsedDate"];
const SECURE_NOTE_KEYS: &[&str] = &["type"];
const CARD_KEYS: &[&str] = &[
    "cardholderName",
    "brand",
    "number",
    "expMonth",
    "expYear",
    "code",
];
const IDENTITY_KEYS: &[&str] = &[
    "title",
    "firstName",
    "middleName",
    "lastName",
    "address1",
    "address2",
    "address3",
    "city",
    "state",
    "postalCode",
    "country",
    "company",
    "email",
    "phone",
    "ssn",
    "username",
    "passportNumber",
    "licenseNumber",
];
const SSH_KEY_KEYS: &[&str] = &["privateKey", "publicKey", "keyFingerprint"];

const RC_LOGIN_PASSWORD: &str = "Interop-RC-Created-Login-Password-1";
const RC_LOGIN_TOTP: &str =
    "otpauth://totp/Interop:rc-created%40example.com?secret=JBSWY3DPEHPK3PXP&issuer=Interop";
const SECURE_NOTE_FIELD_NAME: &str = "Secret field";
const SECURE_NOTE_FIELD_INITIAL: &str = "secret-field-initial";
const LOGIN_EDIT_NAME: &str = "Interop login — edited by rc-core";
const LOGIN_EDIT_NOTES: &str = "Login notes edited by rc-core";
const LOGIN_EDIT_PASSWORD: &str = "Interop-RC-Edited-Login-Password-3";
const SECURE_NOTE_EDIT_NAME: &str = "Interop secure note — edited by rc-core";
const SECURE_NOTE_EDIT_NOTES: &str = "Secure note body edited by rc-core";
const SECURE_NOTE_EDIT_FIELD_VALUE: &str = "secret-field-edited-by-rc-core";
const CARD_EDIT_NAME: &str = "Interop card — edited by rc-core";
const CARD_EDIT_NOTES: &str = "Card notes edited by rc-core";
const CARD_EDIT_NUMBER: &str = "4222222222222";
const IDENTITY_EDIT_NAME: &str = "Interop identity — edited by rc-core";
const IDENTITY_EDIT_NOTES: &str = "Identity notes edited by rc-core";
const IDENTITY_EDIT_SSN: &str = "111-11-1111";
const SSH_EDIT_NAME: &str = "Interop SSH key — edited by rc-core";
const SSH_EDIT_NOTES: &str = "SSH key notes edited by rc-core";

struct Report {
    label: &'static str,
    failed: Vec<String>,
}

impl Report {
    fn new(label: &'static str) -> Self {
        Self {
            label,
            failed: Vec::new(),
        }
    }

    fn emit(&self, status: &str, case: &str, detail: &str) {
        let separator = if detail.is_empty() { "" } else { ": " };
        let mut out = std::io::stdout().lock();
        let _ = writeln!(
            out,
            "[interop {}] {status} {case}{separator}{detail}",
            self.label
        );
    }

    fn record(&mut self, case: &str, outcome: Result<(), String>) {
        match outcome {
            Ok(()) => self.emit("PASS", case, ""),
            Err(detail) => {
                self.emit("FAIL", case, &detail);
                self.failed.push(case.to_owned());
            }
        }
    }

    fn unsupported(&self, case: &str, detail: &str) {
        self.emit("UNSUPPORTED", case, detail);
    }

    fn skip(&self, case: &str, reason: &str) {
        self.emit("SKIP", case, reason);
    }

    fn finish(self) -> TestResult {
        if self.failed.is_empty() {
            return Ok(());
        }
        Err(format!(
            "{} interop case(s) failed for the {} account: {}",
            self.failed.len(),
            self.label,
            self.failed.join(", ")
        )
        .into())
    }
}

struct OfficialCli {
    wrapper: PathBuf,
    appdata: PathBuf,
    session: Option<SecretString>,
}

impl OfficialCli {
    fn new(appdata: PathBuf) -> TestResult<Self> {
        let wrapper = PathBuf::from(required_env("RC_INTEROP_BW")?);
        std::fs::create_dir_all(&appdata)?;
        Ok(Self {
            wrapper,
            appdata,
            session: None,
        })
    }

    fn run(
        &self,
        args: &[&str],
        stdin: Option<&[u8]>,
        password: Option<&SecretString>,
    ) -> TestResult<Value> {
        let mut command = Command::new(&self.wrapper);
        command
            .arg(&self.appdata)
            .args(args)
            .args(["--response", "--nointeraction"])
            .env_remove("BW_SESSION")
            .env_remove(PASSWORD_ENV)
            .stdin(if stdin.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        if let Some(session) = &self.session {
            command.env("BW_SESSION", session.expose_secret());
        }
        if let Some(password) = password {
            command.env(PASSWORD_ENV, password.expose_secret());
        }
        let mut child = command.spawn()?;
        if let Some(input) = stdin {
            child
                .stdin
                .take()
                .ok_or("the CLI stdin is not piped")?
                .write_all(input)?;
        }
        let output = child.wait_with_output()?;
        let verb = args
            .iter()
            .take(2)
            .copied()
            .filter(|arg| CLI_WORDS.contains(arg))
            .collect::<Vec<_>>()
            .join(" ");
        let Ok(response) = serde_json::from_slice::<Value>(&output.stdout) else {
            let stderr = String::from_utf8_lossy(&output.stderr);
            let first_line = stderr.lines().next().unwrap_or_default();
            return Err(format!(
                "bw {verb} exited with {} without a JSON response ({first_line})",
                output.status
            )
            .into());
        };
        if response["success"] != json!(true) {
            let message = response["message"].as_str().unwrap_or("no message");
            return Err(format!("bw {verb} failed: {message}").into());
        }
        Ok(response["data"].clone())
    }

    fn run_with_json(&self, args: &[&str], body: &Value) -> TestResult<Value> {
        let encoded = STANDARD.encode(serde_json::to_vec(body)?);
        self.run(args, Some(encoded.as_bytes()), None)
    }
}

struct OfficialItem {
    case: &'static str,
    id: String,
    requested: Value,
}

fn required_env(name: &str) -> TestResult<String> {
    std::env::var(name)
        .map_err(|_| format!("{name} is not set; run ./scripts/test-e2e.sh --interop").into())
}

fn vaultwarden_url() -> String {
    std::env::var("RC_VW_URL").unwrap_or_else(|_| "http://127.0.0.1:18080".to_owned())
}

fn now_nanos() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
}

fn fresh_scratch_dir(label: &str) -> TestResult<PathBuf> {
    let root = PathBuf::from(required_env("RC_INTEROP_SCRATCH")?);
    let dir = root.join(format!("{label}-{}-{}", std::process::id(), now_nanos()));
    std::fs::create_dir_all(&dir)?;
    Ok(dir)
}

fn run_tool(command: &mut Command) -> TestResult<String> {
    let output = command.stdin(Stdio::null()).output()?;
    if !output.status.success() {
        return Err(format!("{command:?} exited with {}", output.status).into());
    }
    Ok(String::from_utf8(output.stdout)?)
}

fn generate_ssh_key(dir: &Path) -> TestResult<Value> {
    let private_path = dir.join("id_ed25519");
    run_tool(
        Command::new("ssh-keygen")
            .args(["-q", "-t", "ed25519", "-N", "", "-C", "interop", "-f"])
            .arg(&private_path),
    )?;
    let public_path = private_path.with_extension("pub");
    let listing = run_tool(
        Command::new("ssh-keygen")
            .args(["-l", "-E", "sha256", "-f"])
            .arg(&public_path),
    )?;
    let fingerprint = listing
        .split_whitespace()
        .nth(1)
        .ok_or("ssh-keygen printed no fingerprint")?;
    Ok(json!({
        "privateKey": std::fs::read_to_string(&private_path)?,
        "publicKey": std::fs::read_to_string(&public_path)?.trim(),
        "keyFingerprint": fingerprint,
    }))
}

fn generate_account_keypair(dir: &Path) -> TestResult<(String, Vec<u8>)> {
    let generated_path = dir.join("account-generated-key.der");
    run_tool(
        Command::new("openssl")
            .args([
                "genpkey",
                "-algorithm",
                "RSA",
                "-pkeyopt",
                "rsa_keygen_bits:2048",
                "-outform",
                "DER",
                "-out",
            ])
            .arg(&generated_path),
    )?;
    let private_path = dir.join("account-private-key.der");
    run_tool(
        Command::new("openssl")
            .args([
                "pkcs8", "-topk8", "-nocrypt", "-inform", "DER", "-outform", "DER", "-in",
            ])
            .arg(&generated_path)
            .arg("-out")
            .arg(&private_path),
    )?;
    std::fs::remove_file(&generated_path)?;
    let public_path = dir.join("account-public-key.der");
    run_tool(
        Command::new("openssl")
            .args([
                "pkey", "-inform", "DER", "-pubout", "-outform", "DER", "-in",
            ])
            .arg(&private_path)
            .arg("-out")
            .arg(&public_path),
    )?;
    let private_key = std::fs::read(&private_path)?;
    std::fs::remove_file(&private_path)?;
    Ok((STANDARD.encode(std::fs::read(&public_path)?), private_key))
}

fn large_note() -> String {
    let line = "Interop note line — 多字节文本 ✓ Ünïcödé עברית 🔐\n";
    line.repeat(5_000 / line.len() + 1)
}

fn login_body() -> Value {
    json!({
        "type": 1,
        "name": "Interop login — Größe 登录",
        "notes": "Login notes ✓",
        "login": {
            "username": "alice@example.com",
            "password": INITIAL_PASSWORD,
            "totp": "otpauth://totp/Interop:alice%40example.com?secret=JBSWY3DPEHPK3PXP&issuer=Interop",
            "uris": [
                { "uri": "https://default.example.com/login", "match": null },
                { "uri": "https://domain.example.com", "match": 0 },
                { "uri": "https://host.example.com:8443", "match": 1 },
                { "uri": "https://starts.example.com/path", "match": 2 },
                { "uri": "https://exact.example.com/page", "match": 3 },
                { "uri": "^https://regex\\.example\\.com/.*$", "match": 4 },
                { "uri": "https://never.example.com", "match": 5 }
            ]
        }
    })
}

fn custom_fields_body() -> Value {
    json!({
        "type": 1,
        "name": "Interop custom fields",
        "login": { "username": "fields-user", "password": "fields-password" },
        "fields": [
            { "name": "Text field", "value": "text value ✓", "type": 0 },
            { "name": "Hidden field", "value": "hidden value", "type": 1 },
            { "name": "Boolean field", "value": "true", "type": 2 },
            { "name": "Linked username", "value": null, "type": 3, "linkedId": 100 },
            { "name": "Linked password", "value": null, "type": 3, "linkedId": 101 }
        ]
    })
}

fn secure_note_body(name: &str, notes: &str) -> Value {
    json!({
        "type": 2,
        "name": name,
        "notes": notes,
        "secureNote": { "type": 0 }
    })
}

fn card_body() -> Value {
    json!({
        "type": 3,
        "name": "Interop card",
        "notes": "Card notes",
        "card": {
            "cardholderName": "Alice Example",
            "brand": "Visa",
            "number": "4111111111111111",
            "expMonth": "12",
            "expYear": "2030",
            "code": "123"
        }
    })
}

fn identity_body() -> Value {
    json!({
        "type": 4,
        "name": "Interop identity",
        "notes": "Identity notes",
        "identity": {
            "title": "Dr",
            "firstName": "Alice",
            "middleName": "B",
            "lastName": "Example",
            "address1": "1 Example Street",
            "address2": "Suite 2",
            "address3": "Floor 3",
            "city": "Example City",
            "state": "EX",
            "postalCode": "12345",
            "country": "NL",
            "company": "Example Corp",
            "email": "alice@example.com",
            "phone": "+31 20 000 0000",
            "ssn": "000-00-0000",
            "username": "alice-identity",
            "passportNumber": "X0000000",
            "licenseNumber": "L-0000000"
        }
    })
}

fn secure_note_with_field_body(name: &str, notes: &str) -> Value {
    json!({
        "type": 2,
        "name": name,
        "notes": notes,
        "secureNote": { "type": 0 },
        "fields": [
            { "name": SECURE_NOTE_FIELD_NAME, "value": SECURE_NOTE_FIELD_INITIAL, "type": 1 }
        ]
    })
}

fn simple_login_body(name: &str) -> Value {
    json!({
        "type": 1,
        "name": name,
        "login": { "username": "simple-user", "password": "simple-password" }
    })
}

fn create_item(cli: &OfficialCli, case: &'static str, body: Value) -> TestResult<OfficialItem> {
    let created = cli.run_with_json(&["create", "item"], &body)?;
    let id = created["id"]
        .as_str()
        .ok_or("bw create item returned no id")?
        .to_owned();
    Ok(OfficialItem {
        case,
        id,
        requested: body,
    })
}

fn rotate_password(cli: &OfficialCli, item: &mut OfficialItem) -> TestResult {
    let mut current = cli.run(&["get", "item", &item.id], None, None)?;
    current["login"]["password"] = json!(ROTATED_PASSWORD);
    cli.run_with_json(&["edit", "item", &item.id], &current)?;
    item.requested["login"]["password"] = json!(ROTATED_PASSWORD);
    item.requested["passwordHistory"] = json!([{ "password": INITIAL_PASSWORD }]);
    Ok(())
}

fn attach_file(cli: &OfficialCli, dir: &Path, item: &mut OfficialItem) -> TestResult {
    let file = dir.join(ATTACHMENT_NAME);
    std::fs::write(&file, "interop attachment body\n")?;
    let path = file.to_str().ok_or("the scratch path is not UTF-8")?;
    cli.run(
        &["create", "attachment", "--file", path, "--itemid", &item.id],
        None,
        None,
    )?;
    item.requested["attachments"] = json!([{ "fileName": ATTACHMENT_NAME }]);
    Ok(())
}

fn create_folder(cli: &OfficialCli) -> TestResult<String> {
    let created = cli.run_with_json(&["create", "folder"], &json!({ "name": FOLDER_NAME }))?;
    if created["name"] != json!(FOLDER_NAME) {
        return Err("bw create folder returned a different name".into());
    }
    Ok(created["id"]
        .as_str()
        .ok_or("bw create folder returned no id")?
        .to_owned())
}

fn keep(
    items: &mut Vec<OfficialItem>,
    report: &mut Report,
    case: &str,
    result: TestResult<OfficialItem>,
) {
    match result {
        Ok(item) => items.push(item),
        Err(err) => report.record(
            case,
            Err(format!("the CLI could not write the item: {err}")),
        ),
    }
}

fn write_core_kinds(cli: &OfficialCli, report: &mut Report) -> Vec<OfficialItem> {
    let mut items = Vec::new();
    let login = create_item(cli, "login", login_body()).and_then(|mut item| {
        rotate_password(cli, &mut item)?;
        Ok(item)
    });
    keep(&mut items, report, "login", login);
    let fields = create_item(cli, "custom fields", custom_fields_body());
    keep(&mut items, report, "custom fields", fields);
    let note = create_item(
        cli,
        "secure note",
        secure_note_body("Interop secure note", "Secure note body"),
    );
    keep(&mut items, report, "secure note", note);
    keep(
        &mut items,
        report,
        "card",
        create_item(cli, "card", card_body()),
    );
    keep(
        &mut items,
        report,
        "identity",
        create_item(cli, "identity", identity_body()),
    );
    items
}

fn write_flagged_items(
    cli: &OfficialCli,
    dir: &Path,
    report: &mut Report,
    items: &mut Vec<OfficialItem>,
) {
    let mut reprompt = simple_login_body("Interop reprompt");
    reprompt["reprompt"] = json!(1);
    keep(
        items,
        report,
        "reprompt",
        create_item(cli, "reprompt", reprompt),
    );
    let in_folder = create_folder(cli).and_then(|folder_id| {
        let mut body = secure_note_body("Interop item in a folder", "Folder notes");
        body["folderId"] = json!(folder_id);
        create_item(cli, "folder", body)
    });
    keep(items, report, "folder", in_folder);
    let mut favorite = simple_login_body("Interop favorite");
    favorite["favorite"] = json!(true);
    keep(
        items,
        report,
        "favorite",
        create_item(cli, "favorite", favorite),
    );
    let attachment = create_item(
        cli,
        "attachment",
        secure_note_body("Interop attachment", "Attachment notes"),
    )
    .and_then(|mut item| {
        attach_file(cli, dir, &mut item)?;
        Ok(item)
    });
    keep(items, report, "attachment", attachment);
    let unicode = create_item(
        cli,
        "non-ASCII text and large note",
        secure_note_body("非ASCII — Ünïcödé 🔐 עברית Ελληνικά", &large_note()),
    );
    keep(items, report, "non-ASCII text and large note", unicode);
}

fn write_ssh_key(
    cli: &OfficialCli,
    dir: &Path,
    report: &mut Report,
    items: &mut Vec<OfficialItem>,
) {
    let key = match generate_ssh_key(dir) {
        Ok(key) => key,
        Err(err) => {
            report.record("ssh key", Err(format!("ssh-keygen failed: {err}")));
            return;
        }
    };
    let body = json!({
        "type": 5,
        "name": "Interop SSH key",
        "notes": "SSH key notes",
        "sshKey": key
    });
    keep(items, report, "ssh key", create_item(cli, "ssh key", body));
}

fn read_cli_views(cli: &OfficialCli) -> TestResult<BTreeMap<String, Value>> {
    cli.run(&["sync"], None, None)?;
    let listed = cli.run(&["list", "items"], None, None)?;
    let mut views = BTreeMap::new();
    for view in listed["data"]
        .as_array()
        .ok_or("bw list items returned no list")?
    {
        if let Some(id) = view["id"].as_str() {
            views.insert(id.to_owned(), view.clone());
        }
    }
    Ok(views)
}

fn iso_ms(raw: Option<&str>) -> Value {
    let Some(raw) = raw else {
        return Value::Null;
    };
    let Some(seconds) = raw.get(..19) else {
        return json!(raw);
    };
    let digits = raw
        .get(19..)
        .and_then(|rest| rest.strip_prefix('.'))
        .unwrap_or_default();
    let fraction: String = digits
        .chars()
        .take_while(char::is_ascii_digit)
        .take(3)
        .collect();
    json!(format!("{seconds}.{fraction:0<3}Z"))
}

fn exposed(secret: Option<&SecretString>) -> Value {
    secret.map_or(Value::Null, |value| json!(value.expose_secret()))
}

fn array_of(value: &Value) -> &[Value] {
    value.as_array().map_or(&[], Vec::as_slice)
}

fn pick(value: &Value, keys: &[&str]) -> Value {
    if !value.is_object() {
        return Value::Null;
    }
    Value::Object(
        keys.iter()
            .map(|key| ((*key).to_owned(), value[*key].clone()))
            .collect(),
    )
}

fn cli_canonical(view: &Value) -> Value {
    let login = &view["login"];
    let login = if login.is_object() {
        json!({
            "username": login["username"],
            "password": login["password"],
            "totp": login["totp"],
            "uris": array_of(&login["uris"]).iter().map(|uri| pick(uri, URI_KEYS)).collect::<Vec<_>>(),
            "passwordRevisionDate": iso_ms(login["passwordRevisionDate"].as_str()),
        })
    } else {
        Value::Null
    };
    json!({
        "type": view["type"],
        "name": view["name"],
        "notes": view["notes"],
        "favorite": view["favorite"],
        "reprompt": view["reprompt"],
        "folderId": view["folderId"],
        "organizationId": view["organizationId"],
        "collectionIds": array_of(&view["collectionIds"]),
        "fields": array_of(&view["fields"]).iter().map(|field| pick(field, FIELD_KEYS)).collect::<Vec<_>>(),
        "login": login,
        "secureNote": pick(&view["secureNote"], SECURE_NOTE_KEYS),
        "card": pick(&view["card"], CARD_KEYS),
        "identity": pick(&view["identity"], IDENTITY_KEYS),
        "sshKey": pick(&view["sshKey"], SSH_KEY_KEYS),
        "passwordHistory": array_of(&view["passwordHistory"]).iter().map(|entry| json!({
            "password": entry["password"],
            "lastUsedDate": iso_ms(entry["lastUsedDate"].as_str()),
        })).collect::<Vec<_>>(),
        "revisionDate": iso_ms(view["revisionDate"].as_str()),
        "creationDate": iso_ms(view["creationDate"].as_str()),
        "deletedDate": iso_ms(view["deletedDate"].as_str()),
    })
}

fn rc_field(field: &VaultField) -> Value {
    let value = match &field.value {
        VaultFieldValue::Text(value)
        | VaultFieldValue::Boolean(value)
        | VaultFieldValue::Linked(value) => json!(value),
        VaultFieldValue::Hidden(value) | VaultFieldValue::Other { value, .. } => {
            exposed(value.as_ref())
        }
    };
    json!({
        "name": field.name,
        "value": value,
        "type": field.field_type().code(),
        "linkedId": field.linked_id,
    })
}

fn rc_login(login: &VaultLogin) -> Value {
    json!({
        "username": login.username,
        "password": exposed(login.password.as_ref()),
        "totp": exposed(login.totp.as_ref()),
        "uris": login.uris.iter().map(|uri| json!({ "uri": uri.uri, "match": uri.match_type })).collect::<Vec<_>>(),
        "passwordRevisionDate": iso_ms(login.password_revision_date.as_deref()),
    })
}

fn rc_card(card: &VaultCard) -> Value {
    json!({
        "cardholderName": card.cardholder_name,
        "brand": card.brand,
        "number": exposed(card.number.as_ref()),
        "expMonth": card.exp_month,
        "expYear": card.exp_year,
        "code": exposed(card.code.as_ref()),
    })
}

fn rc_identity(identity: &VaultIdentity) -> Value {
    json!({
        "title": identity.title,
        "firstName": identity.first_name,
        "middleName": identity.middle_name,
        "lastName": identity.last_name,
        "address1": identity.address1,
        "address2": identity.address2,
        "address3": identity.address3,
        "city": identity.city,
        "state": identity.state,
        "postalCode": identity.postal_code,
        "country": identity.country,
        "company": identity.company,
        "email": identity.email,
        "phone": identity.phone,
        "ssn": exposed(identity.ssn.as_ref()),
        "username": identity.username,
        "passportNumber": exposed(identity.passport_number.as_ref()),
        "licenseNumber": exposed(identity.license_number.as_ref()),
    })
}

fn rc_ssh_key(ssh_key: &VaultSshKey) -> Value {
    json!({
        "privateKey": exposed(ssh_key.private_key.as_ref()),
        "publicKey": ssh_key.public_key,
        "keyFingerprint": ssh_key.key_fingerprint,
    })
}

fn rc_canonical(item: &VaultItem) -> Value {
    json!({
        "type": item.cipher_type.0,
        "name": item.name,
        "notes": exposed(item.notes.as_ref()),
        "favorite": item.favorite,
        "reprompt": item.reprompt.unwrap_or(0),
        "folderId": item.folder_id,
        "organizationId": item.organization_id,
        "collectionIds": item.collection_ids,
        "fields": item.fields.iter().map(rc_field).collect::<Vec<_>>(),
        "login": item.login.as_ref().map(rc_login),
        "secureNote": item.secure_note.as_ref().map(|note| json!({ "type": note.note_type })),
        "card": item.card.as_ref().map(rc_card),
        "identity": item.identity.as_ref().map(rc_identity),
        "sshKey": item.ssh_key.as_ref().map(rc_ssh_key),
        "passwordHistory": item.password_history.iter().map(|entry| json!({
            "password": exposed(entry.password.as_ref()),
            "lastUsedDate": iso_ms(entry.last_used_date.as_deref()),
        })).collect::<Vec<_>>(),
        "revisionDate": iso_ms(item.revision_date.as_deref()),
        "creationDate": iso_ms(item.creation_date.as_deref()),
        "deletedDate": iso_ms(item.deleted_date.as_deref()),
    })
}

fn child_path(path: &str, key: &str) -> String {
    if path.is_empty() {
        key.to_owned()
    } else {
        format!("{path}.{key}")
    }
}

fn differing_paths(expected: &Value, actual: &Value, path: &str, out: &mut Vec<String>) {
    match (expected, actual) {
        (Value::Object(left), Value::Object(right)) => {
            let mut keys: Vec<&String> = left.keys().chain(right.keys()).collect();
            keys.sort();
            keys.dedup();
            for key in keys {
                differing_paths(
                    left.get(key).unwrap_or(&Value::Null),
                    right.get(key).unwrap_or(&Value::Null),
                    &child_path(path, key),
                    out,
                );
            }
        }
        (Value::Array(left), Value::Array(right)) if left.len() == right.len() => {
            for (idx, (l, r)) in left.iter().zip(right).enumerate() {
                differing_paths(l, r, &format!("{path}[{idx}]"), out);
            }
        }
        (Value::Array(left), Value::Array(right)) => {
            out.push(format!("{path} (length {} vs {})", left.len(), right.len()));
        }
        _ if expected == actual => {}
        _ => out.push(path.to_owned()),
    }
}

fn unwritten_paths(requested: &Value, view: &Value, path: &str, out: &mut Vec<String>) {
    match (requested, view) {
        (Value::Object(left), Value::Object(right)) => {
            for (key, value) in left {
                unwritten_paths(
                    value,
                    right.get(key).unwrap_or(&Value::Null),
                    &child_path(path, key),
                    out,
                );
            }
        }
        (Value::Array(left), Value::Array(right)) if left.len() == right.len() => {
            for (idx, (l, r)) in left.iter().zip(right).enumerate() {
                unwritten_paths(l, r, &format!("{path}[{idx}]"), out);
            }
        }
        _ => differing_paths(requested, view, path, out),
    }
}

fn is_blank(value: &Value) -> bool {
    match value {
        Value::Null => true,
        Value::String(text) => text.is_empty(),
        Value::Array(list) => list.is_empty(),
        Value::Object(map) => map.is_empty(),
        Value::Bool(_) | Value::Number(_) => false,
    }
}

fn unknown_keys(value: &Value, known: &[&str], path: &str, out: &mut Vec<String>) {
    if let Some(map) = value.as_object() {
        for (key, entry) in map {
            if !known.contains(&key.as_str()) && !is_blank(entry) {
                out.push(child_path(path, key));
            }
        }
    }
}

fn unmodeled_paths(view: &Value) -> Vec<String> {
    let mut out = Vec::new();
    unknown_keys(view, TOP_LEVEL_KEYS, "", &mut out);
    unknown_keys(&view["login"], LOGIN_KEYS, "login", &mut out);
    for (idx, uri) in array_of(&view["login"]["uris"]).iter().enumerate() {
        unknown_keys(uri, URI_KEYS, &format!("login.uris[{idx}]"), &mut out);
    }
    for (idx, field) in array_of(&view["fields"]).iter().enumerate() {
        unknown_keys(field, FIELD_KEYS, &format!("fields[{idx}]"), &mut out);
    }
    for (idx, entry) in array_of(&view["passwordHistory"]).iter().enumerate() {
        unknown_keys(
            entry,
            HISTORY_KEYS,
            &format!("passwordHistory[{idx}]"),
            &mut out,
        );
    }
    unknown_keys(
        &view["secureNote"],
        SECURE_NOTE_KEYS,
        "secureNote",
        &mut out,
    );
    unknown_keys(&view["card"], CARD_KEYS, "card", &mut out);
    unknown_keys(&view["identity"], IDENTITY_KEYS, "identity", &mut out);
    unknown_keys(&view["sshKey"], SSH_KEY_KEYS, "sshKey", &mut out);
    out
}

fn check_modeled_fields(
    engine: &VaultEngine,
    item: &OfficialItem,
    view: &Value,
) -> Result<(), String> {
    let mut unwritten = Vec::new();
    unwritten_paths(&item.requested, view, "", &mut unwritten);
    if !unwritten.is_empty() {
        return Err(format!(
            "the CLI's own view differs from what was written at: {}",
            unwritten.join(", ")
        ));
    }
    let read = engine
        .get_item(&item.id)
        .map_err(|err| format!("get_item failed: {err}"))?;
    let mut differing = Vec::new();
    differing_paths(
        &cli_canonical(view),
        &rc_canonical(&read),
        "",
        &mut differing,
    );
    if differing.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "get_item differs from the CLI at: {}",
            differing.join(", ")
        ))
    }
}

fn check_unmodeled_fields(
    engine: &VaultEngine,
    item: &OfficialItem,
    view: &Value,
) -> Result<Option<String>, String> {
    let missing = unmodeled_paths(view);
    if missing.is_empty() {
        return Ok(None);
    }
    let stored = engine
        .storage()
        .get_cipher(&item.id)
        .map_err(|err| format!("reading rc-core's stored cipher failed: {err}"))?
        .ok_or("rc-core stored no cipher for the item")?;
    let stored_json = serde_json::to_value(&stored).map_err(|err| err.to_string())?;
    let kept: Vec<&str> = missing
        .iter()
        .map(String::as_str)
        .filter(|path| !path.contains('.') && !is_blank(&stored_json[*path]))
        .collect();
    Ok(Some(format!(
        "VaultItem from get_item has no field for: {} (still in rc-core's stored cipher: {})",
        missing.join(", "),
        none_or_joined(&kept)
    )))
}

fn none_or_joined(cases: &[&str]) -> String {
    if cases.is_empty() {
        "none".to_owned()
    } else {
        cases.join(", ")
    }
}

fn check_list_items(engine: &VaultEngine, items: &[OfficialItem]) -> Result<(), String> {
    let listed = engine
        .list_items()
        .map_err(|err| format!("list_items failed: {err}"))?;
    let mut problems = Vec::new();
    for item in items {
        match listed.iter().find(|entry| entry.id == item.id) {
            None => problems.push(format!("{} missing", item.case)),
            Some(entry) => {
                if engine.get_item(&item.id).ok().as_ref() != Some(entry) {
                    problems.push(format!("{} differs from get_item", item.case));
                }
            }
        }
    }
    if problems.is_empty() {
        Ok(())
    } else {
        Err(problems.join(", "))
    }
}

fn check_folder_name(engine: &VaultEngine, items: &[OfficialItem]) -> Result<(), String> {
    let folder_id = items
        .iter()
        .find(|item| item.case == "folder")
        .and_then(|item| item.requested["folderId"].as_str())
        .ok_or("the CLI wrote no item in a folder")?;
    let folder = engine
        .get_folder(folder_id)
        .map_err(|err| format!("get_folder failed: {err}"))?;
    if folder.name == FOLDER_NAME {
        Ok(())
    } else {
        Err("get_folder returned a different folder name".to_owned())
    }
}

fn pinned_cli_version() -> TestResult<String> {
    let wrapper = PathBuf::from(required_env("RC_INTEROP_BW")?);
    let manifest = wrapper
        .parent()
        .ok_or("RC_INTEROP_BW has no parent directory")?
        .join("package.json");
    let manifest: Value = serde_json::from_slice(&std::fs::read(manifest)?)?;
    Ok(manifest["dependencies"]["@bitwarden/cli"]
        .as_str()
        .ok_or("scripts/interop/package.json pins no @bitwarden/cli version")?
        .to_owned())
}

async fn sync_json(
    base_url: &ServerUrl,
    engine: &VaultEngine,
    client_version: Option<&str>,
) -> TestResult<Value> {
    let tokens = engine
        .export_session_for_keystore()?
        .ok_or("rc-core holds no session tokens")?;
    let mut request = reqwest::Client::new()
        .get(base_url.endpoint(&["api", "sync"])?)
        .bearer_auth(tokens.access_token.expose_secret());
    if let Some(version) = client_version {
        request = request.header("Bitwarden-Client-Version", version);
    }
    Ok(request.send().await?.error_for_status()?.json().await?)
}

fn cipher_keys_from_sync(body: &Value) -> BTreeMap<String, bool> {
    let mut keys = BTreeMap::new();
    for cipher in array_of(&body["ciphers"]) {
        if let Some(id) = cipher["id"].as_str() {
            let keyed = cipher["key"].as_str().is_some_and(|key| !key.is_empty());
            keys.insert(id.to_owned(), keyed);
        }
    }
    keys
}

fn top_level_sync_diff_excluding_ciphers(
    without_header: &Value,
    with_header: &Value,
) -> Vec<String> {
    let mut out = Vec::new();
    if let (Some(without_map), Some(with_map)) =
        (without_header.as_object(), with_header.as_object())
    {
        let mut keys: Vec<&String> = without_map.keys().chain(with_map.keys()).collect();
        keys.sort();
        keys.dedup();
        for key in keys {
            if key == "ciphers" {
                continue;
            }
            let left = without_map.get(key).unwrap_or(&Value::Null);
            let right = with_map.get(key).unwrap_or(&Value::Null);
            if left != right {
                out.push(key.clone());
            }
        }
    }
    out
}

struct ServerCiphers {
    versioned: BTreeMap<String, bool>,
    version: String,
    header_effect: Vec<String>,
}

impl ServerCiphers {
    async fn fetch(base_url: &ServerUrl, engine: &VaultEngine) -> TestResult<Self> {
        let version = pinned_cli_version()?;
        let with_header = sync_json(base_url, engine, Some(&version)).await?;
        let without_header = sync_json(base_url, engine, None).await?;
        let header_effect = top_level_sync_diff_excluding_ciphers(&without_header, &with_header);
        Ok(Self {
            versioned: cipher_keys_from_sync(&with_header),
            version,
            header_effect,
        })
    }

    fn cases_where(&self, items: &[OfficialItem], keyed: Option<bool>) -> Vec<&'static str> {
        items
            .iter()
            .filter(|item| self.versioned.get(&item.id).copied() == keyed)
            .map(|item| item.case)
            .collect()
    }
}

fn report_sync_header_effect(report: &mut Report, ciphers: &ServerCiphers) {
    let keys: Vec<&str> = ciphers.header_effect.iter().map(String::as_str).collect();
    report.emit(
        "INFO",
        "client-version header effect",
        &format!(
            "top-level /api/sync keys differing between the request without Bitwarden-Client-Version and the one with {}, other than ciphers: {}",
            ciphers.version,
            none_or_joined(&keys),
        ),
    );
}

fn report_cipher_keys(
    report: &mut Report,
    items: &[OfficialItem],
    ciphers: &ServerCiphers,
    failed_items: &[&str],
) {
    let case = "per-cipher key";
    let keyed = ciphers.cases_where(items, Some(true));
    let absent = ciphers.cases_where(items, None);
    let summary = format!(
        "{} of {} CLI items carry a `key` in /api/sync (Bitwarden-Client-Version {}); without a key: {}; absent: {}",
        keyed.len(),
        items.len(),
        ciphers.version,
        none_or_joined(&ciphers.cases_where(items, Some(false))),
        none_or_joined(&absent),
    );
    if keyed.is_empty() {
        report.skip(case, &summary);
        return;
    }
    let unread: Vec<&str> = keyed
        .iter()
        .copied()
        .filter(|case| failed_items.contains(case))
        .collect();
    if unread.is_empty() && absent.is_empty() {
        report.emit("PASS", case, &summary);
    } else {
        report.record(
            case,
            Err(format!(
                "{summary}; not read correctly: {}",
                none_or_joined(&unread)
            )),
        );
    }
}

async fn sign_in_rc_core(
    dir: &Path,
    base_url: &ServerUrl,
    email: &str,
    password: &SecretString,
    label: &str,
) -> TestResult<VaultEngine> {
    let engine = VaultEngine::new(
        VaultStorage::open(dir.join("rc-core.sqlite"))?,
        VaultwardenClient::new(base_url.clone())?,
    )?;
    let device = DeviceInfo::new(
        DeviceType::MAC_OS_DESKTOP,
        format!("rc-interop-{}-{label}", std::process::id()),
        format!("real-coffee-interop-{label}"),
    );
    if engine.sign_in(email, password, &device, None).await? != SignInOutcome::Unlocked {
        return Err("rc-core sign-in did not unlock the vault".into());
    }
    engine.sync().await?;
    Ok(engine)
}

fn check_items(
    report: &mut Report,
    engine: &VaultEngine,
    items: &[OfficialItem],
    views: &BTreeMap<String, Value>,
) -> Vec<&'static str> {
    let mut failed = Vec::new();
    for item in items {
        let Some(view) = views.get(&item.id) else {
            report.record(
                item.case,
                Err("bw list items did not return the item".to_owned()),
            );
            failed.push(item.case);
            continue;
        };
        let modeled = check_modeled_fields(engine, item, view);
        if modeled.is_err() {
            failed.push(item.case);
        }
        report.record(item.case, modeled);
        let case = format!("{} (fields outside rc-core's model)", item.case);
        match check_unmodeled_fields(engine, item, view) {
            Ok(None) => report.record(&case, Ok(())),
            Ok(Some(detail)) => report.unsupported(&case, &detail),
            Err(detail) => report.record(&case, Err(detail)),
        }
    }
    failed
}

async fn official_items_read_by_rc_core(label: &'static str, kdf: KdfConfig) -> TestResult {
    let raw_url = vaultwarden_url();
    let base_url = ServerUrl::parse_loopback_http(&raw_url)?;
    let dir = fresh_scratch_dir(label)?;
    let email = format!(
        "interop-{label}-{}-{}@example.com",
        std::process::id(),
        now_nanos()
    );
    let password = SecretString::new(format!("Interop!{label}#Master2026"));
    let (public_key, private_key) = generate_account_keypair(&dir)?;
    register_user(
        &base_url,
        &reqwest::Client::new(),
        &email,
        &format!("Interop {label}"),
        &password,
        kdf,
        Some((&public_key, &private_key)),
    )
    .await?;

    let mut cli = OfficialCli::new(dir.join("bw"))?;
    cli.run(&["config", "server"], None, None)?;
    let login = cli.run(
        &["login", &email, "--passwordenv", PASSWORD_ENV],
        None,
        Some(&password),
    )?;
    cli.session = Some(SecretString::new(
        login["raw"]
            .as_str()
            .ok_or("bw login returned no session key")?,
    ));

    let mut report = Report::new(label);
    let mut items = write_core_kinds(&cli, &mut report);
    write_ssh_key(&cli, &dir, &mut report, &mut items);
    write_flagged_items(&cli, &dir, &mut report, &mut items);
    let views = read_cli_views(&cli)?;

    let engine = sign_in_rc_core(&dir, &base_url, &email, &password, label).await?;
    let ciphers = ServerCiphers::fetch(&base_url, &engine).await?;
    let failed = check_items(&mut report, &engine, &items, &views);
    report.record("list_items", check_list_items(&engine, &items));
    report.record("folder name", check_folder_name(&engine, &items));
    report_cipher_keys(&mut report, &items, &ciphers, &failed);
    report_sync_header_effect(&mut report, &ciphers);
    report.finish()
}

struct RcItem {
    case: &'static str,
    id: String,
    requested: Value,
}

fn rc_login_new_item() -> (NewVaultItem, Value) {
    let name = "RC login — 创建 데이터 🔐";
    let login = VaultLogin {
        username: Some("rc-core-user@example.com".to_owned()),
        password: Some(SecretString::new(RC_LOGIN_PASSWORD)),
        totp: Some(SecretString::new(RC_LOGIN_TOTP)),
        uris: vec![VaultLoginUri {
            uri: Some("https://rc-created.example.com/login".to_owned()),
            match_type: Some(0),
        }],
        password_revision_date: None,
        fido2_credentials: Vec::new(),
    };
    let mut item = NewVaultItem::login(name, login);
    item.notes = Some(SecretString::new("RC-created login notes ✓"));
    let requested = json!({
        "type": 1,
        "name": name,
        "notes": "RC-created login notes ✓",
        "login": {
            "username": "rc-core-user@example.com",
            "password": RC_LOGIN_PASSWORD,
            "totp": RC_LOGIN_TOTP,
            "uris": [ { "uri": "https://rc-created.example.com/login", "match": 0 } ]
        }
    });
    (item, requested)
}

fn rc_secure_note_new_item() -> (NewVaultItem, Value) {
    let name = "RC secure note — 创建";
    let notes = "RC-created secure note body ✓";
    let item = NewVaultItem::secure_note(name, Some(SecretString::new(notes)));
    let requested = json!({
        "type": 2,
        "name": name,
        "notes": notes,
        "secureNote": { "type": 0 }
    });
    (item, requested)
}

fn rc_card_new_item() -> (NewVaultItem, Value) {
    let name = "RC card";
    let card = VaultCard {
        cardholder_name: Some("Bob Example".to_owned()),
        brand: Some("Visa".to_owned()),
        number: Some(SecretString::new("4222000022220000")),
        exp_month: Some("11".to_owned()),
        exp_year: Some("2031".to_owned()),
        code: Some(SecretString::new("456")),
    };
    let item = NewVaultItem::card(name, card);
    let requested = json!({
        "type": 3,
        "name": name,
        "card": {
            "cardholderName": "Bob Example",
            "brand": "Visa",
            "number": "4222000022220000",
            "expMonth": "11",
            "expYear": "2031",
            "code": "456"
        }
    });
    (item, requested)
}

fn rc_identity_new_item() -> (NewVaultItem, Value) {
    let name = "RC identity";
    let identity = VaultIdentity {
        title: Some("Mx".to_owned()),
        first_name: Some("Bob".to_owned()),
        middle_name: Some("C".to_owned()),
        last_name: Some("Example".to_owned()),
        address1: Some("2 Example Avenue".to_owned()),
        address2: Some("Unit 5".to_owned()),
        address3: Some("Floor 1".to_owned()),
        city: Some("Example Town".to_owned()),
        state: Some("EX".to_owned()),
        postal_code: Some("54321".to_owned()),
        country: Some("DE".to_owned()),
        company: Some("RC Example Corp".to_owned()),
        email: Some("bob@example.com".to_owned()),
        phone: Some("+49 30 000 0000".to_owned()),
        ssn: Some(SecretString::new("999-99-9999")),
        username: Some("bob-identity".to_owned()),
        passport_number: Some(SecretString::new("Y1111111")),
        license_number: Some(SecretString::new("L-1111111")),
    };
    let item = NewVaultItem::identity(name, identity);
    let requested = json!({
        "type": 4,
        "name": name,
        "identity": {
            "title": "Mx",
            "firstName": "Bob",
            "middleName": "C",
            "lastName": "Example",
            "address1": "2 Example Avenue",
            "address2": "Unit 5",
            "address3": "Floor 1",
            "city": "Example Town",
            "state": "EX",
            "postalCode": "54321",
            "country": "DE",
            "company": "RC Example Corp",
            "email": "bob@example.com",
            "phone": "+49 30 000 0000",
            "ssn": "999-99-9999",
            "username": "bob-identity",
            "passportNumber": "Y1111111",
            "licenseNumber": "L-1111111"
        }
    });
    (item, requested)
}

fn rc_ssh_key_new_item(dir: &Path) -> TestResult<(NewVaultItem, Value)> {
    let name = "RC SSH key";
    let key_dir = dir.join("rc-created-ssh-key");
    std::fs::create_dir_all(&key_dir)?;
    let key = generate_ssh_key(&key_dir)?;
    let text = |field: &str| -> TestResult<String> {
        Ok(key[field]
            .as_str()
            .ok_or("ssh-keygen output is incomplete")?
            .to_owned())
    };
    let ssh_key = VaultSshKey {
        private_key: Some(SecretString::new(text("privateKey")?)),
        public_key: Some(text("publicKey")?),
        key_fingerprint: Some(text("keyFingerprint")?),
    };
    let item = NewVaultItem::ssh_key(name, ssh_key);
    let requested = json!({
        "type": 5,
        "name": name,
        "sshKey": key
    });
    Ok((item, requested))
}

type RcNewItemBuilder = fn() -> (NewVaultItem, Value);

async fn create_core_kinds_via_rc_core(
    engine: &VaultEngine,
    dir: &Path,
    report: &mut Report,
) -> Vec<RcItem> {
    let mut items = Vec::new();
    let builders: [(&'static str, RcNewItemBuilder); 4] = [
        ("scope 1 login", rc_login_new_item),
        ("scope 1 secure note", rc_secure_note_new_item),
        ("scope 1 card", rc_card_new_item),
        ("scope 1 identity", rc_identity_new_item),
    ];
    let mut built: Vec<(&'static str, (NewVaultItem, Value))> = builders
        .into_iter()
        .map(|(case, build)| (case, build()))
        .collect();
    match rc_ssh_key_new_item(dir) {
        Ok(ssh) => built.push(("scope 1 ssh key", ssh)),
        Err(err) => report.record("scope 1 ssh key", Err(format!("ssh-keygen failed: {err}"))),
    }
    for (case, (new_item, requested)) in built {
        match engine.create_item(&new_item, None).await {
            Ok(created) => items.push(RcItem {
                case,
                id: created.id,
                requested,
            }),
            Err(err) => report.record(
                case,
                Err(format!("rc-core could not create the item: {err}")),
            ),
        }
    }
    items
}

fn check_scope1(report: &mut Report, items: &[RcItem], views: &BTreeMap<String, Value>) {
    for item in items {
        let Some(view) = views.get(&item.id) else {
            report.record(
                item.case,
                Err("bw list items did not return the item rc-core created".to_owned()),
            );
            continue;
        };
        let mut diff = Vec::new();
        unwritten_paths(&item.requested, view, "", &mut diff);
        let outcome = if diff.is_empty() {
            Ok(())
        } else {
            Err(format!(
                "the CLI's view differs from what rc-core wrote at: {}",
                diff.join(", ")
            ))
        };
        report.record(item.case, outcome);
    }
}

fn write_items_for_rc_edit(
    cli: &OfficialCli,
    dir: &Path,
    report: &mut Report,
) -> Vec<OfficialItem> {
    let mut items = Vec::new();
    keep(
        &mut items,
        report,
        "scope 2 login",
        create_item(cli, "scope 2 login", login_body()),
    );
    keep(
        &mut items,
        report,
        "scope 2 secure note",
        create_item(
            cli,
            "scope 2 secure note",
            secure_note_with_field_body(
                "Interop secure note for rc-core to edit",
                "Secure note body before rc-core's edit",
            ),
        ),
    );
    keep(
        &mut items,
        report,
        "scope 2 card",
        create_item(cli, "scope 2 card", card_body()),
    );
    keep(
        &mut items,
        report,
        "scope 2 identity",
        create_item(cli, "scope 2 identity", identity_body()),
    );
    match generate_ssh_key(dir) {
        Ok(key) => {
            let body = json!({
                "type": 5,
                "name": "Interop SSH key for rc-core to edit",
                "notes": "SSH key notes before rc-core's edit",
                "sshKey": key
            });
            keep(
                &mut items,
                report,
                "scope 2 ssh key",
                create_item(cli, "scope 2 ssh key", body),
            );
        }
        Err(err) => report.record("scope 2 ssh key", Err(format!("ssh-keygen failed: {err}"))),
    }
    items
}

async fn apply_login_edit(engine: &VaultEngine, item: &mut OfficialItem) -> TestResult {
    let mut existing = engine
        .get_item(&item.id)
        .map_err(|err| format!("get_item failed: {err}"))?;
    LOGIN_EDIT_NAME.clone_into(&mut existing.name);
    existing.notes = Some(SecretString::new(LOGIN_EDIT_NOTES));
    let login = existing
        .login
        .as_mut()
        .ok_or("rc-core read no login payload to edit")?;
    login.password = Some(SecretString::new(LOGIN_EDIT_PASSWORD));
    engine
        .update_item(&existing, None)
        .await
        .map_err(|err| format!("update_item failed: {err}"))?;
    item.requested["name"] = json!(LOGIN_EDIT_NAME);
    item.requested["notes"] = json!(LOGIN_EDIT_NOTES);
    item.requested["login"]["password"] = json!(LOGIN_EDIT_PASSWORD);
    item.requested["passwordHistory"] = json!([{ "password": INITIAL_PASSWORD }]);
    Ok(())
}

async fn apply_secure_note_edit(engine: &VaultEngine, item: &mut OfficialItem) -> TestResult {
    let mut existing = engine
        .get_item(&item.id)
        .map_err(|err| format!("get_item failed: {err}"))?;
    SECURE_NOTE_EDIT_NAME.clone_into(&mut existing.name);
    existing.notes = Some(SecretString::new(SECURE_NOTE_EDIT_NOTES));
    let field = existing
        .fields
        .first_mut()
        .ok_or("rc-core read no custom field to edit")?;
    field.value = VaultFieldValue::Hidden(Some(SecretString::new(SECURE_NOTE_EDIT_FIELD_VALUE)));
    engine
        .update_item(&existing, None)
        .await
        .map_err(|err| format!("update_item failed: {err}"))?;
    item.requested["name"] = json!(SECURE_NOTE_EDIT_NAME);
    item.requested["notes"] = json!(SECURE_NOTE_EDIT_NOTES);
    item.requested["fields"][0]["value"] = json!(SECURE_NOTE_EDIT_FIELD_VALUE);
    Ok(())
}

async fn apply_card_edit(engine: &VaultEngine, item: &mut OfficialItem) -> TestResult {
    let mut existing = engine
        .get_item(&item.id)
        .map_err(|err| format!("get_item failed: {err}"))?;
    CARD_EDIT_NAME.clone_into(&mut existing.name);
    existing.notes = Some(SecretString::new(CARD_EDIT_NOTES));
    let card = existing
        .card
        .as_mut()
        .ok_or("rc-core read no card payload to edit")?;
    card.number = Some(SecretString::new(CARD_EDIT_NUMBER));
    engine
        .update_item(&existing, None)
        .await
        .map_err(|err| format!("update_item failed: {err}"))?;
    item.requested["name"] = json!(CARD_EDIT_NAME);
    item.requested["notes"] = json!(CARD_EDIT_NOTES);
    item.requested["card"]["number"] = json!(CARD_EDIT_NUMBER);
    Ok(())
}

async fn apply_identity_edit(engine: &VaultEngine, item: &mut OfficialItem) -> TestResult {
    let mut existing = engine
        .get_item(&item.id)
        .map_err(|err| format!("get_item failed: {err}"))?;
    IDENTITY_EDIT_NAME.clone_into(&mut existing.name);
    existing.notes = Some(SecretString::new(IDENTITY_EDIT_NOTES));
    let identity = existing
        .identity
        .as_mut()
        .ok_or("rc-core read no identity payload to edit")?;
    identity.ssn = Some(SecretString::new(IDENTITY_EDIT_SSN));
    engine
        .update_item(&existing, None)
        .await
        .map_err(|err| format!("update_item failed: {err}"))?;
    item.requested["name"] = json!(IDENTITY_EDIT_NAME);
    item.requested["notes"] = json!(IDENTITY_EDIT_NOTES);
    item.requested["identity"]["ssn"] = json!(IDENTITY_EDIT_SSN);
    Ok(())
}

async fn apply_ssh_key_edit(engine: &VaultEngine, item: &mut OfficialItem) -> TestResult {
    let mut existing = engine
        .get_item(&item.id)
        .map_err(|err| format!("get_item failed: {err}"))?;
    SSH_EDIT_NAME.clone_into(&mut existing.name);
    existing.notes = Some(SecretString::new(SSH_EDIT_NOTES));
    engine
        .update_item(&existing, None)
        .await
        .map_err(|err| format!("update_item failed: {err}"))?;
    item.requested["name"] = json!(SSH_EDIT_NAME);
    item.requested["notes"] = json!(SSH_EDIT_NOTES);
    Ok(())
}

async fn apply_scope2_edits(
    engine: &VaultEngine,
    items: &mut [OfficialItem],
    report: &mut Report,
) -> HashSet<&'static str> {
    let mut failed = HashSet::new();
    for item in items.iter_mut() {
        let outcome = match item.case {
            "scope 2 login" => apply_login_edit(engine, item).await,
            "scope 2 secure note" => apply_secure_note_edit(engine, item).await,
            "scope 2 card" => apply_card_edit(engine, item).await,
            "scope 2 identity" => apply_identity_edit(engine, item).await,
            "scope 2 ssh key" => apply_ssh_key_edit(engine, item).await,
            other => Err(format!("no rc-core edit is defined for case {other}").into()),
        };
        if let Err(err) = outcome {
            report.record(
                item.case,
                Err(format!("rc-core could not edit the item: {err}")),
            );
            failed.insert(item.case);
        }
    }
    failed
}

fn check_scope2(
    report: &mut Report,
    items: &[OfficialItem],
    views: &BTreeMap<String, Value>,
    failed_edits: &HashSet<&'static str>,
) {
    for item in items {
        if failed_edits.contains(item.case) {
            continue;
        }
        let Some(view) = views.get(&item.id) else {
            report.record(
                item.case,
                Err("bw list items did not return the item after rc-core's edit".to_owned()),
            );
            continue;
        };
        let mut diff = Vec::new();
        unwritten_paths(&item.requested, view, "", &mut diff);
        let outcome = if diff.is_empty() {
            Ok(())
        } else {
            Err(format!(
                "the CLI's view after rc-core's edit differs at: {}",
                diff.join(", ")
            ))
        };
        report.record(item.case, outcome);
    }
}

fn find_cipher(sync_body: &Value, id: &str) -> Option<Value> {
    array_of(&sync_body["ciphers"])
        .iter()
        .find(|cipher| cipher["id"].as_str() == Some(id))
        .cloned()
}

const ALWAYS_SKIPPED_CIPHER_KEYS: &[&str] = &["revisionDate", "name", "notes"];
const LOGIN_ALLOWED_ADDITIONS: &[&str] = &["login.passwordRevisionDate"];

fn raw_cipher_subtrees(case: &str) -> Vec<&'static str> {
    let mut subtrees = Vec::new();
    if case.contains("login") {
        subtrees.extend(["login", "passwordHistory"]);
    }
    if case.contains("secure note") {
        subtrees.push("fields");
    }
    if case.contains("card") {
        subtrees.push("card");
    }
    if case.contains("identity") {
        subtrees.push("identity");
    }
    subtrees
}

fn leaf_paths(value: &Value, prefix: &str, out: &mut BTreeMap<String, bool>) {
    match value {
        Value::Null => {
            out.insert(prefix.to_owned(), true);
        }
        Value::Object(map) => {
            if map.is_empty() {
                out.insert(prefix.to_owned(), true);
            }
            for (key, val) in map {
                leaf_paths(val, &format!("{prefix}.{key}"), out);
            }
        }
        Value::Array(items) => {
            if items.is_empty() {
                out.insert(prefix.to_owned(), true);
            }
            for (index, val) in items.iter().enumerate() {
                leaf_paths(val, &format!("{prefix}[{index}]"), out);
            }
        }
        _ => {
            out.insert(prefix.to_owned(), false);
        }
    }
}

fn subtree_key_path_diff(
    label: &str,
    before: &Value,
    after: &Value,
    allowed_additions: &[&str],
) -> Vec<String> {
    let mut before_paths = BTreeMap::new();
    let mut after_paths = BTreeMap::new();
    leaf_paths(before, label, &mut before_paths);
    leaf_paths(after, label, &mut after_paths);
    let mut out = Vec::new();
    for (path, was_null) in &before_paths {
        match after_paths.get(path) {
            None => out.push(format!("{path} (present before the edit, missing after)")),
            Some(is_null) => {
                if !was_null && *is_null {
                    out.push(format!("{path} (non-null before the edit, null after)"));
                }
            }
        }
    }
    for (path, is_null) in &after_paths {
        if before_paths.contains_key(path) || *is_null {
            continue;
        }
        if !allowed_additions.contains(&path.as_str()) {
            out.push(format!("{path} (appeared only after the edit)"));
        }
    }
    out
}

fn password_history_diff(before: &Value, after: &Value) -> Vec<String> {
    let empty = Vec::new();
    let before_arr = before.as_array().unwrap_or(&empty);
    let after_arr = after.as_array().unwrap_or(&empty);
    if after_arr.len() < before_arr.len() {
        return vec![format!(
            "passwordHistory (length shrank from {} to {})",
            before_arr.len(),
            after_arr.len()
        )];
    }
    if after_arr.len() > before_arr.len() + 1 {
        return vec![format!(
            "passwordHistory (length grew from {} to {}, more than the one new entry the password edit allows)",
            before_arr.len(),
            after_arr.len()
        )];
    }
    let mut out = Vec::new();
    for index in 0..before_arr.len() {
        out.extend(subtree_key_path_diff(
            &format!("passwordHistory[{index}]"),
            &before_arr[index],
            &after_arr[index],
            &[],
        ));
    }
    out
}

fn raw_cipher_diff(before: &Value, after: &Value, subtrees: &[&str]) -> Vec<String> {
    let (Some(before_map), Some(after_map)) = (before.as_object(), after.as_object()) else {
        return vec!["raw cipher is not a JSON object".to_owned()];
    };
    let mut keys: Vec<&String> = before_map.keys().chain(after_map.keys()).collect();
    keys.sort();
    keys.dedup();
    let mut out = Vec::new();
    for key in keys {
        if ALWAYS_SKIPPED_CIPHER_KEYS.contains(&key.as_str()) || subtrees.contains(&key.as_str()) {
            continue;
        }
        let before_value = before_map.get(key).unwrap_or(&Value::Null);
        let after_value = after_map.get(key).unwrap_or(&Value::Null);
        if before_value != after_value {
            out.push(key.clone());
        }
    }
    for &subtree in subtrees {
        let before_value = before_map.get(subtree).cloned().unwrap_or(Value::Null);
        let after_value = after_map.get(subtree).cloned().unwrap_or(Value::Null);
        let diff = if subtree == "passwordHistory" {
            password_history_diff(&before_value, &after_value)
        } else {
            let allowed: &[&str] = if subtree == "login" {
                LOGIN_ALLOWED_ADDITIONS
            } else {
                &[]
            };
            subtree_key_path_diff(subtree, &before_value, &after_value, allowed)
        };
        out.extend(diff);
    }
    out
}

fn check_scope3(
    report: &mut Report,
    items: &[OfficialItem],
    before: &BTreeMap<String, Value>,
    after_sync: &Value,
    failed_edits: &HashSet<&'static str>,
) {
    for item in items {
        if failed_edits.contains(item.case) {
            continue;
        }
        let case = format!(
            "{} (raw cipher fields outside rc-core's model)",
            item.case.replacen("scope 2", "scope 3", 1)
        );
        let Some(before_cipher) = before.get(&item.id) else {
            report.record(
                &case,
                Err("no raw cipher captured before the edit".to_owned()),
            );
            continue;
        };
        let Some(after_cipher) = find_cipher(after_sync, &item.id) else {
            report.record(&case, Err("no raw cipher found after the edit".to_owned()));
            continue;
        };
        let subtrees = raw_cipher_subtrees(item.case);
        let diff = raw_cipher_diff(before_cipher, &after_cipher, &subtrees);
        let outcome = if diff.is_empty() {
            Ok(())
        } else {
            Err(format!(
                "the raw cipher changed outside the edited fields at: {}",
                diff.join(", ")
            ))
        };
        report.record(&case, outcome);
    }
}

async fn rc_core_items_read_by_official_cli() -> TestResult {
    let label = "rc-writes";
    let raw_url = vaultwarden_url();
    let base_url = ServerUrl::parse_loopback_http(&raw_url)?;
    let dir = fresh_scratch_dir(label)?;
    let email = format!(
        "interop-{label}-{}-{}@example.com",
        std::process::id(),
        now_nanos()
    );
    let password = SecretString::new(format!("Interop!{label}#Master2026"));
    let (public_key, private_key) = generate_account_keypair(&dir)?;
    register_user(
        &base_url,
        &reqwest::Client::new(),
        &email,
        &format!("Interop {label}"),
        &password,
        KdfConfig::Pbkdf2 {
            iterations: 600_000,
        },
        Some((&public_key, &private_key)),
    )
    .await?;

    let mut cli = OfficialCli::new(dir.join("bw"))?;
    cli.run(&["config", "server"], None, None)?;
    let login = cli.run(
        &["login", &email, "--passwordenv", PASSWORD_ENV],
        None,
        Some(&password),
    )?;
    cli.session = Some(SecretString::new(
        login["raw"]
            .as_str()
            .ok_or("bw login returned no session key")?,
    ));

    let mut report = Report::new(label);
    let engine = sign_in_rc_core(&dir, &base_url, &email, &password, label).await?;

    let scope1_items = create_core_kinds_via_rc_core(&engine, &dir, &mut report).await;
    cli.run(&["sync"], None, None)?;
    let views_after_create = read_cli_views(&cli)?;
    check_scope1(&mut report, &scope1_items, &views_after_create);

    let mut scope2_items = write_items_for_rc_edit(&cli, &dir, &mut report);
    engine.sync().await?;

    let version = pinned_cli_version()?;
    let sync_before = sync_json(&base_url, &engine, Some(&version)).await?;
    let mut before_raw = BTreeMap::new();
    for item in &scope2_items {
        if let Some(cipher) = find_cipher(&sync_before, &item.id) {
            before_raw.insert(item.id.clone(), cipher);
        }
    }

    let failed_edits = apply_scope2_edits(&engine, &mut scope2_items, &mut report).await;
    let sync_after = sync_json(&base_url, &engine, Some(&version)).await?;
    let views_after_edit = read_cli_views(&cli)?;
    check_scope2(&mut report, &scope2_items, &views_after_edit, &failed_edits);
    check_scope3(
        &mut report,
        &scope2_items,
        &before_raw,
        &sync_after,
        &failed_edits,
    );

    report.finish()
}

#[tokio::test]
#[ignore = "requires the local Vaultwarden harness and the pinned Bitwarden CLI; run ./scripts/test-e2e.sh --interop"]
async fn rc_core_writes_are_read_by_official_cli() -> TestResult {
    rc_core_items_read_by_official_cli().await
}

#[tokio::test]
#[ignore = "requires the local Vaultwarden harness and the pinned Bitwarden CLI; run ./scripts/test-e2e.sh --interop"]
async fn pbkdf2_account_reads_official_cli_items() -> TestResult {
    official_items_read_by_rc_core(
        "pbkdf2",
        KdfConfig::Pbkdf2 {
            iterations: 600_000,
        },
    )
    .await
}

#[tokio::test]
#[ignore = "requires the local Vaultwarden harness and the pinned Bitwarden CLI; run ./scripts/test-e2e.sh --interop"]
async fn argon2id_account_reads_official_cli_items() -> TestResult {
    official_items_read_by_rc_core(
        "argon2id",
        KdfConfig::Argon2id {
            iterations: 3,
            memory_mb: 64,
            parallelism: 4,
        },
    )
    .await
}
