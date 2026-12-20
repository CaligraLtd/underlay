//! The Mac's settings the guest follows (see `underlay_proto::Prefs`).
//!
//! The time zone is the system's, set through systemd-timedated as
//! `timedatectl set-timezone` would, so desktops hear of the change.
//!
//! Scrolling belongs to each compositor, which sets libinput's natural
//! scrolling from its own configuration. Every two seconds the agent looks
//! at the compositors running and sets theirs to the Mac's, trackpads and
//! mice alike: Hyprland through its socket (checked each time, so a
//! configuration reload does not undo it), sway through its IPC once per
//! instance, KWin and GNOME through the session bus, as the session's user
//! (`underlay-agent scroll`), once per session bus. Others keep their own
//! setting.
//!
//! Plasma keeps a panel on the screen it was made on and hides it while
//! that screen is away, which here is whenever a display goes to macOS:
//! a desktop could be left with no panel at all. When the outputs change,
//! and at a new login, Plasma is asked (`underlay-agent panels`) to put
//! its panels on the first screen if none is on a screen there is.
//!
//! The same way, and whatever the Mac's settings, the mouse (Underlay
//! Mouse) gets libinput's flat profile: its motion comes already sped up
//! as macOS does it, and speeding it up again made it run away. The
//! trackpad, passed through raw, keeps the desktop's own.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use underlay_proto::Prefs;

const SCAN: Duration = Duration::from_secs(2);
const ZONEINFO: &str = "/usr/share/zoneinfo";
/// Between tries at a session bus with no desktop we know, which may yet
/// start one.
const ASK_AGAIN: Duration = Duration::from_secs(10);

#[derive(Default)]
struct Inner {
    prefs: Option<Prefs>,
    /// sway sockets already told, with what.
    sway: HashMap<PathBuf, Option<bool>>,
    /// Hyprland sockets whose mouse is flat already.
    hyprland: Vec<PathBuf>,
    /// Session buses already told, with what, by the socket's inode (a new
    /// login makes a new one); or when one with no desktop we know was
    /// last asked.
    buses: HashMap<PathBuf, (u64, Option<bool>)>,
    asked: HashMap<PathBuf, Instant>,
    /// The connected outputs, and since when they are these.
    outputs: Option<(String, Instant)>,
    /// Session buses whose panels were seen to with the outputs as they
    /// were then, by the socket's inode.
    panels: HashMap<PathBuf, (u64, String)>,
}

#[derive(Clone, Default)]
pub struct Follow(Arc<Mutex<Inner>>);

impl Follow {
    pub fn start(&self) {
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("prefs".into()).spawn(move || {
            loop {
                me.scroll();
                std::thread::sleep(SCAN);
            }
        });
        if let Err(e) = spawned {
            eprintln!("starting the prefs thread: {e}");
        }
    }

    pub fn update(&self, p: Prefs) {
        if let Some(tz) = &p.timezone {
            set_timezone(tz);
        }
        self.0.lock().unwrap().prefs = Some(p);
        self.scroll();
    }

    fn scroll(&self) {
        let mut inner = self.0.lock().unwrap();
        let natural = inner.prefs.as_ref().and_then(|p| p.natural_scroll);
        let hyprland = hyprland_sockets();
        inner.hyprland.retain(|s| hyprland.contains(s));
        for sock in hyprland {
            if let Some(natural) = natural {
                hyprland_scroll(&sock, natural);
            }
            if !inner.hyprland.contains(&sock) && hyprland_flat_mouse(&sock) {
                inner.hyprland.push(sock);
            }
        }
        let sway = sway_sockets();
        inner.sway.retain(|s, _| sway.contains(s));
        for sock in sway {
            if inner.sway.get(&sock) != Some(&natural) && sway_scroll(&sock, natural) {
                inner.sway.insert(sock, natural);
            }
        }
        for (bus, uid, inode) in session_buses() {
            if inner.buses.get(&bus) == Some(&(inode, natural))
                || inner.asked.get(&bus).is_some_and(|t| t.elapsed() < ASK_AGAIN)
            {
                continue;
            }
            if bus_scroll(&bus, uid, natural) {
                inner.buses.insert(bus, (inode, natural));
            } else {
                inner.asked.insert(bus, Instant::now());
            }
        }
        self.panels(&mut inner);
    }

    /// Once the outputs have held still for a moment: Plasma moves its
    /// screens about as they come and go.
    fn panels(&self, inner: &mut Inner) {
        let now = connected_outputs();
        if inner.outputs.as_ref().map(|o| &o.0) != Some(&now) {
            inner.outputs = Some((now, Instant::now()));
            return;
        }
        let Some((outputs, since)) = inner.outputs.clone() else { return };
        if since.elapsed() < SETTLE {
            return;
        }
        let buses = session_buses();
        inner.panels.retain(|b, _| buses.iter().any(|(bus, _, _)| bus == b));
        for (bus, uid, inode) in buses {
            if inner.panels.get(&bus) == Some(&(inode, outputs.clone())) {
                continue;
            }
            // 0: seen to; 3: no Plasma in this session. Otherwise Plasma
            // is not up yet, and the next scan asks again.
            if matches!(as_user(&bus, uid, &["panels"]), Some(0 | 3)) {
                inner.panels.insert(bus, (inode, outputs.clone()));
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

fn set_timezone(tz: &str) {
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

/// Each running Hyprland's request socket, `/run/user/UID/hypr/SIG/`.
fn hyprland_sockets() -> Vec<PathBuf> {
    read_dir("/run/user").into_iter().flat_map(hyprland_instances).collect()
}

pub(crate) fn hyprland_instances(runtime: PathBuf) -> impl Iterator<Item = PathBuf> {
    read_dir(runtime.join("hypr")).into_iter()
        .map(|dir| dir.join(".socket.sock"))
        .filter(|sock| sock.exists())
}

/// Each running sway's IPC socket, `/run/user/UID/sway-ipc.UID.PID.sock`.
fn sway_sockets() -> Vec<PathBuf> {
    read_dir("/run/user")
        .into_iter()
        .flat_map(read_dir)
        .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with("sway-ipc.")))
        .collect()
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

/// KWin and GNOME, told as the session's user; false when the session has
/// neither (yet), or could not be asked.
fn bus_scroll(bus: &Path, uid: u32, natural: Option<bool>) -> bool {
    let natural = match natural {
        Some(true) => "true",
        Some(false) => "false",
        None => "keep",
    };
    let told = as_user(bus, uid, &["scroll", natural]) == Some(0);
    if told {
        eprintln!("natural scrolling {natural}, mouse flat, in the desktop at {}", bus.display());
    }
    told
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
fn hyprland(sock: &Path, req: &str) -> Option<String> {
    hyprland_request(sock, req, Duration::from_secs(1))
}

pub(crate) fn hyprland_request(sock: &Path, req: &str, timeout: Duration) -> Option<String> {
    let mut s = UnixStream::connect(sock).ok()?;
    s.set_read_timeout(Some(timeout)).ok()?;
    s.set_write_timeout(Some(timeout)).ok()?;
    s.write_all(req.as_bytes()).ok()?;
    let mut out = String::new();
    s.read_to_string(&mut out).ok()?;
    Some(out)
}

fn hyprland_scroll(sock: &Path, natural: bool) {
    // "bool: true" from Lua configuration, "int: 1" from the older.
    let want = [format!("bool: {natural}"), format!("int: {}", natural as u8)];
    let options = ["input:touchpad:natural_scroll", "input:natural_scroll"];
    let set = |o: &str| {
        hyprland(sock, &format!("getoption {o}")).is_some_and(|r| r.lines().next().is_some_and(|l| want.iter().any(|w| w == l)))
    };
    if options.iter().all(|o| set(o)) {
        return;
    }
    // Lua configuration (0.55 and later) takes eval; the older keyword.
    let lua = format!("eval hl.config({{ input = {{ natural_scroll = {natural}, touchpad = {{ natural_scroll = {natural} }} }} }})");
    if hyprland(sock, &lua).as_deref() != Some("ok") {
        for o in options {
            hyprland(sock, &format!("keyword {o} {natural}"));
        }
    }
    eprintln!("natural scrolling {natural} in Hyprland at {}", sock.display());
}

/// Hyprland's name for Underlay Mouse: lower case, spaces as dashes.
const HYPRLAND_MOUSE: &str = "underlay-mouse";

/// Once per Hyprland: a configuration reload sets the mouse back.
fn hyprland_flat_mouse(sock: &Path) -> bool {
    let lua = format!("eval hl.device({{ name = \"{HYPRLAND_MOUSE}\", accel_profile = \"flat\" }})");
    let told = hyprland(sock, &lua).as_deref() == Some("ok")
        || hyprland(sock, &format!("keyword device[{HYPRLAND_MOUSE}]:accel_profile flat")).as_deref() == Some("ok");
    if told {
        eprintln!("mouse flat in Hyprland at {}", sock.display());
    }
    told
}

/// sway's IPC: "i3-ipc", u32 length, u32 type, payload; RUN_COMMAND is 0.
fn sway_scroll(sock: &Path, natural: Option<bool>) -> bool {
    let mut cmd = "input type:pointer accel_profile flat".to_owned();
    if let Some(natural) = natural {
        let state = if natural { "enabled" } else { "disabled" };
        cmd += &format!("; input type:touchpad natural_scroll {state}; input type:pointer natural_scroll {state}");
    }
    let mut msg = b"i3-ipc".to_vec();
    msg.extend_from_slice(&(cmd.len() as u32).to_ne_bytes());
    msg.extend_from_slice(&0u32.to_ne_bytes());
    msg.extend_from_slice(cmd.as_bytes());
    let told = UnixStream::connect(sock).and_then(|mut s| {
        s.set_read_timeout(Some(Duration::from_secs(1)))?;
        s.write_all(&msg)?;
        let mut header = [0; 14];
        s.read_exact(&mut header)
    });
    match told {
        Ok(()) => {
            eprintln!("natural scrolling {natural:?}, mouse flat, in sway at {}", sock.display());
            true
        }
        Err(_) => false,
    }
}
