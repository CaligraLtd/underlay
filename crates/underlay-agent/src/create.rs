//! Create a whole-disk LUKS2 volume in the isolated image builder. Keys
//! travel from vsock to anonymous memory files. Only fd paths reach argv.
use anyhow::{Context, Result, ensure};
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::process::{Command, Stdio};

const DISK: &str = "/dev/vda";

fn key_file(key: &mut [u8]) -> Result<File> {
    // SAFETY: static, NUL-terminated name, no pointers retained.
    let fd = unsafe { libc::memfd_create(c"underlay".as_ptr(), libc::MFD_CLOEXEC) };
    ensure!(fd >= 0, "could not allocate key memory");
    // SAFETY: memfd_create returned this new descriptor exclusively to us.
    let mut file = unsafe { File::from_raw_fd(fd) };
    let written = file.write_all(key);
    key.fill(0);
    written?;
    Ok(file)
}

fn crypt(key: &File, args: &[&str]) -> Result<()> {
    let path = format!("/proc/{}/fd/{}", std::process::id(), key.as_raw_fd());
    let status = Command::new("/usr/bin/cryptsetup")
        .args(["--batch-mode", "--key-file", &path])
        .args(args)
        .stdin(Stdio::null())
        .status()?;
    ensure!(status.success(), "cryptsetup {} failed", args[0]);
    Ok(())
}

pub fn create(args: &[String]) -> Result<()> {
    let [uuid, device] = args else {
        anyhow::bail!("expected UUID and device")
    };
    ensure!(device == DISK && crate::unlock::is_uuid(uuid), "invalid volume");
    let cmdline = std::fs::read_to_string("/proc/cmdline")?;
    let request = format!("underlay_encrypt={uuid}");
    ensure!(
        cmdline.split_ascii_whitespace().any(|arg| arg == request),
        "outside the image builder"
    );
    // Also reject existing boot records and filesystem headers even if the
    // builder's separate signature probe failed to recognize the format.
    let mut header = vec![0; 1024 * 1024];
    File::open(DISK)?.read_exact(&mut header)?;
    ensure!(header.iter().all(|&b| b == 0), "destination disk is not blank");

    let mut keys = crate::unlock::ask(&format!("encrypt {uuid}"));
    let [key, pass] = keys.as_mut_slice() else {
        anyhow::bail!("no keys received")
    };
    ensure!(key.len() >= 32 && pass.len() >= 8 && key != pass, "invalid keys");
    let key = key_file(key)?;
    let pass = key_file(pass)?;
    let recovery = format!("/proc/{}/fd/{}", std::process::id(), pass.as_raw_fd());
    crypt(&key, &["luksFormat", "--type", "luks2", "--uuid", uuid, DISK])?;
    crypt(&key, &["luksAddKey", DISK, &recovery])?;
    crypt(&pass, &["open", "--test-passphrase", DISK]).context("verifying the recovery passphrase")?;
    crypt(&key, &["open", "--allow-discards", DISK, "root"]).context("opening the encrypted volume")
}
