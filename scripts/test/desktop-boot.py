#!/usr/bin/env python3
"""Run Stella's Desktop Mode startup scripts without touching the user's home or SDDM."""
from pathlib import Path
import subprocess
import tempfile
import unittest

LIB = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamac"


class DesktopBootTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.conf = self.root / "zzt-steamos-temp-login.conf"
        self.session = self.root / "plasma.desktop"
        self.session.touch()

    def boot(self, args):
        (self.root / "cmdline").write_text(args + "\n")
        script = (LIB / "desktop-boot").read_text()
        for parent in ("/proc", "/run", "/usr/share/wayland-sessions", "/etc/sddm.conf.d"):
            script = script.replace(parent + "/", "./")
        subprocess.run(["bash", "-c", script], check=True, cwd=self.root)

    def test_desktop_once(self):
        self.boot("rootwait stella.desktop=1 quiet")
        self.assertEqual(self.conf.read_text(), "[Autologin]\nSession=plasma.desktop\n")
        self.assertEqual(self.conf.stat().st_mode & 0o777, 0o644)
        self.conf.unlink()  # SteamOS cleans up the temporary login after sign-in.
        self.boot("stella.desktop=1")
        self.assertFalse(self.conf.exists(), "Return to Gaming Mode must stay in Gaming Mode")

    def test_other_sessions(self):
        for args in ("quiet", "other.stella.desktop=1", "stella.desktop=10", "stella.desktop=0",
                     "stella.frame_vr=1 stella.desktop=1"):
            self.boot(args)
            self.assertFalse(self.conf.exists())
        self.session.unlink()
        self.boot("stella.desktop=1")
        self.assertFalse(self.conf.exists())

    def flatpak(self, remote):
        script = r"""
            set -euo pipefail
            flatpak() {
                echo "$*" >> "$HOME/calls"
                if [[ $1 == remotes ]]; then echo "$REMOTE"; fi
            }
            source "$SETUP"
            source "$SETUP"
            echo "$PATH"
            echo "$XDG_DATA_DIRS"
        """
        env = dict(PATH="/usr/bin:/bin", HOME=str(self.root), SETUP=str(LIB / "desktop-flatpak"),
                   XDG_DATA_DIRS="/opt/share:/usr/share", REMOTE=remote)
        output = subprocess.check_output(["bash", "-c", script], env=env, text=True)
        path, data = output.splitlines()
        for location in ("/var/lib/flatpak", str(self.root / ".local/share/flatpak")):
            self.assertEqual(path.split(":").count(location + "/exports/bin"), 1)
            self.assertEqual(data.split(":").count(location + "/exports/share"), 1)
        self.assertIn("/opt/share", data.split(":"))
        return (self.root / "calls").read_text().splitlines()

    def test_existing_or_disabled_flathub(self):
        self.assertEqual(self.flatpak("other\nflathub"), ["remotes --show-disabled --columns=name"])

    def test_seed_once(self):
        calls = self.flatpak("other")
        self.assertEqual(calls, ["remotes --show-disabled --columns=name",
                                 "remote-add --user --if-not-exists --from flathub "
                                 "/etc/flatpak/remotes.d/flathub.flatpakrepo"])
        self.assertEqual(self.flatpak(""), calls, "respect later removal of the remote")


if __name__ == "__main__":
    unittest.main()
