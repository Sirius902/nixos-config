mod aap;
mod l2cap;
mod log;
mod monitor;
mod provider;
mod session;

use std::process::ExitCode;
use std::time::Duration;

use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::watch;

use crate::log::{log_warn, set_verbose};

const DEFAULT_SETTLE_MS: u64 = 1500;

#[derive(Debug, PartialEq, Eq)]
struct Config {
    verbose: bool,
    settle_delay: Duration,
}

#[derive(Debug, PartialEq, Eq)]
enum Action {
    Run(Config),
    Help,
    Version,
}

fn parse_args_from<I, S>(args: I) -> Result<Action, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    let mut verbose = false;
    let mut settle_ms = DEFAULT_SETTLE_MS;
    let mut iter = args.into_iter();

    while let Some(arg) = iter.next() {
        let arg = arg.as_ref();
        match arg {
            "-v" | "--verbose" => verbose = true,
            "--settle-ms" => {
                let raw = iter
                    .next()
                    .ok_or_else(|| "--settle-ms requires a millisecond value".to_owned())?;
                settle_ms = raw
                    .as_ref()
                    .parse::<u64>()
                    .map_err(|_| format!("invalid --settle-ms value: {}", raw.as_ref()))?;
            }
            _ if arg.starts_with("--settle-ms=") => {
                let raw = &arg["--settle-ms=".len()..];
                settle_ms = raw
                    .parse::<u64>()
                    .map_err(|_| format!("invalid --settle-ms value: {raw}"))?;
            }
            "-h" | "--help" => return Ok(Action::Help),
            "-V" | "--version" => return Ok(Action::Version),
            other => return Err(format!("unknown argument: {other}")),
        }
    }

    Ok(Action::Run(Config {
        verbose,
        settle_delay: Duration::from_millis(settle_ms),
    }))
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    let cfg = match parse_args_from(std::env::args().skip(1)) {
        Ok(Action::Run(cfg)) => cfg,
        Ok(Action::Help) => {
            println!(
                "Usage: airpods-battery [-v|--verbose] [--settle-ms <ms>]\n\
                 Passively reports connected Apple AirPods battery percentages to BlueZ."
            );
            return ExitCode::SUCCESS;
        }
        Ok(Action::Version) => {
            println!("{} {}", env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION"));
            return ExitCode::SUCCESS;
        }
        Err(msg) => {
            eprintln!("error: {msg}");
            return ExitCode::from(2);
        }
    };

    set_verbose(cfg.verbose);

    // Register signal handlers eagerly before monitor::run starts so SIGTERM
    // during startup is never missed on the single-threaded runtime.
    let mut sigterm = match signal(SignalKind::terminate()) {
        Ok(s) => Some(s),
        Err(err) => {
            log_warn!("failed to install SIGTERM handler: {}", err);
            None
        }
    };
    let mut sigint = match signal(SignalKind::interrupt()) {
        Ok(s) => Some(s),
        Err(err) => {
            log_warn!("failed to install SIGINT handler: {}", err);
            None
        }
    };

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    tokio::spawn(async move {
        tokio::select! {
            _ = async {
                match sigterm.as_mut() {
                    Some(s) => s.recv().await,
                    None => std::future::pending().await,
                }
            } => {}
            _ = async {
                match sigint.as_mut() {
                    Some(s) => s.recv().await,
                    None => std::future::pending().await,
                }
            } => {}
        }
        let _ = shutdown_tx.send(true);
    });

    if let Err(err) = monitor::run(cfg.settle_delay, shutdown_rx).await {
        log_warn!("fatal error: {}", err);
        return ExitCode::FAILURE;
    }

    ExitCode::SUCCESS
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_defaults_and_flags() {
        assert_eq!(
            parse_args_from::<[&str; 0], _>([]),
            Ok(Action::Run(Config {
                verbose: false,
                settle_delay: Duration::from_millis(DEFAULT_SETTLE_MS),
            }))
        );
        assert_eq!(
            parse_args_from(["-v", "--settle-ms", "500"]),
            Ok(Action::Run(Config {
                verbose: true,
                settle_delay: Duration::from_millis(500),
            }))
        );
        assert_eq!(
            parse_args_from(["--verbose", "--settle-ms=250"]),
            Ok(Action::Run(Config {
                verbose: true,
                settle_delay: Duration::from_millis(250),
            }))
        );
        assert_eq!(parse_args_from(["--help"]), Ok(Action::Help));
        assert_eq!(parse_args_from(["-V"]), Ok(Action::Version));
    }

    #[test]
    fn rejects_invalid_arguments() {
        assert!(parse_args_from(["--settle-ms"]).is_err());
        assert!(parse_args_from(["--settle-ms", "abc"]).is_err());
        assert!(parse_args_from(["--settle-ms="]).is_err());
        assert!(parse_args_from(["--nope"]).is_err());
    }
}
