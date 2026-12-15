//! Report the guest's view of boot-time virtiofs devices. A retry only
//! runs the installed mount service. The bridge never supplies a path.
use std::collections::HashSet;
#[cfg(target_os = "linux")]
use std::fs;

fn valid(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 32
        && name
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}

fn state(name: &str, tags: &HashSet<String>, info: &str) -> &'static str {
    let source = format!("mac-{name}");
    if !tags.contains(&source) {
        return "absent";
    }
    let destination = format!("/mnt/mac/{name}");
    let mut matched = false;
    for line in info.lines() {
        let Some((before, after)) = line.split_once(" - ") else {
            continue;
        };
        let mut fields = before.split_ascii_whitespace().skip(3);
        let root = fields.next();
        if fields.next() != Some(&destination) {
            continue;
        }
        let mut fs = after.split_ascii_whitespace();
        if matched || root != Some("/") || fs.next() != Some("virtiofs") || fs.next() != Some(&source) {
            return "conflict";
        }
        matched = true;
    }
    if matched { "mounted" } else { "missing" }
}

#[cfg(target_os = "linux")]
fn report(id: &str, names: &[&str]) -> std::io::Result<String> {
    let info = fs::read_to_string("/proc/self/mountinfo")?;
    let tags = fs::read_dir("/sys/fs/virtiofs")?
        .filter_map(|entry| fs::read_to_string(entry.ok()?.path().join("tag")).ok())
        .map(|s| s.trim_end().to_owned())
        .collect();
    let mut data = id.to_owned();
    for name in names {
        data.push('\0');
        data.push_str(state(name, &tags, &info));
    }
    Ok(data)
}

#[cfg(target_os = "linux")]
pub fn request(b: underlay_proto::Bridge, desks: crate::desk::Desks) {
    use std::sync::atomic::{AtomicBool, Ordering};
    static BUSY: AtomicBool = AtomicBool::new(false);
    if BUSY.swap(true, Ordering::AcqRel) {
        return;
    }
    let spawned = std::thread::Builder::new().name("shares".into()).spawn(move || {
        if let [id, action @ ("status" | "retry"), names @ ..] = b.fields().as_slice()
            && !id.is_empty()
            && id.len() <= 64
            && (1..=256).contains(&names.len())
            && names.iter().all(|n| valid(n))
        {
            if *action == "retry" {
                // A fixed unit, independent of both names and nonce.
                let _ = std::process::Command::new("systemctl")
                    .args(["restart", "underlay-shares.service"])
                    .status();
            }
            if let Ok(data) = report(id, names) {
                desks.send(underlay_proto::Bridge::new("shares-v1", data));
            }
        }
        BUSY.store(false, Ordering::Release);
    });
    if spawned.is_err() {
        BUSY.store(false, Ordering::Release);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_tag_and_destination_required() {
        let tags = HashSet::from(["mac-read".to_owned(), "mac-write".to_owned()]);
        let info = "39 22 0:80 / /mnt/mac/read rw - virtiofs mac-read rw\n";
        assert_eq!(state("read", &tags, info), "mounted");
        assert_eq!(state("write", &tags, info), "missing");
        assert_eq!(state("other", &tags, info), "absent");
        for bad in [
            info.replace("mac-read", "mac-write"),
            info.replace("virtiofs", "tmpfs"),
            info.replace(" / ", " /sub "),
            info.repeat(2),
        ] {
            assert_eq!(state("read", &tags, &bad), "conflict");
        }
        assert!(valid("Data_2-b"));
        assert!(!valid("../data"));
        assert!(!valid(""));
    }
}
