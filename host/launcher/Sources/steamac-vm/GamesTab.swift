import SwiftUI

/// Settings > Games: the "Share game statistics" switch and every game this Mac has recorded
/// sessions of (GameStatsStore), each with its numbers, the player's optional rating and its own
/// sharing switch.
struct GamesTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @ObservedObject var store = GameStatsStore.shared
    @State private var showWhatIsSent = false
    @StateObject private var recommendations = GameRecommendations()

    private var games: [GameStatsStore.Game] {
        var all = Dictionary(uniqueKeysWithValues: store.games.map { ($0.appid, $0) })
        for game in settings.games {
            if all[game.appid] == nil { all[game.appid] = .init(appid: game.appid, name: game.name) }
            else if all[game.appid]?.name == nil { all[game.appid]?.name = game.name }
        }
        return all.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.shareGameStats) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Share game statistics")
                        Text(verbatim: GameStatsText.summary)
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text("applies now").font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button("What Is Sent…") { showWhatIsSent = true }
                        .popover(isPresented: $showWhatIsSent, arrowEdge: .bottom) { GameStatsWhatIsSent() }
                    Spacer()
                    Link("Open Statistics Page", destination: GameStatsStore.pageURL)
                }
                if !store.status.isEmpty {
                    Text(verbatim: store.status).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                if games.isEmpty {
                    Text("Games appear here after you play them in SteamOS.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(games) { game in
                        VStack(alignment: .leading, spacing: 10) {
                            GameStatsRow(game: game, store: store, sharingOn: settings.shareGameStats)
                            GameProfileRow(game: game, recommendations: recommendations)
                        }
                        .padding(.vertical, 6)
                    }
                }
            } header: {
                Text("Games")
            } footer: {
                Text("Recommendations aren't fetched automatically. Get Recommendation and Retry send the game's Steam App ID and this Mac's RAM, GPU core count, and performance core count to the statistics service, even with sharing off.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Ratings are optional and shared with the statistics. A game with Share off is kept only on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { recommendations.reset() }
    }
}

private struct GameProfileRow: View {
    @EnvironmentObject var settings: LauncherSettings
    let game: GameStatsStore.Game
    let recommendations: GameRecommendations
    private struct EditorDraft: Identifiable {
        let id = UUID()
        let profile: GameProfile
    }
    @State private var editor: EditorDraft?

    var body: some View {
        let profile = settings.profile(for: game.appid)
        let matched = settings.compatibilityPresets(for: game.appid).first { GameProfile.validEnv(profile.env) && $0.profile == profile.normalized }
        HStack {
            Label(matched?.name ?? String(localized: "Custom settings"), systemImage: "slider.horizontal.3")
                .foregroundStyle(.secondary)
            Spacer()
            Toggle("Microphone", isOn: Binding(get: { profile.microphoneAllowed }, set: { allowed in
                var updated = settings.profile(for: game.appid)
                updated.microphoneAllowed = allowed
                if GameProfile.validEnv(updated.env) {
                    settings.setProfile(updated, for: game.appid)
                } else {
                    // Keep a full custom command intact and let the user resolve the length in the editor.
                    editor = EditorDraft(profile: updated)
                }
            }))
            .toggleStyle(.checkbox)
            .fixedSize()
            .help("Allow microphone access when this game launches. Game audio is unaffected.")
            Button("Compatibility…") { editor = EditorDraft(profile: profile) }
                .accessibilityIdentifier("compatibility-\(game.appid)")
        }
        .sheet(item: $editor) { draft in
            GameCompatibilityEditor(game: game, profile: draft.profile, recommendations: recommendations)
                .environmentObject(settings)
        }
    }

}

private struct GameStatsWhatIsSent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(GameStatsText.whatIsSent, id: \.self) { line in
                Text(verbatim: "• " + line).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .padding(14)
        .frame(width: 380, alignment: .leading)
    }
}

private struct GameStatsRow: View {
    let game: GameStatsStore.Game
    let store: GameStatsStore
    let sharingOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: game.title)
                Text(verbatim: totals).font(.caption).foregroundStyle(.secondary)
                if let last = lastSession { Text(verbatim: last).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            Picker(selection: Binding(get: { game.rating }, set: { store.setRating($0, for: game.appid) })) {
                Text("Not rated").tag(GameRating?.none)
                ForEach(GameRating.allCases) { r in Text(verbatim: r.title).tag(GameRating?.some(r)) }
            } label: {
                EmptyView()
            }
            .labelsHidden()
            .fixedSize()
            Toggle("Share", isOn: Binding(get: { game.sharing }, set: { store.setSharing($0, for: game.appid) }))
                .toggleStyle(.checkbox)
                .fixedSize()
                .help(sharingOn ? String(localized: "Send this game's sessions and rating")
                      : String(localized: "Turn on Share game statistics above to send anything"))
        }
    }

    /// "Sessions: 3 · 4 h 12 min · last played 22 Oct 2026 · App ID 1091500"
    private var totals: String {
        var parts = [String(localized: "Sessions: \(game.totalSessions)")]
        if game.totalPlayS >= 60 {
            parts.append(Duration.seconds(game.totalPlayS).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
        }
        if let d = game.lastPlayed { parts.append(String(localized: "last played \(d.formatted(date: .abbreviated, time: .omitted))")) }
        parts.append(String(localized: "App ID \(String(game.appid))"))
        return parts.joined(separator: " · ")
    }

    private var lastSession: String? {
        guard let r = game.sessions.first?.report else { return nil }
        let graphics: String
        switch r.gfx {
        case "gptk": graphics = "GPTK (D3DMetal)"
        case "dxmt": graphics = "DXMT"
        default:
            let driver = LauncherSettings.VulkanDriver(rawValue: r.vm.driver)?.name ?? r.vm.driver
            graphics = r.gfx == "vulkan" ? "Vulkan · " + driver : driver
        }
        guard r.launched else {
            let failure = String(localized: "Last session: no window appeared")
            return r.gfx == nil ? failure : failure + " · " + graphics
        }
        var parts = [graphics]
        if let f = r.fps {
            parts.append(String(localized: "\(Int(f.avg.rounded())) FPS (1% low \(Int(f.low1.rounded())))"))
        }
        if let mib = r.mem?.gameMiB {
            parts.append(String(localized: "\(ByteCountFormatter.string(fromByteCount: Int64(mib) << 20, countStyle: .memory)) game memory"))
        }
        return String(localized: "Last session: \(parts.joined(separator: " · "))")
    }
}
