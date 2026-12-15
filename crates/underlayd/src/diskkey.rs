//! Only an encrypted boot or its installer gets a disk-key port. Service
//! requests serially and retire the listener when the mapping opens.
//! Diagnostic CLI boots can instead provide explicit key files.
use crate::agent::Agent;
use anyhow::{Context, Result};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::mpsc::{Sender, channel};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;
use underlay_proto::Bridge;

/// How long the person has to answer the app.
const WAIT: Duration = Duration::from_secs(600);

#[derive(Default)]
struct State {
    waiting: HashMap<u32, Sender<Vec<String>>>,
    next: u32,
}

static STATE: OnceLock<Mutex<State>> = OnceLock::new();

fn state() -> &'static Mutex<State> {
    STATE.get_or_init(Mutex::default)
}

pub enum Keys {
    Create(String, Vec<u8>),
    Unlock(String),
    Files(Option<PathBuf>, Option<PathBuf>),
}

impl Keys {
    pub fn from_args(args: &crate::Args) -> Result<Option<Self>> {
        if let Some(volume) = &args.create_volume {
            let mut secret = Vec::new();
            std::io::stdin().take(1089).read_to_end(&mut secret)?;
            anyhow::ensure!(
                (72..=1088).contains(&secret.len()),
                "invalid disk key or passphrase length"
            );
            Ok(Some(Self::Create(volume.clone(), secret)))
        } else if let Some(volume) = &args.unlock_volume {
            Ok(Some(Self::Unlock(volume.clone())))
        } else if args.disk_key_file.is_some() || args.disk_pass_file.is_some() {
            Ok(Some(Self::Files(
                args.disk_key_file.clone(),
                args.disk_pass_file.clone(),
            )))
        } else {
            Ok(None)
        }
    }

    fn accepts(&self, verb: &str, volume: &str) -> bool {
        match self {
            Self::Create(expected, _) => verb == "encrypt" && expected == volume,
            Self::Unlock(expected) => matches!(verb, "unlock" | "opened") && expected == volume,
            Self::Files(..) => true,
        }
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn is_hex(s: &str) -> bool {
    !s.is_empty() && s.len() <= 4096 && s.len().is_multiple_of(2) && s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// A file's bytes as a key: all of them but one newline at the end, which
/// is how a passphrase typed into a file is meant.
fn file_key(path: &Option<PathBuf>) -> Option<String> {
    let mut bytes = std::fs::read(path.as_ref()?).ok()?;
    if bytes.last() == Some(&b'\n') {
        bytes.pop();
    }
    (!bytes.is_empty()).then(|| hex(&bytes))
}

// libkrun opens the Unix socket in this process on behalf of the
// guest. A different Mac process must not be able to claim its keys.
fn from_vmm(conn: &UnixStream) -> bool {
    let mut pid: libc::pid_t = 0;
    let mut len = size_of_val(&pid) as libc::socklen_t;
    // SAFETY: the connected fd stays live and len is the exact size of pid.
    let result = unsafe {
        libc::getsockopt(
            conn.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            (&raw mut pid).cast(),
            &mut len,
        )
    };
    result == 0 && len as usize == size_of_val(&pid) && pid as u32 == std::process::id()
}

pub fn listen(agent: &'static Agent, mut keys: Keys) -> Result<PathBuf> {
    let path = std::env::temp_dir().join(format!("underlay-{}-disk.sock", std::process::id()));
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path).with_context(|| format!("listening at {}", path.display()))?;
    let socket = path.clone();
    std::thread::Builder::new().name("disk-key".into()).spawn(move || {
        for conn in listener.incoming().flatten() {
            if from_vmm(&conn) && serve(conn, agent, &mut keys).is_some() {
                break;
            }
        }
        let _ = std::fs::remove_file(socket);
    })?;
    Ok(path)
}

/// The app's answer to a request.
pub fn answered(b: &Bridge) {
    let f = b.fields();
    if let Some(id) = f.first().and_then(|s| s.parse::<u32>().ok())
        && let Some(tx) = state().lock().unwrap().waiting.remove(&id)
    {
        let _ = tx.send(f[1..].iter().filter(|k| is_hex(k)).map(|k| k.to_string()).collect());
    }
}

fn serve(conn: UnixStream, agent: &'static Agent, source: &mut Keys) -> Option<()> {
    conn.set_read_timeout(Some(Duration::from_secs(5))).ok()?;
    let mut line = String::new();
    BufReader::new((&conn).take(128)).read_line(&mut line).ok()?;
    let words: Vec<&str> = line.split_whitespace().collect();
    let plain = |w: &str| !w.is_empty() && w.len() <= 40 && w.chars().all(|c| c.is_ascii_alphanumeric() || c == '-');
    let word = |i: usize| words.get(i).copied().filter(|w| plain(w));
    let (verb, volume) = (word(0)?, word(1)?);
    let extra = word(2).unwrap_or("");
    if !source.accepts(verb, volume) {
        return None;
    }
    let wants = match verb {
        "unlock" => 1,
        "encrypt" => 2,
        "opened" => 0,
        _ => return None,
    };
    let keys: Vec<String> = if wants == 0 {
        Vec::new()
    } else if let Keys::Create(_, secret) = source {
        let keys = vec![hex(&secret[..64]), hex(&secret[64..])];
        secret.fill(0);
        keys
    } else if let Keys::Files(key, pass) = source {
        match (verb, extra) {
            ("encrypt", _) => [file_key(key), file_key(pass)].into_iter().flatten().collect(),
            (_, "1") => file_key(key).or_else(|| file_key(pass)).into_iter().collect(),
            (_, "2") if key.is_some() => file_key(pass).into_iter().collect(),
            _ => Vec::new(),
        }
    } else {
        let (tx, rx) = channel();
        let id = {
            let mut s = state().lock().unwrap();
            s.next = s.next.wrapping_add(1).max(1);
            let id = s.next;
            s.waiting.insert(id, tx);
            id
        };
        agent.to_app_bridge(Bridge::new("disk", format!("{id}\0{verb}\0{volume}\0{extra}")));
        let keys = rx.recv_timeout(WAIT).unwrap_or_default();
        state().lock().unwrap().waiting.remove(&id);
        keys
    };
    let mut answer = String::new();
    if wants > 0 && keys.len() >= wants {
        answer.push_str("keys\n");
        for k in keys.iter().take(wants) {
            answer.push_str(k);
            answer.push('\n');
        }
        answer.push_str("end\n");
    } else {
        answer.push_str("none\n");
    }
    let _ = (&conn).write_all(answer.as_bytes());
    (verb != "unlock" || keys.is_empty()).then_some(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_requested_volume_and_operation() {
        let unlock = Keys::Unlock("a".into());
        assert!(unlock.accepts("unlock", "a"));
        assert!(!unlock.accepts("unlock", "b"));
        assert!(!unlock.accepts("encrypt", "a"));
        let create = Keys::Create("a".into(), vec![]);
        assert!(create.accepts("encrypt", "a"));
        assert!(!create.accepts("unlock", "a"));
        assert!(!create.accepts("encrypt", "b"));
    }
}
