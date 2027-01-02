use std::sync::atomic::{AtomicBool, Ordering};

static VERBOSE: AtomicBool = AtomicBool::new(false);

pub fn set_verbose(enabled: bool) {
    VERBOSE.store(enabled, Ordering::Relaxed);
}

pub fn is_verbose() -> bool {
    VERBOSE.load(Ordering::Relaxed)
}

macro_rules! log_info {
    ($($arg:tt)*) => {
        eprintln!("info: {}", format_args!($($arg)*));
    };
}

macro_rules! log_warn {
    ($($arg:tt)*) => {
        eprintln!("warn: {}", format_args!($($arg)*));
    };
}

macro_rules! log_debug {
    ($($arg:tt)*) => {
        if $crate::log::is_verbose() {
            eprintln!("debug: {}", format_args!($($arg)*));
        }
    };
}

pub(crate) use {log_debug, log_info, log_warn};
