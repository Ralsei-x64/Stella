import AppKit
import QuartzCore

/// Compact shutdown progress and the post-boot no-picture diagnostic. A click on
/// shutdown progress expands it into the window. Startup progress lives in OverlayView.
final class ProgressPillView: LoaderCardView {
    struct Content: Equatable {
        var title: String
        var detail: String
        /// Overall fraction, when available.
        var fraction: Double?
        init(title: String, detail: String, fraction: Double?) {
            self.title = title
            self.detail = detail
            self.fraction = fraction
        }

        init(_ s: ProgressState) {
            self.init(title: s.title, detail: s.detail, fraction: s.stageId == "boot-failed" ? nil : s.fraction)
        }

        var percentText: String {
            guard let fraction else { return "" }
            return "\(Int((fraction * 100).rounded(.down)))%"
        }
    }

    private(set) var content = Content(title: "", detail: "", fraction: nil)
    var onClick: (() -> Void)?
    var clickable: () -> Bool = { false }

    func update(_ value: Content) {
        content = value
        update(title: value.title, detail: value.detail, status: value.percentText)
    }

    private var acceptsClick: Bool { shown && onClick != nil && clickable() }

    /// The click that activates the window expands the pill too (as clicks reach the guest).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, acceptsClick, let superview else { return nil }
        return cardFrame.contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard acceptsClick, cardFrame.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }

    override func resetCursorRects() {
        if acceptsClick { addCursorRect(cardFrame, cursor: .pointingHand) }
    }

}

/// "Waiting for SteamOS to draw…" after `ready`: the window has had no guest picture at all for
/// `missingThreshold` (scanout off, or no frame since the last scanout set / resize) or the
/// presented picture has been black for `blackThreshold`, while Steam or the desktop has focus
/// and SteamOS neither sleeps nor is paused / suspended (a game's idle GPU is the GPU-idle card's
/// job). The report says what is known: a guest detail line received after `ready` if any, why
/// (display off / no frame / black picture), the heartbeat and the VM's CPU. It ends with the
/// first non-black frame. Black = at least `blackFraction` of Scanout's sparse sample points
/// below its luma threshold; a frame is sampled only when a newer one was presented, at most
/// once per `tick`. Main thread only.
final class NoPictureGuard {
    struct Report: Equatable {
        var title: String
        var detail: String
    }

    static let tick: TimeInterval = 0.25
    static let missingThreshold: TimeInterval = 3
    static let blackThreshold: TimeInterval = 5
    static let blackFraction = 0.995
    static let title = String(localized: "Waiting for SteamOS to draw…")

    private let probe: (UInt64) -> Scanout.Probe
    private var timer: DispatchSourceTimer?
    /// `presented` of the last sampled frame (`.max`: sample the current one).
    private var seen = UInt64.max
    /// Darkness of the latest sampled frame of the current picture.
    private var lastDark: Double?
    /// No picture since (scanout off, or no frame since the last set / resize).
    private var missingSince: CFTimeInterval?
    /// No picture or a black one since; a non-black frame resets it.
    private var darkSince: CFTimeInterval?
    private var shownSince: CFTimeInterval?
    private var lastAlive: CFTimeInterval = 0
    private var cpuSamples: [(CFTimeInterval, Double)] = []

    /// Steam is ready (the boot overlay / pill is gone; the guest is not shutting down).
    var ready = false { didSet { if ready != oldValue { gateChanged("not ready") } } }
    /// A game has focus: the GPU-idle card covers games.
    var gameFocused = false { didSet { if gameFocused != oldValue { gateChanged("game focused") } } }
    /// "Game paused" (GamePause confirmed a frozen game).
    var gamePaused = false { didSet { if gamePaused != oldValue { gateChanged("game paused") } } }
    /// SteamOS sleeps.
    var asleep = false { didSet { if asleep != oldValue { gateChanged("SteamOS asleep") } } }
    /// The VM is paused (suspend, guest sleep).
    var vmPaused = false { didSet { if vmPaused != oldValue { gateChanged("VM paused") } } }
    /// A guest detail line received after `ready` (`log …`), if any.
    var lastKnown: () -> String? = { nil }
    /// Report to show, or nil to hide.
    var onChange: ((Report?) -> Void)?
    private(set) var report: Report?

    init(probe: @escaping (UInt64) -> Scanout.Probe) {
        self.probe = probe
    }

    private var gateOpen: Bool { ready && !gameFocused && !gamePaused && !asleep && !vmPaused }

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + NoPictureGuard.tick, repeating: NoPictureGuard.tick, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    /// Guest heartbeat (`alive <uptime_ms> <loadavg1>`).
    func alive() { lastAlive = CACurrentMediaTime() }

    /// The agent ended with the gamescope session (bare `focus desktop`): no heartbeat is expected.
    func heartbeatsEnded() { lastAlive = 0 }

    /// Closed: hide at once. Opened: the clocks start now (stale dark time never counts).
    private func gateChanged(_ closedBy: String) {
        missingSince = nil
        darkSince = nil
        lastDark = nil
        seen = .max
        cpuSamples.removeAll()
        if !gateOpen { hide(closedBy) }
    }

    private func poll() {
        guard gateOpen else { return }
        let now = CACurrentMediaTime()
        let p = probe(seen)
        if let d = p.dark {
            seen = p.presented
            lastDark = d
        }
        let missing = !p.enabled || !p.hasPicture
        if missing {
            lastDark = nil
            if missingSince == nil { missingSince = now }
            if darkSince == nil { darkSince = now }
        } else {
            missingSince = nil
            if let d = lastDark {
                if d >= NoPictureGuard.blackFraction {
                    if darkSince == nil { darkSince = now }
                } else if darkSince != nil {
                    darkSince = nil
                    hide("first non-black frame")
                }
            }
        }
        noteCPU(now)
        let reason = missing ? (p.enabled ? "no frame" : "display off") : "black picture"
        if shownSince == nil {
            let due = missing ? now - (missingSince ?? now) >= NoPictureGuard.missingThreshold
                              : now - (darkSince ?? now) >= NoPictureGuard.blackThreshold
            guard due, let since = darkSince else { return }
            shownSince = since
            log("no-picture: shown after \(String(format: "%.1f", now - since)) s (\(reason)"
                + (missing ? "" : String(format: " %.1f%%", (lastDark ?? 1) * 100)) + "; \(status(now)))")
        }
        guard let since = shownSince else { return }
        var parts: [String] = []
        if let known = lastKnown(), !known.isEmpty { parts.append(known) }
        let seconds = Int(now - since)
        parts.append(missing
            ? (p.enabled ? String(localized: "no frame \(seconds) s") : String(localized: "display off \(seconds) s"))
            : String(localized: "black picture \(seconds) s"))
        if let guest = guestText(now) { parts.append(guest) }
        let cores = String(format: "%.1f", cpu())
        parts.append(String(localized: "VM CPU \(cores) cores"))
        let r = Report(title: NoPictureGuard.title, detail: parts.joined(separator: " · "))
        if r != report {
            report = r
            onChange?(r)
        }
    }

    private func hide(_ why: String) {
        guard let since = shownSince else { return }
        shownSince = nil
        report = nil
        log("no-picture: hidden after \(String(format: "%.1f", CACurrentMediaTime() - since)) s (\(why))")
        onChange?(nil)
    }

    // MARK: wording

    private func guestText(_ now: CFTimeInterval) -> String? {
        guard lastAlive > 0 else { return nil }
        let age = now - lastAlive
        return age > StallMonitor.heartbeatTimeout
            ? String(localized: "guest not responding for \(Int(age)) s")
            : String(localized: "guest alive")
    }

    private func status(_ now: CFTimeInterval) -> String {
        let guest: String
        if lastAlive > 0 {
            let age = now - lastAlive
            guest = age > StallMonitor.heartbeatTimeout ? "guest not responding for \(Int(age)) s" : "guest alive"
        } else {
            guest = "no guest heartbeat"
        }
        return guest + ", CPU \(String(format: "%.1f", cpu())) cores"
    }

    private func noteCPU(_ now: CFTimeInterval) {
        cpuSamples.append((now, StallMonitor.cpuSeconds()))
        while let first = cpuSamples.first, now - first.0 > 1.01, cpuSamples.count > 2 { cpuSamples.removeFirst() }
    }

    /// Cores this process (vCPUs included) kept busy over the last second.
    private func cpu() -> Double {
        guard cpuSamples.count >= 2, let a = cpuSamples.first, let b = cpuSamples.last, b.0 > a.0 else { return 0 }
        return max(0, (b.1 - a.1) / (b.0 - a.0))
    }
}

class LoaderCardView: NSView {
    var minimumCardHeight: CGFloat { 84 }
    private let cardShadow = StellaCardShadowLayer()
    let surface = StellaCardSurface()
    private var card: StellaStatusCardLayer { surface.card }
    private static let snapshotContext = CIContext()
    private let spinner = CALayer()
    private let titleLayer = StellaTitleLayer()
    private let detailLayer = CATextLayer()
    private let statusLayer = CATextLayer()
    private let linkLayer = CATextLayer()
    private var title = ""
    private var detail = ""
    private var status = ""
    private(set) var shown = false
    /// Shown or hidden (after the fade-out), and the "Report…" link placed or removed on a card
    /// already shown: the window hides the Mac cursor over the picture and shows it over the
    /// link, so it re-decides then.
    var onVisibilityChange: (() -> Void)?

    var currentTitle: String { title }
    var currentDetail: String { detail }
    /// The card and the spinner, in view coordinates (self-test pixel checks).
    var cardFrame: CGRect { surface.frame }
    var spinnerFrame: CGRect { spinner.frame.offsetBy(dx: cardFrame.minX, dy: cardFrame.minY) }
    /// "Report…" on the card (Report a Problem), in view coordinates; empty when not shown.
    var reportLinkFrame: CGRect {
        showsReportLink && onReport != nil ? linkLayer.frame.offsetBy(dx: cardFrame.minX, dy: cardFrame.minY) : .zero
    }
    /// Opens Report a Problem (the link is shown only when this is set).
    var onReport: (() -> Void)?
    /// The "not responding" wording: show the link.
    var showsReportLink = false {
        didSet {
            guard showsReportLink != oldValue else { return }
            reportLinkChanged = true
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }
    }
    /// layout() places the link, then onVisibilityChange re-decides the cursor over it.
    private var reportLinkChanged = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        autoresizingMask = [.width, .height]
        layer!.backgroundColor = OverlayView.color(0, 0.20)
        spinner.opacity = 0.55
        for alpha in [1.0, 0.87, 0.75, 0.63, 0.51, 0.39, 0.27, 0.15] {
            let blade = CALayer()
            blade.backgroundColor = OverlayView.color(0xd9d9d9, alpha)
            spinner.addSublayer(blade)
        }
        detailLayer.alignmentMode = .left
        detailLayer.isWrapped = true
        statusLayer.alignmentMode = .left
        linkLayer.alignmentMode = .left
        linkLayer.truncationMode = .end
        for l in [spinner, titleLayer, detailLayer, statusLayer, linkLayer] { card.addSublayer(l) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        layer!.addSublayer(cardShadow)
        addSubview(surface)
        alphaValue = 0
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard shown, alphaValue > 0, let superview else { return nil }
        return reportLinkFrame.contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard reportLinkFrame.contains(convert(event.locationInWindow, from: nil)) else { return }
        log("stall: Report… clicked")
        onReport?()
    }

    override func resetCursorRects() {
        if !reportLinkFrame.isEmpty { addCursorRect(reportLinkFrame, cursor: .pointingHand) }
    }

    override var isOpaque: Bool { false }

    // MARK: visibility

    /// Pop in on first appearance and start the spinner.
    func show() {
        guard !shown else { return }
        shown = true
        isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        surface.transition(appearing: true, in: self, shadow: cardShadow)
        startSpinner()
        onVisibilityChange?()
    }

    func hide(animated: Bool = true) {
        guard shown || (!animated && !isHidden) else { return }
        shown = false
        surface.transition(appearing: false, in: self, shadow: cardShadow, animated: animated) { [weak self] in
            guard let self else { return }
            self.isHidden = true
            for l in [self.layer!, self.card, self.spinner, self.titleLayer, self.detailLayer, self.statusLayer, self.linkLayer] { l.removeAllAnimations() }
            self.onVisibilityChange?()
        }
    }

    /// True when hidden and idle (no layer animations running).
    var isIdle: Bool {
        isHidden && [layer!, surface.layer!, card, spinner, titleLayer, detailLayer, statusLayer, linkLayer].allSatisfy { ($0.animationKeys() ?? []).isEmpty }
    }

    private func startSpinner() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let rotation = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        rotation.values = (0...8).map { -Double($0) * .pi / 4 }
        rotation.calculationMode = .discrete
        rotation.duration = 0.8
        rotation.repeatCount = .infinity
        spinner.add(rotation, forKey: "spin")
    }

    // MARK: content

    func update(title: String, detail: String, status: String = "") {
        guard title != self.title || detail != self.detail || status != self.status else { return }
        self.title = title
        self.detail = detail
        self.status = status
        setAccessibilityLabel(title)
        setAccessibilityValue([detail, status].filter { !$0.isEmpty }.joined(separator: "\n"))
        needsLayout = true
    }

    private var scaleFactor: CGFloat { max(0.62, min(bounds.width / 1920, bounds.height / 1080)) }
    // Figma exports its 10 px background blur as a Gaussian with a 5 px standard deviation.
    private var backdropSigma: CGFloat { 5 * scaleFactor }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = bounds
        let k = scaleFactor
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let pad = 31 * k, spin = 32 * k, gap = 20 * k
        let width = min(573 * k, max(0, b.width - 16))
        let textX = pad + spin + gap
        let textWidth = max(1, width - textX - pad)
        let titleFont = NSFont.systemFont(ofSize: 24 * k, weight: .medium)
        let bodyFont = NSFont.systemFont(ofSize: 18 * k)
        let body = NSAttributedString(string: detail, attributes: [
            .font: bodyFont, .foregroundColor: OverlayView.color(0xffffff, 0.5)])
        let detailHeight = ceil(body.boundingRect(with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
                                                  options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        let titleHeight = ceil(29 * k)
        let statusHeight = status.isEmpty ? 0 : ceil(21 * k)
        let statusBlock = status.isEmpty ? 0 : 5 * k + statusHeight
        let hasLink = showsReportLink && onReport != nil
        let linkHeight = hasLink ? ceil(23 * k) : 0
        let linkGap = hasLink ? 5 * k : 0
        let textHeight = titleHeight + (detail.isEmpty ? 0 : 5 * k + detailHeight) + statusBlock + linkGap + linkHeight
        let height = max(minimumCardHeight * k, textHeight + 52 * k)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in [layer!, spinner, titleLayer, detailLayer, statusLayer, linkLayer] { l.contentsScale = scale }
        let cardFrame = CGRect(x: b.midX - width / 2, y: min(56 * k, b.height * 0.06), width: width, height: height)
        surface.fit(cardFrame, shadow: cardShadow, designScale: k, backingScale: scale)
        spinner.bounds = CGRect(x: 0, y: 0, width: spin, height: spin)
        spinner.position = CGPoint(x: pad + spin / 2, y: height / 2)
        for (i, blade) in (spinner.sublayers ?? []).enumerated() {
            let angle = CGFloat(i) * .pi / 4
            blade.bounds = CGRect(x: 0, y: 0, width: 4 * k, height: 10 * k)
            blade.position = CGPoint(x: spin / 2 - sin(angle) * 11 * k, y: spin / 2 + cos(angle) * 11 * k)
            blade.cornerRadius = 2 * k
            blade.setAffineTransform(CGAffineTransform(rotationAngle: angle))
        }
        let bottom = (height - textHeight) / 2
        titleLayer.frame = CGRect(x: textX, y: bottom + textHeight - titleHeight, width: textWidth, height: titleHeight)
        titleLayer.setText(title, font: titleFont, alignment: .left)
        detailLayer.frame = CGRect(x: textX, y: bottom + linkHeight + linkGap + statusBlock, width: textWidth, height: detailHeight)
        detailLayer.string = body
        statusLayer.isHidden = status.isEmpty
        statusLayer.frame = CGRect(x: textX, y: bottom + linkHeight + linkGap, width: textWidth, height: statusHeight)
        statusLayer.string = NSAttributedString(string: status, attributes: [
            .font: NSFont.systemFont(ofSize: 18 * k, weight: .medium),
            .foregroundColor: OverlayView.color(0xffffff, 0.5)])
        linkLayer.isHidden = !hasLink
        let link = NSAttributedString(string: String(localized: "Report…", comment: "Link to report an unresponsive VM to the developer"),
                                      attributes: [.font: bodyFont, .foregroundColor: OverlayView.color(0x72bfff),
                                                   .underlineStyle: NSUnderlineStyle.single.rawValue])
        linkLayer.frame = hasLink ? CGRect(x: textX, y: bottom, width: min(textWidth, ceil(link.size().width) + 2), height: linkHeight) : .zero
        linkLayer.string = link
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
        if reportLinkChanged {
            reportLinkChanged = false
            onVisibilityChange?()
        }
    }

    /// Render the indicator (model values) over `background` at `scale` pixels per point.
    func renderImage(scale: CGFloat, under background: CGImage?) -> CGImage? {
        renderLayerImage(scale: scale, under: background) { ctx in
            // A layer-tree snapshot has no WindowServer backdrop. Sample the same guest
            // pixels at output resolution, including pixels beyond the card's rounded edges.
            guard let background else { return }
            let target = self.bounds.size
            let input = CIImage(cgImage: background).transformed(by: CGAffineTransform(
                scaleX: target.width * scale / CGFloat(background.width),
                y: target.height * scale / CGFloat(background.height)))
            let crop = self.cardFrame.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            let blurred = input.clampedToExtent().applyingGaussianBlur(sigma: self.backdropSigma * scale)
            guard let patch = Self.snapshotContext.createCGImage(blurred, from: crop) else { return }
            ctx.addPath(StellaInsetLayer.continuousPath(in: self.cardFrame, radius: self.card.cornerRadius))
            ctx.clip()
            ctx.draw(patch, in: crop.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)))
        }
    }
}
