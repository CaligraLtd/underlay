//! Apply desktop input settings as the session user. Exit 3 while neither
//! KWin nor GNOME owns its bus name, so the agent can retry after login.

use anyhow::{Context, Result, ensure};
use std::fs;
use std::io::Write;
use std::path::Path;
use std::process::Command;
use zbus::blocking::{Connection, Proxy};

const MAC_TRACKPAD: &str = "Underlay Trackpad Follows the Mac";
const MAC_MOUSE: &str = "Underlay Mouse Follows the Mac";

#[derive(Clone, Copy)]
enum Setting {
    Scroll(bool, bool),
    Pointer(bool),
}

pub fn main(args: &[String]) -> ! {
    let setting = match args {
        [cmd, pad, mouse] if cmd == "scroll" => Setting::Scroll(pad == "true", mouse == "true"),
        [cmd, flat] if cmd == "pointer" => Setting::Pointer(flat == "true"),
        _ => std::process::exit(2),
    };
    let code = match run(setting) {
        Ok(true) => 0,
        Ok(false) => 3,
        Err(e) => {
            eprintln!("desktop input: {e}");
            1
        }
    };
    std::process::exit(code)
}

fn run(setting: Setting) -> Result<bool> {
    let bus = Connection::session()?;
    let dbus = Proxy::new(&bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")?;
    let has = |name: &str| dbus.call::<_, _, bool>("NameHasOwner", &(name,));
    let mut told = false;
    if has("org.kde.KWin")? {
        kwin(&bus, setting)?;
        told = true;
    }
    if has("org.gnome.Shell")? {
        match setting {
            Setting::Scroll(pad, mouse) => {
                for (device, natural) in [("touchpad", pad), ("mouse", mouse)] {
                    let schema = format!("org.gnome.desktop.peripherals.{device}");
                    gsettings(&["set", &schema, "natural-scroll", if natural { "true" } else { "false" }])?;
                }
            }
            Setting::Pointer(flat) => {
                let dir = std::env::home_dir().context("missing home directory")?.join(".local/state/underlay");
                if flat {
                    fs::create_dir_all(&dir)?;
                }
                gnome_pointer(&dir, "accel-profile", "'flat'", flat)?;
                gnome_pointer(&dir, "speed", "0.0", flat)?;
            }
        }
        told = true;
    }
    Ok(told)
}

fn kwin(bus: &Connection, setting: Setting) -> Result<()> {
    if matches!(setting, Setting::Pointer(false)) {
        return Ok(());
    }
    const ROOT: &str = "/org/kde/KWin/InputDevice";
    let manager = Proxy::new(bus, "org.kde.KWin", ROOT, "org.kde.KWin.InputDeviceManager")?;
    for name in manager.get_property::<Vec<String>>("devicesSysNames")? {
        let device = Proxy::new(bus, "org.kde.KWin", format!("{ROOT}/{name}"), "org.kde.KWin.InputDevice")?;
        let name = device.get_property::<String>("name").ok();
        let natural = match (setting, name.as_deref()) {
            (Setting::Scroll(pad, _), Some("Underlay Trackpad")) => pad,
            (Setting::Scroll(_, mouse), Some("Underlay Mouse")) => mouse,
            (Setting::Scroll(..), Some(MAC_TRACKPAD | MAC_MOUSE)) => false,
            (Setting::Pointer(true), Some(MAC_MOUSE)) => {
                if device.get_property::<bool>("supportsPointerAcceleration").unwrap_or(false) {
                    if device.get_property::<bool>("pointerAccelerationProfileFlat").ok() != Some(true) {
                        device.set_property("pointerAccelerationProfileFlat", true)?;
                    }
                    if device.get_property::<f64>("pointerAcceleration").ok() != Some(0.0) {
                        device.set_property("pointerAcceleration", 0.0)?;
                    }
                }
                continue;
            }
            _ => continue,
        };
        if device.get_property::<bool>("supportsNaturalScroll").unwrap_or(false)
            && device.get_property::<bool>("naturalScroll").ok() != Some(natural)
        {
            device.set_property("naturalScroll", natural)?;
        }
    }
    Ok(())
}

fn gsettings(args: &[&str]) -> Result<String> {
    let out = Command::new("gsettings").args(args).output()?;
    ensure!(out.status.success(), "gsettings: {}", String::from_utf8_lossy(&out.stderr));
    Ok(String::from_utf8(out.stdout)?.trim().to_owned())
}

// GNOME stores both keys globally. Save each original before changing it;
// a retry, logout or guest restart must not replace it with our override.
fn gnome_pointer(dir: &Path, key: &str, value: &str, enabled: bool) -> Result<()> {
    const MOUSE: &str = "org.gnome.desktop.peripherals.mouse";
    let path = dir.join(key);
    if !enabled && !path.try_exists()? {
        return Ok(());
    }
    let current = gsettings(&["get", MOUSE, key])?;
    if enabled {
        if current != value {
            if !path.try_exists()? {
                let tmp = path.with_extension("tmp");
                let mut saved = fs::File::create(&tmp)?;
                saved.write_all(current.as_bytes())?;
                saved.sync_all()?;
                fs::rename(tmp, &path)?;
            }
            gsettings(&["set", MOUSE, key, value])?;
        }
    } else {
        if current == value {
            gsettings(&["set", MOUSE, key, &fs::read_to_string(&path)?])?;
        }
        fs::remove_file(path)?;
    }
    Ok(())
}
