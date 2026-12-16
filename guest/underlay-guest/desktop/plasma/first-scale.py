"""Choose an initial Plasma scale on a single built-in Retina display."""
import json
from pathlib import Path
import subprocess


def retina(outputs):
    active = [o for o in outputs if o.get("connected") and o.get("enabled")]
    if len(active) != 1:
        return False
    output = active[0]
    # The Mac reserves slot 0 for its own panel even with the lid closed.
    if output.get("name") != "Virtual-1" or output.get("scale", 0) <= 2:
        return False
    size, mm = output["size"], output["sizeMM"]
    # Leave low-resolution modes alone. Older GTK clients render at the
    # next integer scale, so fractional scaling above 2 costs a 3x buffer.
    return (min(size["width"], size["height"]) >= 1600 and
            all(0 < mm[k] and size[k] * 25.4 >= mm[k] * 210 for k in ("width", "height")))


def main():
    # setup-desktop installs this entry only for a new profile. Consume it
    # even if the display is disconnected or KScreen isn't available.
    entry = Path.home() / ".config/autostart/underlay-scale.desktop"
    try:
        entry.unlink()
    except FileNotFoundError:
        return
    try:
        data = subprocess.check_output(["kscreen-doctor", "-j"], timeout=5)
        if retina(json.loads(data)["outputs"]):
            subprocess.run(["kscreen-doctor", "output.Virtual-1.scale.2"], check=True, timeout=5)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError) as error:
        print(f"Underlay: keeping Plasma's display settings ({error})")


if __name__ == "__main__":
    main()
