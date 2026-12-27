//! Restore mouse preferences saved by earlier GNOME integrations, as the user.
use anyhow::{Context, Result, ensure};
use std::fs;
use std::path::Path;
use std::process::Command;

pub fn main() {
    if let Err(e) = restore() {
        eprintln!("restoring mouse settings: {e}");
        std::process::exit(1);
    }
}

fn restore() -> Result<()> {
    let dir = std::env::home_dir().context("missing home directory")?.join(".local/state/underlay");
    for (key, applied) in [("accel-profile", "'flat'"), ("speed", "0.0")] {
        restore_key(&dir.join(key), key, applied, gsettings)?;
    }
    Ok(())
}

fn gsettings(args: &[&str]) -> Result<String> {
    let out = Command::new("gsettings").args(args).output()?;
    ensure!(out.status.success(), "gsettings: {}", String::from_utf8_lossy(&out.stderr));
    Ok(String::from_utf8(out.stdout)?.trim().to_owned())
}

fn restore_key(path: &Path, key: &str, applied: &str, mut settings: impl FnMut(&[&str]) -> Result<String>) -> Result<()> {
    const MOUSE: &str = "org.gnome.desktop.peripherals.mouse";
    if !path.try_exists()? {
        return Ok(());
    }
    // Preserve changes made in Linux since Underlay last wrote the setting.
    if settings(&["get", MOUSE, key])? == applied {
        settings(&["set", MOUSE, key, &fs::read_to_string(path)?])?;
    }
    fs::remove_file(path)?;
    Ok(())
}

#[test]
fn restores_only_unchanged_overrides_once() -> Result<()> {
    let path = std::env::temp_dir().join(format!("underlay-pointer-{}", std::process::id()));
    for current in ["0.0", "0.5"] {
        fs::write(&path, "-0.5")?;
        let mut writes = Vec::new();
        restore_key(&path, "speed", "0.0", |args| {
            if args[0] == "set" { writes.push(args[3].to_owned()); }
            Ok(current.to_owned())
        })?;
        assert_eq!(writes, if current == "0.0" { vec!["-0.5"] } else { vec![] });
        restore_key(&path, "speed", "0.0", |_| panic!("already restored"))?;
    }
    Ok(())
}
