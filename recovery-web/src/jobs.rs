// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Flipper FZCO

//! Running tools as jobs, and the output a page follows while they run.

use crate::catalogue::Catalogue;
use crate::json::{Value, obj};
use crate::sys;
use std::io::Read;
use std::process::Stdio;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

// Bytes of output kept per job or console, for a page that reconnects.
const KEEP: usize = 256 * 1024;
const MAX_JOBS: usize = 30;

/// A growing byte stream that readers follow by absolute offset.
#[derive(Default)]
pub struct Output {
    inner: Mutex<Stream>,
    cond: Condvar,
}

#[derive(Default)]
struct Stream {
    data: Vec<u8>,
    start: u64,
    done: bool,
}

impl Output {
    pub fn push(&self, chunk: &[u8]) {
        let mut s = self.inner.lock().unwrap();
        s.data.extend_from_slice(chunk);
        let extra = s.data.len().saturating_sub(KEEP);
        if extra > 0 {
            s.data.drain(..extra);
            s.start += extra as u64;
        }
        self.cond.notify_all();
    }

    pub fn close(&self) {
        self.inner.lock().unwrap().done = true;
        self.cond.notify_all();
    }

    pub fn done(&self) -> bool {
        self.inner.lock().unwrap().done
    }

    pub fn first(&self) -> u64 {
        self.inner.lock().unwrap().start
    }

    /// The bytes from pos on, waiting up to wait for some: (data, next, done).
    pub fn read(&self, pos: u64, wait: Duration) -> (Vec<u8>, u64, bool) {
        let mut s = self.inner.lock().unwrap();
        let end = |s: &Stream| s.start + s.data.len() as u64;
        if pos.max(s.start) >= end(&s) && !s.done {
            s = self.cond.wait_timeout(s, wait).unwrap().0;
        }
        let pos = pos.max(s.start);
        let from = ((pos - s.start) as usize).min(s.data.len());
        (s.data[from..].to_vec(), end(&s), s.done)
    }
}

/// Copy a pipe into out until it ends, then let ended say how.
pub fn copy_into(mut src: impl Read + Send + 'static, out: Arc<Output>, ended: impl FnOnce() + Send + 'static) {
    std::thread::spawn(move || {
        let mut buf = vec![0; 65536];
        loop {
            match src.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => out.push(&buf[..n]),
            }
        }
        drop(src);
        ended();
        out.close();
    });
}

pub struct Job {
    pub id: String,
    pub action: Value,
    shown: Vec<String>,
    started: f64,
    state: Mutex<(&'static str, Option<i32>)>,
    pid: Mutex<Option<u32>>,
    pub out: Arc<Output>,
}

impl Job {
    pub fn json(&self) -> Value {
        let (state, code) = *self.state.lock().unwrap();
        obj([
            ("id", self.id.as_str().into()),
            ("action", self.action.text("id").into()),
            ("title", self.action.text("title").into()),
            ("args", self.shown.iter().map(|s| s.as_str().into()).collect::<Vec<Value>>().into()),
            ("started", self.started.into()),
            ("state", state.into()),
            ("code", code.map(i64::from).into()),
        ])
    }

    pub fn running(&self) -> bool {
        self.state.lock().unwrap().0 == "running"
    }
}

#[derive(Default)]
pub struct Jobs {
    // Oldest first.
    list: Mutex<(Vec<Arc<Job>>, u64)>,
}

impl Jobs {
    pub fn start(&self, cat: &Catalogue, action: &Value, args: Vec<String>) -> Result<Arc<Job>, String> {
        let shown = action
            .list("params")
            .iter()
            .zip(&args)
            .map(|(p, v)| if p.text("kind") == "secret" { "***".to_string() } else { v.clone() })
            .collect();
        let job = {
            let mut l = self.list.lock().unwrap();
            if action.flag("exclusive") {
                if let Some(busy) = l.0.iter().find(|j| j.running() && j.action.flag("exclusive")) {
                    return Err(format!("{} is still running", busy.action.text("title")));
                }
            }
            l.1 += 1;
            let job = Arc::new(Job {
                id: (l.1).to_string(),
                action: action.clone(),
                shown,
                started: SystemTime::now().duration_since(UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64()),
                state: Mutex::new(("running", None)),
                pid: Mutex::new(None),
                out: Arc::default(),
            });
            l.0.push(job.clone());
            while l.0.len() > MAX_JOBS {
                let Some(i) = l.0.iter().position(|j| !j.running()) else { break };
                l.0.remove(i);
            }
            job
        };
        let spawned = std::io::pipe().and_then(|(r, w)| {
            let mut cmd = cat.command(action.text("script"), &args, action.text("id"));
            std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
            let child = cmd.stdin(Stdio::null()).stdout(w.try_clone()?).stderr(w).spawn()?;
            Ok((r, child))
        });
        match spawned {
            Err(e) => {
                job.out.push(format!("{e}\n").as_bytes());
                *job.state.lock().unwrap() = ("failed", Some(-1));
                job.out.close();
            }
            Ok((r, mut child)) => {
                *job.pid.lock().unwrap() = Some(child.id());
                let j = job.clone();
                copy_into(r, job.out.clone(), move || {
                    let code = sys::reap(&mut child);
                    let mut st = j.state.lock().unwrap();
                    st.1 = Some(code);
                    if st.0 == "running" {
                        st.0 = if code == 0 { "ok" } else { "failed" };
                    }
                });
            }
        }
        Ok(job)
    }

    pub fn get(&self, id: &str) -> Option<Arc<Job>> {
        self.list.lock().unwrap().0.iter().find(|j| j.id == id).cloned()
    }

    /// Newest first.
    pub fn all(&self) -> Vec<Arc<Job>> {
        self.list.lock().unwrap().0.iter().rev().cloned().collect()
    }

    pub fn cancel(&self, job: &Job) {
        let mut st = job.state.lock().unwrap();
        if st.0 == "running" {
            st.0 = "cancelled";
            if let Some(pid) = *job.pid.lock().unwrap() {
                sys::kill_group(pid, sys::SIGTERM);
            }
        }
    }
}
