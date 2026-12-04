use std::path::PathBuf;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CliError {
    Usage(String),
    Runtime(String),
}

impl std::fmt::Display for CliError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Usage(msg) | Self::Runtime(msg) => f.write_str(msg),
        }
    }
}

impl From<rc_core::error::CoreError> for CliError {
    fn from(err: rc_core::error::CoreError) -> Self {
        Self::Runtime(err.to_string())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PasswordSource {
    Env(String),
    Stdin,
    Auto,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TwoFactorSource {
    Code(String),
    Env(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CliCommand {
    Version,
    Help,
    Status {
        data_dir: PathBuf,
    },
    Login {
        data_dir: PathBuf,
        server: String,
        email: String,
        password: PasswordSource,
        totp: Option<TwoFactorSource>,
        remember: bool,
    },
    Sync {
        data_dir: PathBuf,
        password: PasswordSource,
        totp: Option<TwoFactorSource>,
        remember: bool,
    },
    Search {
        data_dir: PathBuf,
        query: String,
        context_url: Option<String>,
        include_deleted: bool,
        reveal: bool,
        password: PasswordSource,
    },
    Totp {
        data_dir: PathBuf,
        target: String,
        reveal: bool,
        password: PasswordSource,
    },
    Lock {
        data_dir: PathBuf,
    },
}

pub fn usage_text() -> &'static str {
    concat!(
        "usage:\n",
        "  rc-cli [--version | -V | version]\n",
        "  rc-cli status --data-dir <DIR>\n",
        "  rc-cli login --data-dir <DIR> --server <URL> --email <EMAIL> [--password-env <VAR> | --password-stdin] [--totp <CODE> | --totp-env <VAR>] [--remember]\n",
        "  rc-cli sync --data-dir <DIR> [--password-env <VAR> | --password-stdin] [--totp <CODE> | --totp-env <VAR>] [--remember]\n",
        "  rc-cli search --data-dir <DIR> [<QUERY> | --query <QUERY>] [--url <URL>] [--include-deleted] [--reveal] [--password-env <VAR> | --password-stdin]\n",
        "  rc-cli totp --data-dir <DIR> <ITEM> [--reveal] [--password-env <VAR> | --password-stdin]\n",
        "  rc-cli lock --data-dir <DIR>\n",
    )
}

pub fn parse_args<I>(raw_args: I) -> Result<CliCommand, CliError>
where
    I: IntoIterator<Item = String>,
{
    let items: Vec<String> = raw_args.into_iter().collect();
    if items.is_empty() {
        return Err(CliError::Usage(usage_text().to_owned()));
    }
    if items.len() == 1 {
        match items[0].as_str() {
            "--version" | "-V" | "version" => return Ok(CliCommand::Version),
            "--help" | "-h" | "help" => return Ok(CliCommand::Help),
            _ => {}
        }
    }

    let (subcommand, rest) = extract_subcommand(&items)?;
    match subcommand.as_str() {
        "status" => parse_data_dir_only(&rest).map(|data_dir| CliCommand::Status { data_dir }),
        "lock" => parse_data_dir_only(&rest).map(|data_dir| CliCommand::Lock { data_dir }),
        "login" => parse_login(&rest),
        "sync" => parse_sync(&rest),
        "search" => parse_search(&rest),
        "totp" => parse_totp(&rest),
        "help" => {
            if rest.is_empty() {
                Ok(CliCommand::Help)
            } else {
                Err(CliError::Usage(format!(
                    "unexpected arguments: {}",
                    rest.join(" ")
                )))
            }
        }
        "version" => Err(CliError::Usage(
            "version subcommand does not accept extra arguments".to_owned(),
        )),
        other => Err(CliError::Usage(format!(
            "unknown subcommand or flag: {other}"
        ))),
    }
}

fn extract_subcommand(items: &[String]) -> Result<(String, Vec<String>), CliError> {
    let mut subcommand: Option<String> = None;
    let mut rest = Vec::new();
    let mut idx = 0;

    while idx < items.len() {
        let arg = &items[idx];
        if subcommand.is_none() {
            if arg == "--data-dir" {
                let val = items
                    .get(idx + 1)
                    .ok_or_else(|| CliError::Usage("missing value for --data-dir".to_owned()))?;
                rest.push(arg.clone());
                rest.push(val.clone());
                idx += 2;
                continue;
            }
            if arg.starts_with("--data-dir=") {
                rest.push(arg.clone());
                idx += 1;
                continue;
            }
            if arg.starts_with('-') {
                return Err(CliError::Usage(format!("unknown flag: {arg}")));
            }
            subcommand = Some(arg.clone());
        } else {
            rest.push(arg.clone());
        }
        idx += 1;
    }

    let cmd = subcommand.ok_or_else(|| CliError::Usage(usage_text().to_owned()))?;
    Ok((cmd, rest))
}

fn take_flag_value(args: &[String], idx: &mut usize, flag: &str) -> Result<String, CliError> {
    if let Some(val) = args[*idx].strip_prefix(&format!("{flag}=")) {
        if val.trim().is_empty() {
            return Err(CliError::Usage(format!("{flag} value cannot be empty")));
        }
        *idx += 1;
        return Ok(val.to_owned());
    }
    let val = args
        .get(*idx + 1)
        .ok_or_else(|| CliError::Usage(format!("missing value for {flag}")))?;
    if val.trim().is_empty() {
        return Err(CliError::Usage(format!("{flag} value cannot be empty")));
    }
    *idx += 2;
    Ok(val.clone())
}

fn is_flag(arg: &str, name: &str) -> bool {
    arg == name || arg.starts_with(&format!("{name}="))
}

fn set_unique(slot: &mut Option<String>, val: String, flag: &str) -> Result<(), CliError> {
    if slot.is_some() {
        return Err(CliError::Usage(format!("duplicate flag: {flag}")));
    }
    *slot = Some(val);
    Ok(())
}

fn set_password_env(slot: &mut Option<PasswordSource>, var: String) -> Result<(), CliError> {
    if slot.is_some() {
        return Err(CliError::Usage(
            "specify at most one of --password-env and --password-stdin".to_owned(),
        ));
    }
    *slot = Some(PasswordSource::Env(var));
    Ok(())
}

fn set_password_stdin(slot: &mut Option<PasswordSource>) -> Result<(), CliError> {
    if slot.is_some() {
        return Err(CliError::Usage(
            "specify at most one of --password-env and --password-stdin".to_owned(),
        ));
    }
    *slot = Some(PasswordSource::Stdin);
    Ok(())
}

fn set_totp_source(
    slot: &mut Option<TwoFactorSource>,
    src: TwoFactorSource,
) -> Result<(), CliError> {
    if slot.is_some() {
        return Err(CliError::Usage(
            "specify at most one of --totp and --totp-env".to_owned(),
        ));
    }
    *slot = Some(src);
    Ok(())
}

fn reject_password_literal(arg: &str) -> Result<(), CliError> {
    if is_flag(arg, "--password") {
        return Err(CliError::Usage(
            "--password is not supported; use --password-env <VAR>, RC_MASTER_PASSWORD, or --password-stdin"
                .to_owned(),
        ));
    }
    Ok(())
}

fn parse_data_dir_only(args: &[String]) -> Result<PathBuf, CliError> {
    let mut data_dir: Option<String> = None;
    let mut idx = 0;
    while idx < args.len() {
        let arg = &args[idx];
        reject_password_literal(arg)?;
        if is_flag(arg, "--data-dir") {
            let val = take_flag_value(args, &mut idx, "--data-dir")?;
            set_unique(&mut data_dir, val, "--data-dir")?;
        } else {
            return Err(CliError::Usage(format!("unexpected argument: {arg}")));
        }
    }
    let dir = data_dir.ok_or_else(|| CliError::Usage("missing required --data-dir".to_owned()))?;
    Ok(PathBuf::from(dir))
}

fn parse_login(args: &[String]) -> Result<CliCommand, CliError> {
    let mut data_dir: Option<String> = None;
    let mut server: Option<String> = None;
    let mut email: Option<String> = None;
    let mut password: Option<PasswordSource> = None;
    let mut totp: Option<TwoFactorSource> = None;
    let mut remember = false;
    let mut idx = 0;

    while idx < args.len() {
        let arg = &args[idx];
        reject_password_literal(arg)?;
        if is_flag(arg, "--data-dir") {
            let val = take_flag_value(args, &mut idx, "--data-dir")?;
            set_unique(&mut data_dir, val, "--data-dir")?;
        } else if is_flag(arg, "--server") {
            let val = take_flag_value(args, &mut idx, "--server")?;
            set_unique(&mut server, val, "--server")?;
        } else if is_flag(arg, "--email") {
            let val = take_flag_value(args, &mut idx, "--email")?;
            set_unique(&mut email, val, "--email")?;
        } else if is_flag(arg, "--password-env") {
            let val = take_flag_value(args, &mut idx, "--password-env")?;
            set_password_env(&mut password, val)?;
        } else if arg == "--password-stdin" {
            set_password_stdin(&mut password)?;
            idx += 1;
        } else if is_flag(arg, "--totp") {
            let val = take_flag_value(args, &mut idx, "--totp")?;
            set_totp_source(&mut totp, TwoFactorSource::Code(val))?;
        } else if is_flag(arg, "--totp-env") {
            let val = take_flag_value(args, &mut idx, "--totp-env")?;
            set_totp_source(&mut totp, TwoFactorSource::Env(val))?;
        } else if arg == "--remember" {
            remember = true;
            idx += 1;
        } else {
            return Err(CliError::Usage(format!("unexpected argument: {arg}")));
        }
    }

    if remember && totp.is_none() {
        return Err(CliError::Usage(
            "--remember requires --totp or --totp-env".to_owned(),
        ));
    }

    Ok(CliCommand::Login {
        data_dir: PathBuf::from(
            data_dir.ok_or_else(|| CliError::Usage("missing required --data-dir".to_owned()))?,
        ),
        server: server.ok_or_else(|| CliError::Usage("missing required --server".to_owned()))?,
        email: email.ok_or_else(|| CliError::Usage("missing required --email".to_owned()))?,
        password: password.unwrap_or(PasswordSource::Auto),
        totp,
        remember,
    })
}

fn parse_sync(args: &[String]) -> Result<CliCommand, CliError> {
    let mut data_dir: Option<String> = None;
    let mut password: Option<PasswordSource> = None;
    let mut totp: Option<TwoFactorSource> = None;
    let mut remember = false;
    let mut idx = 0;

    while idx < args.len() {
        let arg = &args[idx];
        reject_password_literal(arg)?;
        if is_flag(arg, "--data-dir") {
            let val = take_flag_value(args, &mut idx, "--data-dir")?;
            set_unique(&mut data_dir, val, "--data-dir")?;
        } else if is_flag(arg, "--password-env") {
            let val = take_flag_value(args, &mut idx, "--password-env")?;
            set_password_env(&mut password, val)?;
        } else if arg == "--password-stdin" {
            set_password_stdin(&mut password)?;
            idx += 1;
        } else if is_flag(arg, "--totp") {
            let val = take_flag_value(args, &mut idx, "--totp")?;
            set_totp_source(&mut totp, TwoFactorSource::Code(val))?;
        } else if is_flag(arg, "--totp-env") {
            let val = take_flag_value(args, &mut idx, "--totp-env")?;
            set_totp_source(&mut totp, TwoFactorSource::Env(val))?;
        } else if arg == "--remember" {
            remember = true;
            idx += 1;
        } else {
            return Err(CliError::Usage(format!("unexpected argument: {arg}")));
        }
    }

    if remember && totp.is_none() {
        return Err(CliError::Usage(
            "--remember requires --totp or --totp-env".to_owned(),
        ));
    }

    Ok(CliCommand::Sync {
        data_dir: PathBuf::from(
            data_dir.ok_or_else(|| CliError::Usage("missing required --data-dir".to_owned()))?,
        ),
        password: password.unwrap_or(PasswordSource::Auto),
        totp,
        remember,
    })
}

fn parse_search(args: &[String]) -> Result<CliCommand, CliError> {
    let mut data_dir: Option<String> = None;
    let mut query: Option<String> = None;
    let mut context_url: Option<String> = None;
    let mut include_deleted = false;
    let mut reveal = false;
    let mut password: Option<PasswordSource> = None;
    let mut idx = 0;

    while idx < args.len() {
        let arg = &args[idx];
        reject_password_literal(arg)?;
        if is_flag(arg, "--data-dir") {
            let val = take_flag_value(args, &mut idx, "--data-dir")?;
            set_unique(&mut data_dir, val, "--data-dir")?;
        } else if is_flag(arg, "--query") {
            let val = take_flag_value(args, &mut idx, "--query")?;
            set_unique(&mut query, val, "--query")?;
        } else if is_flag(arg, "--url") {
            let val = take_flag_value(args, &mut idx, "--url")?;
            set_unique(&mut context_url, val, "--url")?;
        } else if arg == "--include-deleted" {
            include_deleted = true;
            idx += 1;
        } else if arg == "--reveal" {
            reveal = true;
            idx += 1;
        } else if is_flag(arg, "--password-env") {
            let val = take_flag_value(args, &mut idx, "--password-env")?;
            set_password_env(&mut password, val)?;
        } else if arg == "--password-stdin" {
            set_password_stdin(&mut password)?;
            idx += 1;
        } else if arg.starts_with('-') {
            return Err(CliError::Usage(format!("unknown flag: {arg}")));
        } else if query.is_none() {
            query = Some(arg.clone());
            idx += 1;
        } else {
            return Err(CliError::Usage(format!("unexpected argument: {arg}")));
        }
    }

    Ok(CliCommand::Search {
        data_dir: PathBuf::from(
            data_dir.ok_or_else(|| CliError::Usage("missing required --data-dir".to_owned()))?,
        ),
        query: query.unwrap_or_default(),
        context_url,
        include_deleted,
        reveal,
        password: password.unwrap_or(PasswordSource::Auto),
    })
}

fn parse_totp(args: &[String]) -> Result<CliCommand, CliError> {
    let mut data_dir: Option<String> = None;
    let mut target: Option<String> = None;
    let mut reveal = false;
    let mut password: Option<PasswordSource> = None;
    let mut idx = 0;

    while idx < args.len() {
        let arg = &args[idx];
        reject_password_literal(arg)?;
        if is_flag(arg, "--data-dir") {
            let val = take_flag_value(args, &mut idx, "--data-dir")?;
            set_unique(&mut data_dir, val, "--data-dir")?;
        } else if arg == "--reveal" {
            reveal = true;
            idx += 1;
        } else if is_flag(arg, "--password-env") {
            let val = take_flag_value(args, &mut idx, "--password-env")?;
            set_password_env(&mut password, val)?;
        } else if arg == "--password-stdin" {
            set_password_stdin(&mut password)?;
            idx += 1;
        } else if arg.starts_with('-') {
            return Err(CliError::Usage(format!("unknown flag: {arg}")));
        } else if target.is_none() {
            if arg.trim().is_empty() {
                return Err(CliError::Usage("item target cannot be empty".to_owned()));
            }
            target = Some(arg.clone());
            idx += 1;
        } else {
            return Err(CliError::Usage(format!("unexpected argument: {arg}")));
        }
    }

    Ok(CliCommand::Totp {
        data_dir: PathBuf::from(
            data_dir.ok_or_else(|| CliError::Usage("missing required --data-dir".to_owned()))?,
        ),
        target: target.ok_or_else(|| CliError::Usage("missing required item target".to_owned()))?,
        reveal,
        password: password.unwrap_or(PasswordSource::Auto),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|v| (*v).to_owned()).collect()
    }

    #[test]
    fn parses_version_help_and_data_dir_positions() {
        assert_eq!(parse_args(s(&["--version"])).unwrap(), CliCommand::Version);
        assert_eq!(parse_args(s(&["-V"])).unwrap(), CliCommand::Version);
        assert_eq!(parse_args(s(&["version"])).unwrap(), CliCommand::Version);
        assert_eq!(parse_args(s(&["--help"])).unwrap(), CliCommand::Help);

        assert_eq!(
            parse_args(s(&["status", "--data-dir", "/tmp/vault"])).unwrap(),
            CliCommand::Status {
                data_dir: PathBuf::from("/tmp/vault")
            }
        );
        assert_eq!(
            parse_args(s(&["--data-dir", "/tmp/vault", "lock"])).unwrap(),
            CliCommand::Lock {
                data_dir: PathBuf::from("/tmp/vault")
            }
        );
        assert_eq!(
            parse_args(s(&["status", "--data-dir=/tmp/vault"])).unwrap(),
            CliCommand::Status {
                data_dir: PathBuf::from("/tmp/vault")
            }
        );
    }

    #[test]
    fn rejects_missing_data_dir_literal_password_and_invalid_combinations() {
        assert!(matches!(
            parse_args(s(&["status"])),
            Err(CliError::Usage(_))
        ));
        assert!(matches!(parse_args(s(&["lock"])), Err(CliError::Usage(_))));
        assert!(matches!(
            parse_args(s(&[
                "login",
                "--data-dir",
                "/tmp/d",
                "--server",
                "https://ex.com",
                "--email",
                "a@b.com",
                "--password",
                "secret"
            ])),
            Err(CliError::Usage(_))
        ));
        assert!(matches!(
            parse_args(s(&[
                "search",
                "--data-dir",
                "/tmp/d",
                "--password-env",
                "PW",
                "--password-stdin"
            ])),
            Err(CliError::Usage(_))
        ));
        assert!(matches!(
            parse_args(s(&[
                "login",
                "--data-dir",
                "/tmp/d",
                "--server",
                "https://ex.com",
                "--email",
                "a@b.com",
                "--remember"
            ])),
            Err(CliError::Usage(_))
        ));
        assert!(matches!(
            parse_args(s(&["totp", "--data-dir", "/tmp/d"])),
            Err(CliError::Usage(_))
        ));
        assert!(matches!(
            parse_args(s(&["version", "extra"])),
            Err(CliError::Usage(_))
        ));
    }

    #[test]
    fn parses_search_and_totp_flags() {
        assert_eq!(
            parse_args(s(&[
                "search",
                "--data-dir",
                "/tmp/d",
                "--url",
                "https://github.com",
                "--reveal",
                "--password-env",
                "MY_PW",
                "github"
            ]))
            .unwrap(),
            CliCommand::Search {
                data_dir: PathBuf::from("/tmp/d"),
                query: "github".to_owned(),
                context_url: Some("https://github.com".to_owned()),
                include_deleted: false,
                reveal: true,
                password: PasswordSource::Env("MY_PW".to_owned()),
            }
        );

        assert_eq!(
            parse_args(s(&["totp", "--data-dir", "/tmp/d", "item-1", "--reveal"])).unwrap(),
            CliCommand::Totp {
                data_dir: PathBuf::from("/tmp/d"),
                target: "item-1".to_owned(),
                reveal: true,
                password: PasswordSource::Auto,
            }
        );
    }
}
