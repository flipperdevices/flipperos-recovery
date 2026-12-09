// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Flipper FZCO

//! The one file the page has sent for a manual update, kept as UPLOADS/<id>/<its name>.

use crate::json::{Value, obj};
use crate::sys;
use std::io::{self, Read, Write};
use std::os::unix::fs::DirBuilderExt;
use std::sync::Mutex;

// It sits in RAM, one at a time.
const UPLOADS: &str = "/run/recovery-web-upload";
const MARGIN: u64 = 64 * 1024 * 1024;

struct File {
    id: String,
    name: String,
    bytes: u64,
    sha256: String,
    path: String,
}

#[derive(Default)]
pub struct Uploads {
    current: Mutex<Option<File>>,
}

fn clear() {
    let _ = std::fs::remove_dir_all(UPLOADS);
}

/// A name safe to keep: its last 100 characters of letters, digits and . _ + -.
fn safe_name(name: &str) -> String {
    let base = name.rsplit('/').next().unwrap_or("");
    let s: Vec<char> = base
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || "._+-".contains(c) { c } else { '_' })
        .collect();
    let s: String = s[s.len().saturating_sub(100)..].iter().collect();
    let s = s.trim_start_matches(['.', '-']);
    if s.is_empty() { "upload.bin".to_string() } else { s.to_string() }
}

impl Uploads {
    pub fn new() -> Self {
        clear();
        Self::default()
    }

    /// Take n bytes from src as the file there is now.
    pub fn save(&self, src: &mut impl Read, n: u64, name: &str) -> io::Result<Value> {
        let name = safe_name(name);
        let mut cur = self.current.lock().unwrap();
        *cur = None;
        clear();
        std::fs::DirBuilder::new().mode(0o700).create(UPLOADS)?;
        let free = sys::free_bytes(UPLOADS)?;
        if n + MARGIN > free {
            return Err(io::Error::other(format!("{n} bytes do not fit in RAM, {free} are free")));
        }
        let id = sys::random_hex(8);
        std::fs::create_dir(format!("{UPLOADS}/{id}"))?;
        let path = format!("{UPLOADS}/{id}/{name}");
        let mut sha = sys::Sha256::new();
        let written = (|| {
            let mut f = std::fs::File::create(&path)?;
            let mut buf = vec![0; 1024 * 1024];
            let mut left = n;
            while left > 0 {
                let want = left.min(buf.len() as u64) as usize;
                let got = src.read(&mut buf[..want])?;
                if got == 0 {
                    return Err(io::Error::other("the upload stopped part way"));
                }
                f.write_all(&buf[..got])?;
                sha.update(&buf[..got]);
                left -= got as u64;
            }
            Ok(())
        })();
        if let Err(e) = written {
            clear();
            return Err(e);
        }
        let file = File { id, name, bytes: n, sha256: sha.hex(), path };
        let shown = public(&file);
        *cur = Some(file);
        Ok(shown)
    }

    pub fn public(&self) -> Value {
        self.current.lock().unwrap().as_ref().map_or(Value::Null, public)
    }

    /// The file's path if id is the file there is now.
    pub fn path(&self, id: &str) -> Option<String> {
        let cur = self.current.lock().unwrap();
        let f = cur.as_ref()?;
        (f.id == id && std::path::Path::new(&f.path).is_file()).then(|| f.path.clone())
    }
}

fn public(f: &File) -> Value {
    obj([
        ("id", f.id.as_str().into()),
        ("name", f.name.as_str().into()),
        ("bytes", f.bytes.into()),
        ("sha256", f.sha256.as_str().into()),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names() {
        assert_eq!(safe_name("../../etc/passwd"), "passwd");
        assert_eq!(safe_name("a b\u{e9}.itb"), "a_b_.itb");
        assert_eq!(safe_name(".-.x"), "x");
        assert_eq!(safe_name("..."), "upload.bin");
        assert_eq!(safe_name(&"y".repeat(150)).len(), 100);
    }
}
