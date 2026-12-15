//! Live access belongs to the VMM. The app supplies changes. The guest
//! reports only whether it managed to drain or mount a particular tag.
//! Do not forward the app's request (which can include a host path).
use super::Share;
use crate::agent::Agent;
use anyhow::{Context, Result};
use std::collections::BTreeMap;
use std::ffi::{CString, c_char};
use std::io::Write;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock, mpsc};
use std::time::{Duration, Instant};
use underlay_proto::Bridge;

pub const SLOTS: usize = 4;
pub const APP: &str = "share-live-v1";
pub const GUEST: &str = "share-agent-v1";

pub type Folders = Arc<Mutex<Vec<(String, PathBuf)>>>;
type Change = unsafe extern "C" fn(*const c_char, *const c_char, bool) -> i32;

fn backend() -> Option<Change> {
    // Older development prefixes still boot with static shares.
    // SAFETY: this symbol has the signature in libkrun.h and the VMM
    // remains loaded for the entire lifetime of this process.
    unsafe {
        let symbol = libc::dlsym(libc::RTLD_DEFAULT, c"krun_change_share".as_ptr());
        (!symbol.is_null()).then(|| std::mem::transmute::<*mut libc::c_void, Change>(symbol))
    }
}

#[derive(Clone)]
struct Device {
    tag: String,
    path: PathBuf,
    identity: Option<(u64, u64)>,
    mode: &'static str,
}

fn identity(path: &Path) -> Option<(u64, u64)> {
    let meta = path.symlink_metadata().ok()?;
    meta.is_dir().then(|| (meta.dev(), meta.ino()))
}

struct Live {
    backend: Option<Change>,
    devices: Mutex<BTreeMap<String, Device>>,
    folders: Folders,
    sidecar: Option<PathBuf>,
    busy: AtomicBool,
    waiting: Mutex<Option<(String, mpsc::Sender<String>)>>,
}

static LIVE: OnceLock<Live> = OnceLock::new();

pub fn install(shares: &[Share<'_>], exec: Option<&Path>, enabled: bool) -> Result<(Folders, bool)> {
    let devices = shares
        .iter()
        .filter_map(|s| {
            Some((
                s.tag.strip_prefix("mac-")?.to_owned(),
                Device {
                    tag: s.tag.to_owned(),
                    path: s.path.to_owned(),
                    identity: identity(s.path),
                    mode: if s.read_only { "ro" } else { "rw" },
                },
            ))
        })
        .collect();
    let sidecar = exec.map(|p| {
        let mut path = p.as_os_str().to_owned();
        path.push(".shares");
        PathBuf::from(path)
    });
    let live = Live {
        backend: enabled.then(backend).flatten(),
        devices: Mutex::new(devices),
        folders: Arc::default(),
        sidecar,
        busy: AtomicBool::new(false),
        waiting: Mutex::default(),
    };
    live.publish(&live.devices.lock().unwrap(), &mut live.folders.lock().unwrap())?;
    let result = (live.folders.clone(), live.backend.is_some());
    LIVE.set(live).ok().context("shares already configured")?;
    Ok(result)
}

fn valid(name: &str, limit: usize) -> bool {
    !name.is_empty()
        && name.len() <= limit
        && name
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}

fn valid_request(fields: &[&str]) -> bool {
    let [id, name, mode, extra @ ..] = fields else {
        return false;
    };
    valid(id, 64)
        && valid(name, 32)
        && match *mode {
            "query" | "off" => extra.is_empty(),
            "ro" | "rw" => extra.is_empty() || (extra.len() == 1 && Path::new(extra[0]).is_absolute()),
            _ => false,
        }
}

pub fn request(agent: &'static Agent, b: Bridge) {
    let Some(live) = LIVE.get() else { return };
    let fields = b.fields();
    if !valid_request(&fields) {
        return;
    }
    let [id, name, mode, extra @ ..] = fields.as_slice() else {
        return;
    };
    let prefix = format!("{id}\0{name}");
    let reply = move |effective: &str, status: &str| {
        agent.to_app_bridge(Bridge::new(APP, format!("{prefix}\0{effective}\0{status}")));
    };
    if live.busy.swap(true, Ordering::AcqRel) {
        reply("unknown", "in-progress");
        return;
    }
    let id = id.to_string();
    let name = name.to_string();
    let mode = mode.to_string();
    let path = extra.first().map(PathBuf::from);
    let worker = std::thread::Builder::new().name("live-share".into()).spawn(move || {
        let (effective, status) = live.apply(agent, &id, &name, &mode, path);
        live.busy.store(false, Ordering::Release);
        reply(effective, status);
    });
    if worker.is_err() {
        live.busy.store(false, Ordering::Release);
    }
}

pub fn answered(b: &Bridge) {
    let Some(live) = LIVE.get() else { return };
    let Ok(data) = std::str::from_utf8(&b.data) else { return };
    let Some((prefix, result)) = data.rsplit_once('\0') else {
        return;
    };
    let mut pending = live.waiting.lock().unwrap();
    if pending.as_ref().is_some_and(|(key, _)| key == prefix) {
        let (_, tx) = pending.take().unwrap();
        let _ = tx.send(result.to_owned());
    }
}

impl Live {
    fn publish(&self, devices: &BTreeMap<String, Device>, folders: &mut Vec<(String, PathBuf)>) -> Result<()> {
        *folders = devices
            .iter()
            .filter(|(_, d)| d.mode != "off")
            .map(|(name, d)| (name.clone(), d.path.clone()))
            .collect();
        if let Some(path) = &self.sidecar {
            let list: String = folders
                .iter()
                .filter(|(_, path)| !path.to_string_lossy().contains(['\t', '\n', '\r']))
                .map(|(name, path)| format!("{name}\t{}\n", path.display()))
                .collect();
            let temp = path.with_extension(format!("shares.{}.tmp", std::process::id()));
            let mut out = std::fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(&temp)?;
            if let Err(e) = out
                .write_all(list.as_bytes())
                .and_then(|_| std::fs::rename(&temp, path))
            {
                let _ = std::fs::remove_file(temp);
                return Err(e.into());
            }
        }
        Ok(())
    }

    fn guest(&self, agent: &Agent, id: &str, name: &str, tag: &str, action: &str) -> &'static str {
        let key = format!("{id}\0{action}\0{name}\0{tag}");
        let deadline = Instant::now() + Duration::from_secs(7);
        loop {
            let (tx, rx) = mpsc::channel();
            *self.waiting.lock().unwrap() = Some((key.clone(), tx));
            let sent = agent.share_change(Bridge::new(GUEST, key.clone()));
            let response = sent
                .then(|| rx.recv_timeout(deadline.saturating_duration_since(Instant::now())).ok())
                .flatten();
            self.waiting.lock().unwrap().take();
            match response.as_deref() {
                Some("ok") => return "ok",
                Some("busy") => return "busy",
                Some("conflict") => return "conflict",
                Some("retry") if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(100)),
                None if sent => return "timeout",
                None => return "unavailable",
                _ => return "failed",
            }
        }
    }

    fn apply(
        &self,
        agent: &Agent,
        id: &str,
        name: &str,
        mode: &str,
        path: Option<PathBuf>,
    ) -> (&'static str, &'static str) {
        let mut devices = self.devices.lock().unwrap();
        let current = devices.get(name).map_or("off", |d| d.mode);
        if mode == "query" {
            return (current, "ok");
        }
        let Some(change) = self.backend else {
            return (current, "unavailable");
        };
        let mut device = match (devices.get(name), path) {
            (Some(d), Some(path)) if d.path != path => return (current, "conflict"),
            (Some(d), _) => d.clone(),
            (None, Some(path)) => {
                let slot = devices.values().filter(|d| d.tag.starts_with("underlay-slot-")).count();
                if slot >= SLOTS {
                    return ("off", "unavailable");
                }
                if !path.is_absolute() || path.as_os_str().len() > 4096 {
                    return ("off", "failed");
                }
                let identity = identity(&path);
                if identity.is_none() || devices.values().any(|d| d.identity == identity && d.mode != "off") {
                    return ("off", "conflict");
                }
                Device {
                    tag: format!("underlay-slot-{slot}"),
                    path,
                    identity,
                    mode: "off",
                }
            }
            (None, None) => return ("off", if mode == "off" { "ok" } else { "unavailable" }),
        };
        let guest = |action| self.guest(agent, id, name, &device.tag, action);
        if mode == current {
            return (current, if mode == "off" { "ok" } else { guest(mode) });
        }
        if current == "off" && devices.contains_key(name) {
            return ("off", "unavailable");
        }
        if mode != "off" && (device.identity.is_none() || identity(&device.path) != device.identity) {
            return (current, "conflict");
        }
        let status = guest(if current == "off" { "probe" } else { "drain" });
        if status != "ok" {
            return (current, status);
        }

        // Even a forged guest acknowledgement cannot drain the active
        // host server. libkrun checks DESTROY under the dispatch lock.
        let tag = CString::new(device.tag.as_str()).unwrap();
        let root = CString::new(device.path.as_os_str().as_encoded_bytes()).unwrap();
        let path = if mode == "off" { std::ptr::null() } else { root.as_ptr() };
        // A Finder reveal must also finish before accepting a revoke.
        let Ok(mut folders) = self.folders.try_lock() else {
            if current != "off" && guest(current) != "ok" {
                return (current, "unmounted");
            }
            return (current, "busy");
        };
        // Recheck identity after the guest's potentially slow unmount.
        let result = if mode != "off" && identity(&device.path) != device.identity {
            -libc::ENOENT
        } else {
            // SAFETY: both C strings are live, and NULL means revoke.
            unsafe { change(tag.as_ptr(), path, mode == "ro") }
        };
        if result != 0 {
            drop(folders);
            if current != "off" && guest(current) != "ok" {
                return (current, "unmounted");
            }
            return (current, if result == -libc::EBUSY { "busy" } else { "failed" });
        }
        device.mode = match mode {
            "ro" => "ro",
            "rw" => "rw",
            _ => "off",
        };
        devices.insert(name.to_owned(), device.clone());
        let published = self.publish(&devices, &mut folders).is_ok();
        if !published && let Some(path) = &self.sidecar {
            let _ = std::fs::remove_file(path);
        }
        drop(folders);
        let result = if mode != "off" && guest(mode) != "ok" {
            "unmounted"
        } else if published {
            "ok"
        } else {
            "failed"
        };
        (device.mode, result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_host_grant_can_carry_a_directory() {
        assert!(valid_request(&["id", "data", "ro"]));
        assert!(valid_request(&["id", "Data_2", "rw", "/tmp/fixture"]));
        for fields in [
            &["id", "../data", "ro"][..],
            &["id", "data", "off", "/tmp/fixture"],
            &["id", "data", "query", "/tmp/fixture"],
            &["id", "data", "rw", "relative"],
            &["id", "data", "rw", "/tmp/fixture", "extra"],
            &["id", "data", "drain"],
            &["", "data", "off"],
        ] {
            assert!(!valid_request(fields));
        }
    }
}
