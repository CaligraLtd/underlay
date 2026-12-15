//! The clipboard of the active local login. The agent runs as root,
//! outside any session, and starts helpers as the compositor's owner.
//! Check logind again on each transfer, even between discovery scans.

mod login;
pub(crate) use login::Login;

use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use underlay_proto::agent::Msg;
use underlay_proto::{Clip, Error};

const SCAN: Duration = Duration::from_secs(2);
/// Between starts of a helper for the same socket, if it keeps exiting.
const RESTART: Duration = Duration::from_secs(10);

struct Helper {
    child: Child,
    stdin: ChildStdin,
}

impl Drop for Helper {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[derive(Default)]
struct Inner {
    login: Option<Login>,
    helpers: HashMap<PathBuf, Helper>,
    started: HashMap<PathBuf, Instant>,
    /// The Mac's latest copy, in its chunks, for helpers that start later.
    mac: Vec<Clip>,
    /// The host, while connected, for the sessions' copies.
    host: Option<File>,
}

impl Inner {
    fn refresh(&mut self) -> Option<&Login> {
        let login = Login::current();
        if self.login != login {
            self.helpers.clear();
            self.started.clear();
            self.mac.clear();
            self.login = login;
        }
        self.login.as_ref()
    }
}

#[derive(Clone, Default)]
pub struct Sessions(Arc<Mutex<Inner>>);

impl Sessions {
    pub fn start(&self) {
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("sessions".into()).spawn(move || {
            loop {
                me.scan();
                std::thread::sleep(SCAN);
            }
        });
        if let Err(e) = spawned {
            eprintln!("starting the sessions thread: {e}");
        }
    }

    pub fn set_host(&self, host: Option<File>) {
        let mut inner = self.0.lock().unwrap();
        inner.mac.clear();
        inner.host = host;
    }

    /// Cache chunks only within the login that received the first chunk.
    pub fn mac_copied(&self, c: Clip) {
        let mut inner = self.0.lock().unwrap();
        if inner.refresh().is_none() {
            return;
        }
        if c.offset == 0 {
            inner.mac.clear();
        } else if inner.mac.last().is_none_or(|last| last.serial != c.serial) {
            return;
        }
        inner.mac.push(c.clone());
        let mut out = Vec::new();
        Msg::Clip(c).encode(&mut out);
        inner.helpers.retain(|path, h| match h.stdin.write_all(&out) {
            Ok(()) => true,
            Err(e) => {
                eprintln!("clipboard of {}: {e}", path.display());
                false
            }
        });
    }

    fn scan(&self) {
        let mut inner = self.0.lock().unwrap();
        let Some(login) = inner.refresh() else { return };
        let uid = login.uid;
        let sockets = login.sockets();
        inner.started.retain(|p, _| sockets.contains(p));
        inner
            .helpers
            .retain(|path, h| sockets.contains(path) && matches!(h.child.try_wait(), Ok(None)));
        for path in sockets {
            if inner.helpers.contains_key(&path) || inner.started.get(&path).is_some_and(|t| t.elapsed() < RESTART) {
                continue;
            }
            inner.started.insert(path.clone(), Instant::now());
            match self.spawn(&path, uid) {
                Ok(mut h) => {
                    let mut out = Vec::new();
                    for c in &inner.mac {
                        Msg::Clip(c.clone()).encode(&mut out);
                    }
                    if h.stdin.write_all(&out).is_ok() {
                        eprintln!("sharing the clipboard of {}", path.display());
                        inner.helpers.insert(path, h);
                    }
                }
                Err(e) => eprintln!("clipboard of {}: {e}", path.display()),
            }
        }
    }

    fn spawn(&self, socket: &std::path::Path, uid: u32) -> std::io::Result<Helper> {
        let runtime = socket.parent().unwrap_or(socket);
        // SAFETY: getpwuid returns a pointer into static storage or null;
        // only gid is read from it, before any other call could reuse it.
        let gid = unsafe {
            let pw = libc::getpwuid(uid);
            if pw.is_null() { uid } else { (*pw).pw_gid }
        };
        let mut child = Command::new("/proc/self/exe")
            .arg("clipboard")
            .env_clear()
            .env("PATH", "/usr/bin")
            .env("XDG_RUNTIME_DIR", runtime)
            .env("WAYLAND_DISPLAY", socket.file_name().unwrap_or_default())
            .uid(uid)
            .gid(gid)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        let stdin = child.stdin.take().expect("piped");
        let mut stdout = child.stdout.take().expect("piped");
        let me = self.clone();
        let pid = child.id();
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let mut chunk = [0u8; 64 * 1024];
            while let Ok(n) = stdout.read(&mut chunk) {
                if n == 0 {
                    break;
                }
                buf.extend_from_slice(&chunk[..n]);
                loop {
                    match Msg::decode(&buf) {
                        Ok((m, len)) => {
                            buf.drain(..len);
                            if let Msg::Clip(c) = m {
                                me.send_to_host(pid, c);
                            }
                        }
                        Err(Error::Short) => break,
                        Err(e) => {
                            eprintln!("clipboard helper: {e}");
                            return;
                        }
                    }
                }
            }
        });
        Ok(Helper { child, stdin })
    }

    fn send_to_host(&self, pid: u32, c: Clip) {
        let mut out = Vec::new();
        Msg::Clip(c).encode(&mut out);
        let mut inner = self.0.lock().unwrap();
        if inner.refresh().is_none() || !inner.helpers.values().any(|h| h.child.id() == pid) {
            return;
        }
        if let Some(Err(e)) = inner.host.as_mut().map(|h| h.write_all(&out)) {
            eprintln!("sending the clipboard to the host: {e}");
            inner.host = None;
        }
    }
}

impl Login {
    pub fn sockets(&self) -> Vec<PathBuf> {
        let Ok(listeners) = std::fs::read("/proc/net/unix") else {
            return vec![];
        };
        let listeners = String::from_utf8_lossy(&listeners);
        wayland_sockets()
            .into_iter()
            .filter(|(path, uid)| self.owns(path, *uid, &listeners))
            .map(|(path, _)| path)
            .collect()
    }
}

/// `/run/user/UID/wayland-N` sockets, with their owners.
pub(crate) fn wayland_sockets() -> Vec<(PathBuf, u32)> {
    let mut found = Vec::new();
    let Ok(users) = std::fs::read_dir("/run/user") else {
        return found;
    };
    for user in users.flatten() {
        let Ok(entries) = std::fs::read_dir(user.path()) else {
            continue;
        };
        for e in entries.flatten() {
            let name = e.file_name();
            let name = name.to_string_lossy();
            if !name.starts_with("wayland-") || name.ends_with(".lock") {
                continue;
            }
            if let Ok(m) = e.metadata()
                && m.file_type().is_socket()
                && m.uid() != 0
            {
                found.push((e.path(), m.uid()));
            }
        }
    }
    found
}
