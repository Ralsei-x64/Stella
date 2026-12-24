import AppKit
import CKrun
import Foundation
import ImageIO
import Metal

/// `--selftest-display`: drives the real krun_display_backend vtable in-process (exactly the
/// calls libkrun's GPU thread makes) with synthetic frames in every supported format, then
/// checks the PNG dump path (CPU conversion) and the Metal path (offscreen render through the
/// same renderer/texture the window uses). In window mode the frames are also on screen.
enum SelfTest {
    struct Failure: Error { let message: String }

    static func run(_ o: Options) -> Never {
        let display = DisplayBackend()
        let renderer = Renderer()
        let presenter = Presenter(display: display, renderer: renderer)
        display.sink = presenter
        let outDir = o.selftestOut ?? FileManager.default.currentDirectoryPath
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        var wc: WindowController?
        let matched = DispatchSemaphore(value: 0)
        if !o.headless {
            let app = SteamacApplication.shared
            app.setActivationPolicy(.regular)
            let w = WindowController(title: "steamac-vm display self-test", width: o.displayWidth, height: o.displayHeight,
                                     renderer: renderer, inputs: nil, mouseMode: .auto)
            presenter.view = w.view
            w.view.metalLayer.framebufferOnly = false   // allow reading back what the window presents
            presenter.onScanoutResize = { [weak w] width, height in w?.scanoutResized(width: width, height: height) }
            w.onCloseRequest = { exit(2) }
            wc = w
            w.show()
            // Simulate arriving from a display with a different refresh rate.
            // No host mode change or second monitor is required.
            let rate = DisplayRefresh.rate(on: w.window.screen)
            w.view.guestRefreshRate = rate == 60 ? 120 : 60
            // --refresh match also exercises real AppKit screen changes when the
            // Mac has a second display with a different rate. Leave host modes alone.
            let original = w.window.frame.origin
            let alternate = o.explicit.contains("--refresh") && o.matchDisplay ? NSScreen.screens.first {
                !PSVR2Display.isHeadset($0) && DisplayRefresh.rate(on: $0) != rate
                    && $0.visibleFrame.width >= w.window.frame.width && $0.visibleFrame.height >= w.window.frame.height
            } : nil
            var destinations: [NSPoint] = []
            if let alternate {
                let frame = alternate.visibleFrame
                destinations = [NSPoint(x: frame.midX - w.window.frame.width / 2,
                                        y: frame.midY - w.window.frame.height / 2), original]
            }
            var previous = w.view.guestRefreshRate
            w.onGuestSizeRequest = { [weak w] width, height, hz in
                guard let w, hz != previous, hz == DisplayRefresh.rate(on: w.window.screen),
                      w.view.guestRefreshRate == hz else { return }
                log("selftest: window and guest mode matched at \(hz) Hz (\(width)×\(height))")
                previous = hz
                if destinations.isEmpty {
                    w.onGuestSizeRequest = nil
                    matched.signal()
                } else {
                    w.window.setFrameOrigin(destinations.removeFirst())
                }
            }
            w.matchDisplay = true
            w.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: w.window))
            log("selftest: window number \(w.window.windowNumber) on \(w.window.screen?.localizedName ?? "?")"
                + " backingScale=\(w.window.backingScaleFactor) (screencapture -l\(w.window.windowNumber) out.png)")
        }

        let feeder = Thread {
            var failures: [String] = []
            if wc != nil && matched.wait(timeout: .now() + 5) != .success {
                failures.append("Match Display did not send the screen's refresh rate to the guest")
            }
            failures += feed(display: display, presenter: presenter, renderer: renderer,
                             width: o.displayWidth, height: o.displayHeight, outDir: outDir)
            if failures.isEmpty {
                let metal = Renderer.superResolutionSupported ? "Metal offscreen (+ MetalFX)" : "Metal offscreen"
                let paths = wc == nil ? "CPU PNG + \(metal)" : "CPU PNG + \(metal) + window drawable"
                log("selftest: PASS (\(ScanoutFormat.all.count) formats, \(paths)) -> \(outDir)")
            } else {
                for f in failures { log("selftest: FAIL \(f)") }
            }
            if wc != nil {
                log("selftest: holding window for 6 s")
                Thread.sleep(forTimeInterval: 6)
            }
            exit(failures.isEmpty ? 0 : 1)
        }
        feeder.name = "selftest-gpu-thread"
        feeder.start()

        if wc != nil { NSApp.run() } else { dispatchMain() }
        exit(0)
    }

    typealias RGB = (UInt8, UInt8, UInt8)

    /// Quadrants red/green/blue/white plus an optional yellow square in the center.
    static func fill(_ buf: UnsafeMutablePointer<UInt8>, width w: Int, height h: Int, format: UInt32, square: Bool) {
        let off = ScanoutFormat.rgbOffsets(format)!
        let alphaOff = 6 - off.r - off.g - off.b
        for y in 0..<h {
            for x in 0..<w {
                var c: RGB
                switch (x < w / 2, y < h / 2) {
                case (true, true): c = (255, 0, 0)
                case (false, true): c = (0, 255, 0)
                case (true, false): c = (0, 0, 255)
                case (false, false): c = (255, 255, 255)
                }
                if square && abs(x - w / 2) < 16 && abs(y - h / 2) < 16 { c = (255, 255, 0) }
                let p = buf + (y * w + x) * 4
                p[off.r] = c.0; p[off.g] = c.1; p[off.b] = c.2
                p[alphaOff] = 0   // X/A byte zero: output must still be opaque
            }
        }
    }

    /// Hold two real GPU readers behind an event. Input must still be dispatchable, and queued
    /// partial updates must eventually show the newest complete frame without modifying either reader.
    private static func busyScanoutCheck() -> [String] {
        let display = DisplayBackend(), renderer = Renderer()
        let presenter = Presenter(display: display, renderer: renderer)
        let scanout = presenter.scanout
        _ = scanout.configure(width: 2, height: 1, format: UInt32(KRUN_RESOURCE_FORMAT_B_G_R_A))
        guard let gate = renderer.device.makeSharedEvent(),
              let first = renderer.device.makeBuffer(length: 256, options: .storageModeShared),
              let second = renderer.device.makeBuffer(length: 256, options: .storageModeShared) else {
            return ["GPU delay test resources"]
        }
        func frame(_ a: UInt8, _ b: UInt8, _ damage: DamageRect?) {
            guard let (id, ptr, _) = scanout.alloc() else { return }
            memset(ptr, Int32(a), 4)
            memset(ptr + 4, Int32(b), 4)
            _ = scanout.present(frameId: id, rect: damage)
            presenter.consume()
        }
        func readAfterGate(_ result: MTLBuffer) {
            guard let image = renderer.texture else { return }
            renderer.submitCapture { cb in
                cb.encodeWaitForEvent(gate, value: 1)
                let blit = cb.makeBlitCommandEncoder()!
                blit.copy(from: image, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                          sourceSize: .init(width: 2, height: 1, depth: 1), to: result, destinationOffset: 0,
                          destinationBytesPerRow: 256, destinationBytesPerImage: 256)
                blit.endEncoding()
            }
        }
        let left = DamageRect(x0: 0, y0: 0, x1: 1, y1: 1), right = DamageRect(x0: 1, y0: 0, x1: 2, y1: 1)
        let applied = DispatchSemaphore(value: 0)
        var failures: [String] = []
        DispatchQueue.main.sync {
            frame(10, 20, nil)
            readAfterGate(first)
            // Bounds the test even if an upload regresses to a synchronous GPU wait.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { gate.signaledValue = 1 }
            let start = CACurrentMediaTime()
            frame(30, 20, left)
            readAfterGate(second)
            presenter.onNextFrame = { applied.signal() }
            frame(30, 70, right)
            frame(50, 70, left)
            let elapsed = (CACurrentMediaTime() - start) * 1000
            log(String(format: "selftest: busy GPU, three scanout updates returned to AppKit in %.2f ms", elapsed))
            if gate.signaledValue != 0 || presenter.framesShown != 2 {
                failures.append("scanout blocked AppKit or consumed a busy texture")
            }
        }
        defer { gate.signaledValue = 1 }
        if applied.wait(timeout: .now() + 4) != .success { return failures + ["queued frame never presented"] }
        DispatchQueue.main.sync {
            let pixels = renderer.renderOffscreen(width: 2, height: 1)
            if pixels[0] != 50 || pixels[4] != 70 { failures.append("lost coalesced scanout damage") }
            for (buffer, a, b) in [(first, UInt8(10), UInt8(20)), (second, UInt8(30), UInt8(20))] {
                let bytes = buffer.contents().assumingMemoryBound(to: UInt8.self)
                if bytes[0] != a || bytes[4] != b { failures.append("overwrote in-flight scanout") }
            }
        }
        return failures
    }

    static func feed(display: DisplayBackend, presenter: Presenter, renderer: Renderer,
                     width W: Int, height H: Int, outDir: String) -> [String] {
        guard let ctx = display.makeKrunContext() else { return ["create display context"] }
        defer { krun_display_context_destroy(ctx) }
        var failures: [String] = []

        failures += busyScanoutCheck()

        func present(_ w: Int, _ h: Int, _ fmt: UInt32, square: Bool, damage: KrunRect?) throws {
            var id: UInt32 = 0
            let alloc = krun_display_context_alloc_frame(ctx, 0, &id, nil)
            guard alloc == 0 else { throw Failure(message: "alloc_frame -> \(alloc)") }
            var frame = KrunBytesMut()
            let read = krun_display_context_frame_buffer(ctx, id, &frame, nil)
            guard read == 0, let ptr = frame.data, frame.len == w * h * 4 else {
                krun_display_context_release_frame(ctx, id)
                throw Failure(message: "frame_buffer -> \(read), size \(frame.len)")
            }
            fill(ptr, width: w, height: h, format: fmt, square: square)
            var r = damage ?? KrunRect()
            let rc = damage == nil ? krun_display_context_present_frame(ctx, 0, id, nil, nil)
                                   : krun_display_context_present_frame(ctx, 0, id, &r, nil)
            guard rc == 0 else { throw Failure(message: "present_frame -> \(rc)") }
        }

        for (i, fmt) in ScanoutFormat.all.enumerated() {
            let name = ScanoutFormat.name(fmt)
            // Alternate sizes to exercise reconfiguration (new buffers + texture + window resize).
            let (w, h) = i % 2 == 0 ? (W, H) : (W * 3 / 4 / 2 * 2, H * 3 / 4 / 2 * 2)
            do {
                guard krun_display_context_configure_scanout_frame(ctx, 0, UInt32(w), UInt32(h), fmt, nil) == 0 else {
                    throw Failure(message: "configure_scanout")
                }
                var abandoned: UInt32 = 0
                guard krun_display_context_alloc_frame(ctx, 0, &abandoned, nil) == 0 else {
                    throw Failure(message: "allocate abandoned frame")
                }
                krun_display_context_release_frame(ctx, abandoned)
                var released = KrunBytesMut()
                guard krun_display_context_frame_buffer(ctx, abandoned, &released, nil) == STEAMAC_KRUN_DISPLAY_INVALID_PARAM else {
                    throw Failure(message: "released frame still accessible")
                }
                try present(w, h, fmt, square: false, damage: nil)
                // Second frame: only the center square changed; pass just that damage rect.
                let sq = KrunRect(x: UInt32(w / 2 - 16), y: UInt32(h / 2 - 16), width: 32, height: 32)
                try present(w, h, fmt, square: true, damage: sq)

                let expect: [(Int, Int, RGB)] = [
                    (w / 4, h / 4, (255, 0, 0)), (3 * w / 4, h / 4, (0, 255, 0)),
                    (w / 4, 3 * h / 4, (0, 0, 255)), (3 * w / 4, 3 * h / 4, (255, 255, 255)),
                    (w / 2, h / 2, (255, 255, 0)),
                ]

                // CPU path: PNG dump of the last presented frame, decoded back.
                let png = "\(outDir)/selftest-\(name).png"
                try display.dumpPNG(to: png)
                let (pix, pw, _) = try decodePNG(png)
                for (x, y, c) in expect {
                    let p = (y * pw + x) * 4
                    let got: RGB = (pix[p], pix[p + 1], pix[p + 2])
                    if got != c { failures.append("\(name) PNG (\(x),\(y)) got \(got) want \(c)") }
                }

                // Metal path: same texture the window draws, rendered offscreen at 1.5x (linear, letterboxed)
                // and 2x (nearest), then both again through MetalFX super resolution (sharpening may shift
                // flat colours by a few levels).
                let srModes = Renderer.superResolutionSupported ? [false, true] : [false]
                for sr in srModes {
                    for (sx, rw, rh) in [(1.5, w * 3 / 2, h * 2), (2.0, w * 2, h * 2)] {
                        let bgra: [UInt8] = DispatchQueue.main.sync {
                            presenter.consume()
                            let was = renderer.superResolution
                            renderer.superResolution = sr
                            defer { renderer.superResolution = was }
                            return renderer.renderOffscreen(width: rw, height: rh)
                        }
                        let label = "\(name) Metal \(sx)x" + (sr ? " MetalFX" : "")
                        let tolerance = sr ? 6 : 0
                        let yoff = (Double(rh) - Double(h) * sx) / 2
                        for (x, y, c) in expect {
                            let px = Int(Double(x) * sx), py = Int(yoff + Double(y) * sx)
                            let p = (py * rw + px) * 4
                            let got: RGB = (bgra[p + 2], bgra[p + 1], bgra[p])
                            let off = max(abs(Int(got.0) - Int(c.0)), abs(Int(got.1) - Int(c.1)), abs(Int(got.2) - Int(c.2)))
                            if off > tolerance { failures.append("\(label) (\(px),\(py)) got \(got) want \(c)") }
                        }
                        if yoff >= 2 {
                            let p = (1 * rw + rw / 2) * 4
                            if bgra[p] != 0 || bgra[p + 1] != 0 || bgra[p + 2] != 0 { failures.append("\(label) letterbox not black") }
                        }
                        if sx == 1.5 {
                            try PNG.write(bgrxLike: Data(bgra), width: rw, height: rh,
                                          format: UInt32(KRUN_RESOURCE_FORMAT_B_G_R_A),
                                          to: "\(outDir)/selftest-\(name)-metal\(sr ? "-metalfx" : "").png")
                        }
                    }
                }

                // Both lenses must see the full upright image and a black border.
                if i == 0 {
                    let eyes = try PSVR2Screen(device: renderer.device)
                    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.layerFormat,
                                                                        width: 400, height: 204, mipmapped: false)
                    td.usage = .renderTarget
                    td.storageMode = .shared
                    let target = renderer.device.makeTexture(descriptor: td)!
                    var command: MTLCommandBuffer?
                    DispatchQueue.main.sync {
                        renderer.submitCapture { cb in
                            eyes.encode(renderer.texture!, into: target, on: cb)
                            command = cb
                        }
                    }
                    command?.waitUntilCompleted()
                    for center in [110, 289] {
                        for (x, y, c) in [(center - 22, 88, expect[0].2), (center + 22, 88, expect[1].2),
                                          (center - 22, 116, expect[2].2), (center + 22, 116, expect[3].2),
                                          (center, 0, (UInt8(0), UInt8(0), UInt8(0)))] {
                            var pixel: UInt32 = 0
                            target.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
                            let expected = UInt32(c.0) << 16 | UInt32(c.1) << 8 | UInt32(c.2)
                            if pixel != (0xff000000 | expected) { failures.append("PS VR2 eye (\(x),\(y)) color \(pixel)") }
                        }
                    }
                    // Treat the test pattern's two halves as different eyes.
                    DispatchQueue.main.sync {
                        renderer.submitCapture { cb in
                            eyes.encode(renderer.texture!, into: target, on: cb, mirror: true)
                            command = cb
                        }
                    }
                    command?.waitUntilCompleted()
                    for (x, y, c) in [(200, 51, expect[0].2), (200, 153, expect[2].2),
                                      (350, 51, (UInt8(0), UInt8(0), UInt8(0)))] {
                        var pixel: UInt32 = 0
                        target.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
                        let expected = UInt32(c.0) << 16 | UInt32(c.1) << 8 | UInt32(c.2)
                        if pixel != (0xff000000 | expected) { failures.append("PS VR2 spectator (\(x),\(y)) color \(pixel)") }
                    }
                }

                // Window path: read back the drawable actually presented to the window's CAMetalLayer.
                if presenter.view != nil {
                    let sem = DispatchSemaphore(value: 0)
                    nonisolated(unsafe) var shot: ([UInt8], Int, Int)?
                    DispatchQueue.main.sync {
                        renderer.captureNextDraw = { bytes, dw, dh in shot = (bytes, dw, dh); sem.signal() }
                        presenter.consume()
                        presenter.view?.redraw()
                    }
                    if sem.wait(timeout: .now() + 5) == .timedOut {
                        failures.append("\(name) window drawable capture timed out")
                    } else if let (bytes, dw, dh) = shot {
                        let fit = Renderer.fit(content: CGSize(width: w, height: h), in: CGRect(x: 0, y: 0, width: dw, height: dh))
                        for (x, y, c) in expect {
                            let px = Int(fit.minX + CGFloat(x) * fit.width / CGFloat(w))
                            let py = Int(fit.minY + CGFloat(y) * fit.height / CGFloat(h))
                            let p = (py * dw + px) * 4
                            let got: RGB = (bytes[p + 2], bytes[p + 1], bytes[p])
                            if got != c { failures.append("\(name) window \(dw)x\(dh) (\(px),\(py)) got \(got) want \(c)") }
                        }
                        try PNG.write(bgrxLike: Data(bytes), width: dw, height: dh,
                                      format: UInt32(KRUN_RESOURCE_FORMAT_B_G_R_A), to: "\(outDir)/selftest-\(name)-window.png")
                    }
                }
                log("selftest: \(name) \(w)x\(h) ok=\(failures.isEmpty)")
            } catch let f as Failure {
                failures.append("\(name): \(f.message)")
            } catch {
                failures.append("\(name): \(error)")
            }
            Thread.sleep(forTimeInterval: 0.4)   // visible in the window
        }
        return failures
    }

    static func decodePNG(_ path: String) throws -> ([UInt8], Int, Int) {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw Failure(message: "cannot read \(path)") }
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok = buf.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw Failure(message: "decode \(path)") }
        return (buf, w, h)
    }
}
