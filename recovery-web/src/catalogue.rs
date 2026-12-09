// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Flipper FZCO

//! The tools in actions.json: running their scripts, and checking what the
//! page asks them to run with.

use crate::json::{Value, obj};
use crate::sys;
use crate::uploads::Uploads;
use std::process::Command;
use std::time::Duration;

const PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

pub struct Catalogue {
    prelude: String,
    groups: Value,
    choices: Vec<(String, String)>,
    pub data: Vec<(String, Value)>,
    pub actions: Vec<Value>,
    env: Vec<(String, String)>,
}

/// A script given as one string or as its lines.
fn joined(v: Option<&Value>) -> String {
    match v {
        Some(Value::Arr(lines)) => lines.iter().filter_map(Value::str).collect::<Vec<_>>().join("\n"),
        Some(Value::Str(s)) => s.clone(),
        _ => String::new(),
    }
}

/// The entry with its script joined into one string.
fn with_script(v: &Value) -> Value {
    let Value::Obj(m) = v else { return v.clone() };
    let script = joined(v.get("script"));
    Value::Obj(
        m.iter()
            .map(|(k, x)| (k.clone(), if k == "script" { script.clone().into() } else { x.clone() }))
            .collect(),
    )
}

impl Catalogue {
    pub fn load(path: &str, home: &str, device: &str, fs: &str) -> Result<Self, String> {
        let raw = std::fs::read(path).map_err(|e| format!("{path}: {e}"))?;
        let cat = crate::json::parse(&raw).map_err(|e| format!("{path}: {e}"))?;
        let pairs = |key: &str| match cat.get(key) {
            Some(Value::Obj(m)) => m.clone(),
            _ => Vec::new(),
        };
        let env = [
            ("PATH", PATH),
            ("RW_HOME", home),
            ("RW_DEVICE", device),
            ("RW_FS", fs),
            ("TERM", "dumb"),
            ("NO_COLOR", "1"),
            ("SYSTEMD_COLORS", "0"),
            ("PAGER", "cat"),
            ("SYSTEMD_PAGER", "cat"),
            ("LANG", "C.UTF-8"),
        ];
        Ok(Catalogue {
            prelude: joined(cat.get("prelude")),
            groups: cat.get("groups").cloned().unwrap_or(Value::Arr(Vec::new())),
            choices: pairs("choices").into_iter().map(|(k, v)| (k, joined(Some(&v)))).collect(),
            data: pairs("data").into_iter().map(|(k, v)| (k, with_script(&v))).collect(),
            actions: cat.list("actions").iter().map(with_script).collect(),
            env: env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect(),
        })
    }

    pub fn action(&self, id: &str) -> Option<&Value> {
        self.actions.iter().find(|a| a.text("id") == id)
    }

    pub fn data_entry(&self, name: &str) -> Option<&Value> {
        self.data.iter().find(|(k, _)| k == name).map(|(_, v)| v)
    }

    pub fn public(&self) -> Value {
        const KEEP: [&str; 8] = ["id", "group", "title", "help", "params", "confirm", "exclusive", "download"];
        let actions = self
            .actions
            .iter()
            .map(|a| {
                Value::Obj(KEEP.iter().filter_map(|k| a.get(k).map(|v| (k.to_string(), v.clone()))).collect())
            })
            .collect::<Vec<_>>();
        let data = self
            .data
            .iter()
            .map(|(k, d)| {
                let params = d.get("params").cloned().unwrap_or(Value::Arr(Vec::new()));
                (k.clone(), obj([("params", params)]))
            })
            .collect();
        obj([("groups", self.groups.clone()), ("actions", actions.into()), ("data", Value::Obj(data))])
    }

    /// bash running the prelude and script, with name as $0 and args after it.
    pub fn command(&self, script: &str, args: &[String], name: &str) -> Command {
        let mut c = Command::new("bash");
        c.arg("-c").arg(format!("{}\n{script}", self.prelude)).arg(name).args(args);
        c.envs(self.env.iter().map(|(k, v)| (k, v))).current_dir("/");
        c
    }

    /// [{value, label}] from lines of value, or value TAB label.
    pub fn list_choices(&self, kind: &str) -> Option<Vec<Value>> {
        let script = &self.choices.iter().find(|(k, _)| k == kind)?.1;
        let (out, _) = sys::run(&mut self.command(script, &[], kind), Duration::from_secs(30))
            .unwrap_or_default();
        Some(
            String::from_utf8_lossy(&out)
                .lines()
                .filter_map(|l| {
                    let (value, label) = l.split_once('\t').unwrap_or((l, ""));
                    let label = if label.is_empty() { value } else { label };
                    (!value.is_empty()).then(|| obj([("value", value.into()), ("label", label.into())]))
                })
                .collect(),
        )
    }

    /// A data script's JSON output, or why there is none.
    pub fn query(&self, name: &str, args: &[String]) -> Result<Value, String> {
        let script = self.data_entry(name).map(|d| d.text("script")).unwrap_or("");
        let (out, err) = sys::run(&mut self.command(script, args, name), Duration::from_secs(180))
            .ok_or_else(|| format!("{name} took too long"))?;
        crate::json::parse(&out).map_err(|_| {
            let e = String::from_utf8_lossy(&err).trim().to_string();
            if e.is_empty() { format!("{name} gave nothing") } else { e }
        })
    }
}

// The rules openapi.py publishes as patterns for each kind.
fn name_ok(s: &str) -> bool {
    s.len() > 1
        && s.starts_with('@')
        && s[1..].bytes().all(|c| c.is_ascii_alphanumeric() || b"._+-".contains(&c))
}

fn pattern(kind: &str, v: &str) -> Option<Result<(), &'static str>> {
    let (ok, why) = match kind {
        "profile" => (name_ok(v), "is not a profile name"),
        "snapshot" => (
            match v.split_once('/') {
                Some((dir, name)) => name_ok(dir) && name_ok(name),
                None => name_ok(v),
            },
            "is not a snapshot name",
        ),
        "name" => (name_ok(v), "must be @ and letters, digits, . _ + -"),
        "boot" => (v.len() == 32 && v.bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f')), "is not a boot ID"),
        "build" => ((1..=7).contains(&v.len()) && v.bytes().all(|c| c.is_ascii_digit()), "is not a build number"),
        "entry" => (
            v.len() > ".conf".len()
                && v.ends_with(".conf")
                && v.bytes().all(|c| c.is_ascii_alphanumeric() || b"._+@-".contains(&c)),
            "is not a boot entry",
        ),
        _ => return None,
    };
    Some(if ok { Ok(()) } else { Err(why) })
}

// Kinds whose value must be one the device lists right now: what to mount, and
// what to unmount, are never taken from the page as given.
const LISTED_ONLY: [&str; 3] = ["volume", "mount", "entry"];

// What a person writes in a note, such as what went wrong.
const MAX_NOTE: usize = 2000;

/// A boot entry's text: comments, blank lines and "key value" lines.
fn conf_line(l: &str) -> bool {
    if l.chars().all(char::is_whitespace) || l.starts_with('#') {
        return true;
    }
    let mut chars = l.char_indices();
    if !chars.next().is_some_and(|(_, c)| c.is_ascii_lowercase()) {
        return false;
    }
    let end = chars.find(|(_, c)| !(c.is_ascii_lowercase() || *c == '-')).map_or(l.len(), |(i, _)| i);
    let rest = &l[end..];
    rest.is_empty() || (rest.starts_with(char::is_whitespace) && !rest.trim_start().is_empty())
}

fn conf_ok(v: &str) -> bool {
    v.chars().count() <= 8192 && !v.contains('\0') && v.split('\n').all(conf_line)
}

/// The arguments from the named values given, or a reason to refuse.
pub fn validate(action: &Value, values: &Value, cat: &Catalogue, uploads: &Uploads) -> Result<Vec<String>, String> {
    let params = action.list("params");
    if let Value::Obj(given) = values {
        if let Some((k, _)) = given.iter().find(|(k, _)| !params.iter().any(|p| p.text("name") == k)) {
            return Err(format!("no parameter {k}"));
        }
    }
    let mut args = Vec::new();
    for p in params {
        let name = p.text("name");
        let v = match values.get(name) {
            None => "",
            Some(Value::Str(s)) => s.as_str(),
            Some(_) => return Err(format!("{name} must be a string")),
        };
        let kind = p.text("kind");
        if v.is_empty() {
            if p.flag("optional") {
                args.push(String::new());
                continue;
            }
            return Err(format!("{name} is empty"));
        }
        if kind == "upload" {
            args.push(uploads.path(v).ok_or_else(|| format!("{name} is not the file uploaded last"))?);
            continue;
        }
        if kind == "conf" {
            let v = v.replace("\r\n", "\n");
            if !conf_ok(&v) {
                return Err(format!("{name} has a line that is not a comment or a key and value"));
            }
            args.push(v);
            continue;
        }
        if kind == "note" {
            let v = v.replace("\r\n", "\n");
            if v.contains('\0') {
                return Err(format!("{name} is not valid"));
            }
            if v.chars().count() > MAX_NOTE {
                return Err(format!("{name} is longer than {MAX_NOTE} characters"));
            }
            args.push(v);
            continue;
        }
        if v.chars().count() > 256 || v.contains(['\n', '\0']) {
            return Err(format!("{name} is not valid"));
        }
        if let Some(Err(why)) = pattern(kind, v) {
            return Err(format!("{name} {why}"));
        }
        if LISTED_ONLY.contains(&kind)
            && !cat.list_choices(kind).unwrap_or_default().iter().any(|c| c.text("value") == v)
        {
            return Err(format!("{name} is not one of the choices any more"));
        }
        if kind == "choice" && !p.list("options").iter().any(|o| o.arr().first().and_then(Value::str) == Some(v)) {
            return Err(format!("{name} is not one of the choices"));
        }
        if kind == "text" && v.starts_with('-') {
            return Err(format!("{name} cannot start with -"));
        }
        args.push(v.to_string());
    }
    Ok(args)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn patterns() {
        let ok = |k, v| pattern(k, v) == Some(Ok(()));
        assert!(ok("profile", "@Minimal"));
        assert!(!ok("profile", "Minimal") && !ok("profile", "@") && !ok("profile", "@a/b") && !ok("profile", "@a b"));
        assert!(ok("snapshot", "@snapshots/@Minimal_2026-12-08") && ok("snapshot", "@x"));
        assert!(!ok("snapshot", "@a/@b/@c") && !ok("snapshot", "a/@b") && !ok("snapshot", "@a/"));
        assert!(ok("boot", "0123456789abcdef0123456789abcdef") && !ok("boot", "0123456789ABCDEF0123456789abcdef"));
        assert!(ok("build", "1371") && !ok("build", "12345678") && !ok("build", "") && !ok("build", "1a"));
        assert!(ok("entry", "flipperos-Minimal-7.4.0+3.conf") && ok("entry", "..conf"));
        assert!(!ok("entry", ".conf") && !ok("entry", "a/b.conf") && !ok("entry", "x.cfg"));
        assert_eq!(pattern("text", "x"), None);
    }

    #[test]
    fn conf() {
        assert!(conf_ok("title FlipperOS\n# c\n\n   \nlinux /vmlinuz\noptions a=b c\nkey-x"));
        for bad in ["Title x", "title\tx\n9", "linux  ", "-x y", "a\0", "linux_x y"] {
            assert!(!conf_ok(bad), "{bad:?}");
        }
    }
}
