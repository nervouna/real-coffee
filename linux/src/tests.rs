use super::*;
use rc_core::secret::SecretString;
use std::io::Write;
use std::time::{Duration, Instant};

#[test]
fn samples_require_an_explicit_test_session() {
    assert!(matches!(
        launch_mode(std::iter::empty()),
        Some(Mode::SignedOut)
    ));
    assert!(matches!(
        launch_mode(["--test-session".into()].into_iter()),
        Some(Mode::Test)
    ));
    assert!(launch_mode(["--demo".into()].into_iter()).is_none());
    assert!(launch_mode(["--test-session".into(), "extra".into()].into_iter()).is_none());
    let vault = Vault::new(Mode::SignedOut);
    assert!(vault.items.is_none());
    assert!(vault.search("").is_empty());
}

#[test]
fn core_search_filters_by_login_and_website() {
    let vault = Vault::new(Mode::Test);
    assert_eq!(vault.search("").len(), 3);
    let matches = vault.search("riley atlas.example");
    assert_eq!(matches.len(), 1);
    assert_eq!(matches[0].name, "Atlas");
    assert!(vault.search("no-such-login").is_empty());
}

#[test]
fn clearing_a_session_rejects_outstanding_results() {
    let mut vault = Vault::new(Mode::Test);
    let old = vault.search("atlas");
    assert!(!old.is_empty());
    assert!(vault.apply(vault.search("")));
    vault.clear();
    assert!(!vault.apply(old));
    assert!(vault.items.is_none());
    assert!(vault.rows.is_empty());
    assert!(vault.search("").is_empty());
}

type Check = Result<(), &'static str>;

fn wait_until(ready: impl Fn() -> bool) -> Check {
    let deadline = Instant::now() + Duration::from_secs(5);
    let context = glib::MainContext::default();
    while !ready() {
        if Instant::now() >= deadline {
            return Err("Window did not reach the expected state");
        }
        context.iteration(false);
    }
    Ok(())
}

fn focus_in(window: &gtk::ApplicationWindow, target: &impl IsA<gtk::Widget>) -> bool {
    let target: &gtk::Widget = target.as_ref();
    GtkWindowExt::focus(window).is_some_and(|focus| focus == *target || focus.is_ancestor(target))
}

fn has_keyboard_focus(window: &gtk::ApplicationWindow, target: &impl IsA<gtk::Widget>) -> bool {
    window.is_active()
        && focus_in(window, target)
        && GtkWindowExt::focus(window).is_some_and(|widget| widget.has_focus())
}

fn excludes_marker(widget: &gtk::Widget, marker: &str) -> bool {
    if let Some(label) = widget.downcast_ref::<gtk::Label>()
        && label.text().contains(marker)
    {
        return false;
    }
    let mut child = widget.first_child();
    while let Some(current) = child {
        if !excludes_marker(&current, marker) {
            return false;
        }
        child = current.next_sibling();
    }
    true
}

fn check_cleared(view: &VaultView) {
    assert!(view.vault.borrow().items.is_none());
    assert!(view.vault.borrow().rows.is_empty());
    assert!(view.search.text().is_empty());
    assert!(view.list.row_at_index(0).is_none());
    assert!(view.list.selected_row().is_none());
    assert!(view.name.text().is_empty());
    assert!(view.username.text().is_empty());
    assert!(view.site.text().is_empty());
    assert!(!view.lock.is_visible());
    assert!(!view.content.is_visible());
}

fn check_test_session(app: &gtk::Application, lock_first: bool, keyboard: bool) -> Check {
    let marker = "private-field-canary";
    let mut vault = Vault::new(Mode::Test);
    let items = vault.items.as_mut().ok_or("No fixture session")?;
    for item in items {
        let login = item.login.as_mut().ok_or("Missing login")?;
        login.password = Some(SecretString::new(marker));
    }
    let (window, view) = present(app, vault);
    wait_until(|| {
        window.is_mapped() && window.surface().is_some_and(|surface| surface.is_mapped())
    })?;
    assert!(focus_in(&window, &view.search));
    if keyboard {
        wait_until(|| has_keyboard_focus(&window, &view.search))
            .map_err(|_| "Search focus unavailable")?;
    }
    assert!(view.list.row_at_index(2).is_some());
    assert!(excludes_marker(window.upcast_ref(), marker));
    view.search.set_text("no-such-login");
    assert!(view.list.row_at_index(0).is_none());
    let empty = view.list.first_child().ok_or("Missing empty state")?;
    let message = empty
        .downcast_ref::<gtk::Label>()
        .ok_or("Missing empty label")?;
    assert_eq!(message.text(), "No matching logins");
    assert!(message.is_mapped());
    view.search.set_text("atlas");
    assert!(!message.is_mapped());
    let row = view.list.row_at_index(0).ok_or("Filter returned no row")?;
    assert!(view.list.row_at_index(1).is_none());
    view.search.emit_activate();
    assert!(focus_in(&window, &row));
    if keyboard {
        wait_until(|| has_keyboard_focus(&window, &row)).map_err(|_| "Row focus unavailable")?;
    }
    assert!(view.list.selected_row().is_some());
    assert_eq!(view.name.text(), "Atlas");
    assert_eq!(view.username.text(), "riley");
    assert_eq!(view.site.text(), "https://atlas.example");
    assert!(excludes_marker(window.upcast_ref(), marker));
    view.search.set_text("studio");
    assert!(view.list.selected_row().is_none());
    assert!(row.parent().is_none());
    view.show_selection(Some(&row));
    assert!(view.name.text().is_empty());
    view.search.emit_activate();
    let current = view.list.selected_row().ok_or("No replacement selection")?;
    view.show_selection(Some(&row));
    view.show_selection(None);
    assert_eq!(view.list.selected_row().as_ref(), Some(&current));
    assert_eq!(view.name.text(), "Studio Notes");
    assert_eq!(view.username.text(), "designer");
    assert_eq!(view.site.text(), "https://studio.example");
    let pending = view.vault.borrow().search("");
    if lock_first {
        view.lock.emit_clicked();
        assert_eq!(view.status.text(), "Vault locked");
        check_cleared(&view);
    } else {
        window.close();
        wait_until(|| !window.is_mapped())?;
    }
    view.show_results(pending);
    view.show_selection(Some(&row));
    view.show_selection(Some(&current));
    check_cleared(&view);
    if lock_first {
        window.close();
        wait_until(|| !window.is_mapped())?;
    }
    Ok(())
}

#[test]
fn wayland_search_selection_lock_close_and_fresh_launch() -> Check {
    initialize()?;
    let display = gtk::gdk::Display::default().ok_or("Missing display")?;
    let has_keyboard = || {
        display
            .default_seat()
            .is_some_and(|seat| seat.keyboard().is_some())
    };
    let keyboard = std::env::var_os("RC_REQUIRE_KEYBOARD").is_some() || has_keyboard();
    if keyboard {
        wait_until(has_keyboard).map_err(|_| "Keyboard seat unavailable")?;
    }
    let app = application();
    app.register(None::<&gio::Cancellable>)
        .map_err(|_| "Registration failed")?;
    check_test_session(&app, true, keyboard)?;
    check_test_session(&app, false, keyboard)?;
    let (window, view) = present(&app, Vault::new(Mode::SignedOut));
    wait_until(|| window.is_mapped())?;
    assert_eq!(view.status.text(), "Signed out");
    check_cleared(&view);
    window.close();
    wait_until(|| !window.is_mapped())?;
    let evidence = if keyboard {
        "Active keyboard focus verified"
    } else {
        "Logical focus verified without a keyboard"
    };
    writeln!(std::io::stderr().lock(), "{evidence}").map_err(|_| "Diagnostic failed")
}
