//! `underlay-agent panels`: run by the agent as a session's user when the
//! outputs change (see `prefs`). Plasma shows a panel only on the screen it
//! was made on; when no panel is on a screen there is now, its panels go to
//! the first screen. One on a screen that is there is left where it is.
//! Exits 0 when Plasma was asked, 3 when the session has no Plasma, 1 when
//! it could not be asked (not up yet).

use zbus::blocking::{Connection, Proxy};

const NO_PLASMA: i32 = 3;

/// Plasma's desktop scripting: panels on no screen have screen -1.
const SCRIPT: &str = r#"
var all = panels();
var shown = all.filter(function (p) { return p.screen >= 0; });
if (screenCount > 0 && all.length > 0 && shown.length == 0) {
    all.forEach(function (p) { p.screen = 0; });
    print("moved " + all.length);
}
"#;

pub fn main() -> ! {
    let code = match run() {
        Ok(true) => 0,
        Ok(false) => NO_PLASMA,
        Err(e) => {
            eprintln!("panels: {e}");
            1
        }
    };
    std::process::exit(code)
}

fn run() -> zbus::Result<bool> {
    let bus = Connection::session()?;
    let dbus = Proxy::new(&bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")?;
    let up = dbus.call::<_, _, bool>("NameHasOwner", &("org.kde.plasmashell",))?;
    if !up {
        // KWin without its shell is still starting; nothing is Plasma.
        let kwin = dbus.call::<_, _, bool>("NameHasOwner", &("org.kde.KWin",))?;
        return if kwin { Err(zbus::Error::Failure("Plasma is not up yet".into())) } else { Ok(false) };
    }
    let shell = Proxy::new(&bus, "org.kde.plasmashell", "/PlasmaShell", "org.kde.PlasmaShell")?;
    let said: String = shell.call("evaluateScript", &(SCRIPT,))?;
    if !said.trim().is_empty() {
        eprintln!("Plasma's panels: {}", said.trim());
    }
    Ok(true)
}
