// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Flipper FZCO

//! The recovery web page's server: its files, and the API it and anyone else
//! with the password use. /api/openapi.json describes the API; openapi.py builds
//! it from actions.json at build time.

mod auth;
mod catalogue;
mod console;
mod http;
mod jobs;
mod json;
mod overview;
mod sys;
mod uploads;

use crate::catalogue::{Catalogue, validate};
use crate::http::{Done, Fail, Req, bad};
use crate::jobs::Output;
use crate::json::{Value, obj};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

const COOKIE: &str = "recovery_session";
const HEARTBEAT: Duration = Duration::from_secs(5);
// The largest part is the 128 MiB recovery LU.
const MAX_UPLOAD: u64 = 256 * 1024 * 1024;
const MAX_CONNECTIONS: usize = 64;

const STATIC: [(&str, &str); 5] = [
    ("html", "text/html; charset=utf-8"),
    ("css", "text/css; charset=utf-8"),
    ("js", "text/javascript; charset=utf-8"),
    ("svg", "image/svg+xml"),
    ("png", "image/png"),
];

struct Server {
    www: PathBuf,
    spec: Option<Vec<u8>>,
    os: overview::Os,
    serial: Option<String>,
    auth: auth::Auth,
    cat: Catalogue,
    uploads: uploads::Uploads,
    jobs: jobs::Jobs,
    consoles: Arc<console::Consoles>,
}

const USAGE: &str = "usage: recovery-web [--port N] [--user NAME] [--device DEV] [--home DIR]

  --port    TCP port to serve on (80)
  --user    whose password logs in (root)
  --device  the FlipperOS btrfs, found if omitted
  --home    actions.json, openapi.json, the scripts and www/ (/usr/share/recovery-web)";

fn main() {
    let mut port = 80u16;
    let mut user = "root".to_string();
    let mut device = String::new();
    let mut home = "/usr/share/recovery-web".to_string();
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        let mut val = || args.next().unwrap_or_else(|| die(USAGE));
        match a.as_str() {
            "--port" => port = val().parse().unwrap_or_else(|_| die(USAGE)),
            "--user" => user = val(),
            "--device" => device = val(),
            "--home" => home = val(),
            "-h" | "--help" => {
                println!("{USAGE}");
                return;
            }
            _ => die(USAGE),
        }
    }
    let home = std::fs::canonicalize(&home).unwrap_or_else(|e| die(&format!("{home}: {e}")));
    let home_s = home.to_string_lossy().into_owned();

    let listener = TcpListener::bind(("::", port)).unwrap_or_else(|e| die(&format!("port {port}: {e}")));
    let os = overview::find_os(&device);
    let cat = Catalogue::load(&format!("{home_s}/actions.json"), &home_s, &os.device, &os.fs)
        .unwrap_or_else(|e| die(&e));
    let spec = std::fs::read(home.join("openapi.json")).ok();
    if spec.is_none() {
        eprintln!("no openapi.json in {home_s}: /api/openapi.json answers 404");
    }
    println!(
        "serving http://[::]:{port}/ (system fs {}, -d {})",
        if os.fs.is_empty() { "not found" } else { &os.fs },
        if os.device.is_empty() { "not needed" } else { &os.device }
    );
    let srv = Arc::new(Server {
        www: home.join("www"),
        spec,
        serial: overview::board_serial(),
        os,
        auth: auth::Auth::new(&user),
        cat,
        uploads: uploads::Uploads::new(),
        jobs: jobs::Jobs::default(),
        consoles: console::Consoles::new(),
    });

    let open = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    for stream in listener.incoming() {
        let Ok(stream) = stream else { continue };
        if open.load(std::sync::atomic::Ordering::SeqCst) >= MAX_CONNECTIONS {
            continue;
        }
        open.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let (srv, open) = (srv.clone(), open.clone());
        std::thread::spawn(move || {
            let _ = stream.set_nodelay(true);
            let _ = stream.set_read_timeout(Some(Duration::from_secs(60)));
            let _ = stream.set_write_timeout(Some(Duration::from_secs(60)));
            if let Ok(Some(mut req)) = Req::read(stream) {
                srv.route(&mut req);
            }
            open.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
        });
    }
}

fn die(msg: &str) -> ! {
    eprintln!("{msg}");
    std::process::exit(2)
}

impl Server {
    fn route(&self, req: &mut Req) {
        let done = self.dispatch(req);
        if let Err(Fail::Bad(why)) = done {
            let _ = req.error(400, &format!("bad request: {why}"));
        }
    }

    fn dispatch(&self, req: &mut Req) -> Done {
        let method = req.method.clone();
        let get = method == "GET";
        if method != "GET" && method != "POST" {
            return req.error(405, "not allowed");
        }
        let Some(api) = req.path.strip_prefix("/api/") else {
            let path = req.path.clone();
            return if get { self.file(req, &path) } else { req.error(405, "not allowed") };
        };
        let parts: Vec<String> = api.trim_matches('/').split('/').map(String::from).collect();
        let parts: Vec<&str> = parts.iter().map(String::as_str).collect();
        if get && parts == ["openapi.json"] {
            return match &self.spec {
                Some(s) => req.send(200, s, "application/json", &[]),
                None => req.error(404, "no API description in this build"),
            };
        }
        if get && parts == ["docs"] {
            return self.file(req, "/api-docs.html");
        }
        if !get && parts == ["login"] {
            return self.login(req);
        }
        // A cookie rides along on any site's request; the header proves the
        // page sent it. A bearer token is never sent on its own.
        if !get && req.bearer().is_none() && req.header("x-recovery") != Some("1") {
            return req.error(403, "missing X-Recovery header");
        }
        let token = req.token(COOKIE);
        if parts == ["session"] {
            let ok = self.auth.check(token.as_deref());
            return req.json_with(if ok { 200 } else { 401 }, &obj([("ok", ok.into())]), &[]);
        }
        if !self.auth.check(token.as_deref()) {
            return req.error(401, "log in first");
        }
        if get { self.get(req, &parts) } else { self.post(req, &parts, token.as_deref()) }
    }

    fn file(&self, req: &mut Req, path: &str) -> Done {
        let rel = if path == "/" { "index.html" } else { path.trim_start_matches('/') };
        let ctype = Path::new(rel)
            .extension()
            .and_then(|e| e.to_str())
            .and_then(|e| STATIC.iter().find(|(x, _)| *x == e))
            .map(|(_, t)| *t);
        let www = std::fs::canonicalize(&self.www).unwrap_or_else(|_| self.www.clone());
        let full = std::fs::canonicalize(www.join(rel)).ok().filter(|f| f.starts_with(&www) && f.is_file());
        match (full, ctype) {
            (Some(f), Some(t)) => match std::fs::read(f) {
                Ok(body) => req.send(200, &body, t, &[]),
                Err(_) => req.error(404, "not found"),
            },
            _ => req.error(404, "not found"),
        }
    }

    /// A JSON body gets a bearer token back; the page's form gets the cookie,
    /// which its scripts cannot read.
    fn login(&self, req: &mut Req) -> Done {
        let json = req.is_json();
        let password = if json {
            match req.json_body()?.get("password") {
                None => String::new(),
                Some(Value::Str(s)) => s.clone(),
                Some(v) => v.dump(),
            }
        } else {
            req.form()?.into_iter().find(|(k, _)| k == "password").map(|(_, v)| v).unwrap_or_default()
        };
        let Some(token) = self.auth.login(&password) else {
            return req.error(401, "Wrong password");
        };
        if json {
            return req.json(&obj([("token", token.into())]));
        }
        let cookie = format!("{COOKIE}={token}; Path=/; HttpOnly; SameSite=Strict");
        req.json_with(200, &obj([("ok", true.into())]), &[("Set-Cookie", cookie)])
    }

    fn get(&self, req: &mut Req, parts: &[&str]) -> Done {
        match parts {
            ["overview"] => req.json(&overview::overview(&self.os, &self.serial)),
            ["actions"] => req.json(&self.cat.public()),
            ["choices", kind] => match self.cat.list_choices(kind) {
                Some(found) => req.json(&found.into()),
                None => req.error(404, "no such list"),
            },
            ["jobs"] => req.json(&self.jobs.all().iter().map(|j| j.json()).collect::<Vec<_>>().into()),
            ["jobs", id, rest @ ..] => {
                let Some(job) = self.jobs.get(id) else { return req.error(404, "no such job") };
                match rest {
                    [] => req.json(&job.json()),
                    ["output"] => {
                        let from = self.from(req)?;
                        req.chunked("text/plain; charset=utf-8", &[])?;
                        follow(req, &job.out, from)
                    }
                    _ => req.error(404, "not found"),
                }
            }
            ["download", id] => self.download(req, id),
            ["data", name] if self.cat.data_entry(name).is_some() => {
                let entry = self.cat.data_entry(name).unwrap_or(&Value::Null);
                let args = match validate(entry, &req.named_query(), &self.cat, &self.uploads) {
                    Ok(a) => a,
                    Err(why) => return req.error(400, &why),
                };
                match self.cat.query(name, &args) {
                    Ok(v) => req.json(&v),
                    Err(why) => req.error(502, &why),
                }
            }
            ["upload"] => req.json(&self.uploads.public()),
            ["console", id, "output"] => self.console_output(req, id),
            ["console", id] => {
                let alive = self.consoles.get(id).is_some_and(|c| c.alive());
                req.json(&obj([("alive", alive.into())]))
            }
            _ => req.error(404, "not found"),
        }
    }

    fn post(&self, req: &mut Req, parts: &[&str], token: Option<&str>) -> Done {
        match parts {
            ["logout"] => {
                self.auth.logout(token);
                let gone = format!("{COOKIE}=; Path=/; Max-Age=0");
                req.json_with(200, &obj([("ok", true.into())]), &[("Set-Cookie", gone)])
            }
            ["actions", id] => self.run_action(req, id),
            ["upload"] => self.upload(req),
            ["jobs", id, "cancel"] => {
                let Some(job) = self.jobs.get(id) else { return req.error(404, "no such job") };
                self.jobs.cancel(&job);
                req.json(&job.json())
            }
            ["console"] => {
                let form = req.form()?;
                let num = |k: &str, d: u16| -> Result<u16, Fail> {
                    match form.iter().find(|(n, _)| n == k) {
                        None => Ok(d),
                        Some((_, v)) => v.trim().parse().or_else(|_| bad(format!("{k} is not a number"))),
                    }
                };
                let (rows, cols) = (num("rows", 24)?, num("cols", 80)?);
                match self.consoles.open(rows, cols) {
                    Ok(Some(c)) => req.json(&obj([("id", c.id.as_str().into())])),
                    Ok(None) => req.error(409, "Too many consoles open"),
                    Err(e) => req.error(502, &e.to_string()),
                }
            }
            ["console", id, what] => {
                let Some(con) = self.consoles.get(id) else { return req.error(404, "no such console") };
                match *what {
                    "input" => {
                        let data = req.body()?;
                        let _ = con.write(&data);
                    }
                    "resize" => {
                        let form = req.form()?;
                        let num = |k: &str| -> Result<u16, Fail> {
                            let v = form.iter().find(|(n, _)| n == k).map(|(_, v)| v.as_str());
                            v.and_then(|v| v.trim().parse().ok()).map_or_else(|| bad(format!("{k} is not a number")), Ok)
                        };
                        let _ = con.resize(num("rows")?, num("cols")?);
                    }
                    "close" => con.close(),
                    _ => return req.error(404, "not found"),
                }
                req.json(&obj([("ok", true.into())]))
            }
            _ => req.error(404, "not found"),
        }
    }

    fn from(&self, req: &Req) -> Result<u64, Fail> {
        match req.query_arg("from") {
            None => Ok(0),
            Some(v) => v.trim().parse::<i64>().map(|n| n.max(0) as u64).or_else(|_| bad("from is not a number")),
        }
    }

    fn run_action(&self, req: &mut Req, id: &str) -> Done {
        let Some(action) = self.cat.action(id).filter(|a| a.get("download").is_none()) else {
            return req.error(404, "no such action");
        };
        let body = req.json_body()?;
        let args = match validate(action, &body, &self.cat, &self.uploads) {
            Ok(a) => a,
            Err(why) => return req.error(400, &why),
        };
        match self.jobs.start(&self.cat, action, args) {
            Ok(job) => req.json_with(202, &job.json(), &[]),
            Err(why) => req.error(409, &why),
        }
    }

    fn upload(&self, req: &mut Req) -> Done {
        let n = match req.length()? {
            Some(n) if n > 0 => n,
            _ => return req.error(411, "no file"),
        };
        if n > MAX_UPLOAD {
            return req.error(413, &format!("The file is larger than {} MB", MAX_UPLOAD >> 20));
        }
        if self.jobs.all().iter().any(|j| j.running() && j.action.text("id") == "manual-update") {
            return req.error(409, "The last file is still being written");
        }
        let name = req.query_arg("name").unwrap_or_default();
        match self.uploads.save(&mut req.rd, n, &name) {
            Ok(v) => req.json(&v),
            Err(e) => req.error(507, &e.to_string()),
        }
    }

    fn download(&self, req: &mut Req, id: &str) -> Done {
        let Some(action) = self.cat.action(id).filter(|a| a.get("download").is_some()) else {
            return req.error(404, "no such download");
        };
        let args = match validate(action, &req.named_query(), &self.cat, &self.uploads) {
            Ok(a) => a,
            Err(why) => return req.error(400, &why),
        };
        let mut cmd = self.cat.command(action.text("script"), &args, id);
        std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
        let mut child = match cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn() {
            Ok(c) => c,
            Err(e) => return req.error(502, &e.to_string()),
        };
        let name = action.text("download");
        let sent = (|| {
            req.chunked("application/octet-stream", &[("Content-Disposition", format!("attachment; filename=\"{name}\""))])?;
            let mut out = child.stdout.take().ok_or(Fail::Gone)?;
            let mut buf = vec![0; 65536];
            loop {
                let n = std::io::Read::read(&mut out, &mut buf)?;
                if n == 0 {
                    break;
                }
                req.chunk(&buf[..n])?;
            }
            req.last_chunk()
        })();
        if child.try_wait().ok().flatten().is_none() {
            sys::kill_group(child.id(), sys::SIGTERM);
        }
        sys::reap(&mut child);
        sent
    }

    fn console_output(&self, req: &mut Req, id: &str) -> Done {
        let Some(con) = self.consoles.get(id) else { return req.error(404, "no such console") };
        let from = self.from(req)?.max(con.out.first());
        req.chunked("application/octet-stream", &[("X-Start", from.to_string())])?;
        con.viewers.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let r = follow(req, &con.out, from);
        con.viewers.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
        *con.idle.lock().unwrap() = Instant::now();
        r
    }
}

/// Stream out from pos until it ends or the client leaves.
fn follow(req: &mut Req, out: &Output, mut pos: u64) -> Done {
    loop {
        let (data, next, done) = out.read(pos, HEARTBEAT);
        pos = next;
        if !data.is_empty() {
            req.chunk(&data)?;
        } else if done {
            return req.last_chunk();
        } else if req.hung_up() {
            return Ok(());
        }
    }
}
