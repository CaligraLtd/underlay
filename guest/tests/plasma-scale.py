"""Initial Plasma scale selection and one-time activation."""
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch

script = Path(__file__).resolve().parents[1] / "underlay-guest/desktop/plasma/first-scale.py"
setup = runpy.run_path(str(script))
panel = dict(name="Virtual-1", enabled=True, connected=True, scale=2.45,
             size=dict(width=3024, height=1964), sizeMM=dict(width=301, height=196))


class InitialScale(unittest.TestCase):
    def test_select_panel(self):
        retina = setup["retina"]
        self.assertTrue(retina([panel, dict(panel, enabled=False)]))
        self.assertFalse(retina([]))
        self.assertFalse(retina([panel, dict(panel, name="Virtual-2")]))
        for change in (dict(name="Virtual-2"), dict(scale=2), dict(scale=1.5),
                       dict(connected=False), dict(enabled=False),
                       dict(size=dict(width=1920, height=1080)),
                       dict(sizeMM=dict(width=600, height=400)),
                       dict(sizeMM=dict(width=0, height=196))):
            with self.subTest(change=change):
                self.assertFalse(retina([dict(panel, **change)]))

    def test_one_login(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)):
            entry = Path(tmp) / ".config/autostart/underlay-scale.desktop"
            entry.parent.mkdir(parents=True)
            for data in (b"{}", b"invalid", b'{"outputs":[null]}', json.dumps(dict(outputs=[panel]))):
                entry.touch()
                with patch.object(subprocess, "check_output", return_value=data) as query, \
                     patch.object(subprocess, "run") as apply:
                    setup["main"]()
                    self.assertFalse(entry.exists())
                    setup["main"]()
                    query.assert_called_once()
                    if isinstance(data, str):
                        apply.assert_called_once_with(["kscreen-doctor", "output.Virtual-1.scale.2"],
                                                      check=True, timeout=5)
                    else:
                        apply.assert_not_called()


if __name__ == "__main__":
    unittest.main()
