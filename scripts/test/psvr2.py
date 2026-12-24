#!/usr/bin/env python3
"""Exercise the Mac USB/IP protocol and SteamOS VR setup without hardware."""
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
LIB = ROOT / "guest/layer/usr/lib"
BRIDGE = ROOT / "host/launcher/Sources/CPSVR2"
usb = runpy.run_path(str(LIB / "steamac/stella-psvr2"))
vr = runpy.run_path(str(LIB / "steamac/stella-vr"))


def write(path, data):
    path.parent.mkdir(exist_ok=True, parents=True)
    path.write_bytes(data.encode() if isinstance(data, str) else data)


class PSVR2Test(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def test_usbip_protocol(self):
        test = self.root / "protocol"
        subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", BRIDGE,
                        BRIDGE / "USBIP.c", Path(__file__).with_suffix(".c"), "-o", test], check=True)
        subprocess.run([test], timeout=10, check=True)

    def test_optical_tracking(self):
        test = self.root / "sense-tracking"
        driver = ROOT / "guest/psvr2"
        subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", driver,
                        Path(__file__).with_name("sense-tracking.c"),
                        driver / "sense_tracking.c", "-lm", "-o", test], check=True)
        subprocess.run([test], timeout=10, check=True)

    def test_import(self):
        controller = self.root / "vhci"
        write(controller / "status", "hub port sta spd dev sockfd local_busid\n"
              "hs 0000 004 000 00000000 000000 0-0\nss 0008 006 005 00010002 000003 2-1\n"
              "ss 0009 004 000 00000000 000000 0-0\n")
        a, b = socket.socketpair()
        with a, b:
            a.sendall(b"NOPE")
            self.assertIsNone(usb["attach"](b, controller))
            self.assertFalse((controller / "attach").exists())
            a.sendall(b"SVR2")
            self.assertEqual(usb["attach"](b, controller), 9)
            self.assertEqual((controller / "attach").read_text(), f"9 {b.fileno()} 65537 5\n")
            self.assertTrue(b.getblocking())
            write(controller / "status", "ss 0008 006 005 00010002 000003 2-1\n")
            a.sendall(b"SVR2")
            with self.assertRaises(OSError):
                usb["attach"](b, controller)

    def test_status(self):
        dev = self.root / "bus/usb/devices/2-1"
        write(dev / "idVendor", "054c\n")
        write(dev / "idProduct", "0cde\n")
        write(self.root / "class/drm/card0-Virtual-2/modes", "4000x2040\n")
        for name in ("0005:054C:0E46.0003", "0003:054C:0E45.0004"):
            (self.root / "bus/hid/devices" / name).mkdir(parents=True)
        self.assertEqual(set(vr["devices"](self.root)), {"usb", "panel", "right"})
        write(self.root / "42/comm", "steam\n")
        write(self.root / "42/cmdline", "steam\0-deckard\0-vrgamepadui\0")
        self.assertEqual(vr["session"](self.root), ["frame", "steam"])
        write(self.root / "42/cmdline", "steam\0-deckard\0")
        self.assertEqual(vr["session"](self.root), ["steam"])

    def test_sense_activation(self):
        # A Bluetooth device can exist without a driver claiming it.
        for pid in ("0E45", "0E46"):
            (self.root / f"bus/hid/devices/0005:054C:{pid}.0001").mkdir(parents=True)
        self.assertEqual(set(vr["devices"](self.root)), {"left", "right"})
        write(self.root / "12/comm", "vrserver\n")
        write(self.root / "13/comm", "steam\n")
        write(self.root / "13/task/21/comm", "stella-sense-l\n")
        self.assertEqual(vr["session"](self.root), ["steam", "vrserver"])
        write(self.root / "12/task/22/comm", "stella-sense-r\n")
        self.assertEqual(vr["session"](self.root), ["right-active", "steam", "vrserver"])
        write(self.root / "12/task/23/comm", "stella-sense-l\n")
        self.assertEqual(vr["session"](self.root), ["left-active", "right-active", "steam", "vrserver"])
        write(self.root / "12/task/22/comm", "sense-wait-r\n")
        self.assertEqual(vr["session"](self.root), ["left-active", "right-search", "steam", "vrserver"])

    def test_native_driver(self):
        home, bundled, deckard = self.root / "home", self.root / "vr", self.root / "deckard"
        for binary in ("vrstartup", "vrcmd", "vrpathreg"):
            write(bundled / vr["BIN"] / binary, "")
        write(deckard / "steamvr_first_init.sh", "")
        write(home / ".local/share/Steam/config/loginusers.vdf", '"AllowAutoLogin" "1"')
        folder = self.root / "plugin"
        write(folder / "driver.vrdrivermanifest", '{"name":"psvr2"}')
        driver = folder / vr["BIN"] / "driver_psvr2.so"
        prefix = b"\x7fELF\x02\x01" + bytes(10) + b"\x03\x00"
        write(driver, prefix + b"\x3e\x00")  # x86-64
        state = lambda: set(vr["setup"](home, bundled, deckard, folder))
        self.assertEqual(state(), {"native", "remembered"})
        write(driver, prefix + b"\xb7\x00")
        self.assertIn("register", state())
        write(home / ".config/openvr/openvrpaths.vrpath", json.dumps({"external_drivers": [str(folder)]}))
        self.assertEqual(state(), {"native", "remembered", "driver", "registered"})
        write(folder / "driver.vrdrivermanifest", '{"name":"../bad"}')
        self.assertNotIn("driver", state())

    def test_frame_preflight_and_actions(self):
        prepare = vr["prepare"]
        ready = {"remembered", "native", "driver"}
        with patch.dict(prepare.__globals__, setup=lambda _: ready, devices=lambda: ["usb", "panel"],
                        direct_display=Mock(return_value=True)):
            self.assertTrue(prepare(self.root, self.root))
            self.assertTrue((self.root / "stella-frame-active").is_file())
            ready.remove("driver")
            self.assertFalse(prepare(self.root, self.root))
        with patch("subprocess.run") as run:
            with self.assertRaises(ValueError):
                vr["request"]("launch anything", {"steam"})
            with self.assertRaises(ValueError):
                vr["request"]("register", set())
            run.assert_not_called()
            vr["request"]("launch", {"steam"})
            self.assertEqual(run.call_args.args[0], ["/usr/bin/steam", "steam://run/250820"])
            vr["request"]("register", {"register"})
            self.assertEqual(run.call_args.args[0][0], vr["BUNDLED"] / vr["BIN"] / "vrpathreg")
            self.assertEqual(run.call_args.args[0][-2:], ["adddriver", vr["PLUGIN"]])
            vr["request"]("remove", {"registered"})
            self.assertEqual(run.call_args.args[0][-2:], ["removedriver", vr["PLUGIN"]])

    def test_dashboard_without_controllers(self):
        ready = {"frame", "overlay", "vrserver", "vrcompositor", "vrdashboard"}
        with patch("subprocess.run") as run:
            for missing in ready:
                with self.assertRaises(ValueError):
                    vr["request"]("dashboard", ready - {missing})
            with self.assertRaises(ValueError):
                vr["request"]("recenter --resetroomsetup", ready)
            run.assert_not_called()
            vr["request"]("dashboard", ready)
            vr["request"]("recenter", ready)
            self.assertEqual([c.args[0][-1] for c in run.call_args_list],
                             ["--showdashboard", "--hidedashboard", "--recenter", "--showdashboard"])
            for c in run.call_args_list:
                self.assertEqual(c.args[0][0], vr["BUNDLED"] / vr["BIN"] / "vrcmd")
                self.assertEqual(c.kwargs["env"]["VR_OVERRIDE"], "/opt/steamvr")
            run.side_effect = [None, subprocess.TimeoutExpired("vrcmd", 3), None]
            with self.assertRaises(subprocess.TimeoutExpired):
                vr["request"]("recenter", ready)
            self.assertEqual(run.call_args.args[0][-1], "--showdashboard")

    def test_pc_steamvr_keeps_its_registry(self):
        pc_registry = self.root / ".config/openvr/openvrpaths.vrpath"
        steam = {"runtime": ["/steamapps/common/SteamVR", "/opt/steamvr"],
                 "external_drivers": [str(vr["PLUGIN"])], "log": ["/tmp/vr-logs"]}
        write(pc_registry, json.dumps(steam))
        vr["configure_frame"](self.root)
        self.assertEqual(json.loads(pc_registry.read_text()), steam)
        folder = self.root / ".config/stella/psvr2"
        local = json.loads((folder / "openvrpaths.vrpath").read_text())
        self.assertEqual(local["runtime"], ["/opt/steamvr"])
        self.assertEqual(local["config"], [str(folder)])
        self.assertEqual(local["external_drivers"], steam["external_drivers"])
        self.assertEqual(local["log"], steam["log"])

    def test_frame_profile(self):
        configure = vr["configure_frame"]
        ordinary = self.root / ".local/share/Steam/config/steamvr.vrsettings"
        profile = self.root / ".config/stella/psvr2/steamvr.vrsettings"
        write(ordinary, '{"steamvr":{"enableLinuxVulkanAsync":false}}')
        configure(self.root)
        values = json.loads(profile.read_text())
        self.assertTrue(values["steamvr"]["enableLinuxVulkanAsync"])
        self.assertFalse(values["driver_cv"]["enable"])
        self.assertFalse(json.loads(ordinary.read_text())["steamvr"]["enableLinuxVulkanAsync"])
        values["steamvr"]["showAdvancedSettings"] = True
        write(profile, json.dumps(values))
        configure(self.root)
        self.assertEqual(values, json.loads(profile.read_text()))
        write(profile, "{")
        with self.assertRaises(ValueError):
            configure(self.root)
        self.assertEqual(profile.read_text(), "{")

    def test_direct_display(self):
        with patch("subprocess.run") as run:
            run.return_value.returncode = 0
            self.assertTrue(vr["direct_display"]())
            self.assertEqual(run.call_args.kwargs["env"]["STELLA_PSVR2_DIRECT"], "1")
            run.return_value.returncode = 1
            self.assertFalse(vr["direct_display"]())
            run.side_effect = subprocess.TimeoutExpired("direct-display", 5)
            self.assertFalse(vr["direct_display"]())

    def test_frame_probe_recovery(self):
        prepare = vr["prepare"]
        marker = self.root / "stella-vr-direct"
        active = self.root / "stella-frame-active"
        probe = Mock(side_effect=[False, True, False])
        with patch.dict(prepare.__globals__, setup=lambda _: {"native", "driver", "remembered"},
                        devices=lambda: {"usb", "panel"}, direct_display=probe), patch("time.sleep"):
            self.assertTrue(prepare(self.root, self.root))
            self.assertTrue(marker.exists())
            self.assertTrue(active.exists())
            active.unlink()
            self.assertTrue(prepare(self.root, self.root))  # no second probe
            self.assertEqual(probe.call_count, 2)
            active.unlink()
            marker.unlink()
            with patch("time.monotonic", side_effect=[0, 0, 0, 9]):
                self.assertFalse(prepare(self.root, self.root))
            self.assertFalse(marker.exists())
            self.assertFalse(active.exists())

    def test_service_links(self):
        for target in ("gamescope-session", "plasma-session"):
            service = LIB / f"systemd/user/{target}.target.wants/stella-vr.service"
            self.assertIn("ConditionKernelCommandLine=stella.psvr2=1", service.read_text())
        frame = LIB / "systemd/user/gamescope-session.target.wants/stella-frame-vr.service"
        self.assertIn("ConditionKernelCommandLine=stella.frame_vr=1", frame.read_text())
        self.assertIn("WorkingDirectory=/opt/steamvr/bin/linuxarm64", frame.read_text())
        self.assertIn("VR_PATHREG_OVERRIDE=%h/.config/stella/psvr2/openvrpaths.vrpath", frame.read_text())
        usb_service = LIB / "systemd/system/multi-user.target.wants/stella-psvr2.service"
        self.assertIn("ConditionKernelCommandLine=stella.psvr2=1", usb_service.read_text())

    def test_gamescope_backend(self):
        # Exercise the real session selection without starting a compositor.
        script = (LIB / "steamos/gamescope-session").read_text()
        script = script.replace("source /usr/lib/steamos/gamescope-cleanup", ":")
        script = script.replace("/usr/lib/steamac/stella-vr --probe", 'echo probe')
        script = script.replace("/usr/lib/steamac/stella-vr --prepare", 'test "$READY" = yes')
        script = script.replace('exec gamescope ', 'printf "%s\\n" "$VR_OVERRIDE" "$VR_PATHREG_OVERRIDE" ')
        args = self.root / "cmdline"
        env = dict(os.environ, XDG_RUNTIME_DIR=str(self.root), STEAMAC_CMDLINE=str(args),
                   HOME=str(self.root), VR_OVERRIDE="", VR_PATHREG_OVERRIDE="")
        for client, boot, ready, session, expected in (
            ("frame", True, True, "gamescope", "openvr"),
            ("frame", True, False, "gamescope", "drm"),
            ("frame", False, True, "gamescope", "drm"),
            ("deck", True, True, "gamescope", "drm"),
            ("frame", True, True, "plasma", "drm"),
        ):
            with self.subTest(client=client, boot=boot, ready=ready, session=session):
                write(args, f"stella.psvr2=1 steamac.steam_client={client} stella.frame_vr={int(boot)}\n")
                env.update(READY="yes" if ready else "no", GAMESCOPE_SESSION_TARGET=f"{session}-session.target",
                           STEAMAC_GAMESCOPE_BACKEND="drm", STEAMAC_GAMESCOPE_EXTRA_ARGS="")
                result = subprocess.run(["bash", "-c", script], env=env, check=True, text=True, capture_output=True)
                flags = result.stdout.splitlines()
                self.assertIn("probe", flags)
                self.assertEqual(flags[flags.index("--backend") + 1], expected)
                self.assertEqual("--vr-session-manager" in flags, expected == "openvr")
                self.assertEqual("/opt/steamvr" in flags, expected == "openvr")
                self.assertEqual(str(self.root / ".config/stella/psvr2/openvrpaths.vrpath") in flags,
                                 expected == "openvr")
                self.assertEqual("--prefer-output" in flags, expected == "drm")
                if expected == "drm":
                    self.assertEqual(flags[flags.index("--prefer-output") + 1], "Virtual-1")
        write(args, "steamac.steam_client=frame\n")
        result = subprocess.run(["bash", "-c", script], env=env, check=True, text=True, capture_output=True)
        self.assertNotIn("--prefer-output", result.stdout)
        self.assertNotIn("probe", result.stdout)


if __name__ == "__main__":
    unittest.main()
