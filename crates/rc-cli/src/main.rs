use std::io::{self, Write};
use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    if let (Some("--version" | "-V" | "version"), None) = (args.next().as_deref(), args.next()) {
        let line = format!("rc-cli {}\n", rc_core::version());
        if io::stdout().lock().write_all(line.as_bytes()).is_err() {
            return ExitCode::FAILURE;
        }
        return ExitCode::SUCCESS;
    }

    let _ = io::stderr()
        .lock()
        .write_all(b"usage: rc-cli [--version | version]\n");
    ExitCode::from(2)
}
