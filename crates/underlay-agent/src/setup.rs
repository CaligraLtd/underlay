//! Answer setup-v1 requests outside the agent's control loop. Only one
//! systemd probe may run at a time, even when the bus is unresponsive.
use crate::desk::Desks;
use std::fs;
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
            } else if desktop == "none" || (!automatic && !has_greeter(desktop)) {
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

fn has_greeter(desktop: &str) -> bool {
    desktop == "gnome"
        || (desktop == "plasma"
            && fs::read_link("/etc/systemd/system/display-manager.service")
                .is_ok_and(|target| target.ends_with("plasmalogin.service")))
}

fn matches_desktop(desktop: &str, automatic: bool, process: &str) -> bool {
    match desktop {
        "gnome" => process == "gnome-shell",
        // /proc/comm truncates plasma-login-greeter to 15 bytes.
        "plasma" => process == "plasmashell" || (!automatic && process == "plasma-login-gr"),
        "hyprland" => process == "Hyprland",
        _ => false,
    }
}

fn graphical(desktop: &str, automatic: bool) -> bool {
    // A manual login can hand off to a greeter. An automatic one needs
    // the user, even when the distribution assigns the greeter a high UID.
    let owners = if automatic {
        let Some(login) = crate::sessions::Login::current() else {
            return false;
        };
        if login.sockets().is_empty() {
            return false;
        }
        vec![login.uid]
    } else {
        crate::sessions::wayland_sockets()
            .into_iter()
            .map(|(_, uid)| uid)
            .collect()
    };
    if owners.is_empty() {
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
        if !fs::read_to_string(entry.path().join("comm"))
            .is_ok_and(|name| matches_desktop(desktop, automatic, name.trim()))
        {
            return false;
        }
        // A non-dumpable process can have a root-owned /proc directory.
        let Ok(status) = fs::read_to_string(entry.path().join("status")) else {
            return false;
        };
        status
            .lines()
            .find_map(|line| {
                line.strip_prefix("Uid:")?
                    .split_whitespace()
                    .nth(1)?
                    .parse::<u32>()
                    .ok()
            })
            .is_some_and(|uid| owners.contains(&uid))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plasma_greeter_is_ready_only_for_manual_login() {
        assert!(matches_desktop("plasma", false, "plasma-login-gr"));
        assert!(!matches_desktop("plasma", true, "plasma-login-gr"));
        assert!(matches_desktop("plasma", false, "plasmashell"));
        assert!(matches_desktop("plasma", true, "plasmashell"));
        assert!(!matches_desktop("plasma", false, "kwin_wayland"));
    }
}
