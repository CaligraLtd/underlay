//! The control socket to the app: hello, input, display feedback, stop.

use crate::agent::Agent;
use crate::display::Displays;
use crate::input::Inputs;
use crate::pacing::Presents;
use anyhow::{Context, Result, bail};
use std::io::{Read, Write};
use std::os::fd::RawFd;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::mpsc;
use std::time::{Duration, Instant};
use underlay_proto::{Error, Frame, VERSION};

/// How long the guest gets to power off once asked, as long as the app
/// itself waits.
const STOP_GRACE: Duration = Duration::from_secs(15);

/// Give the agent first chance. Neither a blocked write nor a busy lock
/// should delay the virtual button or push back the hard stop deadline.
fn request_stop(shutdown: RawFd, timeout: Duration, ask: impl FnOnce() -> bool + Send + 'static) {
    let (sent, result) = mpsc::channel();
    let worker = std::thread::Builder::new().name("power-off".into()).spawn(move || {
        let _ = sent.send(ask());
    });
    if worker.is_ok() && result.recv_timeout(timeout) == Ok(true) {
        log::info!("control: asked the agent to power off");
        return;
    }
    let one = 1u64.to_ne_bytes();
    // SAFETY: libkrun provides a nonblocking shutdown fd for this VM.
    let written = unsafe { libc::write(shutdown, one.as_ptr().cast(), one.len()) };
    if written != one.len() as isize {
        log::warn!("control: pressing the power button failed: {}", std::io::Error::last_os_error());
    } else {
        log::info!("control: pressed the guest's power button");
    }
}

pub struct Control {
    stream: UnixStream,
}

impl Control {
    /// Connects to the app and exchanges hellos.
    pub fn connect(path: &Path) -> Result<Control> {
        let mut stream = UnixStream::connect(path).with_context(|| format!("connecting to {}", path.display()))?;
        let mut out = Vec::new();
        Frame::Hello {
            version: VERSION,
            pid: std::process::id(),
        }
        .encode(&mut out);
        stream.write_all(&out)?;
        Ok(Control { stream })
    }

    /// A second handle on the socket, for writing to the app from
    /// elsewhere (the agent's thread).
    pub fn writer(&self) -> Result<UnixStream> {
        Ok(self.stream.try_clone()?)
    }

    /// Serves the socket on a thread of its own until the app goes away.
    /// Input goes to `inputs`; a stop request, or the app closing the
    /// socket, powers the guest off: through its agent if it has one, else
    /// by pressing its power button (writing to `shutdown`). The process
    /// exits if the guest has not within `STOP_GRACE`.
    pub fn serve(
        mut self,
        inputs: &'static Inputs,
        displays: &'static Displays,
        presents: Option<&'static Presents>,
        agent: &'static Agent,
        shutdown: RawFd,
    ) {
        std::thread::Builder::new()
            .name("control".into())
            .spawn(move || {
                match self.run(inputs, displays, presents, agent) {
                    Ok(()) => log::info!("control: app asked to stop"),
                    Err(e) => log::warn!("control: {e:#}; stopping the guest"),
                }
                let deadline = Instant::now() + STOP_GRACE;
                request_stop(shutdown, Duration::from_secs(1), move || agent.power_off());
                // The app may already be gone. A stuck VM must still
                // release its disk at the end of the original grace period.
                std::thread::sleep(deadline.saturating_duration_since(Instant::now()));
                log::error!("control: the guest did not power off; exiting");
                std::process::exit(1);
            })
            .expect("spawning the control thread");
    }

    fn run(
        &mut self,
        inputs: &'static Inputs,
        displays: &'static Displays,
        presents: Option<&'static Presents>,
        agent: &'static Agent,
    ) -> Result<()> {
        let mut buf = Vec::with_capacity(64 * 1024);
        let mut chunk = [0u8; 16 * 1024];
        let mut hello = false;
        loop {
            let n = self.stream.read(&mut chunk)?;
            if n == 0 {
                bail!("the app closed the control socket");
            }
            buf.extend_from_slice(&chunk[..n]);
            let mut at = 0;
            loop {
                let (frame, len) = match Frame::decode(&buf[at..]) {
                    Ok(f) => f,
                    Err(Error::Short) => break,
                    Err(e) => bail!("bad frame from the app: {e}"),
                };
                at += len;
                match frame {
                    Frame::Hello { version, pid } => {
                        if version != VERSION {
                            bail!("the app speaks protocol {version}, this is {VERSION}");
                        }
                        log::info!("control: app {pid} connected");
                        hello = true;
                    }
                    _ if !hello => bail!("the app sent {:?} before hello", frame.kind()),
                    Frame::Input { device, events } => match inputs.get(device) {
                        Some(d) => d.push(&events),
                        None => log::warn!("control: input for {device:?}, which does not exist"),
                    },
                    Frame::Shown {
                        scanout,
                        generation,
                        period_ns,
                        seq,
                        host_time_ns,
                        ..
                    } => {
                        log::trace!("scanout {scanout}: frame {seq} shown at {host_time_ns}");
                        if let Some(p) = presents {
                            p.shown(scanout, generation, seq, host_time_ns, period_ns);
                        }
                    }
                    Frame::Displays(states) => {
                        if let Some(p) = presents {
                            for state in &states {
                                p.output_changed(state.scanout, state.enabled);
                            }
                        }
                        displays.update(&states);
                    }
                    Frame::Wake => agent.set_time(),
                    Frame::Notch(n) => agent.notch(n),
                    Frame::Power(p) => agent.power(p),
                    Frame::Clip(c) => agent.clip(c),
                    Frame::Prefs(p) => agent.prefs(p),
                    Frame::Account(a) => agent.account(a),
                    Frame::Sleep => agent.sleep(),
                    // The disk's keys are the daemon's to pass on, to
                    // an initramfs that has no agent yet.
                    Frame::Bridge(b) if b.topic == "disk-keys" => crate::diskkey::answered(&b),
                    // Only the daemon can opt this boot into localhost relays.
                    Frame::Bridge(b) if b.topic == "forward-v1" => {}
                    Frame::Bridge(b) if b.topic == crate::shares::live::APP => crate::shares::live::request(agent, b),
                    Frame::Bridge(b) if b.topic == crate::shares::OWNER_TOPIC => {
                        crate::shares::update_owner(&b);
                    }
                    Frame::Bridge(b) if b.topic.starts_with("share-live") || b.topic.starts_with("share-agent") => {}
                    Frame::Bridge(b) => agent.bridge(b),
                    Frame::Suspended | Frame::Stats(_) => log::warn!("control: the app sent a frame that is ours to send"),
                    Frame::Stop => return Ok(()),
                }
            }
            buf.drain(..at);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::AsRawFd;

    #[test]
    fn stalled_agent_cannot_block_the_power_button() {
        let (button, mut peer) = UnixStream::pair().unwrap();
        let (_release, stalled) = mpsc::channel::<()>();
        let start = Instant::now();
        request_stop(button.as_raw_fd(), Duration::from_millis(20), move || {
            let _ = stalled.recv_timeout(Duration::from_secs(2));
            true
        });
        assert!(start.elapsed() < Duration::from_secs(1));
        let mut bytes = [0; 8];
        peer.set_nonblocking(true).unwrap();
        peer.read_exact(&mut bytes).unwrap();
        assert_eq!(u64::from_ne_bytes(bytes), 1);
    }

    #[test]
    fn successful_agent_request_does_not_press_the_button() {
        let (button, mut peer) = UnixStream::pair().unwrap();
        request_stop(button.as_raw_fd(), Duration::from_secs(1), || true);
        drop(button);
        let mut bytes = Vec::new();
        peer.read_to_end(&mut bytes).unwrap();
        assert!(bytes.is_empty());
    }
}
