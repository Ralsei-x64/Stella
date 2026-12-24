import Metal
import QuartzCore

/// The SteamOS window seen through both lenses. This path needs no SteamVR
/// compositor. The compositor's own stereo frames must never be warped twice.
final class PSVR2Screen {
    // Approximate the central part of the PS VR2 lens profile. Nominal lens
    // centers and panel dimensions follow Monado's PS VR2 driver. A flat,
    // head-locked screen uses the same viewing direction for both eyes.
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 pos [[position]]; float2 uv; };
    vertex Vertex vrQuad(uint i [[vertex_id]]) {
        float2 uv = float2(i & 1, i >> 1);
        return {float4(2 * uv.x - 1, 1 - 2 * uv.y, 0, 1), uv};
    }
    fragment float4 screen(Vertex v [[stage_in]], texture2d<float> image [[texture(0)]]) {
        float2 p = float2(fract(2 * v.uv.x), v.uv.y) - 0.5;
        p *= float2(2000.0 / 2040.0, 1.0) * 1.879;
        p.x += v.uv.x < 0.5 ? -0.0992 : 0.0992;
        float r2 = dot(p, p);
        float scale = 0.864 + r2 * (0.229 + r2 * (0.105 + 0.170 * r2));
        float aspect = float(image.get_width()) / image.get_height();
        float2 size = min(float2(1.16, 1.16 / aspect), float2(0.88 * aspect, 0.88));
        float2 uv = 0.5 + p * scale / size;
        if (any(uv < 0.0) || any(uv > 1.0)) return float4(0, 0, 0, 1);
        constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        return float4(image.sample(linearSampler, uv).rgb, 1.0);
    }
    // Fit the complete left eye in the Mac window, including the dashboard
    // controls near the bottom, without sampling the neighboring eye.
    fragment float4 spectator(Vertex v [[stage_in]], texture2d<float> image [[texture(0)]],
                              constant float &aspect [[buffer(0)]]) {
        float ratio = aspect * 2040.0 / 2000.0;
        float2 uv = 0.5 + (v.uv - 0.5) * max(float2(ratio, 1.0 / ratio), float2(1.0));
        if (any(uv < 0.0) || any(uv > 1.0)) return float4(0, 0, 0, 1);
        uv.x = min(uv.x * 0.5, 0.5 - 0.5 / image.get_width());
        constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        return float4(image.sample(linearSampler, uv).rgb, 1);
    }
    """

    private let pipeline: MTLRenderPipelineState
    private let spectator: MTLRenderPipelineState

    init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: Self.source, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "vrQuad")
        desc.fragmentFunction = library.makeFunction(name: "screen")
        desc.colorAttachments[0].pixelFormat = Renderer.layerFormat
        pipeline = try device.makeRenderPipelineState(descriptor: desc)
        desc.fragmentFunction = library.makeFunction(name: "spectator")
        spectator = try device.makeRenderPipelineState(descriptor: desc)
    }

    func encode(_ image: MTLTexture, into target: MTLTexture, on command: MTLCommandBuffer, mirror: Bool = false) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(mirror ? spectator : pipeline)
        if mirror {
            var aspect = Float(target.width) / Float(target.height)
            encoder.setFragmentBytes(&aspect, length: MemoryLayout<Float>.stride, index: 0)
        }
        encoder.setFragmentTexture(image, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }
}
