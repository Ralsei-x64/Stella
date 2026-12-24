# Stella features

Stella runs SteamOS in a local virtual machine on an Apple silicon Mac. SteamOS manages your Steam account, library, and games. The macOS app manages the virtual machine and connects it to the Mac’s display, GPU, input devices, and speakers.

## From first launch to your library

Choose **Install SteamOS** or **Use an Existing Disk**. Stella can open an existing FX Steam Launcher disk in place. When creating a disk, Stella downloads Valve’s SteamOS image, verifies its signature, and writes it to a disk image on your Mac. That image keeps your Steam installation, settings, and locally installed games between sessions. You can stop the download and resume it later.

Stella starts Steam in Gaming Mode by default. Select **Boot to Desktop Mode** during setup or under **Settings → General** to start in KDE Plasma on the next boot. **Return to Gaming Mode** switches back for the rest of the session. Steam’s power menu also offers **Switch to Desktop**. A dedicated Frame VR boot takes priority over the desktop preference.

### Flatpak apps

In Desktop Mode, open **Discover** and choose an app from Flathub. Look for apps that support ARM64 (aarch64). Installed apps appear in Plasma’s application launcher. You can also use Konsole to run `flatpak remote-ls flathub --app`, then `flatpak install --user flathub APP_ID` and `flatpak run APP_ID` with the app’s ID. Flatpak keeps your installations on the SteamOS disk between boots.

## CPU and unified memory

Under **Settings → Advanced → CPU core count**, choose **Custom** and enter the number of virtual cores SteamOS can use.

The **Memory** menu offers three modes. **Automatic** picks the guest RAM and graphics budget for your Mac. **Balanced (custom RAM)** lets you type a guest RAM size while Stella calculates VRAM. **Advanced** remembers separate RAM and VRAM values. Enter either in whole MiB. For example, enter `24576` for a 24 GiB VRAM budget. Vulkan games see up to the heap size the Mac’s graphics driver provides. These settings take effect on the next SteamOS start.

## Additional storage

Open **Settings → Advanced → Manage Drives… → Add Drive…**. Choose a source, give it a name, and review it. Changes take effect the next time SteamOS starts.

| Source | What SteamOS receives |
| --- | --- |
| Virtual disk | A sparse ext4 disk, sized from 1 to 8192 GiB. It uses Mac storage as you fill it and is registered as a Steam library on first use. |
| Mounted Mac volume | The files on an external volume, shared live with Finder. |
| Mac folder | The contents of one directory, mounted at the path shown in the wizard. |
| Raw physical disk | The whole external disk, including its partition table. Unmount its volumes in Disk Utility and keep the device connected. macOS may request authorization. Raw mode supports 512-byte logical sectors. |

Mounted volumes, folders, and raw disks default to read-only. Enable writes in the wizard if SteamOS should change their contents. Managed disks and shared folders appear under `/run/media/stella/`. Raw disks appear as block devices in SteamOS.

Clear **Attach on startup** to disconnect a drive on the next boot. The drive’s menu can move a Stella-created image to the Mac Trash once it is idle. **Remove from Stella** forgets a shared folder or external disk and preserves its contents.

## How a game reaches the screen

For compatible Windows games, Proton provides the Windows environment inside SteamOS. FEX translates x86 instructions so that code can run on Apple silicon. The graphics path depends on the API the game uses.

| Game graphics API | How Stella renders it |
| --- | --- |
| Vulkan | The Venus virtual GPU forwards Vulkan commands to the Mac, where KosmicKrisp or MoltenVK translates them to Metal. |
| Direct3D 9, 10, or 11 | DXVK translates Direct3D to Vulkan, which follows the same path to Metal. |
| Direct3D 12 | vkd3d-proton translates Direct3D 12 to Vulkan. |
| Direct3D 10 or 11 with DXMT selected | DXMT sends Metal work directly to the Mac. Enable **Allow DXMT** in Advanced settings and restart the VM before using this path. |

## Per-game compatibility

**Settings → Shaders** controls the shared shader cache, background compilation indicator, and asynchronous compilation. You can clear one game’s shaders or the entire cache. Clearing a cache can cause stutter the next time a game compiles those shaders.

Under **Settings → Compatibility**, click **Compatibility…** beside a title. Open **Preset** and look under **For this game** for its compatibility settings. Choose a preset, inspect the values, then click **Apply**. Each title keeps its own settings.

| Game | What its preset does |
| --- | --- |
| Titanfall 2 | Uses DXMT with KosmicKrisp. A second preset disables microphone capture for stalls when the game opens voice input. Game audio stays on. |
| DOOM Eternal | Uses Vulkan with KosmicKrisp and reports an AMD Radeon RX 6800 XT. Stella’s SteamOS launcher starts the game executable directly. |
| Lay of the Land | Uses Vulkan with KosmicKrisp, exposes 64-bit atomics, and reports Shader Model 6.6. This configuration rendered a world on an M4 Max. |
| PRAGMATA | Uses Vulkan with KosmicKrisp, exposes 64-bit atomics, and reports feature level 12.1 and Shader Model 6.6. This preset is experimental. The game may still show its unsupported GPU warning. |
| The Exit 8 | Selects Vulkan with KosmicKrisp, the combination used in local play sessions. |
| Dragon’s Dogma 2 | Selects Vulkan with KosmicKrisp. SteamOS enables feature level 12.1 and Shader Model 6.6 after checking the driver for 64-bit buffer and image atomics. |

- **Graphics** selects the renderer, Vulkan driver, reported GPU identity, shader model, feature level, and 64-bit atomics. Changing the reported GPU identity can help with an adapter check. Rendering still depends on the features the driver implements.
- Each game in **Settings → Compatibility** has a **Microphone** checkbox. Clear it to block voice capture for that game on its next launch. Game audio still plays. **Runtime** also offers this switch, the DirectX 12 frame-rate limit, the DXVK performance overlay, and Proton logging.
- **My presets…** saves the current settings for reuse with another title. Stella prompts when a change needs Steam to restart. A host Vulkan driver change takes effect on a VM restart.

## Displays, controls, and sound

With **Settings → Display → Guest display follows the window size** enabled, SteamOS resizes with the window. In fullscreen, Stella uses the active monitor’s pixel dimensions within the virtual display’s limits. On a MacBook you can choose whether to use the area behind the notch.

Under **Settings → Display → Refresh rate**, select a fixed rate up to **360 Hz** or **Match Display**. Restart the VM to apply the choice. Match Display follows the screen containing the Stella window as you move it, even at a fixed guest resolution. On variable-refresh displays it uses the fastest refresh the active mode reports. The virtual display rate applies in Gaming Mode and Desktop Mode. Actual game frame rates depend on the game and hardware.

Stella leaves Bluetooth microphones off by default to preserve stereo playback on AirPods and other headsets. For voice chat, choose the Mac’s built-in microphone or a USB microphone in macOS Sound settings. If a Bluetooth headset is the selected input, SteamOS receives silence until you choose another input or enable **Settings → Sound → Allow Bluetooth microphone** and restart the VM. Using a headset microphone can lower playback quality.

**Close overlay apps while Stella runs** is an optional Display setting for direct Metal presentation. It quits Alcove while Stella is visible in fullscreen and reopens it when you leave that Space, turn the setting off, or quit Stella. It only reopens an app Stella closed.

**Settings → General → Share Mac battery with SteamOS** is on by default. SteamOS shows the MacBook’s battery percentage and charging status. Turning it off removes the battery from SteamOS immediately. Macs without an internal battery leave the indicator hidden.

With Discord open on your Mac, **Settings → General → Discord Rich Presence** shows **Steam Library** while you browse Steam and the game title and Steam cover art while you play, with Stella’s logo as a small badge. Both cards show elapsed time and link to Stella’s GitHub repository. Discord shows the **Stella on GitHub** button to other people viewing your activity. You can turn it off during a game.

The pointer follows the Mac cursor in Steam. Games can capture it for relative movement, such as looking around in first person. **Settings → Mouse** controls capture and cursor size. **Controller** maps connected gamepads for SteamOS, and **Sound** lets playback follow the Mac’s default output or use a specific device.

## PlayStation VR2 and Steam Frame

**Settings → VR** controls experimental headset sharing. It starts off. The Mac needs a powered PS VR2 PC adapter, a USB 3 connection and a DisplayPort connection. A Mac that cannot drive the headset as a separate display cannot present the VR view.

1. Connect the adapter, power on the headset and open **Mac Displays**. Extend the desktop to **PS VR2** at 4000 × 2040. Keep another display as the main display. Use 120 Hz if available.
2. Choose **Enable PS VR2 and Select Steam Frame**. If Frame is already selected, turn on **PlayStation VR2**. Restart the VM. Switching to Valve’s ARM64 Frame client may download about 1 GB. Sign in with **Remember me** in Gaming Mode.
3. Return to **Settings → VR**. Check the Mac and SteamOS columns. **Show SteamOS in both eyes** puts the same SteamOS window in each lens, including the Frame client. This fixed screen follows your head. It has no positional tracking and needs no SteamVR registration. Turn it off in this tab to leave the panel blank until a VR app uses it.
4. For immersive VR, select **Register PS VR2 Driver** once. This adds the included [Monado SteamVR plugin](https://monado.freedesktop.org/steamvr.html) to the SteamOS user’s driver list. You can remove it from the same tab.
5. When the headset and driver checks pass, choose **Restart in Frame VR**. This starts the native SteamVR included in SteamOS before the Steam interface so it can take control of the headset display. Put on the headset and move it to wake SteamVR. The Mac window shows the left eye. If you only see the background, choose **Show Steam Dashboard** or face forward and select **Recenter View** in **Settings → VR**. **Restart in Window** returns to the regular session. You can switch the Steam client back in **Advanced**.
6. To use the Sense controllers, pair both in **Mac Bluetooth**, enable **Share Sense controllers** and turn them on before starting Frame VR. They stay paired with macOS and leave the four regular gamepad slots available. If you connected one after startup, choose **Restart in Frame VR**.
7. Hold the controllers apart, pointed forward and slightly below eye level for several seconds. Check **Settings → VR → Optical tracking**. Each checkmark means SteamVR has a measured position and wrist rotation for that hand. Bluetooth and SteamOS detection alone are insufficient. If tracking drops, bring the ring back into view of both lower cameras.

Use either trigger to select items in the dashboard. The PS buttons map to System, Cross and Circle to A and B, and Square and Triangle to D-pad left and up. If pointing drifts, face forward with both controllers pointing ahead and choose **Recenter View**.

**Experimental Sense tracking** uses the headset’s infrared detector for position and each controller’s motion sensors for rotation. Only the overlapping view of the lower camera pair is supported. Hands outside that area, occluded rings and strong infrared sources can interrupt tracking. The preview uses a reference camera calibration. Accuracy on physical controllers still needs verification.

**Open in Frame VR when the headset is connected** starts an immersive session when you launch Stella with PS VR2 sharing and the Frame client enabled. The dedicated VR preview enables this option by default. Standard Stella leaves it off. A regular VM restart always returns to the window.

**SteamVR direct mode is experimental.** The headset session uses MoltenVK for one boot and keeps a separate SteamVR profile in `~/.config/stella/psvr2` in SteamOS. The virtual display resolution stays fixed while the Mac window scales the mirror. A normal restart restores your selected graphics driver. If the headset is missing at startup, Stella returns to the regular window. The dashboard can enter standby when the headset rests on a desk. The Mac panel’s refresh rate can be higher than the frame rate the VM delivers.

For manual setup, enable only **PlayStation VR2** and keep your current Steam client. The command-line equivalents are `--psvr2` and `--no-psvr2`. Add `--steam-client frame` to select Frame for that launch. Headless sessions have no Mac display window or controller input. `--no-gamepad` also disables Sense input.

The display row reports the Mac panel and the guest’s reserved virtual connector separately. A green check confirms detection. Tracking, compositor output and controller behavior still depend on the headset, the driver and virtual GPU support. Audio follows Stella’s regular **Sound** settings. The guest receives no access to other Bluetooth devices or USB ports. See [driver build and verification](guest/psvr2/README.md).

## Storage, suspend, and streaming

- **Storage.** In **Settings → Advanced**, **Grow Disk…** adds room inside SteamOS. After uninstalling games, **Reclaim Disk Space…** can return unused blocks to an APFS volume. You can also share a Mac folder and register it as a Steam library.
- **Suspend.** In **Settings → General**, choose what happens when the window closes. Suspend keeps the VM and running game in memory. Click Stella’s Dock icon to resume. Quitting Stella shuts SteamOS down.
- **Streaming.** Enable Moonlight in **Settings → Streaming** to play the current SteamOS session from another device on your local network. Select the Mac in Moonlight, enter its four-digit pairing PIN on the Mac, then choose **SteamOS**. The client receives the game picture and sound and sends input back to the same session.
