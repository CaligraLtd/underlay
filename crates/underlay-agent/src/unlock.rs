//! Unlock-only path shared by all direct-boot distributions. The app supplies
//! the initramfs and the expected volume ID. Neither a missing volume nor a
//! cancelled prompt may cause a plain filesystem to be mounted.

use std::io::{BufRead, BufReader, Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use underlay_proto::Bridge;
use underlay_proto::exec::DISK_PORT;

pub(crate) fn is_uuid(s: &str) -> bool {
    s.len() == 36
        && s.bytes().enumerate().all(|(i, b)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    if s.is_empty() || s.len() > 4096 || !s.len().is_multiple_of(2) {
        return None;
    }
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok())
        .collect()
}

fn keys(input: impl Read) -> Option<Vec<Vec<u8>>> {
    let mut lines = BufReader::new(input.take(8256)).lines();
    if lines.next()?.ok()? != "keys" {
        return None;
    }
    let mut keys = Vec::new();
    for line in lines {
        let line = line.ok()?;
        if line == "end" {
            return Some(keys);
        }
        if keys.len() >= 2 {
            return None;
        }
        keys.push(unhex(&line)?);
    }
    None
}

/// Retry transport setup as the virtio device comes up. Once a request
/// reaches the host, never replay a cancelled prompt.
pub(crate) fn ask(line: &str) -> Vec<Vec<u8>> {
    let start = Instant::now();
    loop {
        if let Ok(mut conn) = crate::linux::connect_to(DISK_PORT) {
            if writeln!(conn, "{line}").is_err() {
                return Vec::new();
            }
            return keys(conn).unwrap_or_default();
        }
        if start.elapsed() >= Duration::from_secs(5) {
            return Vec::new();
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn open(device: &Path, discards: bool, key: &[u8]) -> bool {
    let mut command = Command::new("cryptsetup");
    command.args(["open", "--type=luks2", "--key-file=-"]);
    if discards {
        command.arg("--allow-discards");
    }
    let Ok(mut child) = command.arg(device).arg("root").stdin(Stdio::piped()).spawn() else {
        return false;
    };
    let written = child.stdin.take().is_some_and(|mut stdin| stdin.write_all(key).is_ok());
    child.wait().is_ok_and(|status| status.success()) && written
}

fn specification(s: &str) -> Option<(&str, bool)> {
    let (uuid, target) = s.strip_prefix("UUID=")?.split_once(':')?;
    if !is_uuid(uuid) {
        return None;
    }
    match target {
        "root" => Some((uuid, false)),
        "root:allow-discards" => Some((uuid, true)),
        _ => None,
    }
}

fn unlock(spec: &str) -> bool {
    let Some((uuid, discards)) = specification(spec) else {
        return false;
    };
    let device = Path::new("/dev/disk/by-uuid").join(uuid);
    let start = Instant::now();
    while !device.exists() && start.elapsed() < Duration::from_secs(10) {
        std::thread::sleep(Duration::from_millis(100));
    }
    // A matching filesystem UUID alone must never trigger a request.
    let Ok(found) = Command::new("cryptsetup").arg("luksUUID").arg(&device).output() else {
        return false;
    };
    if !found.status.success() || String::from_utf8_lossy(&found.stdout).trim() != uuid {
        return false;
    }
    for attempt in 1..=5 {
        let reply = ask(&format!("unlock {uuid} {attempt}"));
        let [key] = reply.as_slice() else { return false };
        if open(&device, discards, key) {
            ask(&format!("opened {uuid}"));
            return true;
        }
    }
    false
}

pub fn main(args: &[String]) -> ! {
    std::process::exit(i32::from(!args.first().is_some_and(|s| unlock(s))))
}

fn luks_uuid(dm: &str) -> Option<String> {
    let (hex, _) = dm.trim().strip_prefix("CRYPT-LUKS2-")?.split_once('-')?;
    if hex.len() != 32 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    Some(format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    ))
}

/// Read the actual root mapping, including on guests without cryptsetup.
fn volume() -> Option<String> {
    let mounts = std::fs::read_to_string("/proc/self/mountinfo").ok()?;
    let device = mounts.lines().find_map(|line| {
        let mut fields = line.split_whitespace();
        let dev = fields.nth(2)?;
        (fields.nth(1)? == "/").then_some(dev)
    })?;
    luks_uuid(&std::fs::read_to_string(format!("/sys/dev/block/{device}/dm/uuid")).ok()?)
}

pub fn report(desks: &crate::desk::Desks) {
    let state = match volume() {
        Some(uuid) => format!("luks\0{uuid}"),
        None => "plain".to_string(),
    };
    desks.send(Bridge::new("disk-state", state));
}

#[cfg(test)]
mod tests {
    use super::*;
    const ID: &str = "11111111-2222-3333-4444-555555555555";

    #[test]
    fn only_a_named_volume_can_be_unlocked() {
        assert_eq!(
            specification(&format!("UUID={ID}:root:allow-discards")),
            Some((ID, true))
        );
        assert_eq!(specification(&format!("UUID={ID}:root")), Some((ID, false)));
        assert_eq!(specification("UUID=------------------------------------:root"), None);
        assert_eq!(specification("PARTUUID=../../etc/passwd:root"), None);
        assert_eq!(specification(&format!("UUID={ID}:root:unexpected")), None);
    }

    #[test]
    fn verify_root_mapping_without_guest_tools() {
        assert_eq!(
            luks_uuid("CRYPT-LUKS2-11111111222233334444555555555555-root\n").as_deref(),
            Some(ID)
        );
        assert_eq!(luks_uuid("LVM-11111111222233334444555555555555-root"), None);
        assert_eq!(luks_uuid("CRYPT-LUKS2-invalid-root"), None);
    }

    #[test]
    fn only_complete_answers_can_supply_keys() {
        assert_eq!(
            keys(&b"keys\n00ff10\n12\nend\n"[..]),
            Some(vec![vec![0, 255, 16], vec![18]])
        );
        for s in ["none\n", "keys\n00", "keys\nxx\nend\n", "keys\n00\n01\n02\nend\n"] {
            assert!(keys(s.as_bytes()).is_none());
        }
    }
}
