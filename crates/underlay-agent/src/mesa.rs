//! Which Mesa the guest draws with, for the app to say when it is older
//! than the guest's graphics need. Read from the Venus driver itself (the
//! virtio Vulkan ICD), where Mesa writes its version as the driver's
//! "driverInfo", so it is the same on any distribution, a disk brought
//! from elsewhere too, without asking its package manager. Sent on
//! connection and after desktop setup, as `mesa` (the version, or "none" without a Venus driver).

use std::path::{Path, PathBuf};

const ICD_DIRS: [&str; 2] = ["/usr/share/vulkan/icd.d", "/etc/vulkan/icd.d"];
const LIB_DIRS: [&str; 4] = ["/usr/lib", "/usr/lib64", "/usr/lib/aarch64-linux-gnu", "/lib/aarch64-linux-gnu"];

/// "25.0.7", or "none".
pub fn version() -> String {
    venus().and_then(|lib| std::fs::read(lib).ok()).and_then(|b| find(&b)).unwrap_or_else(|| "none".into())
}

/// The Venus driver's library, from its ICD manifest.
fn venus() -> Option<PathBuf> {
    for dir in ICD_DIRS {
        let Ok(entries) = std::fs::read_dir(dir) else { continue };
        for e in entries.flatten() {
            let name = e.file_name();
            if !name.to_string_lossy().contains("virtio") {
                continue;
            }
            let Ok(text) = std::fs::read_to_string(e.path()) else { continue };
            let Some(lib) = library_path(&text) else { continue };
            if lib.is_absolute() {
                return Some(lib);
            }
            if let Some(found) = LIB_DIRS.iter().map(|d| Path::new(d).join(&lib)).find(|p| p.exists()) {
                return Some(found);
            }
        }
    }
    None
}

/// `"library_path": "..."` from a manifest; no JSON parser for one string.
fn library_path(json: &str) -> Option<PathBuf> {
    let rest = &json[json.find("\"library_path\"")? + 14..];
    let rest = &rest[rest.find('"')? + 1..];
    Some(PathBuf::from(&rest[..rest.find('"')?]))
}

/// The first "Mesa X.Y" or "Mesa X.Y.Z" in the library.
fn find(b: &[u8]) -> Option<String> {
    let mut at = 0;
    while let Some(i) = b[at..].windows(5).position(|w| w == b"Mesa ") {
        let start = at + i + 5;
        let v: Vec<u8> = b[start..].iter().take(16).copied().take_while(|c| c.is_ascii_digit() || *c == b'.').collect();
        let s = String::from_utf8_lossy(&v).trim_end_matches('.').to_string();
        if s.split('.').count() >= 2 && s.split('.').all(|p| !p.is_empty()) {
            return Some(s);
        }
        at = start;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_version() {
        assert_eq!(find(b"xx Mesa Venus\0Mesa 25.0.7\0").as_deref(), Some("25.0.7"));
        assert_eq!(find(b"Mesa 26.2\0").as_deref(), Some("26.2"));
        assert_eq!(find(b"Mesa 3\0").as_deref(), None);
    }

    #[test]
    fn reads_the_manifest() {
        let json = r#"{"ICD": {"api_version": "1.4", "library_path": "/usr/lib/libvulkan_virtio.so"}}"#;
        assert_eq!(library_path(json), Some(PathBuf::from("/usr/lib/libvulkan_virtio.so")));
    }
}
