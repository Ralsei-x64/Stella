import AppKit
import Combine
import Foundation
import SwiftUI

/// Host-only driver choice is deliberately absent from the guest payload.
struct GameProfile: Codable, Equatable {
    enum GPUVendor: String, Codable, CaseIterable {
        case amd, nvidia
        var name: String { self == .amd ? "AMD Radeon RX 6800 XT" : "NVIDIA GeForce RTX 3070" }
    }
    var gfx: String?
    var driver: String?
    var gpuVendor: GPUVendor?
    var env = ""
    var isDefault: Bool { gfx == nil && driver == nil && gpuVendor == nil && env.isEmpty }
    var microphoneAllowed: Bool {
        get { option("STEAMAC_DISABLE_MIC") != "1" }
        set { setOption("STEAMAC_DISABLE_MIC", to: newValue ? nil : "1") }
    }

    init(gfx: String? = nil, driver: String? = nil, env: String = "", gpuVendor: GPUVendor? = nil) {
        self.gfx = gfx
        self.driver = driver
        self.env = env
        self.gpuVendor = gpuVendor
    }
    /// Every field is optional in the stored JSON: a profile without launch words (or written by
    /// hand, `defaults write … profile.<appid>`) must not be dropped.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gfx = try c.decodeIfPresent(String.self, forKey: .gfx)
        driver = try c.decodeIfPresent(String.self, forKey: .driver)
        gpuVendor = try c.decodeIfPresent(String.self, forKey: .gpuVendor).flatMap(GPUVendor.init(rawValue:))
        env = try c.decodeIfPresent(String.self, forKey: .env) ?? ""
    }

    var guestEnv: String {
        let words = Self.sanitizedEnv(env).split(separator: " ").filter { !$0.hasPrefix("STEAMAC_GPU_VENDOR=") }
        return (words.map(String.init) + (gpuVendor.map { ["STEAMAC_GPU_VENDOR=" + $0.rawValue] } ?? [])).joined(separator: " ")
    }

    // Read the same launch words that existing profiles and the guest already use. An empty
    // assignment enables the driver's extensions, whereas an absent assignment inherits Steam.
    func option(_ name: String) -> String? {
        let prefix = name + "="
        return env.split(separator: " ").last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    mutating func setOption(_ name: String, to value: String?) {
        var words = env.split(separator: " ").filter { !$0.hasPrefix(name + "=") }.map(String.init)
        if let value { words.append(name + "=" + value) }
        env = words.joined(separator: " ")
    }

    var normalized: Self {
        var copy = self
        copy.env = Self.sanitizedEnv(env)
        return copy
    }

    private static let word = try! NSRegularExpression(pattern: "^(VKD3D|DXVK|PROTON|WINE|MESA|RADV|VK|DXMT|MTL|STEAMAC)_[A-Z0-9_]*=[A-Za-z0-9_.,:;+-]*$")
    static func validWord(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return word.firstMatch(in: text, range: range)?.range == range
    }
    static func validEnv(_ text: String) -> Bool {
        text.count <= 256 && text.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ") == text
            && text.split(separator: " ").allSatisfy { validWord(String($0)) }
    }
    /// Matches the service's allowlist, last assignment wins; reports never include rejected words.
    static func sanitizedEnv(_ text: String) -> String {
        var values: [String: String] = [:]
        for word in text.split(separator: " ") where validWord(String(word)) {
            let name = String(word.prefix { $0 != "=" })
            values[name] = String(word)
        }
        var result = ""
        for key in values.keys.sorted() {
            let next = result.isEmpty ? values[key]! : result + " " + values[key]!
            if next.count <= 256 { result = next }
        }
        return result
    }

    var summary: String {
        let graphics = gfx == "dxmt" ? "DXMT" : "Vulkan"
        let driverName = driver.flatMap(LauncherSettings.VulkanDriver.init(rawValue:))?.name
        return ([graphics] + (driverName.map { [$0] } ?? []) + (env.isEmpty ? [] : [env])).joined(separator: " · ")
    }

    static let securityText = String(localized: "Games use DXMT only when their profile selects it. Their D3D11 and D3D10 draw through DXMT directly with the Mac's Metal using native ARM64EC Proton when installed, or Proton 10.0 (x86-64) otherwise; games with Default graphics stay on Vulkan. DXMT has compatibility gaps, including no D3D11 stream output. Allowing DXMT takes effect on the next VM start. Security risk: while on, programs in SteamOS can run code on the Mac with your user's rights. The executor runs inside the VM process and trusts the guest; a fault can stop the VM.")
    static func selfCheck() -> [String] {
        var failures: [String] = []
        let legacy = try? JSONDecoder().decode(GameProfile.self, from: Data(#"{"gfx":"vulkan"}"#.utf8))
        if legacy != GameProfile(gfx: "vulkan") { failures.append("profiles: legacy GPU identity") }
        var identity = GameProfile(env: "PROTON_LOG=1", gpuVendor: .amd)
        if identity.guestEnv != "PROTON_LOG=1 STEAMAC_GPU_VENDOR=amd" { failures.append("profiles: GPU identity payload") }
        identity.gpuVendor = nil
        if identity.guestEnv != "PROTON_LOG=1" { failures.append("profiles: disabling GPU identity") }
        if sanitizedEnv("DXVK_A=1 PROTON_B=2 DXVK_A=3 BAD=secret WINE_X=$(id)") != "DXVK_A=3 PROTON_B=2" { failures.append("profiles: env canonicalization") }
        for value in ["PATH=/tmp", "DXVK_A=$(id)", "DXVK_A=1\nWINE_B=2", String(repeating: "A", count: 257)] {
            if validEnv(value) { failures.append("profiles: accepted invalid env") }
        }
        if !validEnv("VKD3D_CONFIG=dxr;dxr11 MTL_HUD_ENABLED=1") || !validEnv("") { failures.append("profiles: valid env rejected") }
        let data = Data(#"{"recommended":{"driver":"moltenvk","gfx":"vulkan","env":null,"installs":2,"sessions":3,"ratings":{"well":2,"issues":0,"unplayable":0,"no_start":0},"fps_avg_median":29,"launch_rate":1}}"#.utf8)
        if (try? JSONDecoder().decode(GameRecommendation.Response.self, from: data).recommended?.profile) != GameProfile(gfx: "vulkan", driver: "moltenvk") { failures.append("profiles: recommendation decoding") }
        var edited = GameProfile(env: "DXVK_HUD=custom VKD3D_SHADER_MODEL=6_0 PROTON_LOG=1 VKD3D_SHADER_MODEL=6_5")
        if edited.option("VKD3D_SHADER_MODEL") != "6_5" { failures.append("profiles: last raw assignment wins") }
        edited.setOption("VKD3D_SHADER_MODEL", to: "6_6")
        edited.setOption("VKD3D_DISABLE_EXTENSIONS", to: "")
        if edited.guestEnv != "DXVK_HUD=custom PROTON_LOG=1 VKD3D_DISABLE_EXTENSIONS= VKD3D_SHADER_MODEL=6_6" {
            failures.append("profiles: structured options lost a custom value or duplicated a key")
        }
        edited.setOption("VKD3D_DISABLE_EXTENSIONS", to: nil)
        if edited.option("VKD3D_DISABLE_EXTENSIONS") != nil { failures.append("profiles: empty and inherited are distinct") }
        let original = edited
        edited.microphoneAllowed = false
        if edited.microphoneAllowed || !edited.guestEnv.contains("STEAMAC_DISABLE_MIC=1") {
            failures.append("profiles: disabling microphone did not reach the guest")
        }
        edited.microphoneAllowed = true
        if edited != original { failures.append("profiles: restoring microphone changed other launch options") }
        let shader66 = "VKD3D_DISABLE_EXTENSIONS= VKD3D_SHADER_MODEL=6_6"
        let titleProfiles: [(Int, [GameProfile])] = [
            (1237970, [GameProfile(gfx: "dxmt", driver: "kosmickrisp"),
                       GameProfile(gfx: "dxmt", driver: "kosmickrisp", env: "STEAMAC_DISABLE_MIC=1")]),
            (782330, [GameProfile(gfx: "vulkan", driver: "kosmickrisp", gpuVendor: .amd)]),
            (2776090, [GameProfile(gfx: "vulkan", driver: "kosmickrisp", env: shader66)]),
            (3357650, [GameProfile(gfx: "vulkan", driver: "kosmickrisp",
                                   env: "VKD3D_DISABLE_EXTENSIONS= VKD3D_FEATURE_LEVEL=12_1 VKD3D_SHADER_MODEL=6_6")]),
            (2653790, [GameProfile(gfx: "vulkan", driver: "kosmickrisp")]),
            (2054970, [GameProfile(gfx: "vulkan", driver: "kosmickrisp")]),
            (42, [])
        ]
        for (appid, expected) in titleProfiles {
            let presets = CompatibilityPreset.builtIns(for: appid)
            if CompatibilityPreset.forGame(appid).map(\.profile) != expected
                || Set(presets.map(\.id)).count != presets.count {
                failures.append("profiles: unexpected presets for \(appid)")
            }
        }
        let progress = BootProgress()
        var event: GuestGameEvent?
        progress.onGameEvent = { event = $0 }
        let paths: [(String, GuestGraphicsPath)] = [("dxmt", .dxmt), ("vulkan", .vulkan), ("gptk", .gptk)]
        for (wire, path) in paths {
            progress.guestLine("game-gfx 42 \(wire)")
            if event != .gfx(appid: 42, path: path) { failures.append("profiles: game-gfx parsing for \(wire)") }
        }
        progress.guestLine("game-gfx 42 future-path")
        if event != .gfx(appid: 42, path: nil) { failures.append("profiles: unknown graphics path was not invalidated") }
        return failures
    }
}

struct CompatibilityPreset: Identifiable {
    let id: String
    let name: String
    let profile: GameProfile
    var detail: String?

    private static let shader66 = "VKD3D_DISABLE_EXTENSIONS= VKD3D_SHADER_MODEL=6_6"
    private static let vulkan = GameProfile(gfx: "vulkan", driver: "kosmickrisp")

    static func forGame(_ appid: Int) -> [Self] {
        switch appid {
        case 1237970:
            return [
                Self(id: "titanfall", name: String(localized: "Titanfall 2 with DXMT"),
                     profile: GameProfile(gfx: "dxmt", driver: "kosmickrisp")),
                Self(id: "titanfall-no-mic", name: String(localized: "Titanfall 2 with DXMT (microphone off)"),
                     profile: GameProfile(gfx: "dxmt", driver: "kosmickrisp", env: "STEAMAC_DISABLE_MIC=1"))
            ]
        case 782330:
            return [Self(id: "doom", name: String(localized: "DOOM Eternal with KosmicKrisp"),
                         profile: GameProfile(gfx: "vulkan", driver: "kosmickrisp", gpuVendor: .amd))]
        case 2776090:
            return [Self(id: "lay-of-the-land", name: String(localized: "Lay of the Land with SM 6.6"),
                         profile: GameProfile(gfx: "vulkan", driver: "kosmickrisp", env: shader66),
                         detail: String(localized: "Verified in gameplay on an M4 Max using KosmicKrisp."))]
        case 3357650:
            return [Self(id: "pragmata", name: String(localized: "PRAGMATA with SM 6.6 (experimental)"),
                         profile: GameProfile(gfx: "vulkan", driver: "kosmickrisp",
                                              env: "VKD3D_DISABLE_EXTENSIONS= VKD3D_FEATURE_LEVEL=12_1 VKD3D_SHADER_MODEL=6_6"),
                         detail: String(localized: "Uses the settings from local launch tests. The game may still show its unsupported GPU warning."))]
        case 2653790:
            return [Self(id: "the-exit-8", name: String(localized: "The Exit 8 with KosmicKrisp"), profile: vulkan)]
        case 2054970:
            // Empty env keeps steam-title-defaults' hardware check in charge of the DirectX overrides.
            return [Self(id: "dragons-dogma-2", name: String(localized: "Dragon’s Dogma 2 with KosmicKrisp"), profile: vulkan,
                         detail: String(localized: "SteamOS enables feature level 12.1 and shader model 6.6 when the driver supports 64-bit atomics on buffers and images."))]
        default:
            return []
        }
    }

    static let general = [
        Self(id: "default", name: String(localized: "Stella defaults"), profile: GameProfile()),
        Self(id: "sm66", name: String(localized: "DirectX 12 with SM 6.6"), profile: GameProfile(env: shader66)),
        Self(id: "dxvk", name: String(localized: "DirectX 11 with DXVK"), profile: GameProfile(gfx: "vulkan")),
        Self(id: "dxmt", name: String(localized: "DirectX 11 with DXMT"), profile: GameProfile(gfx: "dxmt")),
        Self(id: "logging", name: String(localized: "Proton diagnostics"), profile: GameProfile(env: "PROTON_LOG=1"))
    ]

    static func builtIns(for appid: Int) -> [Self] {
        forGame(appid) + general
    }
}

struct GameRecommendation: Decodable {
    let driver: String
    let gfx: String
    let env: String?
    var profile: GameProfile { GameProfile(gfx: gfx, driver: driver, env: GameProfile.sanitizedEnv(env ?? "")) }
    var usable: Bool {
        guard let choice = LauncherSettings.VulkanDriver(rawValue: driver) else { return false }
        return ["dxmt", "vulkan"].contains(gfx) && choice.unavailableReason == nil
    }
    struct Response: Decodable { let recommended: GameRecommendation? }
}

/// Lifetime is one Games tab opening. A lookup sends the appid and this Mac's limits to the
/// statistics service, so it runs only when the player asks for it (Get Recommendation), never
/// on its own; a failed lookup can be asked for again.
final class GameRecommendations: ObservableObject {
    enum State { case loading, unavailable, found(GameRecommendation) }
    @Published private(set) var rows: [Int: State] = [:]
    private var generation = UUID()
    func reset() { generation = UUID(); rows = [:] }
    func fetch(_ appid: Int) {
        if case .loading = rows[appid] { return }
        guard let base = ProcessInfo.processInfo.environment[GameStatsStore.urlEnv].flatMap(URL.init(string:))
                ?? (Bundle.main.object(forInfoDictionaryKey: "SteamacGameStatsURL") as? String).flatMap(URL.init(string:)),
              var c = URLComponents(url: base.appendingPathComponent("v1/games/\(appid)"), resolvingAgainstBaseURL: false) else {
            rows[appid] = .unavailable; return
        }
        let mac = GameStatsMac.current
        c.queryItems = [URLQueryItem(name: "max_ram_gb", value: String(mac.ramGB))]
            + (mac.gpuCores.map { [URLQueryItem(name: "max_gpu_cores", value: String($0))] } ?? [])
            + (mac.pcores.map { [URLQueryItem(name: "max_pcores", value: String($0))] } ?? [])
        guard let url = c.url else { rows[appid] = .unavailable; return }
        rows[appid] = .loading
        let generation = generation
        URLSession.shared.dataTask(with: url) { [weak self] data, response, _ in
            let result = data.flatMap { try? JSONDecoder().decode(GameRecommendation.Response.self, from: $0).recommended }
            DispatchQueue.main.async {
                guard self?.generation == generation else { return }
                if let result, (response as? HTTPURLResponse)?.statusCode == 200 { self?.rows[appid] = .found(result) }
                else { self?.rows[appid] = .unavailable }
            }
        }.resume()
    }
}

/// One boot's profile synchronization and user-approved restart offers.
final class GameProfileController {
    private let settings: LauncherSettings
    private let port: ProgressPort
    private let options: Options
    private let window: () -> NSWindow?
    private let restart: () -> Void
    private var subscription: AnyCancellable?
    private var agentUp = false
    private var promptedPayload: String?
    private var offeredGames: Set<Int> = []
    private var alert: NSAlert?
    private var prompt: NSPanel?

    init(settings: LauncherSettings, progress: BootProgress, port: ProgressPort, options: Options,
         window: @escaping () -> NSWindow?, restart: @escaping () -> Void) {
        self.settings = settings; self.port = port; self.options = options; self.window = window; self.restart = restart
        let alive = progress.onAlive
        progress.onAlive = { [weak self] ms, load in alive?(ms, load); self?.connected() }
        let ready = progress.onReady
        progress.onReady = { [weak self] in
            ready?(); self?.connected()
            if let self, let id = Supervisor.profileLaunchAppID { _ = self.port.send("launch \(id)") }
        }
        progress.onProfilesOK = { [weak self] hash, pending in self?.acknowledged(hash, pending: pending) }
        let event = progress.onGameEvent
        progress.onGameEvent = { [weak self] e in
            event?(e)
            if case .start(let id) = e { self?.offerDriver(id) }
        }
        let focus = progress.onFocus
        progress.onFocus = { [weak self] f in
            focus?(f)
            if case .game(let id) = f { self?.offerDriver(id) }
        }
        subscription = settings.$profiles.dropFirst().debounce(for: .milliseconds(350), scheduler: DispatchQueue.main).sink { [weak self] _ in self?.send() }
    }

    private func connected() {
        guard !agentUp else { return }
        agentUp = true
        send()
    }
    private func send() {
        guard agentUp else { return }
        struct Payload: Encodable {
            struct Profile: Encodable { let gfx: String?; let env: String? }
            let v = 1
            let games: [String: Profile]
        }
        let games = settings.profiles.reduce(into: [String: Payload.Profile]()) { result, entry in
            let env = entry.value.guestEnv
            if entry.value.gfx != nil || !env.isEmpty { result[String(entry.key)] = .init(gfx: entry.value.gfx, env: env.isEmpty ? nil : env) }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Payload(games: games)) else { return }
        port.send("profiles " + data.base64EncodedString())
    }
    private func acknowledged(_ hash: String, pending: Bool) {
        guard pending, hash != promptedPayload, alert == nil, prompt == nil, window() != nil else { return }
        promptedPayload = hash
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 130),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = String(localized: "Game profiles")
        panel.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 18) {
            Text("Restart Steam to apply the game profiles?").font(.headline)
            HStack {
                Spacer()
                Button("Later") { [weak self] in self?.prompt?.close(); self?.prompt = nil }
                Button("Restart Steam") { [weak self] in
                    _ = self?.port.send("restart-steam")
                    self?.prompt?.close(); self?.prompt = nil
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20))
        prompt = panel
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }
    private func offerDriver(_ appid: Int) {
        let raw = settings.profile(for: appid).driver ?? settings.vulkanDriver.rawValue
        guard appid > 0, !offeredGames.contains(appid), alert == nil, prompt == nil,
              let driver = LauncherSettings.VulkanDriver(rawValue: raw), driver != options.vulkanDriver,
              driver.unavailableReason == nil, let window = window() else { return }
        offeredGames.insert(appid)
        let name = settings.gameName(appid) ?? String(appid)
        let a = NSAlert(); alert = a
        a.messageText = String(localized: "Restart the VM with \(driver.name) for \(name)?")
        a.informativeText = LauncherSettings.VulkanDriver.switchNote
        a.addButton(withTitle: String(localized: "Restart")); a.addButton(withTitle: String(localized: "Not now"))
        a.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.alert = nil
            if response == .alertFirstButtonReturn, Supervisor.queueProfileBoot(driver: driver, appid: appid) { self.restart() }
        }
    }
}
