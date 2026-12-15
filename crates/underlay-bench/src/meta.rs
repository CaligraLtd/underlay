//! What every result carries: which machine, which macOS, which build of
//! ours, and what the machine was running on when it was measured.

use std::path::Path;
use std::process::Command;

use serde::Serialize;

use crate::battery::{self, Battery};

#[derive(Debug, Serialize)]
pub struct Meta {
    pub harness_version: &'static str,
    pub started_unix: u64,
    pub started: String,
    pub machine: Machine,
    pub macos: Macos,
    pub app_commit: String,
    /// The app's packaged kit is distinct from the guest actually running.
    pub bundled_kit: Option<Kit>,
    pub image_version: Option<String>,
    pub power: Power,
}

#[derive(Debug, Serialize)]
pub struct Machine {
    pub model: String,
    pub cpu: String,
    pub performance_cores: u32,
    pub efficiency_cores: u32,
    pub memory_bytes: u64,
}

#[derive(Debug, Serialize)]
pub struct Macos {
    pub version: String,
    pub build: String,
}

#[derive(Debug, Serialize)]
pub struct Power {
    /// "ac" or "battery", from pmset.
    pub source: String,
    pub battery: Option<Battery>,
}

pub fn output(program: &str, args: &[&str]) -> String {
    Command::new(program)
        .args(args)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .unwrap_or_default()
}

fn sysctl(name: &str) -> String {
    output("/usr/sbin/sysctl", &["-n", name])
}

pub fn power_source() -> String {
    let batt = output("/usr/bin/pmset", &["-g", "batt"]);
    if batt.contains("'AC Power'") {
        "ac".into()
    } else if batt.contains("'Battery Power'") {
        "battery".into()
    } else {
        "unknown".into()
    }
}

#[derive(Debug, Serialize)]
pub struct Kit {
    kernel: String,
    agent: String,
    guest: String,
    sha256: String,
}

fn parse_kit(release: &str, version: &str) -> Option<Kit> {
    let mut lines = version.lines();
    let fields = lines.next()?.split_whitespace().collect::<Vec<_>>();
    let [agent, guest, kernel] = fields.as_slice() else {
        return None;
    };
    let hash = lines.next()?;
    if *kernel != release.trim()
        || !agent.starts_with("underlay-agent-")
        || !guest.starts_with("underlay-guest-")
        || hash.len() != 64
        || !hash.bytes().all(|b| b.is_ascii_hexdigit())
        || lines.next().is_some()
    {
        return None;
    }
    Some(Kit {
        kernel: (*kernel).into(),
        agent: (*agent).into(),
        guest: (*guest).into(),
        sha256: hash.into(),
    })
}

fn bundled_kit() -> Option<Kit> {
    // Never infer the benchmark target from another installed copy.
    let app = std::env::var_os("UNDERLAY_BENCH_APP")?;
    let kit = Path::new(&app).join("Contents/Resources/kit");
    let read = |file: &str| std::fs::read_to_string(kit.join(file)).ok();
    let parsed = read("release")
        .zip(read("version"))
        .and_then(|(r, v)| parse_kit(&r, &v));
    if parsed.is_none() {
        eprintln!("missing or inconsistent kit metadata at {}", kit.display());
    }
    parsed
}

pub fn collect(image_version: Option<String>) -> Meta {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let commit = {
        let c = output("git", &["rev-parse", "--short=12", "HEAD"]);
        if c.is_empty() { "uncommitted".into() } else { c }
    };
    let dirty = !output("git", &["status", "--porcelain", "--untracked-files=no"]).is_empty();
    Meta {
        harness_version: env!("CARGO_PKG_VERSION"),
        started_unix: now,
        started: output("/bin/date", &["-u", "+%Y-%m-%dT%H:%M:%SZ"]),
        machine: Machine {
            model: sysctl("hw.model"),
            cpu: sysctl("machdep.cpu.brand_string"),
            performance_cores: sysctl("hw.perflevel0.physicalcpu").parse().unwrap_or(0),
            efficiency_cores: sysctl("hw.perflevel1.physicalcpu").parse().unwrap_or(0),
            memory_bytes: sysctl("hw.memsize").parse().unwrap_or(0),
        },
        macos: Macos {
            version: output("/usr/bin/sw_vers", &["-productVersion"]),
            build: output("/usr/bin/sw_vers", &["-buildVersion"]),
        },
        app_commit: if dirty { format!("{commit}-dirty") } else { commit },
        bundled_kit: bundled_kit(),
        image_version,
        power: Power {
            source: power_source(),
            battery: battery::read(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kit_requires_matching_release_and_digest() {
        let version = format!("underlay-agent-1 underlay-guest-1 7-underlay\n{}\n", "a".repeat(64));
        assert_eq!(parse_kit("7-underlay\n", &version).unwrap().kernel, "7-underlay");
        assert!(parse_kit("old", &version).is_none());
        assert!(parse_kit("7-underlay", &version[..version.len() - 2]).is_none());
        assert!(parse_kit("7-underlay", &version.replace('a', "g")).is_none());
    }
}
