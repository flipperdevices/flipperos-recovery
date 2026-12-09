// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Flipper FZCO

//! Root shells on ptys for the page's console.

use crate::jobs::{Output, copy_into};
use crate::sys;
use std::collections::HashMap;
use std::fs::File;
use std::io::Write;
use std::process::Command;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const MAX_CONSOLES: usize = 4;
// A console nobody has watched for this long is closed.
const ABANDONED: Duration = Duration::from_secs(30 * 60);

pub struct Console {
    pub id: String,
    pub out: Arc<Output>,
    pub viewers: AtomicI32,
    pub idle: Mutex<Instant>,
    master: File,
    pid: u32,
}

impl Console {
    fn open(rows: u16, cols: u16) -> std::io::Result<Console> {
        let (master, slave) = sys::pty()?;
        sys::set_size(&master, rows, cols)?;
        let mut cmd = Command::new("bash");
        cmd.arg("-l")
            .stdin(slave.try_clone()?)
            .stdout(slave.try_clone()?)
            .stderr(slave)
            .env("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
            .env("TERM", "xterm-256color")
            .env("HOME", "/root")
            .env("LANG", "C.UTF-8")
            .env("SHELL", "/bin/bash")
            .current_dir("/root");
        sys::controlling_tty(&mut cmd);
        let mut child = cmd.spawn()?;
        // The slave's copies in cmd close with it, so the master sees the shell end.
        drop(cmd);
        let pid = child.id();
        let master = File::from(master);
        let out = Arc::new(Output::default());
        let o = out.clone();
        copy_into(master.try_clone()?, out.clone(), move || {
            sys::reap(&mut child);
            o.push(b"\r\n[Console closed]\r\n");
        });
        Ok(Console {
            id: sys::random_hex(8),
            out,
            viewers: AtomicI32::new(0),
            idle: Mutex::new(Instant::now()),
            master,
            pid,
        })
    }

    pub fn alive(&self) -> bool {
        !self.out.done()
    }

    pub fn write(&self, data: &[u8]) -> std::io::Result<()> {
        (&self.master).write_all(data)
    }

    pub fn resize(&self, rows: u16, cols: u16) -> std::io::Result<()> {
        sys::set_size(&self.master, rows, cols)
    }

    pub fn close(&self) {
        sys::kill_group(self.pid, sys::SIGHUP);
    }
}

pub struct Consoles {
    map: Mutex<HashMap<String, Arc<Console>>>,
}

impl Consoles {
    pub fn new() -> Arc<Self> {
        let c = Arc::new(Consoles { map: Mutex::default() });
        let weak = Arc::downgrade(&c);
        std::thread::spawn(move || {
            while let Some(c) = weak.upgrade() {
                c.close_abandoned();
                drop(c);
                std::thread::sleep(Duration::from_secs(60));
            }
        });
        c
    }

    fn close_abandoned(&self) {
        let stale: Vec<_> = self
            .map
            .lock()
            .unwrap()
            .values()
            .filter(|c| c.viewers.load(Ordering::SeqCst) == 0 && c.idle.lock().unwrap().elapsed() > ABANDONED)
            .cloned()
            .collect();
        for c in stale {
            c.close();
        }
    }

    /// A new console, or None while MAX_CONSOLES are open.
    pub fn open(&self, rows: u16, cols: u16) -> std::io::Result<Option<Arc<Console>>> {
        let mut map = self.map.lock().unwrap();
        map.retain(|_, c| c.alive());
        if map.len() >= MAX_CONSOLES {
            return Ok(None);
        }
        let c = Arc::new(Console::open(rows, cols)?);
        map.insert(c.id.clone(), c.clone());
        Ok(Some(c))
    }

    pub fn get(&self, id: &str) -> Option<Arc<Console>> {
        self.map.lock().unwrap().get(id).cloned()
    }
}
