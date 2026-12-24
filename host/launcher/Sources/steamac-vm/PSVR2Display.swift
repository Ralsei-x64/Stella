import AppKit
import CPSVR2
import QuartzCore

/// Only present the HMD scanout on an identified, full-resolution, extended PS VR2.
/// A disconnected headset must never move a fullscreen window onto the main display.
final class PSVR2Display: NSObject {
    private let scanout: Scanout
    private let presenter: Presenter
    private let screenView: PSVR2Screen?
    private var lastWindowFrame: UInt64?
    private var window: NSWindow?
    private var target: CGDirectDisplayID?
    private var link: CADisplayLink?
    private var renderer: Renderer?
    private var layer: CAMetalLayer?
    // VMView manages direct Metal sublayers as DXMT game surfaces. Keep the
    // eye mirror separate so Steam focus and HUD updates never hide it.
    struct Mirror {
        let container = CALayer()
        let output = CAMetalLayer()
        init(in parent: CALayer) {
            container.frame = parent.bounds
            container.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            output.frame = container.bounds
            output.autoresizingMask = container.autoresizingMask
            container.addSublayer(output)
            parent.addSublayer(container)
        }
    }
    private var mirror: Mirror?
    private var nextMirrorTime: CFTimeInterval = 0
    private var reportTime: CFTimeInterval = 0
    private var frameCount = 0
    var onDashboardReady: (() -> Void)?
    private var showing = false
    var paused = false { didSet { link?.isPaused = paused; if paused { blank() } } }

    init(scanout: Scanout, presenter: Presenter) {
        self.scanout = scanout
        self.presenter = presenter
        do { screenView = try PSVR2Screen(device: presenter.renderer.device) }
        catch {
            screenView = nil
            log("PS VR2: could not build the SteamOS screen pipeline: \(error)")
        }
        super.init()
        PSVR2Status.shared.canShowScreen = screenView != nil
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didLaunch),
            name: NSApplication.didFinishLaunchingNotification, object: nil)
        screensChanged()
    }

    @objc private func didLaunch() {
        if window == nil { screensChanged() }
    }

    private static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func isHeadset(_ screen: NSScreen) -> Bool {
        guard let id = displayID(screen),
              id != CGMainDisplayID(), CGDisplayIsInMirrorSet(id) == 0,
              let mode = CGDisplayCopyDisplayMode(id),
              mode.pixelWidth == PSVR2Panel.width, mode.pixelHeight == PSVR2Panel.height else { return false }
        let name = screen.localizedName.lowercased().filter { !$0.isWhitespace }
        return (CGDisplayVendorNumber(id) == PSVR2Panel.vendor && CGDisplayModelNumber(id) == PSVR2Panel.product)
            || name == "psvr2" || name == "playstationvr2"
    }

    static var available: Bool { NSScreen.screens.contains(where: isHeadset) }

    @objc private func screensChanged() {
        // Entering a full-screen Space can issue several notifications even
        // though the headset never moved. Keep its last frame during standby.
        let panel = NSScreen.screens.first(where: Self.isHeadset)
        if let panel, let target, Self.displayID(panel) == target, let window,
           window.screen.flatMap(Self.displayID) == target, window.frame == panel.frame,
           window.isVisible, link?.preferredFrameRateRange.preferred == Float(panel.maximumFramesPerSecond) {
            return
        }
        mirror?.container.removeFromSuperlayer()
        mirror = nil
        link?.invalidate()
        link = nil
        window?.orderOut(nil)
        window = nil
        target = nil
        renderer = nil
        layer = nil
        lastWindowFrame = nil
        showing = false
        let status = PSVR2Status.shared
        guard let screen = panel else {
            if status.display { log("PS VR2: extended display disconnected") }
            status.display = false
            return
        }
        let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.backgroundColor = .black
        w.ignoresMouseEvents = true
        w.isExcludedFromWindowsMenu = true
        w.collectionBehavior = [.stationary, .ignoresCycle, .canJoinAllSpaces, .fullScreenAuxiliary]
        w.level = .screenSaver
        w.setFrame(screen.frame, display: false)
        guard let view = w.contentView, let id = Self.displayID(screen),
              w.screen.flatMap(Self.displayID) == id else { status.display = false; return }
        let r = Renderer()
        r.onFirstOnScreen = { log("PS VR2: first guest frame presented on the headset display") }
        let metal = CAMetalLayer()
        metal.device = r.device
        metal.pixelFormat = Renderer.layerFormat
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metal.backgroundColor = NSColor.black.cgColor
        metal.contentsScale = screen.backingScaleFactor
        view.layer = metal
        view.wantsLayer = true
        metal.drawableSize = CGSize(width: Int(PSVR2Panel.width), height: Int(PSVR2Panel.height))
        window = w
        target = id
        renderer = r
        layer = metal
        w.orderFrontRegardless()
        let clock = view.displayLink(target: self, selector: #selector(tick))
        let rate = Float(screen.maximumFramesPerSecond)
        if rate > 0 { clock.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate) }
        clock.isPaused = paused
        clock.add(to: .main, forMode: .common)
        link = clock
        status.display = true
        log("PS VR2: extended display ready at 4000×2040, up to \(screen.maximumFramesPerSecond) Hz")
    }

    private func blank() {
        guard showing else { return }
        mirror?.container.removeFromSuperlayer()
        mirror = nil
        lastWindowFrame = nil
        renderer?.dropTexture()
        if let layer { renderer?.draw(to: layer) }
        showing = false
    }

    // Gamescope uses an OpenVR overlay in Frame mode. Its ordinary desktop
    // scanout stays black. Reuse the uploaded headset texture at a lower rate
    // for the Mac window, leaving the headset's display link in charge.
    private func updateMirror(_ renderer: Renderer, at time: CFTimeInterval) {
        guard time >= nextMirrorTime, let view = presenter.view,
              let screenView, let image = renderer.texture,
              view.window?.occlusionState.contains(.visible) == true else { return }
        nextMirrorTime = time + 1.0 / 30
        let bounds = view.metalLayer.bounds
        guard bounds.width >= 1, bounds.height >= 1 else { return }
        let first = mirror == nil
        if first {
            let surface = Mirror(in: view.metalLayer)
            surface.output.device = renderer.device
            surface.output.pixelFormat = Renderer.layerFormat
            surface.output.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            mirror = surface
        }
        guard let output = mirror?.output else { return }
        let scale = min(view.metalLayer.contentsScale, 1280 / bounds.width, 960 / bounds.height)
        let size = CGSize(width: max(1, (bounds.width * scale).rounded()),
                          height: max(1, (bounds.height * scale).rounded()))
        if output.drawableSize != size { output.drawableSize = size }
        guard let drawable = output.nextDrawable() else { return }
        if first {
            drawable.addPresentedHandler { d in
                if d.presentedTime > 0 { log("PS VR2: left eye presented in the Mac window") }
            }
        }
        renderer.submitCapture { command in
            screenView.encode(image, into: drawable.texture, on: command, mirror: true)
            command.present(drawable)
        }
    }

    @objc private func tick() {
        guard let renderer, let layer, !paused, let target, window?.screen.flatMap(Self.displayID) == target
        else { blank(); return }
        if !scanout.enabled {
            if mirror != nil { blank() }
            let status = PSVR2Status.shared
            let source = presenter.renderer
            guard status.showScreen, status.usb == PSVR2_CONNECTED, let screenView,
                  presenter.scanout.enabled, let image = source.texture else { blank(); return }
            guard lastWindowFrame != presenter.framesShown, let drawable = layer.nextDrawable() else { return }
            if lastWindowFrame == nil {
                drawable.addPresentedHandler { d in
                    if d.presentedTime > 0 { log("PS VR2: SteamOS screen presented to both eyes") }
                }
            }
            // Share the window's queue and texture fence. Never take a second
            // frame from scanout zero or race a partial upload on the CPU.
            source.submitCapture { command in
                screenView.encode(image, into: drawable.texture, on: command)
                command.present(drawable)
            }
            lastWindowFrame = presenter.framesShown
            showing = true
            return
        }
        if lastWindowFrame != nil { blank() }
        guard let size = scanout.geometry, size.width == PSVR2Panel.width, size.height == PSVR2Panel.height
        else { blank(); return }
        let time = CACurrentMediaTime()
        let frame = renderer.readerBlockingUpload() == nil ? scanout.take() : nil
        if let frame {
            renderer.upload(frame)
            scanout.release(frame)
            renderer.draw(to: layer)
            showing = true
            if PerfStats.shared != nil {
                if reportTime == 0 { reportTime = time }
                frameCount += 1
                if time - reportTime >= 3 {
                    log("PS VR2: submitted \(frameCount) headset frames in \(String(format: "%.2f", time - reportTime)) s")
                    frameCount = 0
                    reportTime = time
                }
            }
        }
        // SteamVR can enter standby while Steam is still signing in.
        guard showing, frame != nil || mirror == nil || onDashboardReady != nil else { return }
        let guest = PSVR2Status.shared.guest
        guard guest.contains("overlay") else { return }
        if guest.contains("frame"), guest.contains("vrcompositor"), guest.contains("vrdashboard") {
            onDashboardReady?()
            onDashboardReady = nil
        }
        updateMirror(renderer, at: time)
    }
}
