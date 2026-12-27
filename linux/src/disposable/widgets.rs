use super::{Account, Command, Edit, End, Fault, Grant, Job, Reply, Target, runtime, server, work};
use crate::{LoginSummary, Mode, Vault, VaultView, column, label, present};
use gtk::glib;
use gtk::prelude::*;
use rc_core::secret::SecretString;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use tokio::sync::{mpsc, oneshot};

#[cfg(test)]
#[path = "tests.rs"]
mod tests;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    SignedOut,
    Open(Grant),
    Locked,
    Closed,
}

fn secret_field(caption: &str) -> gtk::PasswordEntry {
    let field = gtk::PasswordEntry::new();
    field.set_enable_undo(false);
    field.set_placeholder_text(Some(caption));
    field.update_property(&[gtk::accessible::Property::Label(caption)]);
    field
}

fn text_field(parent: &gtk::Box, caption: &str) -> gtk::Entry {
    let entry = gtk::Entry::builder().enable_undo(false).build();
    entry.update_property(&[gtk::accessible::Property::Label(caption)]);
    parent.append(&label(caption, "dim-label"));
    parent.append(&entry);
    entry
}

#[derive(Clone)]
struct Draft {
    grant: Grant,
    target: Option<Target>,
}

struct Editor {
    form: gtk::Box,
    title: gtk::Label,
    name: gtk::Entry,
    username: gtk::Entry,
    site: gtk::Entry,
    password: gtk::PasswordEntry,
    save: gtk::Button,
    cancel: gtk::Button,
    draft: RefCell<Option<Draft>>,
}

impl Editor {
    fn new(parent: &gtk::Box) -> Self {
        let form = column(8, 24);
        form.set_hexpand(true);
        let title = label("New login", "title-2");
        form.append(&title);
        let name = text_field(&form, "Name");
        let username = text_field(&form, "Username");
        let site = text_field(&form, "Website");
        let password = secret_field("Password");
        form.append(&label("Password", "dim-label"));
        form.append(&password);
        let commands = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        commands.set_halign(gtk::Align::End);
        let cancel = gtk::Button::with_mnemonic("_Cancel");
        let save = gtk::Button::with_mnemonic("_Save");
        save.add_css_class("suggested-action");
        commands.append(&cancel);
        commands.append(&save);
        form.append(&commands);
        parent.append(&form);
        form.set_visible(false);
        Self {
            form,
            title,
            name,
            username,
            site,
            password,
            save,
            cancel,
            draft: RefCell::new(None),
        }
    }

    fn clear(&self) {
        self.form.set_visible(false);
        self.name.set_text("");
        self.username.set_text("");
        self.site.set_text("");
        self.password.set_text("");
        self.draft.take();
    }

    fn open(&self, grant: Grant, selected: Option<(Target, &LoginSummary)>) {
        self.clear();
        let target = if let Some((target, row)) = selected {
            self.title.set_text("Edit login");
            self.name.set_text(&row.name);
            self.username.set_text(&row.username);
            self.site.set_text(&row.site);
            self.password
                .set_placeholder_text(Some("Leave blank to keep the password"));
            Some(target)
        } else {
            self.title.set_text("New login");
            self.password.set_placeholder_text(Some("Password"));
            None
        };
        self.draft.replace(Some(Draft { grant, target }));
        self.form.set_visible(true);
        self.name.grab_focus();
    }
}

pub(crate) struct Live {
    view: Rc<VaultView>,
    channel: RefCell<Option<mpsc::Sender<Job>>>,
    next: Cell<u64>,
    pending: RefCell<Option<oneshot::Sender<()>>>,
    phase: Cell<Phase>,
    account: Cell<Account>,
    email: gtk::Label,
    password: gtk::PasswordEntry,
    authenticate: gtk::Button,
    sign_out: gtk::Button,
    switch: gtk::Button,
    sync: gtk::Button,
    create: gtk::Button,
    edit: gtk::Button,
    editor: Editor,
    message: gtk::Label,
}

impl Live {
    fn attach(
        window: &gtk::ApplicationWindow,
        view: Rc<VaultView>,
        sender: mpsc::Sender<Job>,
    ) -> Rc<Self> {
        let email = label(Account::First.email(), "dim-label");
        email.set_xalign(0.5);
        let password = secret_field("Test account password");
        let authenticate = gtk::Button::with_mnemonic("_Sign in");
        authenticate.add_css_class("suggested-action");
        view.cover.insert_child_after(&email, Some(&view.status));
        view.cover.insert_child_after(&password, Some(&email));
        view.cover
            .insert_child_after(&authenticate, Some(&password));

        let sync = gtk::Button::with_mnemonic("S_ync");
        let create = gtk::Button::with_mnemonic("_New login");
        let sign_out = gtk::Button::with_mnemonic("Sign _out");
        let switch = gtk::Button::with_label("Switch test account");
        view.header.pack_start(&sync);
        view.header.pack_start(&create);
        view.header.pack_end(&sign_out);
        view.header.pack_end(&switch);

        let edit = gtk::Button::with_mnemonic("_Edit login");
        edit.set_halign(gtk::Align::Start);
        view.fields.append(&edit);
        let editor = Editor::new(&view.content);
        let message = label("", "error");
        message.set_margin_start(16);
        message.set_margin_bottom(12);
        message.set_visible(false);
        view.root.append(&message);

        let live = Rc::new(Self {
            view,
            channel: RefCell::new(Some(sender)),
            next: Cell::new(0),
            pending: RefCell::new(None),
            phase: Cell::new(Phase::SignedOut),
            account: Cell::new(Account::First),
            email,
            password,
            authenticate,
            sign_out,
            switch,
            sync,
            create,
            edit,
            editor,
            message,
        });
        live.connect(window);
        live.render();
        live.password.grab_focus();
        live
    }

    fn on(self: &Rc<Self>, button: &gtk::Button, action: impl Fn(&Rc<Self>) + 'static) {
        let weak = Rc::downgrade(self);
        button.connect_clicked(move |_| {
            if let Some(live) = weak.upgrade() {
                action(&live);
            }
        });
    }

    fn connect(self: &Rc<Self>, window: &gtk::ApplicationWindow) {
        self.on(&self.authenticate, Self::authenticate);
        let weak = Rc::downgrade(self);
        self.password.connect_activate(move |_| {
            if let Some(live) = weak.upgrade() {
                live.authenticate();
            }
        });
        self.on(&self.view.lock, |ui| ui.end(End::Lock));
        self.on(&self.sign_out, |ui| ui.end(End::SignOut));
        self.on(&self.switch, |ui| ui.end(End::Switch));
        self.on(&self.create, |ui| ui.open_editor(false));
        self.on(&self.edit, |ui| ui.open_editor(true));
        self.on(&self.editor.cancel, |ui| ui.dismiss_editor());
        self.on(&self.editor.save, Self::save);
        self.on(&self.sync, |ui| {
            if !ui.editor.form.is_visible()
                && let Some(grant) = ui.grant()
            {
                ui.submit(Command::Sync(grant));
            }
        });
        let closing = Rc::clone(self);
        window.connect_close_request(move |_| {
            closing.end(End::Close);
            glib::Propagation::Proceed
        });
        let suspending = Rc::clone(self);
        window.connect_suspended_notify(move |window| {
            if window.is_mapped() && window.is_suspended() {
                suspending.end(End::Suspend);
            }
        });
        let hiding = Rc::clone(self);
        window.connect_unmap(move |_| hiding.end(End::Suspend));
    }

    fn render(&self) {
        let closed = self.phase.get() == Phase::Closed;
        let ready = !self.busy() && !closed;
        let open = self.grant().is_some();
        let locked = self.phase.get() == Phase::Locked;
        let editing = self.editor.form.is_visible();
        self.view.set_open(open);
        self.view.badge.set_visible(true);
        self.view.status.set_text(match self.phase.get() {
            Phase::Closed => "Session ended",
            Phase::Locked => "Vault locked",
            _ => "Disposable sign-in",
        });
        self.email.set_text(self.account.get().email());
        self.authenticate
            .set_label(if locked { "_Unlock" } else { "_Sign in" });
        self.authenticate.set_sensitive(ready);
        self.password.set_sensitive(ready);
        self.sign_out.set_visible(open || locked || self.busy());
        self.switch.set_sensitive(!closed);
        self.sync.set_visible(open);
        self.create.set_visible(open);
        self.sync.set_sensitive(ready && !editing);
        self.create.set_sensitive(ready && !editing);
        self.edit.set_sensitive(ready);
        self.view.list.set_sensitive(ready && !editing);
        self.view.search.set_sensitive(ready && !editing);
        self.editor.form.set_sensitive(ready);
    }

    fn grant(&self) -> Option<Grant> {
        match self.phase.get() {
            Phase::Open(grant) => Some(grant),
            _ => None,
        }
    }

    fn busy(&self) -> bool {
        self.pending.borrow().is_some()
    }

    fn authenticate(self: &Rc<Self>) {
        if self.busy() {
            return;
        }
        let secret = SecretString::new(self.password.text().to_string());
        self.password.set_text("");
        match self.phase.get() {
            Phase::SignedOut => self.submit(Command::SignIn(self.account.get(), secret)),
            Phase::Locked => self.submit(Command::Unlock(secret)),
            _ => {}
        }
    }

    fn open_editor(&self, editing: bool) {
        let Some(grant) = self.grant() else { return };
        if self.busy() || self.editor.form.is_visible() {
            return;
        }
        let vault = self.view.vault.borrow();
        let selected = if editing {
            let Some(row) = self.view.list.selected_row() else {
                return;
            };
            if row.parent().as_ref() != Some(self.view.list.upcast_ref::<gtk::Widget>()) {
                return;
            }
            let Ok(index) = usize::try_from(row.index()) else {
                return;
            };
            let Some(summary) = vault.rows.get(index) else {
                return;
            };
            let Some(revision) = summary.revision.clone() else {
                return;
            };
            Some((
                Target {
                    id: summary.id.clone(),
                    revision,
                },
                summary,
            ))
        } else {
            None
        };
        self.view.fields.set_visible(false);
        self.view.prompt.set_visible(false);
        self.editor.open(grant, selected);
        drop(vault);
        self.render();
    }

    fn dismiss_editor(&self) {
        self.message.set_visible(false);
        self.editor.clear();
        self.view
            .show_selection(self.view.list.selected_row().as_ref());
        self.render();
    }

    fn save(self: &Rc<Self>) {
        if self.busy() || !self.editor.form.is_visible() {
            return;
        }
        let Some(Draft { grant, target }) = self.editor.draft.borrow().clone() else {
            return;
        };
        if self.grant() != Some(grant) {
            self.dismiss_editor();
            return;
        }
        let name = self.editor.name.text().to_string();
        if name.trim().is_empty() {
            self.message.set_text("Enter a login name");
            self.message.set_visible(true);
            self.editor.name.grab_focus();
            return;
        }
        let edit = Edit {
            target,
            name,
            username: self.editor.username.text().to_string(),
            site: self.editor.site.text().to_string(),
            password: SecretString::new(self.editor.password.text().to_string()),
        };
        self.editor.password.set_text("");
        self.submit(Command::Save(grant, edit));
    }

    fn end(self: &Rc<Self>, reason: End) {
        if self.phase.get() == Phase::Closed {
            return;
        }
        self.pending.take();
        self.phase.set(if reason == End::Close {
            Phase::Closed
        } else {
            Phase::SignedOut
        });
        self.password.set_text("");
        self.editor.clear();
        self.view.clear();
        if reason == End::Switch {
            self.account.set(match self.account.get() {
                Account::First => Account::Second,
                Account::Second => Account::First,
            });
        }
        self.submit(Command::End(reason));
    }

    fn submit(self: &Rc<Self>, command: Command) {
        if self.busy() {
            return;
        }
        let id = self.next.get().wrapping_add(1);
        self.next.set(id);
        self.message.set_visible(false);
        let (cancel, cancelled) = oneshot::channel();
        let (reply, receipt) = oneshot::channel();
        let job = Job {
            id,
            command,
            cancelled,
            reply,
        };
        let sent = self
            .channel
            .borrow()
            .as_ref()
            .is_some_and(|tx| tx.try_send(job).is_ok());
        if !sent || self.phase.get() == Phase::Closed {
            self.channel.take();
            self.editor.clear();
            self.password.set_text("");
            self.view.clear();
            self.phase.set(Phase::Closed);
            self.render();
            return;
        }
        self.pending.replace(Some(cancel));
        self.render();
        let weak = Rc::downgrade(self);
        glib::spawn_future_local(async move {
            let result = receipt.await.unwrap_or(Err(Fault::Origin));
            if let Some(live) = weak.upgrade() {
                live.complete(id, result);
            }
        });
    }

    fn complete(&self, id: u64, result: Result<Reply, Fault>) {
        if self.next.get() != id || self.phase.get() == Phase::Closed {
            return;
        }
        self.pending.take();
        let saving = self.editor.form.is_visible();
        if saving && !matches!(result, Err(Fault::Rejected)) {
            self.editor.clear();
        }
        match result {
            Ok(Reply::SignedOut) => self.phase.set(Phase::SignedOut),
            Ok(Reply::Locked) => self.phase.set(Phase::Locked),
            Ok(Reply::Open(grant, items)) => {
                self.phase.set(Phase::Open(grant));
                self.view.vault.borrow_mut().items = Some(items);
                self.view.filter();
            }
            Err(fault) => {
                let text = match fault {
                    Fault::Credentials => "Check your test password",
                    Fault::Rejected => "Review the login and re-enter the password",
                    Fault::Changed => "Session changed",
                    Fault::ItemChanged => {
                        self.view.clear();
                        "Login changed. Sync before editing again."
                    }
                    Fault::Operation if saving => {
                        self.view.clear();
                        "Save unconfirmed. Sync to check the vault."
                    }
                    Fault::Operation => "Could not complete this operation",
                    Fault::Origin => {
                        self.editor.clear();
                        self.view.clear();
                        self.phase.set(Phase::SignedOut);
                        "Test server unavailable"
                    }
                };
                self.message.set_text(text);
                self.message.set_visible(true);
            }
        }
        self.render();
    }
}

pub(crate) fn login_window(
    app: &gtk::Application,
) -> Result<(gtk::ApplicationWindow, Rc<Live>), Fault> {
    server()?;
    let runtime = runtime().map_err(|_| Fault::Operation)?;
    let (sender, queue) = mpsc::channel(4);
    let (done, completed) = oneshot::channel();
    let hold = app.hold();
    std::thread::Builder::new()
        .name("desktop-vault".into())
        .spawn(move || {
            runtime.block_on(work(queue));
            drop(runtime);
            let _ = done.send(());
        })
        .map_err(|_| Fault::Operation)?;
    glib::spawn_future_local(async move {
        let _ = completed.await;
        drop(hold);
    });
    let (window, view) = present(app, Vault::new(Mode::Disposable));
    let live = Live::attach(&window, view, sender);
    Ok((window, live))
}
