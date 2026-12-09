// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Flipper FZCO

//! HTTP/1.1, one request per connection: every response closes it.

use crate::json::{Value, obj};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::TcpStream;

// Room for a download whose query carries notes in a non-Latin script.
const MAX_HEAD: u64 = 32 * 1024;
pub const MAX_BODY: usize = 64 * 1024;

/// Why a request ends without the answer it asked for.
pub enum Fail {
    /// Something in the request was wrong: 400, with why.
    Bad(String),
    /// The client went away; nothing more to send.
    Gone,
}

impl From<io::Error> for Fail {
    fn from(_: io::Error) -> Self {
        Fail::Gone
    }
}

pub type Done = Result<(), Fail>;

pub fn bad<T>(why: impl Into<String>) -> Result<T, Fail> {
    Err(Fail::Bad(why.into()))
}

pub struct Req {
    pub method: String,
    pub path: String,
    query: String,
    headers: Vec<(String, String)>,
    pub rd: BufReader<TcpStream>,
    pub wr: TcpStream,
}

impl Req {
    /// The next request on stream, or None for one not worth an answer.
    pub fn read(stream: TcpStream) -> io::Result<Option<Req>> {
        let wr = stream.try_clone()?;
        let mut rd = BufReader::new(stream);
        let mut lines = Vec::new();
        let mut left = MAX_HEAD;
        loop {
            let mut line = Vec::new();
            let n = (&mut rd).take(left).read_until(b'\n', &mut line)?;
            if n == 0 || !line.ends_with(b"\n") {
                return Ok(None);
            }
            left -= n as u64;
            let line = String::from_utf8_lossy(&line).trim_end_matches(['\r', '\n']).to_string();
            if line.is_empty() {
                if lines.is_empty() {
                    continue;
                }
                break;
            }
            lines.push(line);
        }
        let mut first = lines[0].split(' ');
        let (Some(method), Some(target), Some(_)) = (first.next(), first.next(), first.next()) else {
            return Ok(None);
        };
        let (path, query) = target.split_once('?').unwrap_or((target, ""));
        let path = path.split_once('#').map_or(path, |(p, _)| p);
        let headers = lines[1..]
            .iter()
            .filter_map(|l| l.split_once(':'))
            .map(|(k, v)| (k.trim().to_ascii_lowercase(), v.trim().to_string()))
            .collect();
        let mut req = Req {
            method: method.to_string(),
            path: path.to_string(),
            query: query.to_string(),
            headers,
            rd,
            wr,
        };
        if req.header("expect").is_some_and(|e| e.eq_ignore_ascii_case("100-continue")) {
            req.wr.write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
        }
        Ok(Some(req))
    }

    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
    }

    pub fn length(&self) -> Result<Option<u64>, Fail> {
        match self.header("content-length") {
            None => Ok(None),
            Some(n) => n.parse().map(Some).or_else(|_| bad("bad Content-Length")),
        }
    }

    pub fn body(&mut self) -> Result<Vec<u8>, Fail> {
        let n = self.length()?.unwrap_or(0);
        if n > MAX_BODY as u64 {
            return bad("request body too large");
        }
        let mut buf = vec![0; n as usize];
        self.rd.read_exact(&mut buf)?;
        Ok(buf)
    }

    pub fn form(&mut self) -> Result<Vec<(String, String)>, Fail> {
        Ok(parse_qs(&String::from_utf8_lossy(&self.body()?)))
    }

    pub fn is_json(&self) -> bool {
        self.header("content-type")
            .is_some_and(|t| t.split(';').next().unwrap_or("").trim() == "application/json")
    }

    /// The request's JSON object; none at all is an empty one.
    pub fn json_body(&mut self) -> Result<Value, Fail> {
        let raw = self.body()?;
        if raw.iter().all(u8::is_ascii_whitespace) {
            return Ok(Value::Obj(Vec::new()));
        }
        match crate::json::parse(&raw) {
            Ok(v @ Value::Obj(_)) => Ok(v),
            Ok(_) => bad("the body must be a JSON object"),
            Err(e) => bad(e),
        }
    }

    pub fn query(&self) -> Vec<(String, String)> {
        parse_qs(&self.query)
    }

    /// The query as name and value, each name once, the last value winning.
    pub fn named_query(&self) -> Value {
        let mut out: Vec<(String, Value)> = Vec::new();
        for (k, v) in self.query() {
            match out.iter_mut().find(|(n, _)| *n == k) {
                Some(slot) => slot.1 = v.into(),
                None => out.push((k, v.into())),
            }
        }
        Value::Obj(out)
    }

    pub fn query_arg(&self, name: &str) -> Option<String> {
        self.query().into_iter().find(|(k, _)| k == name).map(|(_, v)| v)
    }

    pub fn bearer(&self) -> Option<&str> {
        let (kind, tok) = self.header("authorization")?.split_once(' ').unwrap_or(("", ""));
        kind.eq_ignore_ascii_case("bearer").then(|| tok.trim())
    }

    /// The session: a bearer token, or the page's cookie.
    pub fn token(&self, cookie: &str) -> Option<String> {
        if let Some(t) = self.bearer() {
            return Some(t.to_string());
        }
        self.header("cookie")?
            .split(';')
            .filter_map(|p| p.trim().split_once('='))
            .find(|(k, _)| *k == cookie)
            .map(|(_, v)| v.to_string())
    }

    fn head(&mut self, status: u16, ctype: &str, extra: &[(&str, String)], length: Option<usize>) -> io::Result<()> {
        let mut h = format!(
            "HTTP/1.1 {status} {}\r\nServer: recovery-web\r\nContent-Type: {ctype}\r\nCache-Control: no-store\r\nConnection: close\r\n",
            reason(status)
        );
        match length {
            Some(n) => h += &format!("Content-Length: {n}\r\n"),
            None => h += "Transfer-Encoding: chunked\r\nX-Content-Type-Options: nosniff\r\n",
        }
        for (k, v) in extra {
            h += &format!("{k}: {v}\r\n");
        }
        h += "\r\n";
        self.wr.write_all(h.as_bytes())
    }

    pub fn send(&mut self, status: u16, body: &[u8], ctype: &str, extra: &[(&str, String)]) -> Done {
        self.head(status, ctype, extra, Some(body.len()))?;
        self.wr.write_all(body)?;
        Ok(())
    }

    pub fn json_with(&mut self, status: u16, v: &Value, extra: &[(&str, String)]) -> Done {
        let body = v.dump() + "\n";
        self.send(status, body.as_bytes(), "application/json", extra)
    }

    pub fn json(&mut self, v: &Value) -> Done {
        self.json_with(200, v, &[])
    }

    pub fn error(&mut self, status: u16, msg: &str) -> Done {
        self.json_with(status, &obj([("error", msg.into())]), &[])
    }

    pub fn chunked(&mut self, ctype: &str, extra: &[(&str, String)]) -> Done {
        self.head(200, ctype, extra, None)?;
        Ok(())
    }

    pub fn chunk(&mut self, data: &[u8]) -> Done {
        if !data.is_empty() {
            let mut out = format!("{:x}\r\n", data.len()).into_bytes();
            out.extend_from_slice(data);
            out.extend_from_slice(b"\r\n");
            self.wr.write_all(&out)?;
        }
        Ok(())
    }

    pub fn last_chunk(&mut self) -> Done {
        self.wr.write_all(b"0\r\n\r\n")?;
        Ok(())
    }

    /// Whether the client has closed its end.
    pub fn hung_up(&mut self) -> bool {
        if !self.rd.buffer().is_empty() {
            return false;
        }
        let s = self.rd.get_ref();
        if s.set_nonblocking(true).is_err() {
            return true;
        }
        let mut b = [0];
        let gone = match s.peek(&mut b) {
            Ok(0) => true,
            Ok(_) => false,
            Err(e) => e.kind() != io::ErrorKind::WouldBlock,
        };
        let _ = s.set_nonblocking(false);
        gone
    }
}

fn reason(status: u16) -> &'static str {
    match status {
        100 => "Continue",
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        411 => "Length Required",
        413 => "Content Too Large",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        507 => "Insufficient Storage",
        _ => "",
    }
}

/// application/x-www-form-urlencoded pairs, blank values kept.
pub fn parse_qs(s: &str) -> Vec<(String, String)> {
    s.split('&')
        .filter(|p| !p.is_empty())
        .map(|p| {
            let (k, v) = p.split_once('=').unwrap_or((p, ""));
            (unquote(k), unquote(v))
        })
        .collect()
}

fn unquote(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        match b[i] {
            b'+' => out.push(b' '),
            b'%' if i + 2 < b.len() && b[i + 1].is_ascii_hexdigit() && b[i + 2].is_ascii_hexdigit() => {
                let h = std::str::from_utf8(&b[i + 1..i + 3]).unwrap_or("0");
                out.push(u8::from_str_radix(h, 16).unwrap_or(0));
                i += 2;
            }
            c => out.push(c),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn query_strings() {
        assert_eq!(
            parse_qs("a=1&b=&c=x+y%2Fz&a=2&d&e=%zz%4"),
            [("a", "1"), ("b", ""), ("c", "x y/z"), ("a", "2"), ("d", ""), ("e", "%zz%4")]
                .map(|(k, v)| (k.to_string(), v.to_string()))
        );
        assert_eq!(unquote("%41%42"), "AB");
    }
}
