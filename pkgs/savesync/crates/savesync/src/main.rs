mod apply;
mod config;
mod env;
mod http;
mod steam;
mod sync;
mod ui;

use std::path::PathBuf;

use clap::{Parser, Subcommand};

use crate::config::{ClientConfig, default_state_dir, ensure_private_dir};
use crate::sync::SyncContext;
use crate::ui::build_ui;

#[derive(Parser)]
#[command(name = "savesync", about = "Transactional game save sync wrapper")]
struct Cli {
    #[arg(long, global = true)]
    config: Option<PathBuf>,

    #[arg(long, global = true)]
    state_dir: Option<PathBuf>,

    #[arg(long, global = true)]
    non_interactive: bool,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Sync saves before launching a command and upload changes on exit.
    Run {
        game: String,
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        command: Vec<String>,
    },
    /// Show local and remote sync status for one or all configured games.
    Status { game: Option<String> },
    /// Manually pull saves for a game.
    Pull { game: String },
    /// Manually push saves for a game.
    Push {
        game: String,
        #[arg(short, long)]
        message: Option<String>,
    },
    /// Push all enrolled games with pending offline/dirty local changes.
    Flush,
    /// Show revision history (main + conflict snapshots) for a game.
    Log {
        game: String,
        #[arg(long, default_value_t = 30)]
        limit: usize,
    },
    /// Restore a game to any historical or conflict revision.
    Restore { game: String, rev_id: String },
    /// Diagnose config, save roots, proxy/Tailscale resolution, and server auth.
    Doctor,
}

fn main() {
    match real_main() {
        Ok(code) => std::process::exit(code),
        Err(e) => {
            eprintln!("savesync: {e}");
            std::process::exit(1);
        }
    }
}

fn real_main() -> Result<i32, String> {
    let cli = Cli::parse();

    // Bypass config loading and state dir setup when disabled or re-entrant so
    // SAVESYNC_DISABLE=1 works even if config.toml is missing or malformed.
    if let Commands::Run {
        ref game,
        ref command,
    } = cli.command
        && (env::is_disabled() || env::is_reentrant_for(game))
    {
        return sync::spawn_passthrough(command, None);
    }

    let cfg = ClientConfig::load(cli.config.as_deref())?;
    let state_dir = match cli.state_dir {
        Some(p) => p,
        None => default_state_dir()?,
    };
    ensure_private_dir(&state_dir)?;

    let ui = build_ui(&cfg.ui, cli.non_interactive);
    let ctx = SyncContext {
        cfg: &cfg,
        state_dir: &state_dir,
        ui: ui.as_ref(),
    };

    match cli.command {
        Commands::Run { game, command } => ctx.run_game(&game, &command),
        Commands::Status { game } => {
            ctx.status(game.as_deref())?;
            Ok(0)
        }
        Commands::Pull { game } => {
            ctx.pull_game(&game)?;
            Ok(0)
        }
        Commands::Push { game, message } => {
            ctx.push_game(&game, message.as_deref())?;
            Ok(0)
        }
        Commands::Flush => {
            ctx.flush_all(cli.non_interactive)?;
            Ok(0)
        }
        Commands::Log { game, limit } => {
            ctx.log_game(&game, limit)?;
            Ok(0)
        }
        Commands::Restore { game, rev_id } => {
            ctx.restore_revision(&game, &rev_id)?;
            Ok(0)
        }
        Commands::Doctor => {
            ctx.doctor()?;
            Ok(0)
        }
    }
}
