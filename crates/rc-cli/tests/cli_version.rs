use std::process::Command;

#[test]
fn version_flag_prints_version_and_exits_zero() {
    let output = Command::new(env!("CARGO_BIN_EXE_rc-cli"))
        .arg("--version")
        .output()
        .expect("run rc-cli --version");

    assert!(output.status.success());
    let stdout = String::from_utf8(output.stdout).expect("utf8 stdout");
    assert_eq!(stdout, format!("rc-cli {}\n", rc_core::version()));
    assert!(!rc_core::version().is_empty());
}

#[test]
fn version_subcommand_prints_version_and_exits_zero() {
    let output = Command::new(env!("CARGO_BIN_EXE_rc-cli"))
        .arg("version")
        .output()
        .expect("run rc-cli version");

    assert!(output.status.success());
    let stdout = String::from_utf8(output.stdout).expect("utf8 stdout");
    assert_eq!(stdout, format!("rc-cli {}\n", rc_core::version()));
}

#[test]
fn unknown_argument_exits_nonzero() {
    let output = Command::new(env!("CARGO_BIN_EXE_rc-cli"))
        .arg("--unknown-flag")
        .output()
        .expect("run rc-cli with unknown flag");

    assert!(!output.status.success());
}
