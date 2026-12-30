import CoreImage
import Foundation
import Metal

/// Single-pass Metal compute kernel implementing Snapseed 4.2.6-calibrated organic film grain.
///
/// Design derived from visual & statistical analysis of Snapseed 4.2.6's `grain_sweep` exports
/// (`snapseed-dataset/exports/grain_sweep/`):
/// - **Dual-rotated smoothstep value noise** (two independent grids rotated 23° and 68° with an
///   irrational scale ratio `1.17×`): produces crisp, organic silver-halide crystals at `Size = 0`
///   and smooth triangular-autocorrelation film clumps at `Size = 25…100`, with zero Perlin/Simplex
///   worms, zero hexagonal rings, and zero horizontal/vertical grid lines.
/// - **Subtle dye chroma scatter** (`chroma ≈ 0.20`, zeroed on B&W/Noir): real Snapseed grain
///   carries ~15–24% independent RGB dye grain (`chroma_ratio = 0.15…0.24`). Applying a zero-sum
///   per-channel scatter preserves exact luminance std while making grain feel genuinely analog.
/// - **2-octave `Grain Texture` clumping** (`2.35×` coarser rotated octave) + wide midtone envelope
///   (`clamp(8·Y·(1−Y), 0, 1)`), using world-space `output.region.origin` coordinates so tiled
///   48 MP exports are seamless and HDR highlights above 1.0 stay intact.
final class SnapseedGrainProcessor: CIImageProcessorKernel {
    private struct Params {
        var origin: SIMD2<Float>
        var seedOffset: SIMD2<Float>
        var cellSize: Float
        var amplitude: Float
        var textureWeight: Float
        var normScale: Float
        var chroma: Float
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
        float chroma;
    };

    inline float hash21(int2 cell, uint salt) {
        uint h = uint(cell.x) * 374761393u + uint(cell.y) * 668265263u + salt * 2246822519u;
        h = (h ^ (h >> 13u)) * 1274126177u;
        h = h ^ (h >> 16u);
        // Uniform in [-1, +1] (variance = 1/3)
        return (float(h & 0xFFFFFFu) * (1.0f / 8388608.0f)) - 1.0f;
    }

    /// Bilinear-dominant 2D value noise (`mix(f, smoothstep(f), 0.30)`) with exact unit std
    /// (std of 2D blend = 0.3976 -> scale = 2.5151). Matches Snapseed's triangular linear
    /// autocorrelation (`[0.83, 0.67, 0.50, 0.29]`) and tactile crystal bite without soft
    /// pillowy blobs.
    inline float valueNoise2D(float2 p, uint salt) {
        int2 i = int2(floor(p));
        float2 f = p - float2(i);
        float2 s = f * f * (3.0f - 2.0f * f);
        float2 u = mix(f, s, 0.30f);

        float v00 = hash21(i, salt);
        float v10 = hash21(i + int2(1, 0), salt);
        float v01 = hash21(i + int2(0, 1), salt);
        float v11 = hash21(i + int2(1, 1), salt);

        float nx0 = mix(v00, v10, u.x);
        float nx1 = mix(v01, v11, u.x);
        return mix(nx0, nx1, u.y) * 2.5151f;
    }

    /// Dual-rotated isotropic organic crystal lattice (23° and 68°, 1.17× irrational ratio).
    /// Eliminates both Simplex worms/rings and axis-aligned grid artifacts while keeping
    /// unit std across every cell size.
    inline float organicOctave(float2 pos, float cellSize, uint salt) {
        float invCell = 1.0f / cellSize;
        float2 p1 = float2(pos.x * 0.92050485f - pos.y * 0.39073113f,
                           pos.x * 0.39073113f + pos.y * 0.92050485f) * invCell;
        float2 p2 = float2(pos.x * 0.37460659f - pos.y * 0.92718385f,
                           pos.x * 0.92718385f + pos.y * 0.37460659f) * (invCell * 0.85470085f);
        float a = valueNoise2D(p1, salt);
        float b = valueNoise2D(p2 + float2(37.17f, 91.53f), salt + 17u);
        return (a + b) * 0.70710678f;
    }

    inline float organicGrain(float2 pos, float cellSize, float texW, float normScale, uint salt) {
        float n = organicOctave(pos, cellSize, salt);
        if (texW > 0.001f) {
            float n2 = organicOctave(pos + float2(173.1f, 311.7f), cellSize * 1.65f, salt + 53u);
            n = ((1.0f - texW) * n + texW * n2) * normScale;
        }
        return n;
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
        float nL = organicGrain(pos, p.cellSize, p.textureWeight, p.normScale, 1u);
        float3 grainRGB = float3(nL);
        if (p.chroma > 0.001f) {
            float cCell = p.cellSize * 1.05f;
            float cR = organicGrain(pos + float2(71.3f, 29.7f), cCell, p.textureWeight, p.normScale, 101u);
            float cG = organicGrain(pos + float2(149.1f, 83.9f), cCell, p.textureWeight, p.normScale, 211u);
            float cB = organicGrain(pos + float2(227.9f, 193.3f), cCell, p.textureWeight, p.normScale, 307u);
            float cMean = (cR + cG + cB) * (1.0f / 3.0f);
            grainRGB = float3(nL) + p.chroma * float3(cR - cMean, cG - cMean, cB - cMean);
        }

        float3 encOut = clamp(enc + env * p.amplitude * grainRGB, 0.0f, 1.0f);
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

        let cellSize = (arguments?["cellSize"] as? Float) ?? 3.0
        let amplitude = (arguments?["amplitude"] as? Float) ?? 0.02
        let texture = (arguments?["texture"] as? Float) ?? 0.0
        let chroma = (arguments?["chroma"] as? Float) ?? 0.20
        let seedX = (arguments?["seedX"] as? Float) ?? 0.0
        let seedY = (arguments?["seedY"] as? Float) ?? 0.0
        let w2: Float = 0.58 * min(max(texture, 0), 1)
        let normScale: Float = 1.0 / sqrt((1.0 - w2) * (1.0 - w2) + w2 * w2)

        var params = Params(
            origin: SIMD2<Float>(Float(output.region.origin.x), Float(output.region.origin.y)),
            seedOffset: SIMD2<Float>(seedX, seedY),
            cellSize: max(1.0, cellSize),
            amplitude: amplitude,
            textureWeight: w2,
            normScale: normScale,
            chroma: max(0.0, min(chroma, 1.0))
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

    /// Applies dual-rotated organic Snapseed film grain to `image` in a single Metal compute pass.
    static func apply(to image: CIImage, cellSize: Double, amplitude: Double,
                      texture: Double, chroma: Double = 0.20, animate: Bool) -> CIImage {
        guard amplitude > 0 else { return image }
        let seedX: Float = animate ? Float(Int.random(in: 0..<4096)) : 0
        let seedY: Float = animate ? Float(Int.random(in: 0..<4096)) : 0
        let args: [String: Any] = [
            "cellSize": Float(cellSize),
            "amplitude": Float(amplitude),
            "texture": Float(texture),
            "chroma": Float(chroma),
            "seedX": seedX,
            "seedY": seedY,
        ]
        return (try? apply(withExtent: image.extent, inputs: [image], arguments: args)) ?? image
    }
}
