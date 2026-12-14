//! `underlay-agent scroll true|false|keep`: the Mac's scrolling direction
//! (or the desktop's own, with keep), and the mouse's flat profile, for the
//! desktops that keep them behind the session bus, run by the agent as the
//! session's user (see `prefs`).
//!
//! KWin has an object per input device with `naturalScroll` and
//! `pointerAccelerationProfileFlat` properties, which it also writes to the
//! user's configuration; GNOME keeps them in GSettings, for touchpads and
//! mice apart. Exits 0 when a desktop was told, 3 when the session has
//! neither.

use std::process::Command;
use zbus::blocking::{Connection, Proxy};

const NEITHER: i32 = 3;

pub fn main() -> ! {
    let natural = match std::env::args().nth(2).as_deref() {
        Some("true") => Some(true),
        Some("false") => Some(false),
        _ => None,
    };
    let code = match run(natural) {
        Ok(true) => 0,
        Ok(false) => NEITHER,
        Err(e) => {
            eprintln!("scrolling: {e}");
            1
        }
    };
    std::process::exit(code)
}

/// KWin's and GNOME's name for the mouse the app sends.
const MOUSE: &str = "Underlay Mouse";

fn run(natural: Option<bool>) -> zbus::Result<bool> {
    let bus = Connection::session()?;
    let dbus = Proxy::new(&bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")?;
    let has = |name: &str| dbus.call::<_, _, bool>("NameHasOwner", &(name,));
    let mut told = false;
    if has("org.kde.KWin")? {
        kwin(&bus, natural)?;
        told = true;
    }
    if has("org.gnome.Shell")? {
        let gsettings = |schema: &str, key: &str, value: &str| {
            let _ = Command::new("gsettings").args(["set", schema, key, value]).status();
        };
        if let Some(natural) = natural {
            for device in ["touchpad", "mouse"] {
                gsettings(&format!("org.gnome.desktop.peripherals.{device}"), "natural-scroll", &natural.to_string());
            }
        }
        // GNOME's setting is for every mouse; Underlay Mouse is the only one.
        gsettings("org.gnome.desktop.peripherals.mouse", "accel-profile", "flat");
        told = true;
    }
    Ok(told)
}

fn kwin(bus: &Connection, natural: Option<bool>) -> zbus::Result<()> {
    const ROOT: &str = "/org/kde/KWin/InputDevice";
    let manager = Proxy::new(bus, "org.kde.KWin", ROOT, "org.kde.KWin.InputDeviceManager")?;
    for name in manager.get_property::<Vec<String>>("devicesSysNames")? {
        let device = Proxy::new(bus, "org.kde.KWin", format!("{ROOT}/{name}"), "org.kde.KWin.InputDevice")?;
        if let Some(natural) = natural
            && device.get_property::<bool>("supportsNaturalScroll").unwrap_or(false)
            && device.get_property::<bool>("naturalScroll").ok() != Some(natural)
        {
            device.set_property("naturalScroll", natural).map_err(zbus::Error::from)?;
        }
        if device.get_property::<String>("name").ok().as_deref() == Some(MOUSE)
            && device.get_property::<bool>("pointerAccelerationProfileFlat").ok() == Some(false)
        {
            device.set_property("pointerAccelerationProfileFlat", true).map_err(zbus::Error::from)?;
        }
    }
    Ok(())
}
