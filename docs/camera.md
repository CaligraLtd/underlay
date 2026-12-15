# Camera sharing

Start the machine and open its sharing settings. Turn on **Share the built-in
camera** and grant macOS camera access. Choose **Underlay Camera** in Linux.
Any process with access to that video device, including guest root, can
request video until you turn sharing off. Closing settings leaves the call
running. Sleep, switching macOS users, suspension and restarting the VM
end sharing. The next boot needs a fresh grant even if macOS remembers
its permission. Custom command-line launches do not receive a grant.

The camera uses a separate relay from USB. The app checks the peer PID
against the launched helper before sending a greeting. A systemd socket
reserves vsock port 905 and starts a receiver on connection. The receiver
checks the host CID and greeting, then loads v4l2loopback. No camera
capture starts until a Linux app requests frames. The Mac replies with
one 1280 × 720 NV12 frame per request. The receiver converts to planar
YUV420 and clears both buffers between sessions. The module may remain
loaded and the video node can remain visible after sharing ends.

## Guest requirements

New release images include the optional module. On existing Arch machines
with the app repository enabled, run `sudo pacman -Syu underlay-camera`
and restart Linux. Imported distributions use the app's kit at boot.
Check `systemctl status underlay-webcam.socket`, `uname -r` and
`modinfo -F vermagic v4l2loopback` if video is unavailable. The receiver
needs systemd, udev and libkmod. Drivers or policies supplied by a
distribution can affect module loading.

The release carries matching kernel and header packages into the guest
build job. Only the built module ships in the camera package. For a kernel
upgrade, update `_kernel` and bump `pkgrel` in
`guest/underlay-camera/PKGBUILD`. The recipe verifies the headers and
module release. The patch for new readers applies only to the loopback
device named Underlay Camera.

## Verification and provenance

`swift test --package-path host --filter WebcamTests` checks consent,
peer identity, cancellation, deadlines and synthetic pixel packing.
`guest/tests/kit.sh` exercises module inclusion and rollback. Neither
requires a physical camera. Before release, test real application capture,
the last reader closing, fast user switching, sleep, deny, revoke and
disconnect on both Arch and an imported guest. Observe the camera
indicator and confirm that a fresh reader sees no previous session frame.

Adapted from [Robert Borg's PR #5](https://github.com/seg6/underlay/pull/5)
at `76d2ad8834b434acf7714e1d11d172b4e53528cc`, GPL-3.0-only. This includes
the Swift capture and socket code, guest C receiver, systemd and udev
configuration, protocol and packaging changes, fresh-frame patch and
tests. The module source comes from
[v4l2loopback 0.15.4](https://github.com/v4l2loopback/v4l2loopback/tree/v0.15.4)
under GPL-2.0-or-later. Its source URL and SHA-256 are pinned in the recipe.
