# PS VR2 guest support

[User setup](../../features.md#playstation-vr2-and-steam-frame) is in Settings → VR. The hardware bridge and requesting a Frame session are independent choices.

## Build

The layer step in `scripts/build-image.sh` builds the driver on ARM64 using the project's Debian snapshot and a separate Docker build stage. It verifies source archives for [Monado](https://gitlab.freedesktop.org/monado/monado/-/tree/5654211edea30a2a5d45dd1db84a0af883d8a6e2) and [Ceres Solver](https://github.com/ceres-solver/ceres-solver/releases/tag/2.2.0). Ceres is linked statically for Sense tracking. The enabled Monado hardware drivers are PSVR2 and PSSENSE. SteamOS supplies SteamVR, libusb, udev and the C++ runtime.

The layer installs the plugin, resources, source revisions and license notices under `/usr/lib/steamac/psvr2`. Its SteamVR entry point is `bin/linuxarm64/driver_monado.so`. Registration is an explicit per-user action through the ARM64 vrpathreg in SteamOS. A matching kernel, layer and launcher are required. For release packaging follow [the runtime update procedure](../../scripts/ci/README.md#updating-the-runtime).

## Connections

- The launcher only enables its private vsock mapping with PS VR2 sharing on. The guest importer connects to host CID 2, port 3240. A four-byte SVR2 greeting means the host opened the vendor interfaces on a Sony 054c:0cde SuperSpeed device. The importer passes the stream to Linux vhci_hcd. There is no network listener or host device list. From that point the transport uses [USB/IP submit and unlink messages](https://docs.kernel.org/usb/usbip_protocol.html). macOS retains the physical HID and audio interfaces. Isochronous audio is unsupported.
- fx.pad5 and fx.pad6 carry the two Sense devices (054c:0e45 and 054c:0e46) through the existing UHID agent. The guest receives Bluetooth bus identity, HID descriptors and input, output and feature reports. macOS owns pairing. SteamOS does not require a Bluetooth adapter.
- Monado assigns a stable serial to each Sense slot. SteamVR uses the two hand roles, input profile and render models from the bundled Frame controller driver. Controllers are probed at session startup. Each hand uses inertial orientation with yaw aligned on its first optical fix and on a seated reset.
- The session agent reports `left` and `right` for Bluetooth devices visible to Linux. A live detector and IMU give `left-search` or `right-search`. The agent adds `left-active` or `right-active` only while the corresponding SteamVR pose thread reports a valid optical pose. Thread names are local to the running vrserver and disappear on shutdown. No motion data or Bluetooth addresses cross the status port.
- Kernel patch 0010 marks the SNY C207 virtual connector non-desktop. Gamescope prefers Virtual-1 for the normal window. When no app uses the headset connector, the launcher can draw the SteamOS window as a fixed screen in both eyes with approximate lens correction. A native stereo frame bypasses this correction. The Mac desktop is never captured.
- Kernel patch 0011 preserves the USB/IP scatterlist hint in the submit message without setting a local DMA flag. This matters when a VR app cancels outstanding large reads during shutdown.
- The unprivileged session agent reports device and driver status on stella.vr. It accepts only fixed requests. The USB importer runs separately with write access to the virtual USB controller. Both services require stella.psvr2=1.
- The launcher consumes the headset restart request before starting the VM. With stella.frame_vr=1, the guest checks for a remembered sign-in, a registered ARM64 driver, the panel and the USB device before switching Gaming Mode to the OpenVR backend. The dedicated user service starts Valve’s ARM64 runtime without the physical Frame’s firmware or power services. Missing prerequisites leave gamescope on its regular backend.
- Before Gamescope takes DRM master, the direct-display probe checks the Vulkan device for a 4000 × 2040 mode. The launcher uses the result for that session and checks again on a headset boot. The Mesa patch opens card0 for this probe and for the Frame compositor. Games continue using the render node.
- Only the headset boot uses MoltenVK’s specialized compute queue. The Frame compositor requests asynchronous rendering in its own profile under `~/.config/stella/psvr2`. Venus uses normal queue priority and a synchronous presentation path for this compositor. Dashboard clients exchange DRM timeline sync objects through opaque file descriptors. The custom border color extension name is available to the compositor with the actual supported feature bits.
- The service excludes the Frame’s Qualcomm motion estimator and the Gamescope swapchain layer from the direct display path. PS VR2 pose data comes from Monado. The initial brightness is 35%. The Mac window previews the left eye while the headset receives the unmodified stereo scanout.
- The Monado patch forwards the headset’s wear sensor to SteamVR’s `/proximity` input and supports shutdown with either or both Sense controllers absent.
- macOS keeps USB HID interface 0. On PS VR2 boots the launcher adds `usbhid.quirks=0x054c:0x0cde:0x00000004` to keep Linux from polling its interrupt endpoint. A failed clear-halt on that endpoint would reset the whole USB device, disconnecting SteamVR's tracking interfaces. This setting does not apply to the Bluetooth Sense controllers.
- The headset computes its pose on board. The driver reads the pose and inertial reports independently. It skips the raw camera and diagnostic dumps by default, saving about 96 MiB/s in testing. If the last pose is more than 100 ms old or the last inertial sample is more than 50 ms old, the driver stops predicting motion and reports lost tracking until new samples arrive.
- The Frame service, Gamescope and Steam use the OS runtime at `/opt/steamvr` for this session. [OpenVR’s path registry override](https://github.com/ValveSoftware/openvr/blob/master/src/vrcore/vrpathregistry_public.cpp) points them at a copy of the registered driver list under `~/.config/stella/psvr2`. Installing PC SteamVR from the Steam library leaves the ARM64 session usable, and the PC runtime list is preserved.
- When Steam and the compositor report a running dashboard, Stella asks the ARM64 vrcmd to show it once. The user can show or recenter the dashboard again in Settings → VR. These requests only run in the headset session.

## Experimental Sense position tracking

The native plugin reads the headset’s LED detector on endpoint `0x89`. It uses the reported bounding boxes and exposure timestamps. Raw camera streaming stays off. Each controller receives a timed PRESCAN pulse schedule through its existing HID output channel. Left and right use alternate exposures at about 30 samples per second per hand. The driver varies the initial phase until it sees two consistent matches. A lost controller automatically returns to this search.

`sense_tracking.c` accepts correspondences from the lower stereo pair. It rejects steady lights, triangulates nearby rays and fits a 68 mm radius shell to at least four distinct observations. The SteamVR driver transforms the ring centre into tracking space at exposure time and limits velocity prediction to 33 ms. It marks tracking out of range after 130 ms without a fix. There is no fixed hand position fallback. The upper cameras are unused. The centre of the tracked ring approximates the grip and the reference camera geometry can differ from a specific headset.

Protocol references include the [PS VR2 detector layout by Ctrl-Win-Shift-B](https://github.com/ctrl-shift-win-b/PSVR2-Documentation/blob/main/PSVR2_DATASHEET_COMPACT.md) and the [Monado Sense driver](https://monado.pages.freedesktop.org/monado/group__drv__pssense.html). Nominal optical parameters use the [PSVR2HT stereo calibration](https://github.com/SideWayy/psvr2ht/blob/main/data/calib/psvr2-20261016.json) and its [fisheye model](https://github.com/SideWayy/psvr2ht/blob/main/capture/psvr2_capture/include/psvr2ht/capture.hpp) scaled to the 508 × 508 detector grid. Real ring acquisition and positional accuracy remain unverified. Synthetic tests exercise the solver, clock acquisition and recovery independently of the hardware.

## Verification

Run `python3 scripts/test/psvr2.py` and on a Mac also run `python3 scripts/test/hid-passthrough.py` and the launcher's `--selftest-settings` and `--headless --selftest-display`. The kernel smoke test checks the USB controller and SuperSpeed ports. The display test verifies upright images and black borders in both lenses.

With hardware, start full screen on a monitor whose resolution differs from the saved window size. Stella defers window-driven display changes until the regular session is ready. In Frame VR it scales only the Mac mirror because a virtio display hotplug can invalidate the headset modes. Check that SteamOS reports `direct` in the regular window and `overlay` in Frame VR. The second scanout should remain at 4000 × 2040 as the window changes size.

For a stationary test, log `--perf-stats` for at least two minutes. Check that USB reports continue while the dashboard is open and during display standby. The PS VR2 normally sends about 60 poses per second. The log records packet rates and bandwidth without sensor values. A view that keeps moving with the headset stationary or a sustained drop to zero USB reports indicates a tracking failure.

For a controller test, power on both hands before opening Frame VR. Check that vrserver activates distinct `Stella-PSVR2-Sense-L` and `Stella-PSVR2-Sense-R` devices and loads the Frame profile. Present both rings to the lower cameras and wait for both optical indicators in Settings. With the headset stationary, move one hand at a time forward, sideways and vertically. Then hold both hands still and turn your head. Verify that the virtual controllers stay in place in the room. Cover a ring and check that its status clears and then recovers when uncovered. Rotate each wrist independently and select an item with each trigger.

For a dedicated preview bundle, set the boolean `StellaFrameVRPreview` in its Info.plist before signing. This defaults **Open in Frame VR when the headset is connected** to on. The launcher still requires headset sharing, the Frame client and an extended PS VR2 display. The guest checks the driver and the Steam login before starting the compositor. Standard bundles omit this key.

Verify hot-plug, both controllers in both connection orders, suspend and resume, then unplug and reconnect the headset. Check the tracking view, dashboard controls and return to the regular window after reboot. `--perf-stats` logs headset submissions separately from Mac window frames. A manual SIGUSR1 frame dump includes `-headset.png` when the headset scanout is active. For diagnostics in SteamOS, check the USB and user session journals.

```sh
journalctl -b -u stella-psvr2
journalctl --user -b -u stella-vr -u stella-frame-vr -u gamescope-session
cat /sys/devices/platform/vhci_hcd.0/status
cat /sys/class/drm/card*-*/modes
```
