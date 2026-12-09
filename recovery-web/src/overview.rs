// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Flipper FZCO

//! What the overview shows, and where the FlipperOS filesystem is.

use crate::json::{Value, obj};
use crate::sys;
use std::process::Command;
use std::time::Duration;

const PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

fn read(path: &str) -> Option<String> {
    let b = std::fs::read(path).ok()?;
    Some(String::from_utf8_lossy(&b).replace('\0', "").trim().to_string())
}

fn run_out(argv: &[&str]) -> Option<String> {
    let mut cmd = Command::new(argv[0]);
    cmd.args(&argv[1..]).env_clear().env("PATH", PATH);
    let (out, _) = sys::run(&mut cmd, Duration::from_secs(10))?;
    Some(String::from_utf8_lossy(&out).into_owned())
}

fn run_json(argv: &[&str]) -> Value {
    run_out(argv).and_then(|s| crate::json::parse(s.as_bytes()).ok()).unwrap_or(Value::Null)
}

pub struct Os {
    /// The system btrfs, for RW_FS.
    pub fs: String,
    /// What the btrfs tools need as -d, for RW_DEVICE.
    pub device: String,
    /// The profile booted, or None in recovery.
    pub profile: Option<String>,
}

pub fn find_os(over: &str) -> Os {
    if !over.is_empty() {
        return Os { fs: over.into(), device: over.into(), profile: None };
    }
    let mnt = run_json(&["findmnt", "-J", "-o", "SOURCE,FSTYPE", "/"]);
    let root = mnt.list("filesystems").first().cloned().unwrap_or(Value::Null);
    if root.text("fstype") == "btrfs" {
        let src = root.text("source");
        let (dev, sub) = src.split_once('[').unwrap_or((src, ""));
        let sub = sub.trim_end_matches(']').trim_start_matches('/');
        return Os { fs: dev.into(), device: String::new(), profile: (!sub.is_empty()).then(|| sub.into()) };
    }
    let blk = run_json(&["lsblk", "-J", "-o", "PATH,LABEL,FSTYPE,PKNAME"]);
    let mut found: Vec<&Value> = blk
        .list("blockdevices")
        .iter()
        .filter(|d| d.text("fstype") == "btrfs" && d.text("label") == "flipperos")
        .collect();
    // An SD card can carry a whole FlipperOS too; the internal disk is the device's.
    found.sort_by_key(|d| d.text("pkname").starts_with("mmcblk"));
    let dev = found.first().map_or("", |d| d.text("path")).to_string();
    Os { fs: dev.clone(), device: dev, profile: None }
}

/// The serial U-Boot and the USB gadget derive from the CPU ID.
pub fn board_serial() -> Option<String> {
    run_out(&["rk3576_cpu_serial.sh"])?
        .lines()
        .find_map(|l| l.split_once(':').filter(|(k, _)| *k == "serial").map(|(_, v)| v.trim().to_string()))
}

pub fn overview(os: &Os, serial: &Option<String>) -> Value {
    let osr: Vec<(String, Value)> = read("/etc/os-release")
        .unwrap_or_default()
        .lines()
        .map(|l| {
            let (k, v) = l.split_once('=').unwrap_or((l, ""));
            (k.to_string(), v.trim_matches('"').into())
        })
        .collect();
    let osr = Value::Obj(osr);
    let mem = |key: &str| -> Value {
        read("/proc/meminfo")
            .unwrap_or_default()
            .lines()
            .find_map(|l| l.split_once(':').filter(|(k, _)| *k == key).map(|(_, v)| v.to_string()))
            .and_then(|v| v.split_whitespace().next()?.parse::<u64>().ok())
            .map(|kb| kb * 1024)
            .into()
    };
    let base = "/sys/class/power_supply";
    let mut supplies: Vec<String> = std::fs::read_dir(base)
        .map(|d| d.filter_map(|e| e.ok()?.file_name().into_string().ok()).collect())
        .unwrap_or_default();
    supplies.sort();
    let battery = supplies
        .iter()
        .find(|n| read(&format!("{base}/{n}/type")).as_deref() == Some("Battery"))
        .map(|n| {
            let cap = read(&format!("{base}/{n}/capacity")).and_then(|c| c.parse::<u64>().ok());
            obj([("capacity", cap.into()), ("status", read(&format!("{base}/{n}/status")).into())])
        });
    let mut addrs = Vec::new();
    for link in run_json(&["ip", "-j", "-4", "addr"]).arr() {
        let ifname = link.text("ifname");
        if ifname == "lo" {
            continue;
        }
        for a in link.list("addr_info") {
            let len = a.get("prefixlen").map_or(String::new(), Value::dump);
            addrs.push(obj([
                ("ifname", ifname.into()),
                ("addr", format!("{}/{len}", a.text("local")).into()),
            ]));
        }
    }
    let field = |k: &str| -> Value { osr.get(k).cloned().unwrap_or(Value::Null) };
    let version = match osr.get("BUILD_GIT") {
        Some(Value::Str(s)) if !s.is_empty() => s.as_str().into(),
        _ => field("VERSION"),
    };
    let uptime: f64 = read("/proc/uptime")
        .and_then(|u| u.split_whitespace().next()?.parse().ok())
        .unwrap_or(0.0);
    obj([
        ("model", read("/proc/device-tree/model").into()),
        ("serial", serial.clone().into()),
        ("system", field("PRETTY_NAME")),
        ("version", version),
        ("build_date", field("BUILD_DATE")),
        ("kernel", read("/proc/sys/kernel/osrelease").into()),
        ("uptime", uptime.into()),
        ("memory", obj([("total", mem("MemTotal")), ("available", mem("MemAvailable"))])),
        ("battery", battery.into()),
        ("addresses", addrs.into()),
        ("recovery", os.profile.is_none().into()),
        ("profile", os.profile.clone().into()),
        ("os_device", os.fs.as_str().into()),
        ("os_release", osr),
    ])
}
