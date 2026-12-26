import CoreImage
import Foundation
import Metal

/// Single-pass Metal compute kernel implementing Snapseed 4.2.6's 2D Simplex film grain.
///
/// Why Metal 2D Simplex instead of Gaussian-blurred white noise:
/// - 2D FFT analysis of Snapseed's `grain_sweep` exports (`snapseed-dataset/exports/grain_sweep/`)
///   showed `0.1–0.8%` DC energy at `Texture = 0` (band-pass cellular grain, zero blotchy low-frequency
///   clouds) and a clean second octave at `f_0 / 2` as `Texture` increases `0 -> 100`.
/// - Runs in one GPU compute pass directly on `CIImageProcessorKernel`'s `.RGBAh` textures
///   with 32-bit integer hashing (`xxhash`) and world-space `output.region.origin` coordinates,
///   so tiled 48 MP exports are seamless and zero-mean negative noise is never clamped.
final class SnapseedGrainProcessor: CIImageProcessorKernel {
    private struct Params {
        var origin: SIMD2<Float>
        var seedOffset: SIMD2<Float>
        var cellSize: Float
        var amplitude: Float
        var textureWeight: Float
        var normScale: Float
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct GrainParams {
        float2 origin;
        float2 seedOffset;
        float cellSize;
        float amplitude;
        float textureWeight;
        float normScale;
    };

    inline float2 grad2(int2 cell) {
        uint h = uint(cell.x) * 374761393u + uint(cell.y) * 668265263u;
        h = (h ^ (h >> 13u)) * 1274126177u;
        h = h ^ (h >> 16u);
        float ang = float(h & 0xFFFFu) * (6.28318530718f / 65536.0f);
        return float2(cos(ang), sin(ang));
    }

    inline float simplex2d(float2 p) {
        const float F2 = 0.3660254037844386f; // 0.5 * (sqrt(3) - 1)
        const float G2 = 0.21132486540518713f; // (3 - sqrt(3)) / 6

        float s = (p.x + p.y) * F2;
        int2 i = int2(floor(p + s));
        float t = float(i.x + i.y) * G2;
        float2 x0 = p - (float2(i) - t);

        int2 i1 = (x0.x > x0.y) ? int2(1, 0) : int2(0, 1);
        float2 x1 = x0 - float2(i1) + G2;
        float2 x2 = x0 - 1.0f + 2.0f * G2;

        float2 g0 = grad2(i);
        float2 g1 = grad2(i + i1);
        float2 g2 = grad2(i + int2(1, 1));

        float t0 = max(0.0f, 0.5f - dot(x0, x0));
        float t1 = max(0.0f, 0.5f - dot(x1, x1));
        float t2 = max(0.0f, 0.5f - dot(x2, x2));
        float t0_4 = (t0 * t0) * (t0 * t0);
        float t1_4 = (t1 * t1) * (t1 * t1);
        float t2_4 = (t2 * t2) * (t2 * t2);

        float raw = 70.0f * (t0_4 * dot(g0, x0) + t1_4 * dot(g1, x1) + t2_4 * dot(g2, x2));
        return raw * 2.6385f; // exact unit std (1 / 0.3790)
    }

    inline float3 linearToSRGB(float3 c) {
        float3 lo = c * 12.92f;
        float3 hi = 1.055f * pow(max(c, float3(0.0f)), float3(1.0f / 2.4f)) - 0.055f;
        return select(hi, lo, c <= 0.0031308f);
    }

    inline float3 sRGBToLinear(float3 c) {
        float3 lo = c / 12.92f;
        float3 hi = pow(max((c + 0.055f) / 1.055f, float3(0.0f)), float3(2.4f));
        return select(hi, lo, c <= 0.04045f);
    }

    kernel void snapseedGrain(
        texture2d<half, access::read> inTex [[texture(0)]],
        texture2d<half, access::write> outTex [[texture(1)]],
        constant GrainParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
        float4 pix = float4(inTex.read(gid));
        float3 lin = pix.rgb;
        float3 clamped = clamp(lin, 0.0f, 1.0f);
        float3 enc = linearToSRGB(clamped);

        // Wide Snapseed midtone envelope: flat across Y 0.15..0.85, zero at black and white.
        float y = dot(enc, float3(0.2126f, 0.7152f, 0.0722f));
        float env = clamp(8.0f * y * (1.0f - y), 0.0f, 1.0f);

        float2 pos = float2(gid) + p.origin + p.seedOffset;
        float n = simplex2d(pos / p.cellSize);
        if (p.textureWeight > 0.001f) {
            float n2 = simplex2d(pos / (p.cellSize * 2.0f) + float2(173.1f, 311.7f));
            n = ((1.0f - p.textureWeight) * n + p.textureWeight * n2) * p.normScale;
        }

        float3 encOut = clamp(enc + env * p.amplitude * n, 0.0f, 1.0f);
        // Preserve any HDR headroom above 1.0 untouched.
        float3 linOut = sRGBToLinear(encOut) + max(lin - 1.0f, 0.0f);
        outTex.write(half4(half3(linOut), half(pix.a)), gid);
    }
    """

    private static let pipelineLock = NSLock()
    private static var cachedPipelines: [ObjectIdentifier: MTLComputePipelineState] = [:]

    private static func pipeline(for device: MTLDevice) -> MTLComputePipelineState? {
        let key = ObjectIdentifier(device)
        pipelineLock.lock()
        if let hit = cachedPipelines[key] {
            pipelineLock.unlock()
            return hit
        }
        pipelineLock.unlock()

        guard let library = try? device.makeLibrary(source: metalSource, options: nil),
              let fn = library.makeFunction(name: "snapseedGrain"),
              let state = try? device.makeComputePipelineState(function: fn) else {
            return nil
        }
        pipelineLock.lock()
        cachedPipelines[key] = state
        pipelineLock.unlock()
        return state
    }

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        outputRect
    }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let input = inputs?.first,
              let inTex = input.metalTexture,
              let outTex = output.metalTexture,
              let cmdBuf = output.metalCommandBuffer,
              let state = pipeline(for: cmdBuf.device),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            return
        }

        let cellSize = (arguments?["cellSize"] as? Float) ?? 4.0
        let amplitude = (arguments?["amplitude"] as? Float) ?? 0.02
        let texture = (arguments?["texture"] as? Float) ?? 0.0
        let seedX = (arguments?["seedX"] as? Float) ?? 0.0
        let seedY = (arguments?["seedY"] as? Float) ?? 0.0
        let w2: Float = 0.72 * min(max(texture, 0), 1)
        let normScale: Float = 1.0 / sqrt((1.0 - w2) * (1.0 - w2) + w2 * w2)

        var params = Params(
            origin: SIMD2<Float>(Float(output.region.origin.x), Float(output.region.origin.y)),
            seedOffset: SIMD2<Float>(seedX, seedY),
            cellSize: max(1.5, cellSize),
            amplitude: amplitude,
            textureWeight: w2,
            normScale: normScale
        )

        encoder.setComputePipelineState(state)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(outTex, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)

        let w = state.threadExecutionWidth
        let h = max(1, state.maxTotalThreadsPerThreadgroup / w)
        let tgSize = MTLSize(width: w, height: h, depth: 1)
        let gridSize = MTLSize(width: outTex.width, height: outTex.height, depth: 1)
        encoder.dispatchThreads(gridSize, threadsPerThreadgroup: tgSize)
        encoder.endEncoding()
    }

    /// Applies 2D Simplex film grain to `image` in a single Metal compute pass.
    static func apply(to image: CIImage, cellSize: Double, amplitude: Double,
                      texture: Double, animate: Bool) -> CIImage {
        guard amplitude > 0 else { return image }
        let seedX: Float = animate ? Float(Int.random(in: 0..<4096)) : 0
        let seedY: Float = animate ? Float(Int.random(in: 0..<4096)) : 0
        let args: [String: Any] = [
            "cellSize": Float(cellSize),
            "amplitude": Float(amplitude),
            "texture": Float(texture),
            "seedX": seedX,
            "seedY": seedY,
        ]
        return (try? apply(withExtent: image.extent, inputs: [image], arguments: args)) ?? image
    }
}
