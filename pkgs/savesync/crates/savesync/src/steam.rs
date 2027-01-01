use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::path::{Path, PathBuf};

use crate::config::home_dir;

const MAX_VDF_BYTES: u64 = 4 * 1024 * 1024;
const MAX_VDF_DEPTH: usize = 32;

#[derive(Debug, Clone)]
pub struct SteamLibrary {
    pub path: PathBuf,
    pub apps: Vec<u32>,
}

pub fn resolve_steam_compatdata(app_id: u32) -> Result<PathBuf, String> {
    let vdf_path = find_libraryfolders_vdf()?;
    let libs = parse_libraryfolders_vdf(&vdf_path)?;

    // 1. Prefer the library where Steam registers this AppID, if compatdata exists there.
    let registered = libs
        .iter()
        .find(|lib| lib.apps.contains(&app_id))
        .map(|lib| lib.path.clone());

    if let Some(ref reg) = registered {
        let candidate = reg
            .join("steamapps")
            .join("compatdata")
            .join(app_id.to_string());
        if candidate.is_dir() {
            return Ok(candidate);
        }
    }

    // 2. Fall back to any library that already has compatdata/<appid> (e.g. moved games).
    for lib in &libs {
        let candidate = lib
            .path
            .join("steamapps")
            .join("compatdata")
            .join(app_id.to_string());
        if candidate.is_dir() {
            return Ok(candidate);
        }
    }

    // 3. If the game is installed in a library but never launched yet, point at
    //    that library's expected compatdata path so pre-first-launch checks work.
    if let Some(reg) = registered {
        return Ok(reg
            .join("steamapps")
            .join("compatdata")
            .join(app_id.to_string()));
    }

    Err(format!(
        "Steam AppID {app_id} not found in {}",
        vdf_path.display()
    ))
}

fn find_libraryfolders_vdf() -> Result<PathBuf, String> {
    if let Some(p) = env::var_os("SAVESYNC_STEAM_VDF").filter(|v| !v.is_empty()) {
        return Ok(PathBuf::from(p));
    }
    let home = home_dir()?;
    let xdg_data_home = env::var_os("XDG_DATA_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    let aurora_steam_root = env::var_os("AURORA_STEAM_ROOT")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    find_libraryfolders_vdf_in(
        &home,
        xdg_data_home.as_deref(),
        aurora_steam_root.as_deref(),
    )
}

fn find_libraryfolders_vdf_in(
    home: &Path,
    xdg_data_home: Option<&Path>,
    aurora_steam_root: Option<&Path>,
) -> Result<PathBuf, String> {
    let mut candidates = Vec::new();
    if let Some(root) = aurora_steam_root {
        candidates.push(root.join("steamapps/libraryfolders.vdf"));
    }
    let data_home = xdg_data_home
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".local/share"));
    candidates.push(data_home.join("Steam/steamapps/libraryfolders.vdf"));
    candidates.push(data_home.join("Steam-ARM64/steamapps/libraryfolders.vdf"));
    candidates.push(home.join(".steam/steam/steamapps/libraryfolders.vdf"));
    candidates.push(home.join(".steam/root/steamapps/libraryfolders.vdf"));
    candidates.push(home.join("Library/Application Support/Steam/steamapps/libraryfolders.vdf"));
    for c in candidates {
        if c.is_file() {
            return Ok(c);
        }
    }
    Err("Steam libraryfolders.vdf not found".to_owned())
}

#[derive(Debug)]
enum VdfValue {
    Str(String),
    Map(BTreeMap<String, VdfValue>),
}

pub fn parse_libraryfolders_vdf(path: &Path) -> Result<Vec<SteamLibrary>, String> {
    let meta = fs::metadata(path).map_err(|e| format!("failed to stat {}: {e}", path.display()))?;
    if meta.len() > MAX_VDF_BYTES {
        return Err(format!(
            "VDF file {} exceeds size limit ({MAX_VDF_BYTES} bytes)",
            path.display()
        ));
    }
    let content =
        fs::read_to_string(path).map_err(|e| format!("failed to read {}: {e}", path.display()))?;

    let mut parser = VdfParser::new(&content);
    let root = parser.parse_map(0)?;
    let folders = match root
        .get("libraryfolders")
        .or_else(|| root.get("LibraryFolders"))
    {
        Some(VdfValue::Map(m)) => m,
        _ => return Err("missing 'libraryfolders' root object in VDF".to_owned()),
    };

    let mut libs = Vec::new();
    for val in folders.values() {
        let VdfValue::Map(entry) = val else {
            continue;
        };
        let Some(VdfValue::Str(raw_path)) = entry.get("path") else {
            continue;
        };
        if raw_path.contains('\0') {
            return Err("libraryfolders.vdf contains NUL byte in path".to_owned());
        }
        let lib_path = PathBuf::from(raw_path);
        if !lib_path.is_absolute() {
            return Err(format!(
                "libraryfolders.vdf contains non-absolute path: {raw_path:?}"
            ));
        }

        let mut apps = Vec::new();
        if let Some(VdfValue::Map(app_map)) = entry.get("apps") {
            for k in app_map.keys() {
                if let Ok(id) = k.parse::<u32>() {
                    apps.push(id);
                }
            }
        }
        libs.push(SteamLibrary {
            path: lib_path,
            apps,
        });
    }
    Ok(libs)
}

enum Token {
    LBrace,
    RBrace,
    Str(String),
}

struct VdfParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> VdfParser<'a> {
    fn new(input: &'a str) -> Self {
        Self {
            bytes: input.as_bytes(),
            pos: 0,
        }
    }

    fn skip_ws_and_comments(&mut self) {
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b.is_ascii_whitespace() {
                self.pos += 1;
            } else if b == b'/'
                && self.pos + 1 < self.bytes.len()
                && self.bytes[self.pos + 1] == b'/'
            {
                self.pos += 2;
                while self.pos < self.bytes.len() && self.bytes[self.pos] != b'\n' {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    fn parse_token(&mut self) -> Result<Option<Token>, String> {
        self.skip_ws_and_comments();
        if self.pos >= self.bytes.len() {
            return Ok(None);
        }
        let b = self.bytes[self.pos];
        if b == b'{' {
            self.pos += 1;
            return Ok(Some(Token::LBrace));
        }
        if b == b'}' {
            self.pos += 1;
            return Ok(Some(Token::RBrace));
        }
        if b == b'"' {
            self.pos += 1;
            let mut out: Vec<u8> = Vec::new();
            while self.pos < self.bytes.len() {
                let c = self.bytes[self.pos];
                self.pos += 1;
                if c == b'"' {
                    let s = String::from_utf8(out)
                        .map_err(|_| "invalid UTF-8 in quoted VDF string".to_owned())?;
                    return Ok(Some(Token::Str(s)));
                }
                if c == b'\\' && self.pos < self.bytes.len() {
                    let esc = self.bytes[self.pos];
                    self.pos += 1;
                    match esc {
                        b'n' => out.push(b'\n'),
                        b't' => out.push(b'\t'),
                        b'\\' => out.push(b'\\'),
                        b'"' => out.push(b'"'),
                        other => out.push(other),
                    }
                } else {
                    out.push(c);
                }
            }
            return Err("unterminated quoted string in VDF".to_owned());
        }
        let start = self.pos;
        while self.pos < self.bytes.len()
            && !self.bytes[self.pos].is_ascii_whitespace()
            && self.bytes[self.pos] != b'{'
            && self.bytes[self.pos] != b'}'
        {
            self.pos += 1;
        }
        let s = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|_| "non-UTF-8 token in VDF".to_owned())?;
        Ok(Some(Token::Str(s.to_owned())))
    }

    fn parse_map(&mut self, depth: usize) -> Result<BTreeMap<String, VdfValue>, String> {
        if depth > MAX_VDF_DEPTH {
            return Err(format!("VDF nesting exceeds max depth {MAX_VDF_DEPTH}"));
        }
        let mut map = BTreeMap::new();
        while let Some(tok) = self.parse_token()? {
            let key = match tok {
                Token::RBrace => {
                    if depth == 0 {
                        return Err("unexpected '}' at root of VDF".to_owned());
                    }
                    return Ok(map);
                }
                Token::LBrace => return Err("unexpected '{' where key expected in VDF".to_owned()),
                Token::Str(s) => s,
            };
            let next = self
                .parse_token()?
                .ok_or_else(|| "unexpected EOF after key in VDF".to_owned())?;
            match next {
                Token::LBrace => {
                    let sub = self.parse_map(depth + 1)?;
                    map.insert(key, VdfValue::Map(sub));
                }
                Token::RBrace => {
                    return Err("unexpected '}' where value expected in VDF".to_owned());
                }
                Token::Str(val) => {
                    map.insert(key, VdfValue::Str(val));
                }
            }
        }
        if depth != 0 {
            return Err("unclosed '{' in VDF".to_owned());
        }
        Ok(map)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_multi_library_vdf() {
        let dir = tempfile::tempdir().unwrap();
        let vdf = dir.path().join("libraryfolders.vdf");
        fs::write(
            &vdf,
            r#"
"libraryfolders"
{
	"0"
	{
		"path"		"/home/deck/.local/share/Steam"
		"apps"
		{
			"228980"		"123"
		}
	}
	"1"
	{
		"path"		"/media/steam"
		"apps"
		{
			"22330"		"5987389233"
			"335300"		"19302833578"
		}
	}
}
"#,
        )
        .unwrap();

        let libs = parse_libraryfolders_vdf(&vdf).unwrap();
        assert_eq!(libs.len(), 2);
        assert_eq!(libs[1].path, PathBuf::from("/media/steam"));
        assert!(libs[1].apps.contains(&22330));
        assert!(libs[1].apps.contains(&335300));
    }

    #[test]
    fn preserves_utf8_paths_and_quoted_braces() {
        let dir = tempfile::tempdir().unwrap();
        let vdf = dir.path().join("utf8.vdf");
        fs::write(
            &vdf,
            r#"
"libraryfolders"
{
	"0"
	{
		"path"		"/media/ゲーム/Steam"
		"label"		"{"
		"apps"
		{
			"22330"		"1"
		}
	}
}
"#,
        )
        .unwrap();
        let libs = parse_libraryfolders_vdf(&vdf).unwrap();
        assert_eq!(libs.len(), 1);
        assert_eq!(libs[0].path, PathBuf::from("/media/ゲーム/Steam"));
        assert_eq!(libs[0].apps, vec![22330]);
    }

    #[test]
    fn rejects_relative_library_path() {
        let dir = tempfile::tempdir().unwrap();
        let vdf = dir.path().join("bad.vdf");
        fs::write(
            &vdf,
            r#""libraryfolders" { "0" { "path" "relative/steam" } }"#,
        )
        .unwrap();
        assert!(parse_libraryfolders_vdf(&vdf).is_err());
    }

    #[test]
    fn finds_steam_arm64_and_aurora_root_vdf() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        let arm64_vdf = home.join(".local/share/Steam-ARM64/steamapps/libraryfolders.vdf");
        fs::create_dir_all(arm64_vdf.parent().unwrap()).unwrap();
        fs::write(&arm64_vdf, r#""libraryfolders" {}"#).unwrap();

        assert_eq!(
            find_libraryfolders_vdf_in(home, None, None).unwrap(),
            arm64_vdf
        );

        let custom_root = home.join("custom-aurora-steam");
        let custom_vdf = custom_root.join("steamapps/libraryfolders.vdf");
        fs::create_dir_all(custom_vdf.parent().unwrap()).unwrap();
        fs::write(&custom_vdf, r#""libraryfolders" {}"#).unwrap();

        assert_eq!(
            find_libraryfolders_vdf_in(home, None, Some(&custom_root)).unwrap(),
            custom_vdf
        );

        let xdg = home.join("xdg-data");
        let xdg_vdf = xdg.join("Steam-ARM64/steamapps/libraryfolders.vdf");
        fs::create_dir_all(xdg_vdf.parent().unwrap()).unwrap();
        fs::write(&xdg_vdf, r#""libraryfolders" {}"#).unwrap();

        assert_eq!(
            find_libraryfolders_vdf_in(home, Some(&xdg), None).unwrap(),
            xdg_vdf
        );
    }
}
