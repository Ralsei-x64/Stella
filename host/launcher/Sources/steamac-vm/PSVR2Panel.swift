// The panel is a dedicated, non-desktop DRM connector (kernel patch 0010).
// Leave it present across cable reconnects. The Mac desktop is never mirrored to it.
enum PSVR2Panel {
    static let width: UInt32 = 4000
    static let height: UInt32 = 2040
    static let vendor: UInt32 = 0x4dd9 // SNY
    static let product: UInt32 = 0xc207

    // EDID 1.4 with a DisplayID extension. Both timings exceed the 16-bit
    // pixel clock limit of an ordinary EDID detailed timing descriptor.
    static var edid: [UInt8] {
        var bytes: [UInt8] = [0, 255, 255, 255, 255, 255, 255, 0,
                              UInt8(vendor >> 8), UInt8(truncatingIfNeeded: vendor),
                              UInt8(truncatingIfNeeded: product), UInt8(product >> 8),
                              1, 0, 0, 0, 1, 33, 1, 4, 0xa5, 13, 7, 120, 0x04,
                              0xee, 0x91, 0xa3, 0x54, 0x4c, 0x99, 0x26, 0x0f, 0x50, 0x54, 0, 0, 0]
        bytes += [UInt8](repeating: 1, count: 16) // unused standard timings
        bytes += [0, 0, 0, 0xfc, 0] + Array("PS VR2\n      ".utf8)
        for _ in 0..<3 { bytes += [0, 0, 0, 0x10] + [UInt8](repeating: 0, count: 14) }
        bytes.append(1)
        bytes.append(0 &- bytes.reduce(0, &+))
        // DisplayID 1.3, one Type I detailed timing block.
        bytes += [0x70, 0x13, 43, 3, 0, 3, 0, 40]
        for hz in [120, 90] {
            let clock = (Int(width) + 160) * (Int(height) + 160) * hz / 10000 - 1
            for shift in [0, 8, 16] { bytes.append(UInt8(truncatingIfNeeded: clock >> shift)) }
            bytes.append(hz == 120 ? 0x80 : 0)
            for field in [Int(width), 160, 48, 32, Int(height), 160, 3, 5] {
                bytes.append(UInt8(truncatingIfNeeded: field - 1))
                bytes.append(UInt8((field - 1) >> 8))
            }
        }
        bytes.append(0 &- bytes[129...].reduce(0, &+))
        bytes += [UInt8](repeating: 0, count: 255 - bytes.count)
        bytes.append(0 &- bytes[128...].reduce(0, &+))
        return bytes
    }
}
