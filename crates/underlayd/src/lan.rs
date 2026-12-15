//! Optional socket_vmnet connection. The external service chooses the
//! physical interface. Keep stream framing off the virtio worker and
//! leave checksum and segmentation to Linux for a plain Ethernet link.
use crate::krun;
use anyhow::{Context, Result};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::fd::IntoRawFd;
use std::os::unix::net::{UnixDatagram, UnixStream};
use std::path::Path;
use std::sync::Mutex;
use std::time::Duration;

static WAITING: Mutex<Option<(UnixDatagram, UnixStream)>> = Mutex::new(None);
const MAX: usize = 16384;

pub fn attach(ctx: u32, socket: &Path, disk: &Path) -> Result<()> {
    let stream = UnixStream::connect(socket).with_context(|| format!("connecting to {}", socket.display()))?;
    let (device, peer) = UnixDatagram::pair()?;
    // Locally administered unicast address. Distinct from gvproxy's fixed MAC.
    let mut hash = DefaultHasher::new();
    disk.hash(&mut hash);
    let mut mac = [0x02; 6];
    mac[1..].copy_from_slice(&hash.finish().to_be_bytes()[3..]);
    // SAFETY: libkrun takes ownership of the device fd and copies the MAC.
    let rc =
        unsafe { krun::krun_add_net_unixgram(ctx, std::ptr::null(), device.into_raw_fd(), mac.as_mut_ptr(), 0, 0) };
    krun::check("krun_add_net_unixgram", rc)?;
    *WAITING.lock().unwrap() = Some((peer, stream));
    Ok(())
}

// Older agents create relays for localhost listeners unconditionally.
// Keep this NIC offline until the guest speaks the opt-in protocol.
pub fn activate(version: u32) {
    let mut waiting = WAITING.lock().unwrap();
    if version < 10 {
        if waiting.is_some() {
            log::warn!("bridged network offline until the Linux agent is updated");
        }
        return;
    }
    if let Some((peer, stream)) = waiting.take()
        && let Err(e) = start(peer, stream)
    {
        log::error!("starting bridged network: {e}");
    }
}

fn start(peer: UnixDatagram, stream: UnixStream) -> io::Result<()> {
    let rx = peer.try_clone()?;
    let mut input = stream.try_clone()?;
    let mut output = stream;
    output.set_write_timeout(Some(Duration::from_secs(5)))?;
    std::thread::Builder::new().name("lan-out".into()).spawn(move || {
        let mut buf = [0u8; MAX + 5];
        while let Ok(n) = peer.recv(&mut buf[4..]) {
            if n == 0 {
                break;
            }
            if !(14..=MAX).contains(&n) {
                continue;
            }
            buf[..4].copy_from_slice(&(n as u32).to_be_bytes());
            if output.write_all(&buf[..4 + n]).is_err() {
                break;
            }
        }
        let _ = output.shutdown(Shutdown::Both);
    })?;
    std::thread::Builder::new().name("lan-in".into()).spawn(move || {
        let mut buf = [0u8; MAX];
        let mut len = [0; 4];
        while input.read_exact(&mut len).is_ok() {
            let n = u32::from_be_bytes(len) as usize;
            if !(14..=MAX).contains(&n) || input.read_exact(&mut buf[..n]).is_err() || rx.send(&buf[..n]).is_err() {
                break;
            }
        }
        log::warn!("bridge disconnected");
        let _ = rx.shutdown(Shutdown::Both);
        let _ = input.shutdown(Shutdown::Both);
    })?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stream_framing() {
        let (device, peer) = UnixDatagram::pair().unwrap();
        let (mut helper, stream) = UnixStream::pair().unwrap();
        helper.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        device.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        start(peer, stream).unwrap();
        let data = [42; 256];
        device.send(&data).unwrap();
        let mut encoded = [0; 260];
        helper.read_exact(&mut encoded).unwrap();
        assert_eq!(&encoded[..4], &256u32.to_be_bytes());
        assert_eq!(&encoded[4..], &data);
        for chunk in encoded.chunks(7) {
            helper.write_all(chunk).unwrap();
        }
        let mut received = [0; 256];
        assert_eq!(device.recv(&mut received).unwrap(), received.len());
        assert_eq!(received, data);
        helper.write_all(&u32::MAX.to_be_bytes()).unwrap();
        assert_eq!(helper.read(&mut received).unwrap(), 0);
    }
}
