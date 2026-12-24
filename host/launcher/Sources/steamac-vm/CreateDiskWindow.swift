import AppKit
import SwiftUI

/// SteamOS setup assistant. First run: Welcome (install SteamOS or use an existing disk) → Set Up
/// → License → Install → ready; Settings > Advanced "Create New Disk…" starts at Set Up. Set Up
/// keeps the essentials in view (location with the space it needs, Steam client, crash reports)
/// and folds the branch, home size and password under Advanced. License has Valve's agreements
/// (SteamOSLicense: Install stays disabled until they are accepted). Install runs DiskCreator
/// with its phase, progress, time left, stop and resume (a stopped or failed run keeps the
/// downloaded chunks; Resume continues from there).
final class CreateDiskModel: ObservableObject {
    enum Step: Int, CaseIterable {
        case welcome, setup, license, install

        var title: String {
            switch self {
            case .welcome: String(localized: "Welcome")
            case .setup: String(localized: "Set Up")
            case .license: String(localized: "License")
            case .install: String(localized: "Installation")
            }
        }
    }

    /// Install's phases, from DiskCreator's stages.
    enum Phase: Int, CaseIterable {
        case prepare, download, write, finish

        /// DiskCreator's stages that make up the phase.
        var stages: [String] {
            switch self {
            case .prepare: ["meta", "download", "verify"]
            case .download: ["reconstruct"]
            case .write: ["write"]
            case .finish: ["payload"]
            }
        }

        init(stage: String) {
            switch stage {
            case "reconstruct": self = .download
            case "write": self = .write
            case "payload": self = .finish
            default: self = .prepare
            }
        }

        var title: String {
            switch self {
            case .prepare: String(localized: "Preparing")
            case .download: String(localized: "Downloading")
            case .write: String(localized: "Writing")
            case .finish: String(localized: "Finishing")
            }
        }
    }

    @Published var step: Step
    @Published var path: String
    @Published var branch: String
    @Published var homeGiB = DiskLayout.defaultHomeGiB
    /// Empty = no password (release default; Settings > Advanced "Enable SSH" sets one later).
    @Published var password = AppBundle.releaseDefaults ? "" : "steamos"
    @Published private(set) var running = false
    @Published private(set) var status: DiskCreator.Status?
    @Published private(set) var error: String?
    @Published private(set) var interrupted = false
    @Published private(set) var result: DiskCreator.Result?
    /// The disk is written (or, for --selftest-settings captures, shown as written).
    @Published private(set) var done = false
    /// Estimated seconds left, once the progress rate is known.
    @Published private(set) var remaining: TimeInterval?
    /// The checkbox; starts checked once the current agreement was accepted (SteamOSLicense).
    @Published var licenseAccepted: Bool
    let settings: LauncherSettings
    /// First run: the Welcome step comes first and the window ends by starting SteamOS.
    let firstRun: Bool
    var onFinish: ((DiskCreator.Result) -> Void)?
    private var creator: DiskCreator?
    /// (time, fraction) of the last 30 s, for `remaining`.
    private var samples: [(Date, Double)] = []

    init(settings: LauncherSettings, firstRun: Bool = false) {
        self.settings = settings
        self.firstRun = firstRun
        step = firstRun ? .welcome : .setup
        branch = settings.steamosBranch
        licenseAccepted = SteamOSLicense.acceptedAt(settings) != nil
        path = CreateDiskModel.freePath(DiskCreator.defaultPath)
    }

    var steps: [Step] { firstRun ? Step.allCases : [.setup, .license, .install] }

    /// `steamos.img`, else `steamos-2.img`, … (an existing disk is never overwritten).
    static func freePath(_ p: String) -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: p) else { return p }
        let base = (p as NSString).deletingPathExtension, ext = (p as NSString).pathExtension
        for i in 2... where !fm.fileExists(atPath: "\(base)-\(i).\(ext)") { return "\(base)-\(i).\(ext)" }
        return p
    }

    var pathExists: Bool { FileManager.default.fileExists(atPath: path) }

    /// Peak use while the disk is created: the rootfs, its download cache and the sparse disk.
    /// DiskCreator's preflight asks for about this much (README, manual/building.md), so the
    /// warning shows before an install that would fail.
    static let neededBytes: Int64 = 27_000_000_000

    /// Free and total bytes of the volume the disk would be written to.
    var volumeSpace: (free: Int64, total: Int64)? {
        var dir = (path as NSString).deletingLastPathComponent
        while !FileManager.default.fileExists(atPath: dir) && dir != "/" { dir = (dir as NSString).deletingLastPathComponent }
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: dir),
              let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value,
              let total = (attrs[.systemSize] as? NSNumber)?.int64Value, total > 0 else { return nil }
        return (free, total)
    }

    var freeSpace: String {
        guard let free = volumeSpace?.free else { return "" }
        let gigabytes = String(format: "%.0f", Double(free) / 1e9)
        return String(localized: "\(gigabytes) GB free there; about 27 GB are needed while the disk is created. The disk is sparse and grows as you install games.")
    }

    var phase: Phase { done ? .finish : Phase(stage: status?.stage ?? "") }

    /// Progress within the current phase, 0...1. Preparing spans DiskCreator's meta, download and
    /// verify stages, so its bar runs once across all three instead of restarting at each.
    var phaseFraction: Double {
        if done { return 1 }
        guard let status else { return 0 }
        return Self.phaseFraction(phase, overall: status.fraction)
    }

    static func phaseFraction(_ phase: Phase, overall: Double) -> Double {
        let r = DiskCreator.overallRange(stages: phase.stages)
        return r.upperBound > r.lowerBound ? max(0, min(1, (overall - r.lowerBound) / (r.upperBound - r.lowerBound))) : 0
    }

    /// --selftest-settings: Preparing's bar never goes back while meta, download and verify run.
    static func phaseSelfCheck() -> [String] {
        let creatorStages: [(String, Double)] = [("meta", 0), ("meta", 1), ("download", 0), ("download", 0.5),
                                                 ("download", 1), ("verify", 0), ("verify", 1)]
        var last = -1.0
        for (stage, f) in creatorStages {
            let v = phaseFraction(Phase(stage: stage), overall: DiskCreator.overallFraction(stage: stage, f))
            if v < last { return ["setup assistant: Preparing bar went back at \(stage) \(f): \(last) -> \(v)"] }
            last = v
        }
        return last == 1 ? [] : ["setup assistant: Preparing bar ends at \(last), not 1"]
    }

    func start() {
        guard !running, licenseAccepted else { return }
        SteamOSLicense.accept(settings, via: "SteamOS setup assistant")
        settings.steamosBranch = branch
        error = nil
        interrupted = false
        running = true
        step = .install
        samples = []
        remaining = nil
        let c = DiskCreator()
        creator = c
        c.onStatus = { [weak self] s in DispatchQueue.main.async { self?.record(s) } }
        let request = DiskCreator.Request(path: path, branch: branch, homeGiB: homeGiB,
                                          password: password.isEmpty ? nil : password)
        log("create-disk (UI): \(request.path) branch \(request.branch) home \(request.homeGiB) GiB")
        Thread {
            let outcome: Swift.Result<DiskCreator.Result, Error>
            do { outcome = .success(try c.run(request)) } catch { outcome = .failure(error) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.running = false
                self.creator = nil
                self.remaining = nil
                switch outcome {
                case .success(let r):
                    log("create-disk (UI): done: \(r.path) = SteamOS \(r.buildID)")
                    self.result = r
                    self.done = true
                    self.onFinish?(r)
                case .failure(let e as DiskCreator.Cancelled):
                    log("create-disk (UI): \(e)")
                    self.interrupted = true
                case .failure(let e):
                    log("create-disk (UI): error: \(e)")
                    CrashReporting.diskCreationFailed(e, branch: request.branch)
                    self.error = NetworkFailure.localizedMessage(e, server: .valve)
                    self.interrupted = true
                }
            }
        }.start()
    }

    func cancel() { creator?.cancel() }

    private func record(_ s: DiskCreator.Status) {
        status = s
        let now = Date()
        samples.append((now, s.fraction))
        samples.removeAll { now.timeIntervalSince($0.0) > 30 }
        guard let first = samples.first, now.timeIntervalSince(first.0) >= 8, s.fraction > first.1, s.fraction > 0.02 else {
            if samples.count < 2 { remaining = nil }
            return
        }
        remaining = (1 - s.fraction) / ((s.fraction - first.1) / now.timeIntervalSince(first.0))
    }

    /// --selftest-settings: show a step with a made-up status, no download.
    func preview(step: Step, status: DiskCreator.Status? = nil, remaining: TimeInterval? = nil, running: Bool = false,
                 done: Bool = false) {
        self.step = step
        self.running = running
        self.status = status
        self.remaining = remaining
        self.done = done
    }
}

// MARK: - Assistant

private struct SetupSidebar: View {
    @ObservedObject var model: CreateDiskModel
    @Environment(\.colorScheme) private var scheme

    private func symbol(_ step: CreateDiskModel.Step) -> String {
        switch step {
        case .welcome: "gamecontroller"
        case .setup: "slider.horizontal.3"
        case .license: "doc.text"
        case .install: "arrow.down.circle"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let logo = scheme == .dark ? StellaBrand.onDark : StellaBrand.onLight {
                Image(nsImage: logo).resizable().scaledToFit().frame(width: 132)
                    .accessibilityLabel(Text(verbatim: "Stella"))
                    .padding(.leading, 12).padding(.bottom, 24)
            }
            ForEach(model.steps, id: \.self) { step in
                let selected = model.step == step
                let complete = model.done || step.rawValue < model.step.rawValue
                let label = HStack(spacing: 4) {
                    StellaSidebarLabel(title: step.title, symbol: symbol(step), selected: selected, selectionColor: .white)
                    if complete {
                        Image(systemName: "checkmark").font(.caption.bold())
                            .foregroundStyle(selected ? Color.white : Color.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 34)
                .background(selected ? Color(nsColor: .systemBlue) : .clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .contentShape(Rectangle())
                if complete && !model.running && !model.done {
                    Button { model.step = step } label: { label }.buttonStyle(.plain)
                } else {
                    label.opacity(complete || selected ? 1 : 0.6)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 60)
        .frame(width: 194)
        .background { StellaSidebarBackground() }
    }
}

private struct StepHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).font(.title.bold()).accessibilityAddTraits(.isHeader)
            Text(verbatim: subtitle).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, CreateDiskView.inset + SettingsFormStyle.rowInset)
        .padding(.bottom, 16)
    }
}

private struct WelcomeStep: View {
    @ObservedObject var model: CreateDiskModel
    let chooseExisting: () -> Void
    @State private var showLooked = false

    var body: some View {
        StepHeader(title: String(localized: "Welcome to Stella"),
                   subtitle: String(localized: "Install SteamOS to play your Steam library on this Mac, or open a disk you already have."))
        Form {
            if !model.settings.diskImage.isEmpty {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: (model.settings.diskImage as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1).truncationMode(.middle)
                            Text(verbatim: AppBundle.invalidDiskMessage).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            Section {
                choice("Install SteamOS", symbol: "arrow.down.circle",
                       detail: String(localized: "Downloads the official image from Valve (about 4.5 GB) and checks its signature.")) {
                    model.step = .setup
                }
                choice("Use an Existing Disk", symbol: "externaldrive",
                       detail: String(localized: "Choose a SteamOS disk image you already have. It is used in place, never copied."),
                       action: chooseExisting)
            }
            Section {
                DisclosureGroup("Where Stella looked for a disk", isExpanded: $showLooked) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(AppBundle.defaultDiskCandidates(), id: \.self) {
                            Text(verbatim: ($0 as NSString).abbreviatingWithTildeInPath)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                }
            }
        }
    }

    private func choice(_ title: LocalizedStringResource, symbol: String, detail: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.title2).foregroundStyle(.blue).frame(width: 26)
                Label2(title: title, detail: detail)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SetupStep: View {
    @ObservedObject var model: CreateDiskModel
    @State private var showAdvanced = false

    var body: some View {
        Group {
            StepHeader(title: String(localized: "Set Up SteamOS"),
                       subtitle: String(localized: "You can change these settings later, except for the disk location."))
            Form {
                Section {
                    HStack {
                        Text("Location")
                        Spacer()
                        Text(verbatim: (model.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(model.pathExists ? Color.red : Color.secondary)
                        Button("Choose…") { choose() }
                    }
                    storage
                }
                Section {
                    SteamClientPicker(settings: model.settings)
                    StartupModeToggle(settings: model.settings)
                }
                Section {
                    DisclosureGroup(isExpanded: $showAdvanced) {
                        Picker("SteamOS branch", selection: $model.branch) {
                            ForEach(DiskCreator.branches, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Stepper(value: $model.homeGiB, in: 16...2048, step: 16) {
                            HStack {
                                Text("Home partition (games, sparse)")
                                Spacer()
                                Text("\(model.homeGiB) GB").monospacedDigit()
                            }
                        }
                        HStack {
                            Text("Password for user steamos (optional)")
                            Spacer()
                            SecureField("none", text: $model.password).frame(width: 160)
                        }
                    } label: {
                        Text("Advanced")
                    }
                }
                Section {
                    CrashReportsToggle(settings: model.settings)
                }
            }
        }
    }

    /// Volume usage: used, then what the new disk needs (blue), then the rest that stays free.
    @ViewBuilder private var storage: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.pathExists {
                Text("A file with this name exists; it is never overwritten. Choose another name.")
                    .font(.caption).foregroundStyle(.red)
            } else if let space = model.volumeSpace {
                let used = Double(space.total - space.free) / Double(space.total)
                let need = min(Double(CreateDiskModel.neededBytes), Double(space.free)) / Double(space.total)
                GeometryReader { g in
                    HStack(spacing: 0) {
                        Rectangle().fill(Color.secondary.opacity(0.45)).frame(width: g.size.width * used)
                        Rectangle().fill(Color.accentColor).frame(width: max(3, g.size.width * need))
                        Rectangle().fill(Color.secondary.opacity(0.15))
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 6)
                Text(verbatim: model.freeSpace)
                    .font(.caption)
                    .foregroundStyle(space.free < CreateDiskModel.neededBytes ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func choose() {
        let panel = NSSavePanel()
        panel.title = String(localized: "Location of the new SteamOS disk")
        panel.nameFieldStringValue = (model.path as NSString).lastPathComponent
        panel.directoryURL = URL(fileURLWithPath: (model.path as NSString).deletingLastPathComponent)
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            // NSSavePanel asked about replacing; DiskCreator never replaces: pick a free name instead.
            model.path = CreateDiskModel.freePath(url.path)
        }
    }
}

private struct LicenseStep: View {
    @ObservedObject var model: CreateDiskModel

    var body: some View {
        StepHeader(title: String(localized: "Valve's License"), subtitle: SteamOSLicense.localizedSummary)
        Form {
            Section {
                agreement("SteamOS End User License Agreement", SteamOSLicense.eulaURL)
                agreement("Steam Subscriber Agreement", SteamOSLicense.ssaURL)
            }
            Section {
                Toggle("I accept Valve's SteamOS license and the Steam Subscriber Agreement",
                       isOn: $model.licenseAccepted)
                    .toggleStyle(.checkbox)
                    .disabled(model.running || model.result != nil)
            }
        }
    }

    private func agreement(_ title: LocalizedStringKey, _ url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 12) {
                Image(systemName: "doc.text").frame(width: 20).foregroundStyle(.blue)
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "arrow.up.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct InstallStep: View {
    @ObservedObject var model: CreateDiskModel

    private var title: String {
        if model.done { return String(localized: "SteamOS Is Ready") }
        if model.error != nil { return String(localized: "Failed") }
        if model.interrupted { return String(localized: "Stopped") }
        return model.status?.localizedTitle ?? String(localized: "Starting…")
    }

    private var subtitle: String {
        if model.done {
            return model.firstRun
                ? String(localized: "The first start finishes the setup inside the virtual machine and signs you in to Steam. It takes a few minutes.")
                : String(localized: "The new disk is used from the next start.")
        }
        return String(localized: "You can stop and resume the installation. Stella keeps the data you’ve downloaded.")
    }

    var body: some View {
        StepHeader(title: title, subtitle: subtitle)
        Form {
            Section {
                ForEach(CreateDiskModel.Phase.allCases, id: \.self) { phase in
                    phaseRow(phase)
                }
            }
            if let error = model.error {
                Section {
                    Label {
                        Text(verbatim: error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            } else if model.done {
                Section {
                    LabeledContent("Location") {
                        Text(verbatim: ((model.result?.path ?? model.path) as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    if let result = model.result {
                        LabeledContent("SteamOS", value: result.version)
                    }
                }
            }
        }
    }

    private func phaseRow(_ phase: CreateDiskModel.Phase) -> some View {
        let done = model.done || phase.rawValue < model.phase.rawValue
        let active = !done && phase == model.phase
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : active ? "circle.inset.filled" : "circle")
                .foregroundStyle(done ? Color.green : active ? Color.accentColor : Color.secondary)
                .font(.system(size: 15)).frame(width: 20)
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(verbatim: phase.title).foregroundStyle(active || done ? .primary : .secondary)
                    Spacer()
                    if active, let left = model.remaining, model.running {
                        Text(verbatim: CreateDiskModel.timeLeft(left)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if active {
                    ProgressView(value: model.phaseFraction)
                        .accessibilityLabel(Text(verbatim: phase.title))
                    if let status = model.status, model.error == nil {
                        Text(verbatim: status.localizedDetail).monospacedDigit()
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

extension CreateDiskModel {
    static func timeLeft(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded(.up))
        return minutes <= 1 ? String(localized: "Less than a minute left") : String(localized: "About \(minutes) min left")
    }
}

// MARK: - Window

private struct CreateDiskView: View {
    @ObservedObject var model: CreateDiskModel
    let chooseExisting: () -> Void
    let close: () -> Void
    let startSteamOS: () -> Void

    static let inset: CGFloat = 30

    var body: some View {
        HStack(spacing: 0) {
            SetupSidebar(model: model)
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    switch model.step {
                    case .welcome: WelcomeStep(model: model, chooseExisting: chooseExisting)
                    case .setup: SetupStep(model: model)
                    case .license: LicenseStep(model: model)
                    case .install: InstallStep(model: model)
                    }
                }
                .id(model.step)
                .stellaForm(inset: Self.inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 48)
                Divider()
                HStack(spacing: 10) {
                    secondaryButton
                    Spacer()
                    primaryButton
                }
                .padding(.horizontal, Self.inset)
                .padding(.vertical, 16)
            }
            .background { StellaPanelBackground() }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder private var secondaryButton: some View {
        switch model.step {
        case .welcome:
            Button("Quit") { close() }.keyboardShortcut(.cancelAction)
        case .setup:
            if model.firstRun { Button("Back") { model.step = .welcome } }
            else { Button("Cancel") { close() }.keyboardShortcut(.cancelAction) }
        case .license:
            Button("Back") { model.step = .setup }
        case .install:
            if model.running { Button("Stop") { model.cancel() } }
            else if !model.done { Button("Back") { model.step = .setup } }
        }
    }

    @ViewBuilder private var primaryButton: some View {
        switch model.step {
        case .welcome:
            EmptyView()
        case .setup:
            Button("Continue") { model.step = .license }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(model.pathExists)
        case .license:
            Button(model.interrupted ? String(localized: "Resume") : String(localized: "Install")) { model.start() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!model.licenseAccepted || model.pathExists)
        case .install:
            if model.done {
                Button(model.firstRun ? String(localized: "Start SteamOS") : String(localized: "Done")) {
                    model.firstRun ? startSteamOS() : close()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            } else if !model.running {
                Button(model.error != nil ? String(localized: "Try Again") : String(localized: "Resume")) { model.start() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

final class CreateDiskWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let model: CreateDiskModel
    private var modal = false
    /// First run: an existing image chosen on the Welcome step.
    private var chosenPath: String?
    private static var current: CreateDiskWindowController?
    /// The non-modal window (Settings > Advanced, --selftest-settings captures).
    static var visibleWindow: NSWindow? { current?.window }

    init(settings: LauncherSettings, firstRun: Bool = false) {
        model = CreateDiskModel(settings: settings, firstRun: firstRun)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 810, height: 646),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = firstRun ? String(localized: "Welcome to Stella") : String(localized: "Create SteamOS Disk")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.titlebarSeparatorStyle = .none
        window.minSize = NSSize(width: 700, height: 490)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.delegate = self
        let surface = NSVisualEffectView(frame: window.contentView!.bounds)
        surface.material = .underWindowBackground
        surface.blendingMode = .behindWindow
        let assistant = NSHostingView(rootView: CreateDiskView(
            model: model,
            chooseExisting: { [weak self] in self?.chooseExisting() },
            close: { [weak self] in self?.window.performClose(nil) },
            startSteamOS: { NSApp.stopModal(withCode: .OK) }))
        assistant.sizingOptions = []
        for view in [assistant, SettingsEdgeView()] {
            view.frame = surface.bounds
            view.autoresizingMask = [.width, .height]
            surface.addSubview(view)
        }
        window.contentView = surface
    }

    /// First run: blocks until there is a disk (a new one, or an existing image) and returns its
    /// path and whether to start SteamOS now, or nil when the user quits before there is one. A
    /// disk written before the window was closed (on "SteamOS Is Ready") is kept, not started.
    static func runFirstRun(settings: LauncherSettings) -> (path: String, start: Bool)? {
        let c = CreateDiskWindowController(settings: settings, firstRun: true)
        c.modal = true
        c.window.center()
        let code = NSApp.runModal(for: c.window)
        c.window.orderOut(nil)
        return firstRunOutcome(code: code, written: c.model.result?.path, chosen: c.chosenPath)
    }

    static func firstRunOutcome(code: NSApplication.ModalResponse, written: String?,
                                chosen: String?) -> (path: String, start: Bool)? {
        let start = code == .OK
        if let written { return (written, start) }
        guard start, let chosen else { return nil }
        return (chosen, true)
    }

    /// --selftest-settings: closing the window after the disk was written keeps the disk.
    static func firstRunSelfCheck() -> [String] {
        var f: [String] = []
        if firstRunOutcome(code: .cancel, written: "/d.img", chosen: nil).map({ $0 == ("/d.img", false) }) != true {
            f.append("first run: a written disk is lost when the window is closed")
        }
        if firstRunOutcome(code: .OK, written: "/d.img", chosen: nil).map({ $0 == ("/d.img", true) }) != true
            || firstRunOutcome(code: .OK, written: nil, chosen: "/e.img").map({ $0 == ("/e.img", true) }) != true
            || firstRunOutcome(code: .cancel, written: nil, chosen: nil) != nil {
            f.append("first run: start / existing disk / quit outcomes")
        }
        return f
    }

    /// Settings > Advanced: the new disk becomes the configured disk image (next start).
    static func show(settings: LauncherSettings, firstRun: Bool = false) {
        if let c = current {
            c.window.makeKeyAndOrderFront(nil)
            return
        }
        let c = CreateDiskWindowController(settings: settings, firstRun: firstRun)
        c.model.onFinish = { r in settings.diskImage = r.path }
        current = c
        c.window.center()
        c.window.makeKeyAndOrderFront(nil)
    }

    /// --selftest-settings: the open window's model, to show each step.
    static var visibleModel: CreateDiskModel? { current?.model }

    private func chooseExisting() {
        let panel = NSOpenPanel()
        AppBundle.configureDiskPanel(panel)
        panel.message = String(localized: "Raw GPT disk image (e.g. steamos.img). It stays where it is.")
        guard panel.runModal() == .OK, let url = panel.url,
              MainActor.assumeIsolated({ AppBundle.acceptDiskSelection(url.path) }) else { return }
        chosenPath = url.path
        if modal { NSApp.stopModal(withCode: .OK) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.running else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Stop creating the disk?")
        alert.informativeText = String(localized: "Downloaded data is kept; creating the disk again continues from there.")
        alert.addButton(withTitle: String(localized: "Stop"))
        alert.addButton(withTitle: String(localized: "Continue"))
        if alert.runModal() == .alertFirstButtonReturn { model.cancel() }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if modal { NSApp.stopModal(withCode: .cancel) }
        if CreateDiskWindowController.current === self { CreateDiskWindowController.current = nil }
    }
}
