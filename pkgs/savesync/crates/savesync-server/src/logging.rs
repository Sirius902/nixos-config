use std::env;
use std::fmt::{self, Write as _};
use std::io::Write as _;
use std::sync::Mutex;
use std::time::Instant;

use savesync_core::manifest::sanitize_display;
use tracing::field::{Field, Visit};
use tracing::metadata::LevelFilter;
use tracing::{Event, Level, Metadata, Subscriber, span};

/// Target used by unauthenticated/bad-request rejections and hyper connection
/// errors so a noisy peer cannot churn journald or mask `5xx` error logs.
pub const LIMITED_TARGET: &str = "savesync_server::limited";

const MAX_FIELD_CHARS: usize = 120;
const RATE_LIMIT_BURST: f64 = 20.0;
const RATE_LIMIT_REFILL_PER_SEC: f64 = 2.0;

pub fn parse_level(raw: &str) -> Result<Level, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "error" | "err" => Ok(Level::ERROR),
        "warn" | "warning" => Ok(Level::WARN),
        "info" => Ok(Level::INFO),
        "debug" => Ok(Level::DEBUG),
        other => Err(format!(
            "invalid log_level {other:?} (expected error, warn, info, or debug)"
        )),
    }
}

/// Precedence: `--log-level` > `SAVESYNC_LOG` > `config.toml` > `"info"`.
pub fn resolve_level(cli_override: Option<&str>, config_level: &str) -> Result<Level, String> {
    if let Some(cli) = cli_override {
        return parse_level(cli);
    }
    if let Ok(env_val) = env::var("SAVESYNC_LOG")
        && !env_val.trim().is_empty()
    {
        return parse_level(&env_val);
    }
    parse_level(config_level)
}

pub fn init(level: Level) {
    let sub = JournalSubscriber::new(level, detect_journal_stream());
    let _ = tracing::subscriber::set_global_default(sub);
}

/// Implements the `systemd.exec(5)` `JOURNAL_STREAM` check so `<N>` priority
/// prefixes are emitted only when stderr is directly connected to journald.
fn detect_journal_stream() -> bool {
    let Ok(val) = env::var("JOURNAL_STREAM") else {
        return false;
    };
    let Some((dev_s, ino_s)) = val.split_once(':') else {
        return false;
    };
    let (Ok(dev), Ok(ino)) = (dev_s.parse::<u64>(), ino_s.parse::<u64>()) else {
        return false;
    };
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::fstat(libc::STDERR_FILENO, &mut st) };
    rc == 0 && (st.st_dev as u64) == dev && (st.st_ino as u64) == ino
}

struct TokenBucket {
    tokens: f64,
    last: Instant,
    suppressed: u64,
}

struct RateLimiter {
    burst: f64,
    refill_per_sec: f64,
    inner: Mutex<TokenBucket>,
}

impl RateLimiter {
    fn new(burst: f64, refill_per_sec: f64, now: Instant) -> Self {
        Self {
            burst,
            refill_per_sec,
            inner: Mutex::new(TokenBucket {
                tokens: burst,
                last: now,
                suppressed: 0,
            }),
        }
    }

    fn allow(&self, now: Instant) -> Option<u64> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let elapsed = now.saturating_duration_since(guard.last).as_secs_f64();
        guard.tokens = (guard.tokens + elapsed * self.refill_per_sec).min(self.burst);
        guard.last = now;
        if guard.tokens >= 1.0 {
            guard.tokens -= 1.0;
            let suppressed = std::mem::take(&mut guard.suppressed);
            Some(suppressed)
        } else {
            guard.suppressed = guard.suppressed.saturating_add(1);
            None
        }
    }
}

pub struct JournalSubscriber {
    max_level: Level,
    journal_mode: bool,
    limiter: RateLimiter,
}

impl JournalSubscriber {
    pub fn new(max_level: Level, journal_mode: bool) -> Self {
        Self {
            max_level,
            journal_mode,
            limiter: RateLimiter::new(RATE_LIMIT_BURST, RATE_LIMIT_REFILL_PER_SEC, Instant::now()),
        }
    }

    fn format_line(&self, level: Level, visitor: &LogfmtVisitor, suppressed: u64) -> String {
        let msg = visitor.message.as_deref().unwrap_or("");
        let mut line = String::with_capacity(64 + msg.len() + visitor.fields.len());
        if self.journal_mode {
            let prio = match level {
                Level::ERROR => '3',
                Level::WARN => '4',
                Level::INFO => '6',
                Level::DEBUG | Level::TRACE => '7',
            };
            let _ = write!(line, "<{prio}>{msg}{}", visitor.fields);
        } else {
            let prefix = match level {
                Level::ERROR => "savesync-server: error: ",
                Level::WARN => "savesync-server: warning: ",
                Level::INFO => "savesync-server: ",
                Level::DEBUG | Level::TRACE => "savesync-server: debug: ",
            };
            let _ = write!(line, "{prefix}{msg}{}", visitor.fields);
        }
        if suppressed > 0 {
            let _ = write!(line, " suppressed={suppressed}");
        }
        line.push('\n');
        line
    }
}

impl Subscriber for JournalSubscriber {
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        metadata.level() <= &self.max_level && metadata.target().starts_with("savesync_server")
    }

    fn max_level_hint(&self) -> Option<LevelFilter> {
        Some(self.max_level.into())
    }

    fn new_span(&self, _span: &span::Attributes<'_>) -> span::Id {
        span::Id::from_u64(1)
    }

    fn record(&self, _span: &span::Id, _values: &span::Record<'_>) {}

    fn record_follows_from(&self, _span: &span::Id, _follows: &span::Id) {}

    fn event(&self, event: &Event<'_>) {
        let meta = event.metadata();
        if !self.enabled(meta) {
            return;
        }
        let suppressed = if meta.target() == LIMITED_TARGET {
            match self.limiter.allow(Instant::now()) {
                Some(n) => n,
                None => return,
            }
        } else {
            0
        };

        let mut visitor = LogfmtVisitor::default();
        event.record(&mut visitor);

        let line = self.format_line(*meta.level(), &visitor, suppressed);
        let mut stderr = std::io::stderr().lock();
        let _ = stderr.write_all(line.as_bytes());
    }

    fn enter(&self, _span: &span::Id) {}

    fn exit(&self, _span: &span::Id) {}
}

#[derive(Default)]
struct LogfmtVisitor {
    message: Option<String>,
    fields: String,
}

impl LogfmtVisitor {
    fn push_str_field(&mut self, name: &str, raw: &str) {
        let clean = truncate_chars(&sanitize_display(raw), MAX_FIELD_CHARS);
        let force_quote = matches!(name, "msg" | "reason");
        if !force_quote && is_bare_safe(&clean) {
            let _ = write!(self.fields, " {name}={clean}");
        } else {
            let _ = write!(self.fields, " {name}=\"{}\"", escape_quoted(&clean));
        }
    }
}

impl Visit for LogfmtVisitor {
    fn record_i64(&mut self, field: &Field, value: i64) {
        let _ = write!(self.fields, " {}={value}", field.name());
    }

    fn record_u64(&mut self, field: &Field, value: u64) {
        let _ = write!(self.fields, " {}={value}", field.name());
    }

    fn record_i128(&mut self, field: &Field, value: i128) {
        let _ = write!(self.fields, " {}={value}", field.name());
    }

    fn record_u128(&mut self, field: &Field, value: u128) {
        let _ = write!(self.fields, " {}={value}", field.name());
    }

    fn record_bool(&mut self, field: &Field, value: bool) {
        let _ = write!(self.fields, " {}={value}", field.name());
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "message" {
            self.message = Some(sanitize_display(value));
        } else {
            self.push_str_field(field.name(), value);
        }
    }

    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        let formatted = format!("{value:?}");
        if field.name() == "message" {
            self.message = Some(sanitize_display(&formatted));
        } else {
            self.push_str_field(field.name(), &formatted);
        }
    }
}

fn is_bare_safe(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'/' | b':'))
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let mut chars = s.chars();
    let prefix: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{prefix}...")
    } else {
        prefix
    }
}

fn escape_quoted(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            other => out.push(other),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn parses_log_levels() {
        assert_eq!(parse_level("error").unwrap(), Level::ERROR);
        assert_eq!(parse_level("WARN").unwrap(), Level::WARN);
        assert_eq!(parse_level("warning").unwrap(), Level::WARN);
        assert_eq!(parse_level("info").unwrap(), Level::INFO);
        assert_eq!(parse_level("debug").unwrap(), Level::DEBUG);
        assert!(parse_level("verbose").is_err());
    }

    #[test]
    fn sanitizes_quotes_and_truncates_fields() {
        let mut v = LogfmtVisitor {
            message: Some(sanitize_display("commit\nforged")),
            ..Default::default()
        };
        v.push_str_field("game", "oblivion");
        v.push_str_field("msg", "hello \"world\"\n\x1b[31m\u{2028}injected\\x");
        let long = "a".repeat(150);
        v.push_str_field("reason", &long);

        let sub_plain = JournalSubscriber::new(Level::INFO, false);
        let plain = sub_plain.format_line(Level::INFO, &v, 0);
        assert!(!plain.trim_end().contains('\n'));
        assert!(plain.starts_with("savesync-server: commitforged game=oblivion "));
        assert!(plain.contains(r#"msg="hello \"world\"injected\\x""#));
        assert!(plain.contains(&format!("reason=\"{}...\"", "a".repeat(MAX_FIELD_CHARS))));

        let sub_journal = JournalSubscriber::new(Level::INFO, true);
        let j = sub_journal.format_line(Level::WARN, &v, 7);
        assert!(j.starts_with("<4>commitforged "));
        assert!(j.ends_with(" suppressed=7\n"));
    }

    #[test]
    fn rate_limiter_suppresses_burst_and_reports_count() {
        let t0 = Instant::now();
        let rl = RateLimiter::new(2.0, 1.0, t0);
        assert_eq!(rl.allow(t0), Some(0));
        assert_eq!(rl.allow(t0), Some(0));
        assert_eq!(rl.allow(t0), None);
        assert_eq!(rl.allow(t0), None);
        assert_eq!(rl.allow(t0 + Duration::from_secs(1)), Some(2));
        assert_eq!(rl.allow(t0 + Duration::from_secs(2)), Some(0));
    }
}
