use super::*;
use crate::disposable::{Session, device, eligible, new_engine, owns_listener, summary};
use crate::support::register_user;
use crate::{application, initialize, launch_mode, sample_login};
use gtk::gio;
use rc_core::api::CipherRequest;
use rc_core::crypto::KdfConfig;
use rc_core::model::VaultItem;
use rc_core::vault::{SessionEpoch, SignInOutcome, VaultEngine, VaultStatus};
use serde_json::json;
use std::io::Write;
use std::time::{Duration, Instant};

type Check<T = ()> = Result<T, &'static str>;

fn passed(stage: &str) -> Check {
    writeln!(std::io::stderr().lock(), "Fixture {stage} passed").map_err(|_| "Evidence unavailable")
}

fn wait_for(condition: impl Fn() -> bool) -> Check {
    let deadline = Instant::now() + Duration::from_secs(45);
    let context = glib::MainContext::default();
    while !condition() {
        if Instant::now() >= deadline {
            return Err("Widget did not settle");
        }
        if !context.iteration(false) {
            std::thread::sleep(Duration::from_millis(2));
        }
    }
    Ok(())
}

fn password() -> Check<SecretString> {
    let high = getrandom::u64().map_err(|_| "Randomness unavailable")?;
    let low = getrandom::u64().map_err(|_| "Randomness unavailable")?;
    Ok(SecretString::new(format!("{high:016x}{low:016x}")))
}

fn launch() -> Check<gtk::Application> {
    passed("gtk-test-entered")?;
    initialize()?;
    passed("wayland-initialized")?;
    let app = application();
    passed("application-created")?;
    app.register(None::<&gio::Cancellable>)
        .map_err(|_| "GTK unavailable")?;
    passed("application-registered")?;
    Ok(app)
}

fn authenticate(ui: &Live, password: &SecretString) {
    ui.password.set_text(password.expose_secret());
    ui.authenticate.emit_clicked();
    assert!(ui.password.text().is_empty());
}

fn settled(ui: &Live) -> Check {
    wait_for(|| !ui.busy())
}

fn require_open(ui: &Live) -> Check<Grant> {
    settled(ui)?;
    assert!(!ui.message.is_visible());
    ui.grant().ok_or("No unlocked session")
}

fn cleared(ui: &Live) {
    let view = &ui.view;
    assert!(view.vault.borrow().items.is_none());
    assert!(view.vault.borrow().rows.is_empty());
    assert!(view.list.row_at_index(0).is_none());
    assert!(view.search.text().is_empty());
    assert!(view.name.text().is_empty());
    assert!(view.site.text().is_empty());
    assert!(view.username.text().is_empty());
    assert!(!view.content.is_visible());
    assert!(ui.editor.name.text().is_empty());
    assert!(ui.editor.username.text().is_empty());
    assert!(ui.editor.site.text().is_empty());
    assert!(ui.editor.password.text().is_empty());
    assert!(!ui.editor.form.is_visible());
    assert!(ui.password.text().is_empty());
    assert!(ui.grant().is_none());
}

fn created_item(engine: &VaultEngine) -> Check<VaultItem> {
    let mut items = engine.list_items().map_err(|_| "List failed")?;
    assert_eq!(items.len(), 1);
    items.pop().ok_or("Missing login")
}

fn verify_login(item: &VaultItem, user: &str, secret: &SecretString) -> Check {
    let login = item.login.as_ref().ok_or("Missing login data")?;
    let correct = item.name == "Summer trip"
        && login.username.as_deref() == Some(user)
        && login.password.as_ref() == Some(secret)
        && login.uris.first().and_then(|uri| uri.uri.as_deref()) == Some("https://trip.invalid");
    assert!(correct);
    Ok(())
}

async fn register(master: &SecretString) -> Check<VaultEngine> {
    let origin = server().map_err(|_| "Fixture unavailable")?;
    passed("server-binding")?;
    let http = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(20))
        .build()
        .map_err(|_| "Registration client failed")?;
    for account in [Account::First, Account::Second] {
        register_user(
            &origin,
            &http,
            account.email(),
            "Desktop fixture",
            master,
            KdfConfig::Pbkdf2 {
                iterations: 600_000,
            },
            None,
        )
        .await
        .map_err(|_| "Registration failed")?;
    }
    passed("registration")?;
    let engine = new_engine().map_err(|_| "Observer unavailable")?;
    let observer = device("observer");
    let outcome = engine
        .sign_in(Account::First.email(), master, &observer, None)
        .await
        .map_err(|_| "Observer sign-in failed")?;
    assert!(matches!(outcome, SignInOutcome::Unlocked));
    passed("observer-ready")?;
    Ok(engine)
}

async fn insert_extras(observer: &VaultEngine, secret: &SecretString) -> Check<String> {
    observer
        .sync()
        .await
        .map_err(|_| "Initial readback failed")?;
    let item = created_item(observer)?;
    verify_login(&item, "riley", secret)?;
    let wire = observer
        .storage()
        .get_cipher(&item.id)
        .map_err(|_| "Missing wire data")?
        .ok_or("Missing cipher")?;
    let mut login = wire.login.ok_or("Missing wire login")?;
    login
        .extra
        .insert("futureProperty".into(), json!({"flag": [true, 8]}));
    let uri = login
        .uris
        .as_mut()
        .and_then(|uris| uris.first_mut())
        .ok_or("Missing wire URI")?;
    uri.extra
        .insert("futureHint".into(), json!(["fixture", false]));
    let mut request = CipherRequest::new(wire.cipher_type, wire.name);
    request.login = Some(login);
    request.key = wire.key;
    request.last_known_revision_date = wire.revision_date;
    request.encrypted_for = observer
        .profile()
        .map_err(|_| "Profile unavailable")?
        .map(|p| p.id);
    let token = observer
        .export_session_for_keystore()
        .map_err(|_| "Observer locked")?
        .ok_or("No session")?
        .access_token;
    let updated = observer
        .client()
        .update_cipher(&token, &item.id, &request)
        .await
        .map_err(|_| "Fixture extension failed")?;
    require_extras(updated.login)?;
    Ok(item.id)
}

fn require_extras(login: Option<rc_core::api::Login>) -> Check {
    let login = login.ok_or("Missing login")?;
    let uri = login
        .uris
        .as_ref()
        .and_then(|uris| uris.first())
        .ok_or("Missing URI")?;
    let intact = login.extra.get("futureProperty") == Some(&json!({"flag": [true, 8]}))
        && uri.extra.get("futureHint") == Some(&json!(["fixture", false]));
    assert!(intact);
    Ok(())
}

fn create(ui: &Live, secret: &SecretString) -> Check {
    ui.create.emit_clicked();
    assert!(ui.editor.form.is_visible());
    ui.editor.name.set_text("   ");
    ui.editor.username.set_text("riley");
    ui.editor.site.set_text("https://trip.invalid");
    ui.editor.password.set_text(secret.expose_secret());
    ui.editor.save.emit_clicked();
    assert!(!ui.busy());
    assert!(ui.editor.form.is_visible());
    assert_eq!(ui.message.text(), "Enter a login name");
    let retained = ui.editor.username.text() == "riley"
        && ui.editor.site.text() == "https://trip.invalid"
        && ui.editor.password.text().as_str() == secret.expose_secret();
    assert!(retained);
    passed("invalid-draft")?;
    ui.editor.name.set_text("Summer trip");
    ui.editor.save.emit_clicked();
    assert!(ui.editor.password.text().is_empty());
    require_open(ui)?;
    assert!(!ui.editor.form.is_visible());
    assert!(ui.view.list.row_at_index(0).is_some());
    let vault = ui.view.vault.borrow();
    let row = vault
        .items
        .as_ref()
        .and_then(|items| items.first())
        .ok_or("No summary")?;
    assert!(
        row.login
            .as_ref()
            .is_some_and(|login| login.password.is_none())
    );
    passed("create")
}

fn edit(ui: &Live) -> Check {
    ui.sync.emit_clicked();
    require_open(ui)?;
    let view = &ui.view;
    view.search.set_text("not-present");
    assert!(view.list.row_at_index(0).is_none());
    view.search.set_text("trip.invalid");
    view.search.emit_activate();
    assert!(view.list.selected_row().is_some());
    passed("search")?;
    ui.edit.emit_clicked();
    assert!(ui.editor.form.is_visible());
    assert!(ui.editor.password.text().is_empty());
    ui.editor.username.set_text("alex");
    ui.editor.save.emit_clicked();
    require_open(ui)?;
    ui.sync.emit_clicked();
    require_open(ui)?;
    view.search.set_text("alex");
    view.search.emit_activate();
    let changed = view.username.text() == "alex";
    assert!(changed);
    passed("edit-and-sync")
}

fn reject_write(ui: &Rc<Live>, previous: Grant) -> Check {
    let active = require_open(ui)?;
    assert!(active != previous);
    let draft = Edit {
        target: None,
        name: "Superseded".into(),
        username: "old".into(),
        site: "https://old.invalid".into(),
        password: password()?,
    };
    ui.submit(Command::Save(previous, draft));
    settled(ui)?;
    assert!(ui.grant() == Some(active));
    assert_eq!(ui.message.text(), "Session changed");
    ui.sync.emit_clicked();
    assert!(require_open(ui)? == active);
    Ok(())
}

fn lifecycle(ui: &Rc<Live>, master: &SecretString) -> Check {
    let original = require_open(ui)?;
    ui.edit.emit_clicked();
    assert!(ui.editor.form.is_visible());
    ui.editor.password.set_text(password()?.expose_secret());
    ui.view.lock.emit_clicked();
    settled(ui)?;
    cleared(ui);
    assert!(matches!(ui.phase.get(), Phase::Locked));
    passed("lock")?;
    authenticate(ui, &password()?);
    settled(ui)?;
    cleared(ui);
    assert!(matches!(ui.phase.get(), Phase::Locked));
    authenticate(ui, master);
    let unlocked = require_open(ui)?;
    assert!(ui.view.list.row_at_index(0).is_some());
    reject_write(ui, original)?;
    passed("password-unlock")?;
    ui.sign_out.emit_clicked();
    settled(ui)?;
    cleared(ui);
    authenticate(ui, master);
    let same_account = require_open(ui)?;
    reject_write(ui, original)?;
    reject_write(ui, unlocked)?;
    assert!(ui.view.list.row_at_index(0).is_some());
    assert!(ui.view.list.row_at_index(1).is_none());
    passed("same-account-sign-in")?;
    ui.switch.emit_clicked();
    settled(ui)?;
    cleared(ui);
    authenticate(ui, master);
    require_open(ui)?;
    assert!(ui.view.list.row_at_index(0).is_none());
    reject_write(ui, same_account)?;
    assert!(ui.view.list.row_at_index(0).is_none());
    passed("reject-stale-write")?;
    passed("account-replacement")
}

async fn send(session: &mut Session, id: u64, command: Command) -> Check<Result<Reply, Fault>> {
    let (job, _cancel, mut receipt) = request(id, command);
    session.execute(job).await;
    receipt.try_recv().map_err(|_| "Missing worker reply")
}

fn require_locked(session: &Session) -> Check {
    assert!(session.grant.is_none());
    let engine = session.engine.as_ref().ok_or("Lost locked session")?;
    assert_eq!(engine.status(), VaultStatus::Locked);
    Ok(())
}

async fn recover_session(master: &SecretString) -> Check<Session> {
    let mut session = Session {
        fail_grant: true,
        ..Session::default()
    };
    let sign_in = || Command::SignIn(Account::First, master.clone());
    let unlock = || Command::Unlock(master.clone());
    let result = send(&mut session, 1, sign_in()).await?;
    assert!(matches!(result, Err(Fault::Operation)));
    assert!(!session.fail_grant && session.engine.is_none() && session.grant.is_none());
    let retry = send(&mut session, 2, sign_in()).await?;
    assert!(matches!(retry, Ok(Reply::Open(_, _))));
    passed("failed-sign-in-rolled-back")?;
    assert!(matches!(session.end(End::Lock), Reply::Locked));
    session.fail_listing = true;
    let result = send(&mut session, 3, unlock()).await?;
    assert!(matches!(result, Err(Fault::Operation)));
    assert!(!session.fail_listing);
    require_locked(&session)?;
    let (job, _cancel, receipt) = request(4, unlock());
    drop(receipt);
    session.execute(job).await;
    require_locked(&session)?;
    let retry = send(&mut session, 5, unlock()).await?;
    assert!(matches!(retry, Ok(Reply::Open(_, _))));
    passed("failed-unlock-relocked-and-retried")?;
    Ok(session)
}

async fn cancel_preflight(master: &SecretString, observer: &VaultEngine) -> Check {
    let mut session = recover_session(master).await?;
    let grant = session.grant.ok_or("Missing grant")?;
    let invalid = Edit {
        target: None,
        name: String::new(),
        username: String::new(),
        site: String::new(),
        password: password()?,
    };
    let rejected = send(&mut session, 6, Command::Save(grant, invalid)).await?;
    assert!(matches!(rejected, Err(Fault::Rejected)));
    assert!(session.authorize(grant).is_ok());
    let item = created_item(observer)?;
    let edit = Edit {
        target: Some(Target {
            id: item.id,
            revision: item.revision_date.ok_or("Missing revision")?,
        }),
        name: "Cancelled".into(),
        username: "cancelled".into(),
        site: "https://cancelled.invalid".into(),
        password: password()?,
    };
    let (job, cancel, mut receipt) = request(7, Command::Save(grant, edit));
    session.cancel_after_preflight = Some(cancel);
    session.execute(job).await;
    assert!(session.cancel_after_preflight.is_none());
    assert!(matches!(receipt.try_recv(), Ok(Err(Fault::Changed))));
    session.end(End::SignOut);
    assert!(session.authorize(grant).is_err());
    observer
        .sync()
        .await
        .map_err(|_| "Cancellation check failed")?;
    let unchanged = created_item(observer)?.name == "Summer trip";
    assert!(unchanged);
    passed("cancelled-preflight-did-not-write")
}

async fn protection_changes(
    ui: &Live,
    observer: &VaultEngine,
    master: &SecretString,
    secret: &SecretString,
) -> Check {
    ui.switch.emit_clicked();
    settled(ui)?;
    authenticate(ui, master);
    require_open(ui)?;
    ui.view.search.emit_activate();
    ui.edit.emit_clicked();
    assert!(ui.editor.form.is_visible());
    ui.editor.username.set_text("blocked");
    let mut item = created_item(observer)?;
    item.reprompt = Some(1);
    let epoch = observer.session_epoch().map_err(|_| "Observer locked")?;
    let protected = observer
        .update_item(&item, Some(epoch))
        .await
        .map_err(|_| "Protection failed")?;
    assert_eq!(protected.reprompt, Some(1));
    ui.editor.save.emit_clicked();
    settled(ui)?;
    assert_eq!(
        ui.message.text(),
        "Login changed. Sync before editing again."
    );
    assert!(!ui.editor.form.is_visible());
    assert!(ui.editor.username.text().is_empty());
    assert!(ui.view.username.text().is_empty());
    assert!(ui.view.list.row_at_index(0).is_none());
    ui.sync.emit_clicked();
    require_open(ui)?;
    assert!(ui.view.list.row_at_index(0).is_none());
    observer
        .sync()
        .await
        .map_err(|_| "Protected readback failed")?;
    let stored = created_item(observer)?;
    verify_login(&stored, "alex", secret)?;
    assert_eq!(stored.reprompt, Some(1));
    passed("protected-edit-rejected")
}

fn wait_for_paint(window: &gtk::ApplicationWindow) -> Check {
    let surface = window.surface().ok_or("Window surface unavailable")?;
    let clock = surface.frame_clock();
    let first_frame = clock.frame_counter() + 1;
    window.queue_draw();
    wait_for(|| {
        let start = first_frame.max(clock.history_start());
        let painted = (start..=clock.frame_counter())
            .filter_map(|id| clock.timings(id))
            .any(|frame| frame.is_complete());
        window.is_mapped() && surface.is_mapped() && painted
    })
    .map_err(|_| "Window frame did not complete")?;
    surface.display().sync();
    Ok(())
}

fn suspend(window: &gtk::ApplicationWindow) -> Check {
    let surface = window.surface().ok_or("Window surface unavailable")?;
    window.set_visible(false);
    wait_for(|| !window.is_mapped() && !surface.is_mapped())?;
    surface.display().sync();
    Ok(())
}

fn close_window(window: &gtk::ApplicationWindow) -> Check {
    let surface = window.surface().ok_or("Window surface unavailable")?;
    let display = surface.display();
    window.close();
    wait_for(|| !window.is_mapped() && surface.is_destroyed())
        .map_err(|_| "Window surface did not close")?;
    display.sync();
    Ok(())
}

fn close(window: &gtk::ApplicationWindow, ui: &Live) -> Check {
    let sender = ui.channel.borrow().clone().ok_or("Missing worker")?;
    close_window(window)?;
    wait_for(|| !window.is_mapped() && sender.is_closed())?;
    cleared(ui);
    Ok(())
}

async fn round_trip(app: &gtk::Application) -> Check {
    let master = password()?;
    let secret = password()?;
    let observer = register(&master).await?;
    let (window, ui) = login_window(app).map_err(|_| "Login window unavailable")?;
    wait_for_paint(&window)?;
    passed("login-window-mapped")?;
    authenticate(&ui, &password()?);
    settled(&ui)?;
    passed("wrong-password-settled")?;
    cleared(&ui);
    assert!(matches!(ui.phase.get(), Phase::SignedOut));
    assert!(ui.message.is_visible());
    assert_eq!(ui.message.text(), "Check your test password");
    passed("wrong-password")?;
    authenticate(&ui, &master);
    require_open(&ui)?;
    passed("sign-in-and-sync")?;
    create(&ui, &secret)?;
    let id = insert_extras(&observer, &secret).await?;
    edit(&ui)?;
    observer.sync().await.map_err(|_| "Readback failed")?;
    let item = created_item(&observer)?;
    let same = item.id == id;
    assert!(same);
    verify_login(&item, "alex", &secret)?;
    passed("independent-readback")?;
    let wire = observer
        .storage()
        .get_cipher(&id)
        .map_err(|_| "Missing update")?
        .ok_or("Missing wire update")?;
    require_extras(wire.login)?;
    passed("unknown-fields")?;
    lifecycle(&ui, &master)?;
    cancel_preflight(&master, &observer).await?;
    observer.sync().await.map_err(|_| "Final readback failed")?;
    verify_login(&created_item(&observer)?, "alex", &secret)?;
    protection_changes(&ui, &observer, &master, &secret).await?;
    suspend(&window)?;
    settled(&ui)?;
    cleared(&ui);
    assert!(matches!(ui.phase.get(), Phase::Locked));
    window.present();
    wait_for_paint(&window)?;
    passed("simulated-suspend")?;
    ui.sign_out.emit_clicked();
    settled(&ui)?;
    cleared(&ui);
    assert!(matches!(ui.phase.get(), Phase::SignedOut));
    passed("sign-out")?;
    close(&window, &ui)
}

#[test]
fn wayland_login_round_trip() -> Check {
    let app = launch()?;
    let runtime = runtime().map_err(|_| "Runtime unavailable")?;
    passed("round-trip-runtime")?;
    runtime.block_on(round_trip(&app))
}

#[test]
fn fresh_process_is_signed_out() -> Check {
    let app = launch()?;
    let mode = launch_mode(std::iter::empty()).ok_or("Missing default launch")?;
    assert!(matches!(mode, Mode::SignedOut));
    let (fresh, clean) = present(&app, Vault::new(mode));
    wait_for_paint(&fresh)?;
    assert!(clean.vault.borrow().items.is_none());
    assert_eq!(clean.status.text(), "Signed out");
    close_window(&fresh)?;
    let (window, ui) = login_window(&app).map_err(|_| "Login window unavailable")?;
    wait_for_paint(&window)?;
    cleared(&ui);
    assert!(matches!(ui.phase.get(), Phase::SignedOut));
    close(&window, &ui)?;
    passed("restart")
}

fn test_reply(id: u64) -> Reply {
    let grant = Grant {
        id,
        epoch: SessionEpoch::from(1_u64),
    };
    let row = sample_login("Pending", "example", "https://pending.invalid");
    Reply::Open(grant, vec![row])
}

fn deliver(job: Job, reply: Reply) -> Check {
    job.reply.send(Ok(reply)).map_err(|_| "Lost receiver")
}

fn next(rx: &mut mpsc::Receiver<Job>) -> Check<Job> {
    rx.try_recv().map_err(|_| "No request")
}

#[derive(Clone, Copy)]
enum Delayed {
    SignIn,
    Unlock,
    Sync,
    Save,
}

fn retry_rejected_save(ui: &Live, receiver: &mut mpsc::Receiver<Job>) -> Check {
    ui.create.emit_clicked();
    ui.editor.name.set_text("Pending save");
    ui.editor.username.set_text("pending-user");
    ui.editor.password.set_text(password()?.expose_secret());
    ui.editor.save.emit_clicked();
    let rejected = next(receiver)?;
    assert!(matches!(rejected.command, Command::Save(_, _)));
    rejected
        .reply
        .send(Err(Fault::Rejected))
        .map_err(|_| "Lost error reply")?;
    settled(ui)?;
    assert!(ui.editor.form.is_visible() && ui.editor.form.is_sensitive());
    let retained =
        ui.editor.name.text() == "Pending save" && ui.editor.username.text() == "pending-user";
    assert!(retained);
    assert!(ui.editor.password.text().is_empty());
    assert!(ui.message.is_visible());
    ui.editor.password.set_text(password()?.expose_secret());
    ui.editor.save.emit_clicked();
    assert!(!ui.editor.form.is_sensitive());
    Ok(())
}

fn late_work(app: &gtk::Application, end: End, delayed: Delayed) -> Check {
    let (window, view) = present(app, Vault::new(Mode::SignedOut));
    let (sender, mut receiver) = mpsc::channel(4);
    let ui = Live::attach(&window, view, sender);
    wait_for_paint(&window)?;
    authenticate(&ui, &password()?);
    if !matches!(delayed, Delayed::SignIn) {
        deliver(next(&mut receiver)?, test_reply(1))?;
        require_open(&ui)?;
        if matches!(delayed, Delayed::Unlock) {
            ui.view.lock.emit_clicked();
            deliver(next(&mut receiver)?, Reply::Locked)?;
            settled(&ui)?;
            authenticate(&ui, &password()?);
        } else if matches!(delayed, Delayed::Sync) {
            ui.sync.emit_clicked();
        } else {
            retry_rejected_save(&ui, &mut receiver)?;
        }
    }
    let old = next(&mut receiver)?;
    assert!(matches!(
        (delayed, &old.command),
        (Delayed::SignIn, Command::SignIn(Account::First, _))
            | (Delayed::Unlock, Command::Unlock(_))
            | (Delayed::Sync, Command::Sync(_))
            | (Delayed::Save, Command::Save(_, _))
    ));
    match end {
        End::Lock => ui.view.lock.emit_clicked(),
        End::Switch => ui.switch.emit_clicked(),
        End::SignOut => ui.sign_out.emit_clicked(),
        End::Suspend => suspend(&window)?,
        End::Close => close_window(&window)?,
    }
    let current = next(&mut receiver)?;
    assert!(matches!(current.command, Command::End(reason) if reason == end));
    assert!(old.cancelled.has_changed().is_err());
    cleared(&ui);
    if end == End::Close {
        drop(current);
    } else {
        let reply =
            if matches!(end, End::Lock | End::Suspend) && !matches!(delayed, Delayed::SignIn) {
                Reply::Locked
            } else {
                Reply::SignedOut
            };
        deliver(current, reply)?;
        settled(&ui)?;
        if matches!(end, End::Switch | End::SignOut) {
            authenticate(&ui, &password()?);
            let newer = next(&mut receiver)?;
            let expected = if end == End::Switch {
                Account::Second
            } else {
                Account::First
            };
            assert!(matches!(newer.command, Command::SignIn(account, _) if account == expected));
            let grant = Grant {
                id: newer.id,
                epoch: SessionEpoch::from(1_u64),
            };
            deliver(newer, Reply::Open(grant, Vec::new()))?;
            require_open(&ui)?;
        }
    }
    let phase = ui.phase.get();
    deliver(old, test_reply(1))?;
    let ready = Rc::new(Cell::new(false));
    let mark = Rc::clone(&ready);
    glib::idle_add_local_once(move || mark.set(true));
    wait_for(|| ready.get())?;
    assert!(ui.phase.get() == phase);
    assert!(ui.view.list.row_at_index(0).is_none());
    if !matches!(phase, Phase::Open(_)) {
        cleared(&ui);
    }
    if end != End::Close {
        close_window(&window)?;
    }
    Ok(())
}

#[test]
fn stale_gtk_replies() -> Check {
    let app = launch()?;
    for (end, stage) in [
        (End::Lock, "lock-rejects-late-replies"),
        (End::SignOut, "sign-out-and-sign-in-reject-late-replies"),
        (End::Switch, "replacement-rejects-late-replies"),
        (End::Close, "close-rejects-late-replies"),
        (End::Suspend, "suspend-rejects-late-replies"),
    ] {
        for delayed in [
            Delayed::SignIn,
            Delayed::Unlock,
            Delayed::Sync,
            Delayed::Save,
        ] {
            late_work(&app, end, delayed)?;
        }
        passed(stage)?;
    }
    Ok(())
}

#[test]
fn protected_logins_are_unavailable() {
    let mut record = sample_login("Private", "hidden", "https://private.invalid");
    record.reprompt = Some(1);
    assert!(!eligible(&record));
    assert!(summary(record).is_none());
}

#[test]
fn identity_requires_owner_and_private_loopback() {
    let table = "0: 0100007F:46FF 00000000:0000 0A 0:0 00:0 0 10001 0 45";
    let sockets = ["45".to_owned()];
    assert!(owns_listener(table, &sockets));
    assert!(!owns_listener(table, &["12".to_owned()]));
    assert!(!owns_listener(
        &table.replace("0100007F", "00000000"),
        &sockets
    ));
    assert!(!owns_listener(&table.replace("0A", "01"), &sockets));
    assert!(!owns_listener(&format!("{table}\n{table}"), &sockets));
}
