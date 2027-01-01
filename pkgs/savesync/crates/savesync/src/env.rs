use std::env;
use std::process::Command;

pub const ACTIVE_GAME_VAR: &str = "SAVESYNC_ACTIVE_GAME";
pub const DISABLE_VAR: &str = "SAVESYNC_DISABLE";

const STASHED_LOADER_VARS: &[&str] = &[
    "LD_PRELOAD",
    "LD_AUDIT",
    "LD_LIBRARY_PATH",
    "GCONV_PATH",
    "LOCPATH",
];

pub fn is_disabled() -> bool {
    env::var(DISABLE_VAR).is_ok_and(|v| v == "1")
}

pub fn is_reentrant_for(game_id: &str) -> bool {
    env::var(ACTIVE_GAME_VAR).is_ok_and(|v| v == game_id)
}

/// Applies the exact pre-shim loader environment captured by the static C shim
/// (`SAVESYNC_ORIG_*`) onto `cmd`, stripping the internal stash variables so
/// Steam's `LD_PRELOAD` / `LD_LIBRARY_PATH` reach `%command%` bit-for-bit
/// identically.
pub fn configure_child_env(cmd: &mut Command, game_id: Option<&str>) {
    for &var in STASHED_LOADER_VARS {
        let set_key = format!("SAVESYNC_ORIG_{var}_SET");
        let val_key = format!("SAVESYNC_ORIG_{var}");
        if env::var_os(&set_key).is_some() {
            if let Some(orig) = env::var_os(&val_key) {
                cmd.env(var, orig);
            } else {
                cmd.env(var, "");
            }
        }
        cmd.env_remove(&set_key);
        cmd.env_remove(&val_key);
    }

    if let Some(id) = game_id {
        cmd.env(ACTIVE_GAME_VAR, id);
    }
}
