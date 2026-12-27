use gtk::prelude::*;
use gtk::{gio, glib};
use rc_core::model::{CipherType, VaultItem, VaultLogin, VaultLoginUri};
use rc_core::search::{SearchQuery, search_items};
use std::cell::RefCell;
use std::ffi::OsString;
use std::rc::Rc;

#[cfg(feature = "disposable")]
mod disposable;
#[cfg(all(test, feature = "disposable"))]
#[path = "../../crates/rc-core/tests/support/mod.rs"]
mod support;
#[cfg(test)]
mod tests;

#[derive(Clone, Copy)]
enum Mode {
    SignedOut,
    Test,
    #[cfg(feature = "disposable")]
    Disposable,
}

fn launch_mode(mut arguments: impl Iterator<Item = OsString>) -> Option<Mode> {
    match (arguments.next(), arguments.next()) {
        (None, None) => Some(Mode::SignedOut),
        (Some(flag), None) if flag == "--test-session" => Some(Mode::Test),
        #[cfg(feature = "disposable")]
        (Some(flag), None) if flag == "--disposable-login" => Some(Mode::Disposable),
        _ => None,
    }
}

fn sample_login(name: &str, username: &str, site: &str) -> VaultItem {
    VaultItem {
        id: name.to_owned(),
        organization_id: None,
        folder_id: None,
        cipher_type: CipherType::LOGIN,
        name: name.to_owned(),
        notes: None,
        favorite: false,
        reprompt: None,
        fields: Vec::new(),
        login: Some(VaultLogin {
            username: Some(username.to_owned()),
            uris: vec![VaultLoginUri {
                uri: Some(site.to_owned()),
                match_type: None,
            }],
            ..VaultLogin::default()
        }),
        secure_note: None,
        card: None,
        identity: None,
        ssh_key: None,
        password_history: Vec::new(),
        collection_ids: Vec::new(),
        revision_date: None,
        creation_date: None,
        deleted_date: None,
    }
}

struct LoginSummary {
    #[cfg(feature = "disposable")]
    id: String,
    #[cfg(feature = "disposable")]
    revision: Option<String>,
    name: String,
    username: String,
    site: String,
}

struct Vault {
    items: Option<Vec<VaultItem>>,
    rows: Vec<LoginSummary>,
}

impl Vault {
    fn new(mode: Mode) -> Self {
        let items = if matches!(mode, Mode::Test) {
            Some(vec![
                sample_login("Atlas", "riley", "https://atlas.example"),
                sample_login(
                    "Northwind Mail",
                    "mailbox",
                    "https://mail.northwind.example",
                ),
                sample_login("Studio Notes", "designer", "https://studio.example"),
            ])
        } else {
            None
        };
        Self {
            items,
            rows: Vec::new(),
        }
    }

    fn search(&self, query: &str) -> Vec<LoginSummary> {
        let Some(items) = &self.items else {
            return Vec::new();
        };
        let request = SearchQuery {
            query,
            ..SearchQuery::default()
        };
        search_items(items, &request)
            .into_iter()
            .filter_map(|hit| {
                let login = hit.item.login.as_ref()?;
                Some(LoginSummary {
                    #[cfg(feature = "disposable")]
                    id: hit.item.id.clone(),
                    #[cfg(feature = "disposable")]
                    revision: hit.item.revision_date.clone(),
                    name: hit.item.name.clone(),
                    username: login.username.clone().unwrap_or_default(),
                    site: login.uris.first()?.uri.clone()?,
                })
            })
            .collect()
    }

    fn apply(&mut self, rows: Vec<LoginSummary>) -> bool {
        if self.items.is_none() {
            return false;
        }
        self.rows = rows;
        true
    }

    fn clear(&mut self) {
        self.items = None;
        self.rows.clear();
    }
}

fn initialize() -> Result<(), &'static str> {
    gtk::gdk::set_allowed_backends("wayland");
    gtk::init().map_err(|_| "Wayland startup failed")
}

fn application() -> gtk::Application {
    gtk::Application::builder()
        .application_id("io.damao.realcoffee")
        .flags(gio::ApplicationFlags::NON_UNIQUE)
        .build()
}

fn main() -> glib::ExitCode {
    let Some(mode) = launch_mode(std::env::args_os().skip(1)) else {
        return glib::ExitCode::from(64);
    };
    #[cfg(feature = "disposable")]
    if matches!(mode, Mode::Disposable) && disposable::server().is_err() {
        return glib::ExitCode::from(77);
    }
    if initialize().is_err() {
        return glib::ExitCode::from(69);
    }
    let app = application();
    app.connect_activate(move |app| {
        #[cfg(feature = "disposable")]
        if matches!(mode, Mode::Disposable) {
            if disposable::login_window(app).is_err() {
                app.quit();
            }
            return;
        }
        present(app, Vault::new(mode));
    });
    app.run_with_args(&["real-coffee-linux"])
}

fn column(spacing: i32, margin: i32) -> gtk::Box {
    gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(spacing)
        .margin_top(margin)
        .margin_bottom(margin)
        .margin_start(margin)
        .margin_end(margin)
        .build()
}

fn label(text: &str, style: &str) -> gtk::Label {
    let label = gtk::Label::builder()
        .label(text)
        .ellipsize(gtk::pango::EllipsizeMode::End)
        .xalign(0.0)
        .build();
    label.add_css_class(style);
    label
}

fn field(parent: &gtk::Box, caption: &str) -> gtk::Label {
    let group = column(4, 0);
    let name = label(caption, "dim-label");
    let value = label("", "body");
    group.append(&name);
    group.append(&value);
    parent.append(&group);
    value
}

struct VaultView {
    #[cfg(feature = "disposable")]
    header: gtk::HeaderBar,
    #[cfg(feature = "disposable")]
    root: gtk::Box,
    vault: RefCell<Vault>,
    badge: gtk::Label,
    lock: gtk::Button,
    content: gtk::Box,
    search: gtk::SearchEntry,
    list: gtk::ListBox,
    fields: gtk::Box,
    name: gtk::Label,
    username: gtk::Label,
    site: gtk::Label,
    prompt: gtk::Label,
    cover: gtk::Box,
    status: gtk::Label,
}

impl VaultView {
    fn new(window: &gtk::ApplicationWindow, vault: Vault) -> Self {
        let header = gtk::HeaderBar::new();
        let badge = label("Test session", "heading");
        let lock = gtk::Button::with_mnemonic("_Lock");
        lock.set_tooltip_text(Some("Lock vault"));
        header.pack_start(&badge);
        header.pack_end(&lock);
        window.set_titlebar(Some(&header));

        let root = column(0, 0);
        window.set_child(Some(&root));
        let cover = column(14, 24);
        cover.set_valign(gtk::Align::Center);
        cover.set_halign(gtk::Align::Center);
        cover.set_vexpand(true);
        let icon = gtk::Image::from_icon_name("system-lock-screen-symbolic");
        icon.set_pixel_size(48);
        let status = label("Signed out", "title-1");
        status.set_xalign(0.5);
        let close = gtk::Button::with_mnemonic("_Close window");
        let weak_window = window.downgrade();
        close.connect_clicked(move |_| {
            if let Some(window) = weak_window.upgrade() {
                window.close();
            }
        });
        cover.append(&icon);
        cover.append(&status);
        cover.append(&close);
        root.append(&cover);

        let content = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        content.set_vexpand(true);
        root.append(&content);
        let sidebar = column(12, 16);
        sidebar.set_width_request(256);
        let search = gtk::SearchEntry::builder()
            .placeholder_text("Search logins")
            .enable_undo(false)
            .build();
        search.update_property(&[gtk::accessible::Property::Label("Search logins")]);
        sidebar.append(&search);
        let list = gtk::ListBox::new();
        list.add_css_class("navigation-sidebar");
        list.update_property(&[gtk::accessible::Property::Label("Logins")]);
        list.set_selection_mode(gtk::SelectionMode::Single);
        list.set_placeholder(Some(&gtk::Label::new(Some("No matching logins"))));
        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vexpand(true)
            .child(&list)
            .build();
        sidebar.append(&scroll);
        content.append(&sidebar);
        content.append(&gtk::Separator::new(gtk::Orientation::Vertical));

        let prompt = label("Select a login", "dim-label");
        prompt.set_xalign(0.5);
        prompt.set_hexpand(true);
        let fields = column(24, 32);
        fields.set_hexpand(true);
        let name = label("", "title-1");
        fields.append(&name);
        let username = field(&fields, "Username");
        let site = field(&fields, "Website");
        content.append(&prompt);
        content.append(&fields);

        Self {
            #[cfg(feature = "disposable")]
            header,
            #[cfg(feature = "disposable")]
            root,
            vault: RefCell::new(vault),
            badge,
            lock,
            content,
            search,
            list,
            fields,
            name,
            username,
            site,
            prompt,
            cover,
            status,
        }
    }

    fn set_open(&self, open: bool) {
        self.lock.set_visible(open);
        self.badge.set_visible(open);
        self.content.set_visible(open);
        self.cover.set_visible(!open);
    }

    fn filter(&self) {
        let rows = self.vault.borrow().search(&self.search.text());
        self.show_results(rows);
    }

    fn show_results(&self, rows: Vec<LoginSummary>) {
        if !self.vault.borrow_mut().apply(rows) {
            return;
        }
        self.clear_rows();
        for login in &self.vault.borrow().rows {
            let row = column(3, 10);
            row.append(&label(&login.name, "heading"));
            row.append(&label(&login.username, "dim-label"));
            self.list.append(&row);
        }
    }

    fn clear_rows(&self) {
        self.list.unselect_all();
        while let Some(row) = self.list.row_at_index(0) {
            self.list.remove(&row);
        }
        self.show_selection(None);
    }

    fn show_selection(&self, selection: Option<&gtk::ListBoxRow>) {
        if self.list.selected_row().as_ref() != selection {
            return;
        }
        let vault = self.vault.borrow();
        let selected = if let Some(row) = selection {
            if row.parent().as_ref() != Some(self.list.upcast_ref::<gtk::Widget>()) {
                return;
            }
            let Ok(index) = usize::try_from(row.index()) else {
                return;
            };
            vault.rows.get(index)
        } else {
            None
        };
        self.name.set_text(selected.map_or("", |login| &login.name));
        self.username
            .set_text(selected.map_or("", |login| &login.username));
        self.site.set_text(selected.map_or("", |login| &login.site));
        self.fields.set_visible(selected.is_some());
        self.prompt.set_visible(selected.is_none());
    }

    fn clear(&self) {
        if self.vault.borrow().items.is_none() {
            return;
        }
        self.vault.borrow_mut().clear();
        self.set_open(false);
        self.search.set_text("");
        self.clear_rows();
        self.status.set_text("Vault locked");
    }
}

fn present(app: &gtk::Application, vault: Vault) -> (gtk::ApplicationWindow, Rc<VaultView>) {
    let window = gtk::ApplicationWindow::builder()
        .application(app)
        .title("Real Coffee")
        .default_width(800)
        .default_height(500)
        .build();
    let open = vault.items.is_some();
    let view = Rc::new(VaultView::new(&window, vault));
    let target = Rc::downgrade(&view);
    view.search.connect_changed(move |_| {
        if let Some(view) = target.upgrade() {
            view.filter();
        }
    });
    let list = view.list.clone();
    view.search.connect_activate(move |_| {
        if let Some(row) = list.row_at_index(0) {
            list.select_row(Some(&row));
            row.grab_focus();
        }
    });
    let target = Rc::downgrade(&view);
    view.list.connect_row_selected(move |_, row| {
        if let Some(view) = target.upgrade() {
            view.show_selection(row);
        }
    });
    let target = Rc::downgrade(&view);
    view.lock.connect_clicked(move |_| {
        if let Some(view) = target.upgrade() {
            view.clear();
        }
    });
    let closing = Rc::clone(&view);
    window.connect_close_request(move |_| {
        closing.clear();
        glib::Propagation::Proceed
    });
    let clearing = Rc::clone(&view);
    window.connect_unmap(move |_| clearing.clear());
    view.set_open(open);
    if open {
        view.filter();
    }
    window.present();
    if open {
        view.search.grab_focus();
    }
    (window, view)
}
