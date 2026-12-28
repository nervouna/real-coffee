use super::{CipherType, VaultItem, VaultLogin, VaultLoginUri, sample_login};
use rc_core::api::{DeviceType, ServerUrl, VaultwardenClient};
use rc_core::error::CoreError;
use rc_core::model::NewVaultItem;
use rc_core::secret::SecretString;
use rc_core::storage::VaultStorage;
use rc_core::vault::{DeviceInfo, SessionEpoch, SignInOutcome, VaultEngine, VaultStatus};
use std::fs;
use tokio::runtime::Runtime;
use tokio::sync::{mpsc, oneshot, watch};

mod widgets;
pub(super) use widgets::login_window;

#[derive(Clone, Copy)]
pub(super) enum Fault {
    Origin,
    Credentials,
    Rejected,
    Changed,
    ItemChanged,
    Operation,
}

impl From<CoreError> for Fault {
    fn from(error: CoreError) -> Self {
        match error {
            CoreError::Conflict(_) | CoreError::NotFound(_) => Self::ItemChanged,
            _ => Self::Operation,
        }
    }
}

fn write_failure(error: CoreError) -> Fault {
    match error {
        CoreError::InvalidInput(_)
        | CoreError::Api {
            status: 400 | 422, ..
        } => Fault::Rejected,
        error => error.into(),
    }
}

fn owns_listener(table: &str, sockets: &[String]) -> bool {
    let mut found = false;
    for line in table.lines() {
        let mut fields = line.split_whitespace();
        let Some(address) = fields.nth(1) else {
            continue;
        };
        if !address.ends_with(":46FF") || fields.nth(1) != Some("0A") {
            continue;
        }
        let Some(inode) = fields.nth(5) else {
            return false;
        };
        if found || address != "0100007F:46FF" || !sockets.iter().any(|s| s == inode) {
            return false;
        }
        found = true;
    }
    found
}

pub(super) fn server() -> Result<ServerUrl, Fault> {
    if std::env::var("RC_LINUX_DISPOSABLE").as_deref() != Ok("1")
        || std::env::vars_os().any(|(key, _)| {
            matches!(
                key.to_string_lossy().to_ascii_lowercase().as_str(),
                "http_proxy" | "https_proxy" | "all_proxy" | "rc_vw_url"
            )
        })
        || fs::read_to_string("/proc/1/comm").map_err(|_| Fault::Origin)? != "vaultwarden\n"
    {
        return Err(Fault::Origin);
    }
    let mut devices = fs::read_dir("/sys/class/net").map_err(|_| Fault::Origin)?;
    let device = devices.next().and_then(Result::ok).ok_or(Fault::Origin)?;
    if device.file_name() != "lo" || devices.next().is_some() {
        return Err(Fault::Origin);
    }

    let mut sockets = Vec::new();
    for entry in fs::read_dir("/proc/1/fd").map_err(|_| Fault::Origin)? {
        let path = entry.map_err(|_| Fault::Origin)?.path();
        if let Ok(link) = fs::read_link(path)
            && let Some(value) = link.to_str()
            && let Some(inode) = value
                .strip_prefix("socket:[")
                .and_then(|s| s.strip_suffix(']'))
        {
            sockets.push(inode.to_owned());
        }
    }
    let table = fs::read_to_string("/proc/net/tcp").map_err(|_| Fault::Origin)?;
    if !owns_listener(&table, &sockets) {
        return Err(Fault::Origin);
    }
    ServerUrl::parse_loopback_http("http://127.0.0.1:18175").map_err(|_| Fault::Origin)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Account {
    First,
    Second,
}

impl Account {
    fn email(self) -> &'static str {
        match self {
            Self::First => "desktop-one@example.com",
            Self::Second => "desktop-two@example.com",
        }
    }
}

fn device(name: &str) -> DeviceInfo {
    DeviceInfo::new(
        DeviceType::LINUX_DESKTOP,
        format!("linux-{name}"),
        "GTK fixture",
    )
}

fn new_engine() -> Result<VaultEngine, Fault> {
    let client = VaultwardenClient::new(server()?)?;
    Ok(VaultEngine::new(VaultStorage::open_in_memory()?, client)?)
}

fn eligible(item: &VaultItem) -> bool {
    item.cipher_type == CipherType::LOGIN
        && item.login.is_some()
        && !item.is_api_credential()
        && item.reprompt.unwrap_or_default() == 0
        && item.organization_id.is_none()
        && item.deleted_date.is_none()
}

fn summary(item: VaultItem) -> Option<VaultItem> {
    if !eligible(&item) {
        return None;
    }
    let login = item.login?;
    let username = login.username.as_deref().unwrap_or_default();
    let site = login
        .uris
        .first()
        .and_then(|u| u.uri.as_deref())
        .unwrap_or_default();
    let mut visible = sample_login(&item.name, username, site);
    visible.id = item.id;
    visible.revision_date = item.revision_date;
    Some(visible)
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Grant {
    id: u64,
    epoch: SessionEpoch,
}

#[derive(Clone)]
struct Target {
    id: String,
    revision: String,
}

struct Edit {
    target: Option<Target>,
    name: String,
    username: String,
    site: String,
    password: SecretString,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum End {
    Lock,
    SignOut,
    Switch,
    Suspend,
    Close,
}

enum Command {
    SignIn(Account, SecretString),
    Unlock(SecretString),
    Sync(Grant),
    Save(Grant, Edit),
    End(End),
}

enum Reply {
    SignedOut,
    Locked,
    Open(Grant, Vec<VaultItem>),
}

struct Job {
    id: u64,
    command: Command,
    cancelled: watch::Receiver<()>,
    reply: oneshot::Sender<Result<Reply, Fault>>,
}

type Receipt = oneshot::Receiver<Result<Reply, Fault>>;

fn request(id: u64, command: Command) -> (Job, watch::Sender<()>, Receipt) {
    let (cancel, cancelled) = watch::channel(());
    let (reply, receipt) = oneshot::channel();
    let job = Job {
        id,
        command,
        cancelled,
        reply,
    };
    (job, cancel, receipt)
}

#[derive(Default)]
struct Session {
    engine: Option<VaultEngine>,
    grant: Option<Grant>,
    #[cfg(test)]
    fail_grant: bool,
    #[cfg(test)]
    fail_listing: bool,
    #[cfg(test)]
    cancel_after_preflight: Option<watch::Sender<()>>,
}

impl Session {
    fn end(&mut self, reason: End) -> Reply {
        self.grant = None;
        if matches!(reason, End::Lock | End::Suspend)
            && let Some(engine) = &self.engine
            && engine.lock().is_ok()
        {
            return Reply::Locked;
        }
        if let Some(engine) = self.engine.take() {
            let _ = engine.sign_out();
        }
        Reply::SignedOut
    }

    fn issue_grant(&mut self, id: u64) -> Result<Grant, Fault> {
        #[cfg(test)]
        if std::mem::take(&mut self.fail_grant) {
            return Err(Fault::Operation);
        }
        let engine = self.engine.as_ref().ok_or(Fault::Changed)?;
        if engine.status() != VaultStatus::Unlocked {
            return Err(Fault::Changed);
        }
        let grant = Grant {
            id,
            epoch: engine.session_epoch()?,
        };
        self.grant = Some(grant);
        Ok(grant)
    }

    fn authorize(&self, grant: Grant) -> Result<&VaultEngine, Fault> {
        let engine = self.engine.as_ref().ok_or(Fault::Changed)?;
        if self.grant != Some(grant)
            || engine.status() != VaultStatus::Unlocked
            || engine.session_epoch()? != grant.epoch
        {
            return Err(Fault::Changed);
        }
        Ok(engine)
    }

    async fn authenticate(
        &mut self,
        account: Account,
        password: &SecretString,
    ) -> Result<(), Fault> {
        self.end(End::SignOut);
        let candidate = new_engine()?;
        match candidate
            .sign_in(account.email(), password, &device("desktop"), None)
            .await
        {
            Ok(SignInOutcome::Unlocked) => {}
            Ok(SignInOutcome::TwoFactorRequired(_))
            | Err(CoreError::Auth(_) | CoreError::InvalidMasterPassword) => {
                return Err(Fault::Credentials);
            }
            Err(_) => return Err(Fault::Operation),
        }
        server()?;
        candidate.sync().await?;
        self.engine = Some(candidate);
        Ok(())
    }

    async fn perform(
        &mut self,
        id: u64,
        command: Command,
        cancelled: &watch::Receiver<()>,
    ) -> Result<Reply, Fault> {
        server()?;
        let grant = match command {
            Command::SignIn(account, password) => {
                self.authenticate(account, &password).await?;
                self.issue_grant(id)?
            }
            Command::Unlock(password) => {
                let engine = self.engine.as_ref().ok_or(Fault::Changed)?;
                if engine.status() != VaultStatus::Locked {
                    return Err(Fault::Changed);
                }
                engine
                    .unlock_with_password(&password)
                    .map_err(|_| Fault::Credentials)?;
                self.issue_grant(id)?
            }
            Command::Sync(grant) => {
                self.authorize(grant)?.sync().await?;
                grant
            }
            Command::Save(grant, edit) => {
                if edit.target.is_some() {
                    self.authorize(grant)?.sync().await?;
                    server()?;
                    #[cfg(test)]
                    drop(self.cancel_after_preflight.take());
                }
                save(self.authorize(grant)?, grant.epoch, edit, cancelled).await?;
                server()?;
                self.authorize(grant)?.sync().await?;
                grant
            }
            Command::End(reason) => return Ok(self.end(reason)),
        };
        server()?;
        #[cfg(test)]
        if std::mem::take(&mut self.fail_listing) {
            return Err(Fault::Operation);
        }
        let items = self
            .authorize(grant)?
            .list_items()?
            .into_iter()
            .filter_map(summary)
            .collect();
        Ok(Reply::Open(grant, items))
    }

    async fn execute(&mut self, job: Job) {
        let rollback = match job.command {
            Command::SignIn(..) => Some(End::SignOut),
            Command::Unlock(_) => Some(End::Lock),
            _ => None,
        };
        let mut cancellation = job.cancelled.clone();
        let mut result = tokio::select! {
            biased;
            _ = cancellation.changed() => return,
            result = self.perform(job.id, job.command, &job.cancelled) => result,
        };
        if matches!(result, Err(Fault::Origin)) {
            self.end(End::SignOut);
        } else if let Some(reason) = rollback {
            if result.is_ok() {
                if check_active(&job.cancelled).is_err() || job.reply.send(result).is_err() {
                    self.end(reason);
                }
                return;
            }
            let restored = self.end(reason);
            if reason == End::Lock && matches!(restored, Reply::SignedOut) {
                result = Ok(Reply::SignedOut);
            }
        }
        let _ = job.reply.send(result);
    }
}

fn check_active(cancelled: &watch::Receiver<()>) -> Result<(), Fault> {
    if !matches!(cancelled.has_changed(), Ok(false)) {
        return Err(Fault::Changed);
    }
    Ok(())
}

async fn save(
    engine: &VaultEngine,
    epoch: SessionEpoch,
    edit: Edit,
    cancelled: &watch::Receiver<()>,
) -> Result<(), Fault> {
    if edit.name.trim().is_empty() {
        return Err(Fault::Rejected);
    }
    let address = VaultLoginUri {
        uri: Some(edit.site),
        match_type: None,
    };
    if let Some(target) = edit.target {
        let mut item = engine.get_item(&target.id)?;
        if !eligible(&item) || item.revision_date.as_ref() != Some(&target.revision) {
            return Err(Fault::ItemChanged);
        }
        let login = item.login.as_mut().ok_or(Fault::ItemChanged)?;
        item.name = edit.name;
        login.username = Some(edit.username);
        if !edit.password.is_empty() {
            login.password = Some(edit.password);
        }
        if let Some(first) = login.uris.first_mut() {
            first.uri = address.uri;
        } else {
            login.uris.push(address);
        }
        check_active(cancelled)?;
        engine
            .update_item(&item, Some(epoch))
            .await
            .map_err(write_failure)?;
    } else {
        let login = VaultLogin {
            username: Some(edit.username),
            password: Some(edit.password),
            uris: vec![address],
            ..VaultLogin::default()
        };
        check_active(cancelled)?;
        engine
            .create_item(&NewVaultItem::login(edit.name, login), Some(epoch))
            .await
            .map_err(write_failure)?;
    }
    Ok(())
}

fn runtime() -> std::io::Result<Runtime> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
}

async fn work(mut queue: mpsc::Receiver<Job>) {
    let mut session = Session::default();
    while let Some(job) = queue.recv().await {
        if let Command::End(reason) = job.command {
            let reply = session.end(reason);
            if reason == End::Close {
                return;
            }
            let _ = job.reply.send(Ok(reply));
        } else {
            session.execute(job).await;
        }
    }
}
