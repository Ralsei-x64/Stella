import AppKit
import CKrun
import CPSVR2
import SwiftUI

/// One VM per process. All published state lives on the main queue.
final class PSVR2Status: ObservableObject {
    static let shared = PSVR2Status()
    private var port: ProgressPort?
    private var expiry: DispatchWorkItem?
    @Published private(set) var enabled = false
    @Published private(set) var usb = Int32(PSVR2_WAITING)
    @Published var display = false
    @Published var canShowScreen = false
    @Published var showScreen = true
    @Published var hands = [false, false]
    @Published private(set) var guest = Set<String>()
    @Published private(set) var message = ""

    func connect(devices: KrunMmioDeviceManager) throws -> ProgressPort {
        guard let dir = Supervisor.runDir else { throw OptionError("PS VR2 needs the VM run directory") }
        let path = dir + "/psvr2-\(getpid()).sock"
        let error = psvr2_start(path, { poses, reports, mib in
            DispatchQueue.main.async {
                if PerfStats.shared != nil {
                    log(String(format: "PS VR2: USB %.0f poses/s, %.0f status reports/s, %.2f MiB/s", poses, reports, mib))
                }
            }
        }) { state in
            DispatchQueue.main.async {
                let status = PSVR2Status.shared
                if status.usb != state {
                    status.usb = state
                    log("PS VR2: USB state \(state)")
                }
            }
        }
        guard error == 0 else { throw OptionError("PS VR2 socket: \(String(cString: strerror(error)))") }
        let socket = try krunHandle("krun_vsock_device_new") { krun_vsock_device_new(3, 0, $0) }
        withKrunPath(path) { krun_vsock_device_add_unix_port(socket, 3240, $0, false) }
        krun_mmio_device_manager_add(devices, socket)
        let session = try ProgressPort()
        session.start(name: "stella.vr") { [weak self] in self?.receive($0) }
        port = session
        enabled = true
        return session
    }

    private func receive(_ line: String) {
        if line == "ok dashboard" || line == "ok recenter" {
            log("PS VR2: SteamOS accepted \(line.dropFirst(3))")
            message = ""
            return
        }
        if line == "error steam" {
            registering = nil
            message = String(localized: "SteamOS couldn’t complete the request. Check Steam and the driver files.")
            return
        }
        guard line.hasPrefix("status "), line.utf8.count < 256 else { return }
        let known: Set<String> = ["native", "driver", "registered", "register", "remembered", "steam", "frame",
                                  "usb", "panel", "left", "right", "left-active", "right-active",
                                  "left-search", "right-search", "vrserver", "vrcompositor", "vrdashboard", "overlay", "direct"]
        let state = known.intersection(line.split(separator: " ").dropFirst().map(String.init))
        if state != guest {
            guest = state
            log("PS VR2: SteamOS \(state.sorted().joined(separator: " "))")
        }
        if state.contains("registered") == registering || (state.contains("vrcompositor") && !state.contains("overlay")) {
            message = ""
            registering = nil
        }
        // On a headset-only setup there is no controller system button.
        // Give the dashboard time to publish its overlay before showing it.
        if canShowDashboard && !requestedDashboard {
            requestedDashboard = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.showDashboard()
            }
        }
        expiry?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.guest = [] }
        expiry = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeout)
    }

    private var registering: Bool?
    private var requestedDashboard = false
    var canShowDashboard: Bool {
        guest.isSuperset(of: ["frame", "overlay", "vrserver", "vrcompositor", "vrdashboard"])
    }

    func showDashboard(recenter: Bool = false) {
        guard canShowDashboard, let port else { return }
        port.send(recenter ? "recenter" : "dashboard")
    }
    private var marker: URL? {
        Supervisor.runDir.map { URL(fileURLWithPath: $0).appendingPathComponent("frame-vr-once") }
    }

    // Consume before starting Linux. A normal restart (including after a bad
    // driver) always goes back to the windowed DRM session.
    func bootCommandLine(_ options: Options, autoStart: Bool) -> String {
        var requested = false
        if let marker, FileManager.default.fileExists(atPath: marker.path) {
            do { try FileManager.default.removeItem(at: marker) }
            catch { log("PS VR2: could not consume the Frame boot request"); return options.cmdline }
            requested = true
        }
        return Self.frameCommandLine(options, boot: Supervisor.bootNumber, requested: requested,
                                     autoStart: autoStart, available: PSVR2Display.available)
    }

    static func frameCommandLine(_ options: Options, boot: Int, requested: Bool,
                                 autoStart: Bool, available: @autoclosure () -> Bool) -> String {
        let words = options.cmdline.split(separator: " ")
        if !requested {
            if boot > 1 {
                return words.filter { $0 != "stella.frame_vr=1" }.joined(separator: " ")
            }
            guard autoStart, !words.contains(where: { $0.hasPrefix("stella.frame_vr=") }) else {
                return options.cmdline
            }
        }
        let base = words.filter { !$0.hasPrefix("stella.frame_vr=") }.joined(separator: " ")
        guard options.psvr2, !options.headless, options.steamClient == .frame, available() else { return base }
        return base + " stella.frame_vr=1"
    }

    var canEnterFrame: Bool {
        display && usb == PSVR2_CONNECTED && guest.isSuperset(of: ["native", "driver", "remembered", "frame", "usb", "panel", "direct"])
    }

    func enterFrame(restart: () -> Void) {
        guard canEnterFrame, let marker else { return }
        do {
            try Data().write(to: marker, options: .atomic)
            restart()
        } catch {
            message = String(localized: "Couldn’t request the headset session. Try restarting Stella.")
        }
    }

    func register(_ install: Bool) {
        guard guest.contains(install ? "register" : "registered"), let port else { return }
        registering = install
        port.send(install ? "register" : "remove")
        message = String(localized: "Updating SteamVR drivers…")
    }

    func requestSteamVR(install: Bool) {
        guard guest.contains("steam"), let port else { return }
        port.send(install ? "install" : "launch")
        message = install ? String(localized: "Confirm the SteamVR installation in SteamOS.")
                          : String(localized: "Launch requested. Check SteamVR in SteamOS for driver or setup prompts.")
    }
}

struct PSVR2Setup: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @ObservedObject private var status = PSVR2Status.shared

    private func device(_ title: LocalizedStringKey, mac: Bool, guest: String) -> some View {
        GridRow {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            mark(mac)
            mark(status.guest.contains(guest))
        }
    }

    private func mark(_ found: Bool) -> some View {
        Image(systemName: found ? "checkmark.circle.fill" : "circle.dashed")
            .foregroundStyle(found ? Color.green : Color.secondary)
            .accessibilityLabel(found ? Text("Detected") : Text("Waiting"))
    }

    private var hardware: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connect the powered PC adapter over USB 3 and DisplayPort. Extend the Mac desktop to PS VR2 at 4000 × 2040.")
                .foregroundStyle(.secondary)
            HStack(spacing: 20) {
                Link("Mac Displays", destination: URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
                Link("Mac Bluetooth", destination: URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!)
            }
            if status.enabled {
                Grid(horizontalSpacing: 24, verticalSpacing: 6) {
                    GridRow { Color.clear.frame(height: 1); Text("Mac"); Text("SteamOS") }.font(.caption.bold())
                    device("Headset USB", mac: status.usb == PSVR2_CONNECTED, guest: "usb")
                    device("Headset display", mac: status.display, guest: "panel")
                    if settings.psvr2Sense {
                        device("Left Sense", mac: status.hands[0], guest: "left")
                        device("Right Sense", mac: status.hands[1], guest: "right")
                    }
                }
                if status.usb == PSVR2_BUSY {
                    Text("The headset is unavailable. Close other VR apps and check USB 3.").foregroundStyle(.orange)
                }
                if status.canShowScreen {
                    Toggle("Show SteamOS in both eyes", isOn: $status.showScreen)
                    Text("See the SteamOS window on a fixed screen in the headset. A VR app takes over when it uses the headset display.")
                        .foregroundStyle(.secondary)
                }
                if settings.psvr2Sense && context.needsInputMonitoring {
                    Button("Mac Input Monitoring Settings…") {
                        context.requestInputMonitoring?()
                        openInputMonitoringSettings()
                    }
                }
            } else {
                Text("Start the VM with PlayStation VR2 enabled to see connection status.").foregroundStyle(.secondary)
            }
        }
    }

    private var client: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Steam Frame client").font(.headline)
                Spacer()
                if status.guest.contains("frame") {
                    Label("Running", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if settings.steamClient == .frame {
                    Text("Selected").foregroundStyle(.secondary)
                } else {
                    Button("Enable PS VR2 and Select Steam Frame") {
                        settings.psvr2 = true
                        settings.steamClient = .frame
                    }
                    .disabled(settings.overrides[.psvr2] == "--no-psvr2" || settings.overrides[.steamClient] != nil)
                }
            }
            Text("Switching clients can download about 1 GB. Sign in with Remember me in Gaming Mode to finish switching. You can change the client again in Advanced.").foregroundStyle(.secondary)
        }
    }

    private var runtime: some View {
        VStack(alignment: .leading, spacing: 8) {
            if status.guest.contains("overlay") {
                Label("Steam Frame headset session", systemImage: "visionpro")
                if settings.psvr2Sense && status.guest.contains("vrserver") {
                    senseStatus
                }
                HStack {
                    Button("Show Steam Dashboard") { status.showDashboard() }
                    Button("Recenter View") { status.showDashboard(recenter: true) }
                }.disabled(!status.canShowDashboard || context.restartRequested)
                Text("Look straight ahead in the headset, then choose Recenter View to bring the dashboard in front of you.")
                    .foregroundStyle(.secondary)
                Text("Restart the VM to return to the regular window.").foregroundStyle(.secondary)
                Button("Restart in Window") { context.restart?() }.disabled(context.restartRequested)
            } else if status.guest.contains("native") {
                Text("SteamVR for ARM64 is installed.").font(.headline)
                if status.guest.contains("registered") {
                    HStack {
                        Label("Stella’s Monado driver is registered", systemImage: "checkmark.circle.fill")
                        Spacer()
                        Button("Remove Registration") { status.register(false) }
                    }
                } else if status.guest.contains("driver") {
                    Label("External ARM64 VR driver found", systemImage: "checkmark.circle.fill")
                } else if status.guest.contains("register") {
                    Text("Register the included Monado driver for the PS VR2 headset and Sense controllers. You can remove its registration here.")
                    Button("Register PS VR2 Driver") { status.register(true) }
                } else {
                    Text("The ARM64 PS VR2 driver or the SteamVR registration tool is missing.").foregroundStyle(.orange)
                }
                if status.guest.contains("direct") {
                    Text("Frame VR uses MoltenVK for one boot. The next restart returns to the window and your usual graphics driver.").foregroundStyle(.secondary)
                    Button("Restart in Frame VR") {
                        if let restart = context.restart { status.enterFrame(restart: restart) }
                    }.disabled(!status.canEnterFrame || context.restart == nil || context.restartRequested || settings.restartPending)
                } else {
                    Text("SteamVR can’t access the headset through Vulkan on this virtual GPU. Use the fixed screen to browse the Frame client.")
                        .foregroundStyle(.secondary)
                }
            } else if status.guest.contains("steam") {
                Text("The native Frame runtime is unavailable. You can use SteamVR with a compatible guest driver.").foregroundStyle(.secondary)
                HStack {
                    Button("Install SteamVR") { status.requestSteamVR(install: true) }
                    Button("Start SteamVR") { status.requestSteamVR(install: false) }
                        .disabled(!status.guest.contains("usb") || !status.display || !status.guest.contains("panel"))
                }
            } else {
                Text("Stella checks the guest’s SteamVR runtime and PS VR2 driver after startup. The headset interface requires an ARM64 driver and compatible virtual GPU support.").foregroundStyle(.secondary)
            }
            if status.guest.contains("vrcompositor") {
                Label("SteamVR compositor running", systemImage: "checkmark.circle.fill")
            }
            if !status.message.isEmpty {
                Text(status.message).foregroundStyle(.secondary)
            }
            Link("PS VR2 on Linux", destination: URL(string: "https://vronlinux.org/docs/hardware/psvr2/")!)
        }
    }

    private var senseStatus: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Optical tracking")
                Spacer()
                mark(status.guest.contains("left-active"))
                Text("Left")
                mark(status.guest.contains("right-active"))
                Text("Right")
            }
            if status.guest.isSuperset(of: ["left-active", "right-active"]) {
                Text("SteamVR is tracking the position and rotation of both controllers.").foregroundStyle(.secondary)
            } else if status.guest.contains("left-search") || status.guest.contains("right-search") {
                Text("Hold the rings apart in front of the headset, a little below eye level. Keep them visible for a few seconds while the sensors sync.")
                    .foregroundStyle(.secondary)
            }
            if !status.guest.isSuperset(of: ["left", "right"]) ||
                status.guest.isDisjoint(with: ["left-search", "left-active"]) ||
                status.guest.isDisjoint(with: ["right-search", "right-active"]) {
                Text("Power on both Sense controllers. If they connected after SteamVR started, restart in Frame VR to detect them.")
                    .foregroundStyle(.secondary)
                Button("Restart in Frame VR") {
                    if let restart = context.restart { status.enterFrame(restart: restart) }
                }.disabled(!status.canEnterFrame || context.restart == nil || context.restartRequested || settings.restartPending)
            }
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.psvr2) {
                    Label2(title: "PlayStation VR2",
                           detail: String(localized: "Share the headset’s USB connection and display with SteamOS."),
                           now: false, key: .psvr2, experimental: true)
                }
                hardware
                Toggle(isOn: $settings.psvr2Sense) {
                    Label2(title: "Share Sense controllers",
                           detail: String(localized: "Pair both controllers in Mac Bluetooth and power them on before starting Frame VR."),
                           now: false, key: .psvr2Sense, experimental: true)
                }.disabled(!settings.psvr2 && !status.enabled)
            }
            Section {
                client
                Toggle("Open in Frame VR when the headset is connected", isOn: $settings.startFrameVR)
                    .disabled(!settings.psvr2 && !status.enabled)
                Text("Applies when you open Stella with the Frame client. Restarting the VM returns to the regular window.")
                    .foregroundStyle(.secondary)
                runtime
            }
        }
    }
}
