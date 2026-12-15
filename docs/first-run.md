# First-run architecture review

A new machine should lead to a usable desktop, a login prompt or a
console, according to the choices made in the library. If setup stops,
the library should say where it stopped and offer a way forward that
preserves the machine.

## What happens today

| Stage | Owner | Evidence and recovery |
| --- | --- | --- |
| Choose Linux | `Onboarding.swift`, `LibraryModel.Draft` | Distribution determines available desktops. An import bypasses account creation. |
| Prepare disk | `Bundled.prepareDisk`, `ImageBuild` | The builder reports progress. Disk errors offer the build log and a retry. Cancellation waits for the worker before discarding the new machine. |
| Encrypt disk (optional) | `DiskCreation`, `ImageBuild.provision` | New installs only. Confirm a recovery passphrase and optionally save a key for Touch ID. Verify the encrypted copy before creating the account. |
| Create account | `account.rs`, `firstboot` | The service either consumes the account or prompts on tty1. The Mac stores the pending login preference without saving the password. |
| Install desktop | `setup-desktop` | Package and configuration failures leave a pending desktop. Restart and Retry reboots that machine and reuses the existing account. Save any open work first. |
| Start session | `FirstBoot.swift` | Automatic login requires a Wayland socket and the corresponding desktop process under the same UID. Manual GNOME accepts the greeter. Manual Plasma and Hyprland start from tty1, so a live getty is sufficient. Console installs also use getty. |
| Hand over | `LibraryModel.setupDone`, `desk.rs` | Clear the pending preference, request fresh Mesa information and show the shortcut back to macOS. |

The Mac sends a `setup-v1` bridge request every three seconds with a
fresh request ID, desktop and login mode. The agent checks systemd and
matches Wayland sockets to processes owned by the same user. The Mac
requires a frame on a connected output from this boot. A still console
is enough. It can replay the last frame when its window is recreated.

Two missed replies enable the older CLI probe, with one process at a
time. A minute of silence or 90 seconds waiting for the login screen
offers recovery without interrupting an installation.

## Recommended rewrites in order

1. **Track the first desktop frame.** A frame from this boot can still be
   the boot console. Correlate a new compositor session with the next
   presented frame before treating this as a guarantee of visible content.
2. **Give each setup attempt a single Swift owner.** Disk preparation,
   cancellation, process lifetime and selection currently span
   `LibraryModel`, `App`, `ImageBuild` and the global `Machines.current`.
   Pass an immutable machine ID and paths into a worker. Make an actor
   own cancellation and cleanup, with a main-actor view model publishing
   one state. Test rapid cancellation, switching machines, reopening and
   late replies from previous boots. Migrate setup first. The VM renderer,
   input pipeline and library storage can stay in place.
3. **Separate distribution installation from desktop configuration.**
   Keep package lists and package-manager recovery in distribution-specific
   scripts. Give each desktop a small, repeatable configuration and
   validation step. Preserve existing user files. Record the failed step
   and a bounded diagnostic log without credentials. A retry currently
   reruns the installer and can encounter the same package-manager error.
4. **Make the library adaptive.** The 1040 × 680 window and overlay form
   assume a single content size. Move the form into a native sheet with
   keyboard focus restoration, field-level validation and a scrollable
   layout. Test long translated labels, increased text size, VoiceOver,
   reduced motion and keyboard-only completion. Keep the shared SwiftUI
   controls and AppKit integration. A framework replacement would leave
   the lifecycle and accessibility problems unresolved.

## Verification

Run `swift test --package-path host`, `bash guest/tests/firstboot.sh`
and `cargo test --workspace --locked`. The app's `--ui-snapshots DIR`
mode renders staged library states without starting a guest. Those images
exercise layout only.

For a release, exercise fresh and cached images for Arch, Debian, Fedora
and Ubuntu with GNOME, Plasma and console, plus Arch with Hyprland. Include
manual login, an interrupted package transaction, quitting and reopening
during setup, and an imported disk. Check a visible panel or launcher,
launch a real application, verify DNS and audio, then switch to macOS and
back. Repeat on an external display. Keep the guest disk separate from
the user's machines.

During this review, disposable Debian 13 guests booted from a cached base.
GNOME displayed its welcome screen and opened Files. A deliberately failed
Plasma install reported interruption, resumed after restart and opened
Dolphin. The host received Mesa 26.1.6 after installation. Those
desktop runs used intermediate revisions of the development app and
guest kit. A final console run downloaded a fresh Debian 13 image, built
the disk, created the user and reached an automatic tty1 login. Physical
input and the rest of the release matrix remain unverified.
