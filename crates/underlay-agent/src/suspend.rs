//! Sleep. The guest has no sleep of its own: when the Mac sleeps its vCPUs
//! stop, and they run again when it wakes. But a desktop expects the steps
//! around a suspend: logind tells lockers and idle daemons to prepare, the
//! machine sleeps, and on resume they ask for the password. So suspending
//! stays logind's, and only the sleep itself is replaced: underlay-guest
//! makes `systemd-suspend.service` run `underlay-agent suspend`, which asks
//! this agent, over a socket in /run, to tell the host the guest is
//! suspended. The helper waits for an explicit resume or loss of the
//! agent connection. A desktop suspend need not involve Mac sleep.

use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::process::Command;
use std::sync::{Arc, Mutex};
use underlay_proto::agent::Msg;

const SOCKET: &str = "/run/underlay/suspend.sock";

#[derive(Default)]
struct Inner {
    host: Option<File>,
    /// `underlay-agent suspend` processes waiting for resume.
    waiting: Vec<UnixStream>,
}

#[derive(Clone, Default)]
pub struct Suspend(Arc<Mutex<Inner>>);

impl Suspend {
    pub fn start(&self) {
        let _ = std::fs::create_dir_all("/run/underlay");
        let _ = std::fs::remove_file(SOCKET);
        let listener = match UnixListener::bind(SOCKET) {
            Ok(l) => l,
            Err(e) => return eprintln!("listening on {SOCKET}: {e}"),
        };
        let _ = std::fs::set_permissions(SOCKET, std::fs::Permissions::from_mode(0o600));
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("suspend".into()).spawn(move || {
            for s in listener.incoming().flatten() {
                me.suspended(s);
            }
        });
        if let Err(e) = spawned {
            eprintln!("starting the suspend thread: {e}");
        }
    }

    pub fn set_host(&self, host: Option<File>) {
        let mut inner = self.0.lock().unwrap();
        inner.host = host;
        if inner.host.is_none() {
            // Nobody is left to say the Mac woke.
            inner.waiting.clear();
        }
    }

    /// systemd reached the sleep itself: tell the host, and keep the
    /// caller waiting. Without a host it returns at once.
    fn suspended(&self, caller: UnixStream) {
        let mut inner = self.0.lock().unwrap();
        if tell(&mut inner.host) {
            eprintln!("suspended; waiting for resume");
            inner.waiting.push(caller);
        } else {
            eprintln!("no host to sleep; the suspend ends at once");
        }
    }

    /// The Mac woke (the host set the clock): suspends end.
    pub fn woke(&self) {
        let mut inner = self.0.lock().unwrap();
        if !inner.waiting.is_empty() {
            eprintln!("resuming");
            inner.waiting.clear();
        }
    }

    /// The Mac is about to sleep: suspend as the desktop sees it. If
    /// logind will not (an inhibitor, sleep turned off), the Mac is not
    /// kept waiting.
    pub fn mac_sleeping(&self) {
        let me = self.clone();
        let _ = std::thread::Builder::new().name("mac-sleeping".into()).spawn(move || {
            let asked = Command::new("systemctl").args(["suspend", "--no-block"]).status();
            if !asked.is_ok_and(|s| s.success()) {
                eprintln!("the Mac is sleeping and systemd would not suspend; letting it go");
                tell(&mut me.0.lock().unwrap().host);
            }
        });
    }
}

fn tell(host: &mut Option<File>) -> bool {
    let mut out = Vec::new();
    Msg::Suspended.encode(&mut out);
    match host.as_mut().map(|h| h.write_all(&out)) {
        Some(Ok(())) => true,
        Some(Err(e)) => {
            eprintln!("telling the host of the suspend: {e}");
            *host = None;
            false
        }
        None => false,
    }
}

/// The agent closes its end on resume, host disconnect or agent exit.
/// A timeout here would silently resume the desktop behind a paused UI.
pub fn main() {
    let Ok(mut s) = UnixStream::connect(SOCKET) else {
        eprintln!("no agent to suspend; continuing");
        return;
    };
    let _ = s.read_exact(&mut [0u8; 1]);
}
