//! The Mac's settings the guest follows (see `underlay_proto::Prefs`).
//!
//! The time zone is the system's, set through systemd-timedated as
//! `timedatectl set-timezone` would, so desktops hear of the change.
//!
//! Plasma keeps a panel on the screen it was made on and hides it while
//! that screen is away, which here is whenever a display goes to macOS:
//! a desktop could be left with no panel at all. When the outputs change,
//! and at a new login, Plasma is asked (`underlay-agent panels`) to put
//! its panels on the first screen if none is on a screen there is.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};
use underlay_proto::Prefs;

const SCAN: Duration = Duration::from_secs(2);
const ZONEINFO: &str = "/usr/share/zoneinfo";

#[derive(Default)]
struct Sessions {
    restored: HashMap<PathBuf, u64>,
    /// The connected outputs, and since when they are these.
    outputs: Option<(String, Instant)>,
    /// Session buses whose panels were seen to with the outputs as they
    /// were then, by the socket's inode.
    panels: HashMap<PathBuf, (u64, String)>,
}

pub fn start() {
    let spawned = std::thread::Builder::new().name("prefs".into()).spawn(|| {
        let mut sessions = Sessions::default();
        loop {
            sessions.refresh();
            std::thread::sleep(SCAN);
        }
    });
    if let Err(e) = spawned {
        eprintln!("starting the prefs thread: {e}");
    }
}

impl Sessions {
    /// Once the outputs have held still for a moment: Plasma moves its
    /// screens about as they come and go.
    fn refresh(&mut self) {
        let now = connected_outputs();
        if self.outputs.as_ref().map(|o| &o.0) != Some(&now) {
            self.outputs = Some((now, Instant::now()));
            return;
        }
        let Some((outputs, since)) = self.outputs.clone() else { return };
        if since.elapsed() < SETTLE {
            return;
        }
        let buses = session_buses();
        self.restored.retain(|b, _| buses.iter().any(|(bus, _, _)| bus == b));
        self.panels.retain(|b, _| buses.iter().any(|(bus, _, _)| bus == b));
        for (bus, uid, inode) in buses {
            // Older versions saved GNOME overrides. Check once per login.
            if self.restored.get(&bus) != Some(&inode) && as_user(&bus, uid, &["restore-pointer"]) == Some(0) {
                self.restored.insert(bus.clone(), inode);
            }
            if self.panels.get(&bus) == Some(&(inode, outputs.clone())) {
                continue;
            }
            // 0: seen to; 3: no Plasma in this session. Otherwise Plasma
            // is not up yet, and the next scan asks again.
            if matches!(as_user(&bus, uid, &["panels"]), Some(0 | 3)) {
                self.panels.insert(bus, (inode, outputs.clone()));
            }
        }
    }
}

/// How long the outputs hold still before Plasma's panels are looked at.
const SETTLE: Duration = Duration::from_secs(4);

/// The DRM connectors that are connected, as one string.
fn connected_outputs() -> String {
    let mut out: Vec<String> = read_dir("/sys/class/drm")
        .into_iter()
        .filter(|p| std::fs::read_to_string(p.join("status")).is_ok_and(|s| s.trim() == "connected"))
        .filter_map(|p| p.file_name()?.to_str().map(str::to_owned))
        .collect();
    out.sort();
    out.join(",")
}

pub fn set_timezone(tz: &str) {
    if !Prefs::plain_timezone(tz) || !Path::new(ZONEINFO).join(tz).is_file() {
        eprintln!("the host's time zone {tz:?} is not one this guest has");
        return;
    }
    let current = std::fs::read_link("/etc/localtime").ok();
    if current.is_some_and(|l| l.ends_with(tz)) {
        return;
    }
    let set = zbus::blocking::Connection::system().and_then(|bus| {
        bus.call_method(
            Some("org.freedesktop.timedate1"),
            "/org/freedesktop/timedate1",
            Some("org.freedesktop.timedate1"),
            "SetTimezone",
            &(tz, false),
        )
    });
    match set {
        Ok(_) => eprintln!("time zone set to {tz}"),
        Err(e) => eprintln!("setting the time zone to {tz}: {e}"),
    }
}

pub(crate) fn hyprland_instances(runtime: PathBuf) -> impl Iterator<Item = PathBuf> {
    read_dir(runtime.join("hypr")).into_iter()
        .map(|dir| dir.join(".socket.sock"))
        .filter(|sock| sock.exists())
}

/// Each user's session bus, `/run/user/UID/bus`, with the user and the
/// socket's inode.
fn session_buses() -> Vec<(PathBuf, u32, u64)> {
    read_dir("/run/user")
        .into_iter()
        .filter_map(|dir| {
            let uid = dir.file_name()?.to_str()?.parse().ok()?;
            let bus = dir.join("bus");
            let inode = std::fs::metadata(&bus).ok()?.ino();
            Some((bus, uid, inode))
        })
        .collect()
}

/// `underlay-agent ARGS` as the session's user, on its bus; its exit code.
fn as_user(bus: &Path, uid: u32, args: &[&str]) -> Option<i32> {
    let runtime = bus.parent()?;
    // SAFETY: getpwuid returns a pointer into static storage or null; only
    // the gid is read from it, before any other call could reuse it.
    let gid = unsafe {
        let pw = libc::getpwuid(uid);
        if pw.is_null() { uid } else { (*pw).pw_gid }
    };
    // A session that does not answer must not hold up the rest.
    let status = Command::new("timeout")
        .args(["5", "/usr/lib/underlay/underlay-agent"])
        .args(args)
        .env_clear()
        .env("PATH", "/usr/bin")
        .env("XDG_RUNTIME_DIR", runtime)
        .env("DBUS_SESSION_BUS_ADDRESS", format!("unix:path={}", bus.display()))
        .uid(uid)
        .gid(gid)
        .status();
    status.ok()?.code()
}

fn read_dir(dir: impl AsRef<Path>) -> Vec<PathBuf> {
    std::fs::read_dir(dir).map_or_else(|_| Vec::new(), |d| d.flatten().map(|e| e.path()).collect())
}

/// One request on a Hyprland socket, which answers and closes.
pub(crate) fn hyprland_request(sock: &Path, req: &str, timeout: Duration) -> Option<String> {
    let mut s = UnixStream::connect(sock).ok()?;
    s.set_read_timeout(Some(timeout)).ok()?;
    s.set_write_timeout(Some(timeout)).ok()?;
    s.write_all(req.as_bytes()).ok()?;
    let mut out = String::new();
    s.read_to_string(&mut out).ok()?;
    Some(out)
}
