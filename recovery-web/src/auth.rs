// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Flipper FZCO

//! Logging in with a user's password from /etc/shadow, and the sessions it opens.

use crate::sys;
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

const SESSION_IDLE: Duration = Duration::from_secs(12 * 3600);

pub struct Auth {
    user: String,
    sessions: Mutex<HashMap<String, Instant>>,
    // One attempt at a time, so a wrong password costs every guesser a second.
    attempt: Mutex<()>,
}

impl Auth {
    pub fn new(user: &str) -> Self {
        Auth { user: user.to_string(), sessions: Mutex::default(), attempt: Mutex::default() }
    }

    fn stored_hash(&self) -> Option<String> {
        let shadow = std::fs::read_to_string("/etc/shadow").ok()?;
        let line = shadow.lines().find(|l| l.split(':').next() == Some(&self.user))?;
        let h = line.split(':').nth(1)?;
        (!h.is_empty() && !h.starts_with(['!', '*'])).then(|| h.to_string())
    }

    pub fn login(&self, password: &str) -> Option<String> {
        {
            let _one = self.attempt.lock().unwrap_or_else(|e| e.into_inner());
            let ok = self.stored_hash().is_some_and(|h| {
                sys::crypt_hash(password, &h).is_some_and(|got| sys::same(got.as_bytes(), h.as_bytes()))
            });
            if !ok {
                std::thread::sleep(Duration::from_secs(1));
                return None;
            }
        }
        let token = sys::random_hex(32);
        self.sessions.lock().unwrap().insert(token.clone(), Instant::now());
        Some(token)
    }

    pub fn check(&self, token: Option<&str>) -> bool {
        let Some(token) = token else { return false };
        let mut s = self.sessions.lock().unwrap();
        match s.get_mut(token) {
            None => false,
            Some(seen) if seen.elapsed() > SESSION_IDLE => {
                s.remove(token);
                false
            }
            Some(seen) => {
                *seen = Instant::now();
                true
            }
        }
    }

    pub fn logout(&self, token: Option<&str>) {
        if let Some(t) = token {
            self.sessions.lock().unwrap().remove(t);
        }
    }
}
