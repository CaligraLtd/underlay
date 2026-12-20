//! Paths never cross the guest bridge. Normal unmount in the system
//! namespace drains users before the VMM changes the backing directory.
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

fn valid(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 32
        && name
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}

fn resolve_mnt_base(mnt: &Path, var_mnt: &Path) -> Option<PathBuf> {
    let meta = fs::symlink_metadata(mnt).ok()?;
    if meta.file_type().is_dir() {
        return Some(mnt.to_path_buf());
    }
    if !meta.file_type().is_symlink() {
        return None;
    }
    let target = fs::read_link(mnt).ok()?;
    if target != Path::new("var/mnt") && target != var_mnt {
        return None;
    }
    let parent = var_mnt.parent()?;
    if !fs::symlink_metadata(parent).ok()?.file_type().is_dir() {
        return None;
    }
    let var_meta = fs::symlink_metadata(var_mnt).ok()?;
    var_meta.file_type().is_dir().then(|| var_mnt.to_path_buf())
}

#[cfg(target_os = "linux")]
fn mount_base() -> Option<&'static str> {
    match resolve_mnt_base(Path::new("/mnt"), Path::new("/var/mnt"))?.to_str() {
        Some("/mnt") => Some("/mnt"),
        Some("/var/mnt") => Some("/var/mnt"),
        _ => None,
    }
}

fn state(base: &str, name: &str, source: &str, tags: &HashSet<String>, info: &str) -> &'static str {
    if !tags.contains(source) {
        return "absent";
    }
    let destination = format!("{base}/mac/{name}");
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
        if matched || root != Some("/") || fs.next() != Some("virtiofs") || fs.next() != Some(source) {
            return "conflict";
        }
        matched = true;
    }
    if matched { "mounted" } else { "missing" }
}

#[cfg(target_os = "linux")]
fn tags() -> std::io::Result<HashSet<String>> {
    Ok(fs::read_dir("/sys/fs/virtiofs")?
        .filter_map(|entry| fs::read_to_string(entry.ok()?.path().join("tag")).ok())
        .map(|s| s.trim_end().to_owned())
        .collect())
}

#[cfg(target_os = "linux")]
fn report(id: &str, names: &[&str]) -> std::io::Result<String> {
    let info = fs::read_to_string("/proc/self/mountinfo")?;
    let tags = tags()?;
    let base = mount_base();
    let mut data = id.to_owned();
    for name in names {
        data.push('\0');
        let Some(base) = base else {
            data.push_str("conflict");
            continue;
        };
        let tag = tags
            .iter()
            .find(|t| t.starts_with("underlay-slot-") && slot_name(t).as_deref() == Some(*name));
        let boot = format!("mac-{name}");
        data.push_str(state(base, name, tag.unwrap_or(&boot), &tags, &info));
    }
    Ok(data)
}

#[cfg(target_os = "linux")]
pub fn request(b: underlay_proto::Bridge, desks: crate::desk::Desks) {
    use std::sync::atomic::{AtomicBool, Ordering};
    static BUSY: AtomicBool = AtomicBool::new(false);
    if BUSY.swap(true, Ordering::AcqRel) {
        if b.topic == "share-agent-v1" {
            let _ = desks.send(underlay_proto::Bridge::new(
                "share-agent-v1",
                [b.data, b"\0retry".to_vec()].concat(),
            ));
        }
        return;
    }
    let spawned = std::thread::Builder::new().name("shares".into()).spawn(move || {
        if b.topic == "share-agent-v1" {
            if let [id, action, name, tag] = b.fields().as_slice()
                && id.len() <= 64
                && valid_change(action, name, tag)
            {
                let status = run_change(action, name, tag);
                BUSY.store(false, Ordering::Release);
                desks.send(underlay_proto::Bridge::new(
                    "share-agent-v1",
                    format!("{id}\0{action}\0{name}\0{tag}\0{status}"),
                ));
                return;
            }
        } else if let [id, action @ ("status" | "retry"), names @ ..] = b.fields().as_slice()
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

fn valid_change(action: &str, name: &str, tag: &str) -> bool {
    valid(name)
        && matches!(action, "probe" | "drain" | "ro" | "rw")
        && (tag.strip_prefix("mac-") == Some(name)
            || matches!(tag.strip_prefix("underlay-slot-"), Some("0" | "1" | "2" | "3")))
}

#[cfg(target_os = "linux")]
const MOUNTS: &str = "/run/underlay-shares";

#[cfg(target_os = "linux")]
pub fn slot_name(tag: &str) -> Option<String> {
    let slot = tag.strip_prefix("underlay-slot-")?;
    if !matches!(slot, "0" | "1" | "2" | "3") {
        return None;
    }
    let marker = fs::read_to_string(format!("{MOUNTS}/{tag}")).ok()?;
    let (name, mode) = marker.trim().split_once(' ')?;
    (valid(name) && matches!(mode, "ro" | "rw")).then(|| name.to_owned())
}

// The agent's PrivateTmp and ProtectHome put it in a separate mount namespace.
// systemd runs this fixed helper in the system namespace, with a deadline.
#[cfg(target_os = "linux")]
fn run_change(action: &str, name: &str, tag: &str) -> String {
    let output = std::process::Command::new("systemd-run")
        .args([
            "--quiet",
            "--pipe",
            "--wait",
            "--collect",
            "-p",
            "RuntimeMaxSec=5s",
            "-p",
            "TimeoutStopSec=1s",
            "/usr/lib/underlay/underlay-agent",
            "share-change",
            action,
            name,
            tag,
        ])
        .output();
    match output {
        Ok(out) if out.status.success() => String::from_utf8_lossy(&out.stdout).trim().to_owned(),
        _ => "failed".into(),
    }
}

#[cfg(target_os = "linux")]
pub fn change(args: &[String]) -> &'static str {
    let [action, name, tag] = args else { return "failed" };
    // SAFETY: geteuid has no preconditions.
    if !valid_change(action, name, tag) || unsafe { libc::geteuid() } != 0 {
        return "failed";
    }
    apply(action, name, tag).unwrap_or("failed")
}

#[cfg(target_os = "linux")]
fn apply(action: &str, name: &str, tag: &str) -> std::io::Result<&'static str> {
    use std::ffi::CString;
    let Some(base) = mount_base() else {
        return Ok("conflict");
    };
    let mac = format!("{base}/mac");
    let mount = format!("{mac}/{name}");
    let target = CString::new(mount.as_str()).unwrap();
    if [mac.as_str(), mount.as_str()].iter().any(|p| Path::new(p).is_symlink()) {
        return Ok("conflict");
    }
    let info = fs::read_to_string("/proc/self/mountinfo")?;
    let current = state(base, name, tag, &tags()?, &info);
    if !matches!(current, "mounted" | "missing") {
        return Ok("conflict");
    }
    if action == "probe" {
        // Do not hide guest files under a new mount. Validate before
        // asking the host to grant the slot access to the Mac directory.
        if current == "mounted" {
            return Ok("conflict");
        }
        return Ok(match fs::read_dir(&mount) {
            Ok(mut entries) => {
                if entries.next().is_none() {
                    "ok"
                } else {
                    "conflict"
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => "ok",
            _ => "conflict",
        });
    }
    fs::create_dir_all(MOUNTS)?;
    let marker = format!("{MOUNTS}/{tag}");
    if action == "drain" {
        // Never force or lazy-detach. An open fd, cwd or mmap must keep the
        // old share mounted and the app informed of the actual permissions.
        // SAFETY: target is a valid, NUL-terminated absolute path.
        if current == "mounted" && unsafe { libc::umount2(target.as_ptr(), libc::UMOUNT_NOFOLLOW) } != 0 {
            return Ok(match std::io::Error::last_os_error().raw_os_error() {
                Some(libc::EBUSY) => "busy",
                _ => "failed",
            });
        }
        fs::write(marker, "off\n")?;
        return Ok("ok");
    }
    if current == "mounted" {
        return Ok("ok");
    }
    // A failed remount can be retried by underlay-shares.service.
    fs::write(marker, format!("{name} {action}\n"))?;
    fs::create_dir_all(&mount)?;
    let source = CString::new(tag).unwrap();
    let mut flags = libc::MS_NODEV | libc::MS_NOSUID;
    if action == "ro" {
        flags |= libc::MS_RDONLY;
    }
    // SAFETY: all strings live through the call. virtiofs takes no extra data.
    let result = unsafe {
        libc::mount(
            source.as_ptr(),
            target.as_ptr(),
            c"virtiofs".as_ptr(),
            flags,
            std::ptr::null(),
        )
    };
    // A mount can complete before virtiofs finishes FUSE_INIT. Require
    // a real metadata operation before reporting the folder usable.
    Ok(if result == 0 && fs::metadata(&mount).is_ok() {
        "ok"
    } else {
        "failed"
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_tag_and_destination_required() {
        let tags = HashSet::from(["mac-read".to_owned(), "mac-write".to_owned()]);
        let info = "39 22 0:80 / /mnt/mac/read rw - virtiofs mac-read rw\n";
        assert_eq!(state("/mnt", "read", "mac-read", &tags, info), "mounted");
        assert_eq!(state("/mnt", "write", "mac-write", &tags, info), "missing");
        assert_eq!(state("/mnt", "other", "mac-other", &tags, info), "absent");
        for bad in [
            info.replace("mac-read", "mac-write"),
            info.replace("virtiofs", "tmpfs"),
            info.replace(" / ", " /sub "),
            info.repeat(2),
        ] {
            assert_eq!(state("/mnt", "read", "mac-read", &tags, &bad), "conflict");
        }
        assert!(valid_change("drain", "read", "mac-read"));
        assert!(valid_change("ro", "read", "underlay-slot-2"));
        assert!(!valid_change("rw", "read", "mac-write"));
        assert!(!valid_change("ro", "read", "underlay-kit"));
        assert!(!valid_change("rw", "../x", "underlay-slot-2"));
        assert!(!valid_change("rw", "read", "underlay-slot-4"));
        assert!(valid("Data_2-b"));
        assert!(!valid("../data"));
        assert!(!valid(""));
    }

    #[test]
    fn ostree_var_mnt_mountinfo_is_detected() {
        let tags = HashSet::from(["mac-sharing".to_owned()]);
        let info = "39 22 0:80 / /var/mnt/mac/sharing rw - virtiofs mac-sharing rw\n";
        assert_eq!(state("/var/mnt", "sharing", "mac-sharing", &tags, info), "mounted");
        assert_eq!(state("/mnt", "sharing", "mac-sharing", &tags, info), "missing");
        assert_eq!(
            state("/var/mnt", "sharing", "mac-sharing", &tags, &info.replace("virtiofs", "tmpfs")),
            "conflict"
        );
    }

    #[test]
    fn resolve_mnt_base_accepts_dir_and_ostree_symlink_only() {
        use std::os::unix::fs::symlink;
        let root = std::env::temp_dir().join(format!("underlay-shares-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join("real/mnt")).unwrap();
        assert_eq!(
            resolve_mnt_base(&root.join("real/mnt"), &root.join("real/var/mnt")),
            Some(root.join("real/mnt"))
        );

        fs::create_dir_all(root.join("ostree-rel/var/mnt")).unwrap();
        symlink("var/mnt", root.join("ostree-rel/mnt")).unwrap();
        assert_eq!(
            resolve_mnt_base(&root.join("ostree-rel/mnt"), &root.join("ostree-rel/var/mnt")),
            Some(root.join("ostree-rel/var/mnt"))
        );

        let abs_var_mnt = root.join("ostree-abs/var/mnt");
        fs::create_dir_all(&abs_var_mnt).unwrap();
        symlink(&abs_var_mnt, root.join("ostree-abs/mnt")).unwrap();
        assert_eq!(
            resolve_mnt_base(&root.join("ostree-abs/mnt"), &abs_var_mnt),
            Some(abs_var_mnt)
        );

        fs::create_dir_all(root.join("evil/other")).unwrap();
        symlink(root.join("evil/other"), root.join("evil/mnt")).unwrap();
        assert_eq!(resolve_mnt_base(&root.join("evil/mnt"), &root.join("evil/var/mnt")), None);

        fs::create_dir_all(root.join("sym-var-mnt/var")).unwrap();
        fs::create_dir_all(root.join("sym-var-mnt/other")).unwrap();
        symlink(root.join("sym-var-mnt/other"), root.join("sym-var-mnt/var/mnt")).unwrap();
        symlink("var/mnt", root.join("sym-var-mnt/mnt")).unwrap();
        assert_eq!(
            resolve_mnt_base(&root.join("sym-var-mnt/mnt"), &root.join("sym-var-mnt/var/mnt")),
            None
        );

        fs::create_dir_all(root.join("sym-var/real-var/mnt")).unwrap();
        symlink(root.join("sym-var/real-var"), root.join("sym-var/var")).unwrap();
        symlink("var/mnt", root.join("sym-var/mnt")).unwrap();
        assert_eq!(
            resolve_mnt_base(&root.join("sym-var/mnt"), &root.join("sym-var/var/mnt")),
            None
        );

        fs::create_dir_all(root.join("file")).unwrap();
        fs::write(root.join("file/mnt"), b"").unwrap();
        assert_eq!(resolve_mnt_base(&root.join("file/mnt"), &root.join("file/var/mnt")), None);
        assert_eq!(resolve_mnt_base(&root.join("missing/mnt"), &root.join("missing/var/mnt")), None);

        let _ = fs::remove_dir_all(&root);
    }
}
