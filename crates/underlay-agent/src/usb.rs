// Adapted from ratchethq/underlay 475bbc57 (Michael Kuehl), GPL-3.0-only.
//! The Mac's USB devices, plugged into the guest (see
//! `underlay_proto::usb`): each connection the host makes offers one, and
//! is given to a free port of the kernel's virtual host controller,
//! `vhci_hcd`. From there the kernel talks to the device over it, and the
//! device is unplugged when the connection ends.

use anyhow::{Context, Result, bail};
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use underlay_proto::usb::{self, Offer};

/// The first controller: eight high-speed ports and eight SuperSpeed ones,
/// unless the kernel was built otherwise.
const VHCI: &str = "/sys/devices/platform/vhci_hcd.0";

pub fn start() {
    let spawned = std::thread::Builder::new().name("usb".into()).spawn(|| {
        if let Err(e) = serve() {
            eprintln!("usb: {e:#}");
        }
    });
    if let Err(e) = spawned {
        eprintln!("starting the usb thread: {e}");
    }
}

fn serve() -> Result<()> {
    let listener = listen()?;
    loop {
        // SAFETY: the kernel fills the vsock peer address and length.
        let mut addr: libc::sockaddr_vm = unsafe { std::mem::zeroed() };
        let mut len = size_of::<libc::sockaddr_vm>() as libc::socklen_t;
        // SAFETY: addr and len describe one sockaddr_vm.
        let fd = unsafe {
            libc::accept4(
                listener.as_raw_fd(),
                (&raw mut addr).cast(),
                &mut len,
                libc::SOCK_CLOEXEC,
            )
        };
        if fd < 0 {
            std::thread::sleep(std::time::Duration::from_millis(200));
            continue;
        }
        // SAFETY: fd is the accepted descriptor, owned here alone.
        let mut conn = File::from(unsafe { OwnedFd::from_raw_fd(fd) });
        if addr.svm_cid != libc::VMADDR_CID_HOST {
            continue;
        }
        match offered(&mut conn).and_then(|offer| attach(&mut conn, offer)) {
            Ok(port) => eprintln!("usb: a device of the Mac's on port {port}"),
            Err(e) => {
                let _ = conn.write_all(&[usb::REFUSED]);
                eprintln!("usb: {e:#}");
            }
        }
        // The kernel has the socket now, or nobody wants it.
    }
}

fn offered(conn: &mut File) -> Result<Offer> {
    let mut bytes = [0u8; Offer::LEN];
    // A disconnected or silent helper must not block subsequent attaches.
    // Avoid SO_RCVTIMEO here because the kernel inherits the same socket.
    let mut poll = libc::pollfd {
        fd: conn.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    let mut rest = bytes.as_mut_slice();
    while !rest.is_empty() {
        let ms = deadline
            .saturating_duration_since(std::time::Instant::now())
            .as_millis() as i32;
        // SAFETY: poll points to a single live descriptor.
        if ms == 0 || unsafe { libc::poll(&raw mut poll, 1, ms) } <= 0 {
            bail!("timed out waiting for the USB offer");
        }
        let count = conn.read(rest).context("reading the offer")?;
        if count == 0 {
            bail!("incomplete USB offer");
        }
        rest = &mut rest[count..];
    }
    Offer::decode(&bytes).context("not an offer of a device")
}

/// Gives the connection to a free port. Returns the port.
fn attach(conn: &mut File, offer: Offer) -> Result<u32> {
    if !std::path::Path::new(VHCI).exists() {
        // The module makes the controller; without it there is none.
        let _ = std::process::Command::new("modprobe").arg("vhci-hcd").status();
    }
    let status = std::fs::read_to_string(format!("{VHCI}/status")).context("no vhci_hcd in this kernel")?;
    let Some(port) = free_port(&status, offer.super_speed()) else {
        bail!("every port of the virtual controller is taken");
    };
    // Said before the kernel has the socket: after, what is written to it
    // is the kernel's to write.
    conn.write_all(&[usb::TAKEN]).context("answering the offer")?;
    let line = format!("{port} {} {} {}", conn.as_raw_fd(), offer.devid, offer.speed);
    std::fs::write(format!("{VHCI}/attach"), line).context("attaching the device")?;
    Ok(port)
}

/// The first port nothing is attached to, of the hub for the speed, in
/// what `status` reads as:
///
/// ```text
/// hub port sta spd dev      sockfd local_busid
/// hs  0000 004 000 00000000 000000 0-0
/// ss  0008 004 000 00000000 000000 0-0
/// ```
fn free_port(status: &str, super_speed: bool) -> Option<u32> {
    let hub = if super_speed { "ss" } else { "hs" };
    // What the kernel calls VDEV_ST_NULL: a port with no device.
    const FREE: &str = "004";
    status.lines().skip(1).find_map(|line| {
        let mut fields = line.split_whitespace();
        let (h, port, state) = (fields.next()?, fields.next()?, fields.next()?);
        (h == hub && state == FREE).then(|| port.parse().ok()).flatten()
    })
}

fn listen() -> Result<OwnedFd> {
    // SAFETY: socket(2) with constant arguments; owned right away.
    let fd = unsafe { libc::socket(libc::AF_VSOCK, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error()).context("creating a vsock socket");
    }
    // SAFETY: fd is a new descriptor nothing else owns.
    let fd = unsafe { OwnedFd::from_raw_fd(fd) };
    // SAFETY: a zeroed sockaddr_vm is valid; the fields are set below.
    let mut addr: libc::sockaddr_vm = unsafe { std::mem::zeroed() };
    addr.svm_family = libc::AF_VSOCK as libc::sa_family_t;
    addr.svm_cid = libc::VMADDR_CID_ANY;
    addr.svm_port = usb::PORT;
    // SAFETY: addr is a sockaddr_vm of the size passed.
    let r = unsafe {
        libc::bind(
            fd.as_raw_fd(),
            (&raw const addr).cast(),
            size_of::<libc::sockaddr_vm>() as libc::socklen_t,
        )
    };
    // SAFETY: listen on the bound descriptor.
    if r != 0 || unsafe { libc::listen(fd.as_raw_fd(), 4) } != 0 {
        return Err(std::io::Error::last_os_error()).context("binding the vsock port");
    }
    Ok(fd)
}

#[cfg(test)]
mod tests {
    use super::*;

    const STATUS: &str = "hub port sta spd dev      sockfd local_busid\n\
        hs  0000 006 002 00010002 000003 1-1\n\
        hs  0001 004 000 00000000 000000 0-0\n\
        ss  0008 004 000 00000000 000000 0-0\n";

    #[test]
    fn a_device_takes_the_first_free_port_of_its_hub() {
        assert_eq!(free_port(STATUS, false), Some(1));
        assert_eq!(free_port(STATUS, true), Some(8));
        assert_eq!(free_port("hub port sta\nhs 0000 006\n", false), None);
    }
}
