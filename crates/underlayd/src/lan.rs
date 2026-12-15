//! Optional socket_vmnet connection. The external service chooses the
//! physical interface. Keep stream framing off the virtio worker and
//! leave checksum and segmentation to Linux for a plain Ethernet link.
use crate::krun;
use anyhow::{Context, Result};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::fd::{AsRawFd, IntoRawFd};
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::os::unix::net::{UnixDatagram, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

static WAITING: Mutex<Option<Bridge>> = Mutex::new(None);
static ENABLED: AtomicBool = AtomicBool::new(false);
const MAX: usize = 16384;
const RETRY: Duration = Duration::from_millis(100);
const MAX_RETRY: Duration = Duration::from_secs(5);

struct Bridge {
    peer: UnixDatagram,
    stream: UnixStream,
    endpoint: Endpoint,
}

/// A replacement socket may have a new inode. Keep the chosen path and
/// original identities, and never rediscover a different interface.
struct Endpoint {
    path: PathBuf,
    owner: u32,
    service: u32,
}

impl Endpoint {
    fn open(socket: &Path) -> io::Result<(Self, UnixStream)> {
        let path = std::path::absolute(socket)?;
        let name = path
            .file_name()
            .ok_or_else(|| io::Error::other("missing bridge socket name"))?;
        // Resolve directory aliases such as /var/run just once. Never
        // follow a replacement symlink at the socket itself.
        let path = path.parent().unwrap().canonicalize()?.join(name);
        let owner = std::fs::symlink_metadata(&path)?.uid();
        let stream = connect(&path, owner)?;
        let service = peer_uid(&stream)?;
        Ok((Self { path, owner, service }, stream))
    }

    fn reconnect(&self) -> io::Result<UnixStream> {
        let stream = connect(&self.path, self.owner)?;
        if peer_uid(&stream)? != self.service {
            return Err(io::Error::other("bridge peer changed identity"));
        }
        Ok(stream)
    }
}

fn connect(path: &Path, owner: u32) -> io::Result<UnixStream> {
    let before = std::fs::symlink_metadata(path)?;
    if !before.file_type().is_socket() || before.uid() != owner || path.canonicalize()? != path {
        return Err(io::Error::other("bridge socket changed type or owner"));
    }
    let stream = UnixStream::connect(path)?;
    let after = std::fs::symlink_metadata(path)?;
    if (before.dev(), before.ino()) != (after.dev(), after.ino()) {
        return Err(io::Error::other("bridge replaced during connection"));
    }
    stream.set_write_timeout(Some(MAX_RETRY))?;
    Ok(stream)
}

fn peer_uid(stream: &UnixStream) -> io::Result<u32> {
    let (mut uid, mut gid) = (0, 0);
    // SAFETY: stream owns a connected Unix fd. Both output pointers are valid.
    if unsafe { libc::getpeereid(stream.as_raw_fd(), &mut uid, &mut gid) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(uid)
}

pub fn attach(ctx: u32, socket: &Path, disk: &Path) -> Result<()> {
    let (endpoint, stream) = Endpoint::open(socket).with_context(|| format!("connecting to {}", socket.display()))?;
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
    *WAITING.lock().unwrap() = Some(Bridge { peer, stream, endpoint });
    Ok(())
}

// Older agents create relays for localhost listeners unconditionally.
// Keep this NIC offline until the guest speaks the opt-in protocol.
pub fn activate(version: u32) {
    let mut waiting = WAITING.lock().unwrap();
    ENABLED.store(version >= 10, Ordering::Release);
    if version < 10 {
        if waiting.is_some() {
            log::warn!("bridged network offline until the Linux agent is updated");
        }
        return;
    }
    if let Some(bridge) = waiting.take()
        && let Err(e) = start(bridge, &ENABLED)
    {
        log::error!("starting bridged network: {e}");
    }
}

// Keep a single pair of workers for the VM's lifetime. A broken stream
// must never shut down the guest's datagram socket. Continue draining guest
// traffic during outages so stale packets are not replayed after recovery.
fn start(bridge: Bridge, enabled: &'static AtomicBool) -> io::Result<()> {
    let Bridge { peer, stream, endpoint } = bridge;
    let rx = peer.try_clone()?;
    rx.set_write_timeout(Some(Duration::from_millis(100)))?;
    let mut input = stream.try_clone()?;
    let current = Arc::new(Mutex::new(Some(Arc::new(stream))));
    let output = Arc::downgrade(&current);
    std::thread::Builder::new().name("lan-out".into()).spawn(move || {
        let mut buf = [0u8; MAX + 5];
        while let Ok(n) = peer.recv(&mut buf[4..]) {
            if n == 0 {
                break;
            }
            if !(14..=MAX).contains(&n) || !enabled.load(Ordering::Acquire) {
                continue;
            }
            let Some(stream) = current.lock().unwrap().clone() else {
                continue;
            };
            buf[..4].copy_from_slice(&(n as u32).to_be_bytes());
            if (&*stream).write_all(&buf[..4 + n]).is_err() {
                // Wake the reader even if only the write side failed.
                let _ = stream.shutdown(Shutdown::Both);
            }
        }
        if let Some(stream) = current.lock().unwrap().take() {
            let _ = stream.shutdown(Shutdown::Both);
        }
    })?;
    std::thread::Builder::new().name("lan-in".into()).spawn(move || {
        let mut delay = RETRY;
        loop {
            let since = Instant::now();
            let Err(error) = receive(&mut input, &rx, enabled) else {
                return;
            };
            let _ = input.shutdown(Shutdown::Both);
            let Some(link) = output.upgrade() else { return };
            *link.lock().unwrap() = None;
            drop(link);
            if since.elapsed() >= MAX_RETRY {
                delay = RETRY;
            }
            log::warn!("bridge disconnected: {error}; retrying {}", endpoint.path.display());
            loop {
                std::thread::sleep(delay);
                delay = (delay * 2).min(MAX_RETRY);
                if output.strong_count() == 0 {
                    return;
                }
                if !enabled.load(Ordering::Acquire) {
                    continue;
                }
                if let Ok(stream) = endpoint.reconnect()
                    && let Ok(reader) = stream.try_clone()
                    && let Some(link) = output.upgrade()
                {
                    input = reader;
                    *link.lock().unwrap() = Some(Arc::new(stream));
                    log::info!("bridge reconnected to {}", endpoint.path.display());
                    break;
                }
            }
        }
    })?;
    Ok(())
}

fn receive(input: &mut UnixStream, rx: &UnixDatagram, enabled: &AtomicBool) -> io::Result<()> {
    let mut buf = [0u8; MAX];
    let mut len = [0; 4];
    loop {
        input.read_exact(&mut len)?;
        let n = u32::from_be_bytes(len) as usize;
        if !(14..=MAX).contains(&n) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid Ethernet frame length",
            ));
        }
        input.read_exact(&mut buf[..n])?;
        if enabled.load(Ordering::Acquire)
            && let Err(e) = rx.send(&buf[..n])
            && !matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut)
        {
            return Err(e);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use std::os::unix::net::UnixListener;

    #[test]
    fn replacement_must_keep_socket_and_peer_identity() {
        let path = PathBuf::from(format!("/tmp/underlay-lan-peer-{}.sock", std::process::id()));
        let _listener = UnixListener::bind(&path).unwrap();
        let (mut endpoint, _stream) = Endpoint::open(&path).unwrap();
        endpoint.owner ^= 1;
        assert!(endpoint.reconnect().is_err());
        endpoint.owner ^= 1;
        endpoint.service ^= 1;
        assert!(endpoint.reconnect().is_err());
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn framing_and_reconnect() {
        static READY: AtomicBool = AtomicBool::new(true);
        let path = PathBuf::from(format!("/tmp/underlay-lan-{}.sock", std::process::id()));
        let server = UnixListener::bind(&path).unwrap();
        let (endpoint, stream) = Endpoint::open(&path).unwrap();
        let (mut helper, _) = server.accept().unwrap();
        let (device, peer) = UnixDatagram::pair().unwrap();
        helper.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        device.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        start(Bridge { peer, stream, endpoint }, &READY).unwrap();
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
        // The guest may restart into an agent too old for opt-in relays.
        READY.store(false, Ordering::Release);
        device.send(&data).unwrap();
        helper.write_all(&encoded).unwrap();
        helper.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        device.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        assert!(helper.read(&mut received).is_err());
        assert!(device.recv(&mut received).is_err());
        helper.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        device.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        READY.store(true, Ordering::Release);
        helper.write_all(&u32::MAX.to_be_bytes()).unwrap();
        assert_eq!(helper.read(&mut received).unwrap(), 0);

        // A symlink to another valid service must not receive guest data.
        std::fs::remove_file(&path).unwrap();
        let other = path.with_extension("other");
        let wrong = UnixListener::bind(&other).unwrap();
        symlink(&other, &path).unwrap();
        assert!(Endpoint::open(&path).is_err());
        std::thread::sleep(Duration::from_millis(200));
        wrong.set_nonblocking(true).unwrap();
        assert!(wrong.accept().is_err());
        std::fs::remove_file(other).unwrap();
        std::fs::remove_file(&path).unwrap();

        let server = UnixListener::bind(&path).unwrap();
        server.set_nonblocking(true).unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        let mut helper = loop {
            assert!(Instant::now() < deadline);
            if let Ok((stream, _)) = server.accept() {
                break stream;
            }
            std::thread::sleep(Duration::from_millis(10));
        };
        helper.set_nonblocking(false).unwrap();
        helper.write_all(&encoded).unwrap();
        assert_eq!(device.recv(&mut received).unwrap(), received.len());
        assert_eq!(received, data);
        device.send(&data).unwrap();
        helper.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let mut next = [0; 260];
        helper.read_exact(&mut next).unwrap();
        assert_eq!(next, encoded);
        std::fs::remove_file(path).unwrap();
        let _ = device.shutdown(Shutdown::Both);
    }
}
