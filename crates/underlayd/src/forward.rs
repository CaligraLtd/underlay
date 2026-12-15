//! The Mac's localhost, forwarded to what listens in the guest: the agent
//! says which ports (see `underlay_proto::agent::Ports`), and gvproxy,
//! which is the guest's network, is asked over its API socket to listen on
//! `127.0.0.1` for each and pass connections on. Only this Mac reaches
//! them; nothing listens on its other addresses.

use anyhow::{Context, Result, bail};
use std::collections::{BTreeMap, BTreeSet};
use std::io::{Read, Write};
use std::net::Ipv4Addr;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;
use underlay_proto::agent::Ports;

// Keep HTTP work off the agent and display control threads. Only the
// latest guest snapshot matters, even if the proxy is slow to answer.
pub struct Forward {
    desired: Arc<Mutex<Desired>>,
    wake: mpsc::SyncSender<()>,
}

#[derive(Default)]
struct Desired {
    ports: Option<Ports>,
    restarted: bool,
}

impl Forward {
    pub fn new(api: PathBuf) -> Forward {
        let desired = Arc::new(Mutex::new(Desired::default()));
        let latest = desired.clone();
        let (wake, rx) = mpsc::sync_channel(1);
        std::thread::Builder::new()
            .name("forward".into())
            .spawn(move || {
                let mut proxy = Proxy {
                    api,
                    exposed: BTreeMap::new(),
                    refused: BTreeSet::new(),
                };
                while rx.recv().is_ok() {
                    let ports = {
                        let mut state = latest.lock().unwrap();
                        if std::mem::take(&mut state.restarted) {
                            proxy.exposed.clear();
                            proxy.refused.clear();
                        }
                        state.ports.clone()
                    };
                    if let Some(ports) = ports {
                        proxy.apply(&ports);
                    }
                }
            })
            .expect("starting forwarding worker");
        Forward { desired, wake }
    }

    pub fn update(&self, p: &Ports) {
        self.desired.lock().unwrap().ports = Some(p.clone());
        let _ = self.wake.try_send(());
    }

    pub fn restarted(&self) {
        self.desired.lock().unwrap().restarted = true;
        let _ = self.wake.try_send(());
    }
}

struct Proxy {
    api: PathBuf,
    exposed: BTreeMap<u16, (Ipv4Addr, u16)>,
    refused: BTreeSet<u16>,
}

impl Proxy {
    fn apply(&mut self, p: &Ports) {
        let addr = Ipv4Addr::from(p.addr);
        // The guest says where to; only to itself, on gvproxy's network,
        // and only ports a program without privileges could have.
        let ok = addr.octets()[..3] == [192, 168, 127];
        let wanted: BTreeMap<u16, (Ipv4Addr, u16)> = p
            .ports
            .iter()
            .filter(|&&(port, target)| ok && port >= 1024 && target >= 1024)
            .map(|&(port, target)| (port, (addr, target)))
            .collect();
        self.refused.retain(|port| wanted.contains_key(port));
        let gone: Vec<u16> = self
            .exposed
            .iter()
            .filter(|(port, to)| wanted.get(port) != Some(to))
            .map(|(&port, _)| port)
            .collect();
        for port in gone {
            self.exposed.remove(&port);
            match self.post("unexpose", &format!(r#"{{"local":"127.0.0.1:{port}"}}"#)) {
                Ok(()) => log::info!("forward: localhost:{port} closed"),
                Err(e) => log::warn!("forward: closing localhost:{port}: {e:#}"),
            }
        }
        for (&port, &(addr, target)) in &wanted {
            if self.exposed.contains_key(&port) || self.refused.contains(&port) {
                continue;
            }
            let body = format!(r#"{{"local":"127.0.0.1:{port}","remote":"{addr}:{target}"}}"#);
            match self.post("expose", &body) {
                Ok(()) => {
                    log::info!("forward: localhost:{port} goes to the guest");
                    self.exposed.insert(port, (addr, target));
                }
                Err(e) => {
                    log::warn!("forward: localhost:{port} is not forwarded: {e:#}");
                    self.refused.insert(port);
                }
            }
        }
    }

    fn post(&self, what: &str, body: &str) -> Result<()> {
        let mut s = UnixStream::connect(&self.api).with_context(|| format!("connecting to {}", self.api.display()))?;
        s.set_read_timeout(Some(Duration::from_secs(5)))?;
        s.set_write_timeout(Some(Duration::from_secs(5)))?;
        write!(
            s,
            "POST /services/forwarder/{what} HTTP/1.1\r\nHost: gvproxy\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        )?;
        let mut answer = String::new();
        // The status line is what matters; a reset after it is not an error.
        let _ = s.read_to_string(&mut answer);
        let status = answer.lines().next().unwrap_or("");
        if status.split(' ').nth(1) == Some("200") {
            return Ok(());
        }
        let said = answer.rsplit("\r\n\r\n").next().unwrap_or("").trim();
        bail!("{}", if said.is_empty() { status } else { said })
    }
}
