//! Answer setup-v1 requests outside the agent's control loop. Only one
//! systemd probe may run at a time, even when the bus is unresponsive.
use crate::desk::Desks;
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use underlay_proto::Bridge;

static BUSY: AtomicBool = AtomicBool::new(false);

pub fn request(b: Bridge, desks: Desks) {
    if BUSY.swap(true, Ordering::AcqRel) {
        return;
    }
    let spawned = std::thread::Builder::new().name("setup".into()).spawn(move || {
        if let [
            id,
            desktop @ ("none" | "plasma" | "gnome" | "hyprland"),
            mode @ ("automatic" | "manual"),
        ] = b.fields().as_slice()
            && id.len() <= 64
            && let Some(stage) = observe(desktop, *mode == "automatic")
        {
            desks.send(Bridge::new("setup-v1", format!("{id}\0{stage}")));
        }
        BUSY.store(false, Ordering::Release);
    });
    if spawned.is_err() {
        BUSY.store(false, Ordering::Release);
    }
}

fn service(unit: &str) -> Option<String> {
    let output = Command::new("systemctl")
        .args(["show", "-p", "ActiveState", "--value", unit])
        .output()
        .ok()?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).trim().to_owned())
}

fn nonempty(path: &str) -> bool {
    fs::metadata(path).is_ok_and(|m| m.len() > 0)
}

fn observe(desktop: &str, automatic: bool) -> Option<&'static str> {
    let service_state = service("underlay-firstboot.service")?;
    let pending = nonempty("/var/lib/underlay/pending-desktop");
    Some(match service_state.as_str() {
        "failed" if pending => "interrupted",
        "failed" => "failed",
        "activating" => match fs::read_to_string("/run/underlay/setup-stage")
            .unwrap_or_default()
            .trim()
        {
            "account" => "account",
            "installing" => "installing",
            _ => "booting",
        },
        "active" | "inactive" if Path::new("/var/lib/underlay/user-created").exists() => {
            if pending {
                "installing"
            } else if desktop != "none" && !nonempty("/etc/underlay/session") {
                "failed"
            } else if desktop == "none" || (!automatic && desktop != "gnome") {
                if service("getty@tty1.service")? == "active" {
                    "ready"
                } else {
                    "starting"
                }
            } else if graphical(desktop, automatic) {
                "ready"
            } else {
                "starting"
            }
        }
        _ => "booting",
    })
}

fn graphical(desktop: &str, automatic: bool) -> bool {
    let process = match desktop {
        "gnome" => "gnome-shell",
        "plasma" => "plasmashell",
        "hyprland" => "Hyprland",
        _ => return false,
    };
    let sockets = crate::sessions::wayland_sockets();
    if sockets.is_empty() {
        return false;
    }
    let Ok(mut entries) = fs::read_dir("/proc") else {
        return false;
    };
    entries.any(|entry| {
        let Ok(entry) = entry else { return false };
        if !entry.file_name().as_encoded_bytes().iter().all(u8::is_ascii_digit) {
            return false;
        }
        let Ok(meta) = entry.metadata() else { return false };
        let uid = meta.uid();
        (!automatic || uid >= 1000)
            && sockets.iter().any(|(_, owner)| *owner == uid)
            && fs::read_to_string(entry.path().join("comm")).is_ok_and(|name| name.trim() == process)
    })
}
