mod args;
mod commands;

use crate::args::CliError;
use std::io::{self, Write};
use std::process::ExitCode;

fn write_stdout(output: &str) -> bool {
    let mut stdout = io::stdout().lock();
    writeln!(stdout, "{output}").is_ok()
}

fn write_stderr(message: &str) {
    let mut stderr = io::stderr().lock();
    let _ = writeln!(stderr, "{message}");
}

fn main() -> ExitCode {
    let command = match args::parse_args(std::env::args().skip(1)) {
        Ok(cmd) => cmd,
        Err(err) => {
            write_stderr(&err.to_string());
            return ExitCode::from(2);
        }
    };

    match commands::execute(command) {
        Ok(output) => {
            if write_stdout(&output) {
                ExitCode::SUCCESS
            } else {
                ExitCode::FAILURE
            }
        }
        Err(CliError::Usage(msg)) => {
            write_stderr(&msg);
            ExitCode::from(2)
        }
        Err(CliError::Runtime(msg)) => {
            write_stderr(&msg);
            ExitCode::FAILURE
        }
    }
}
