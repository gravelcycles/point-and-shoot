import CoreImage
import Foundation
import Metal

/// Metal compute kernel implementing Snapseed 4.2.6's exact band-pass emulsion film grain.
///
/// Reverse-engineered directly from Snapseed 4.2.6 synthetic grey/ramp probes (1000–4000 px)
/// and real iPhone exports (2048–7002 px):
/// - **Working grid + hardware bilinear upsample**: grain is synthesized on a world-space grid
///   (`gridStep = max(1, longSide / 2880)`) from deterministic `U(-1, 1)` white noise so tiled
///   48 MP exports are bit-for-bit seamless across tile boundaries.
/// - **Separable Gaussian `G(σ(Size))` + 3×3 Binomial Laplacian (`I − G₃ₓ₃`)**:
///   - At `Texture = 0` (Classic Grainy Film `X01`–`Y01`, `A01`–`L05`), outputs pure zero-DC
///     band-pass Laplacian-of-Gaussian grain with Snapseed's exact negative autocorrelation ring
///     (`ac = [-0.25, +0.03]` at `Size 0`, `[+0.51, -0.10, -0.15]` at `Size 25`) — crisp,
///     velvety, uniform silver-halide granules with zero low-frequency blotchiness.
///   - As `Texture` rises `0 → 100` (Flagship Emulsions `KP1`–`TC1`), smoothly restores the
///     low-pass `G(σ)` field (`tMix = t^1.25`) for organic multi-scale film clumping.
/// - **Pure monochrome (`corr(R, G) = 1.000`)** with Snapseed's **symmetric per-channel
///   highlight/shadow envelope** (`0.27` at 0/1 rising smoothly to `1.00` across `0.155…0.845`),
///   leaving HDR highlights above `1.0` untouched.
final class SnapseedGrainProcessor: CIImageProcessorKernel {
    private struct BlurParams {
        var gridOrigin: SIMD2<Int32>
        var radius: Int32
        var salt: UInt32
    }

    private struct MixParams {
        var weightLap: Float
        var weightGauss: Float
    }

    private struct CompositeParams {
        var outOrigin: SIMD2<Float>
        var gridOrigin: SIMD2<Float>
        var invGridStep: Float
        var amplitude: Float
    }

    private struct Pipelines {
        let rawNoise: MTLComputePipelineState
        let horizBlur: MTLComputePipelineState
        let vertBlur: MTLComputePipelineState
        let lapMix: MTLComputePipelineState
        let composite: MTLComputePipelineState
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct BlurParams {
        int2 gridOrigin;
        int radius;
        uint salt;
    };

    struct MixParams {
        float weightLap;
        float weightGauss;
    };

    struct CompositeParams {
        float2 outOrigin;
        float2 gridOrigin;
        float invGridStep;
        float amplitude;
    };

    inline float hash21(int2 cell, uint salt) {
        uint h = uint(cell.x) * 374761393u + uint(cell.y) * 668265263u + salt * 2246822519u;
        h = (h ^ (h >> 13u)) * 1274126177u;
        h = h ^ (h >> 16u);
        // Uniform in [-1, +1] (exact variance = 1/3)
        return (float(h & 0xFFFFFFu) * (1.0f / 8388608.0f)) - 1.0f;
    }

    /// Fast path when radius == 0 (Size = 0): populate texB directly from deterministic hash.
    kernel void grainRawNoise(
        texture2d<float, access::write> outB [[texture(0)]],
        constant BlurParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outB.get_width() || gid.y >= outB.get_height()) { return; }
        int2 cell = p.gridOrigin + int2(gid);
        outB.write(float4(hash21(cell, p.salt), 0.0f, 0.0f, 0.0f), gid);
    }

    /// Pass 1: horizontal 1D Gaussian blur of on-the-fly world-space white noise.
    kernel void grainHorizBlur(
        texture2d<float, access::write> outH [[texture(0)]],
        constant BlurParams &p [[buffer(0)]],
        constant float *taps [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outH.get_width() || gid.y >= outH.get_height()) { return; }
        int2 cell = p.gridOrigin + int2(gid);
        int r = p.radius;
        float sum = 0.0f;
        for (int dx = -r; dx <= r; ++dx) {
            sum += hash21(cell + int2(dx, 0), p.salt) * taps[dx + r];
        }
        outH.write(float4(sum, 0.0f, 0.0f, 0.0f), gid);
    }

    /// Pass 2: vertical 1D Gaussian blur from texH -> texB (with 1-texel border for Laplacian).
    kernel void grainVertBlur(
        texture2d<float, access::read> inH [[texture(0)]],
        texture2d<float, access::write> outB [[texture(1)]],
        constant BlurParams &p [[buffer(0)]],
        constant float *taps [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outB.get_width() || gid.y >= outB.get_height()) { return; }
        int r = p.radius;
        float sum = 0.0f;
        for (int dy = -r; dy <= r; ++dy) {
            sum += inH.read(uint2(gid.x, uint(int(gid.y) + r + dy))).x * taps[dy + r];
        }
        outB.write(float4(sum, 0.0f, 0.0f, 0.0f), gid);
    }

    /// Pass 3: 3×3 Binomial Laplacian (I − G_3x3) + Texture Gaussian mix -> unit-std grain field.
    kernel void grainLapMix(
        texture2d<float, access::read> inB [[texture(0)]],
        texture2d<half, access::write> outN [[texture(1)]],
        constant MixParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outN.get_width() || gid.y >= outN.get_height()) { return; }
        uint2 c = gid + uint2(1u, 1u);
        float bc = inB.read(c).x;
        float n = 0.0f;
        if (p.weightLap > 1e-6f) {
            float bl  = inB.read(uint2(c.x - 1u, c.y)).x;
            float br  = inB.read(uint2(c.x + 1u, c.y)).x;
            float bu  = inB.read(uint2(c.x, c.y - 1u)).x;
            float bd  = inB.read(uint2(c.x, c.y + 1u)).x;
            float bul = inB.read(uint2(c.x - 1u, c.y - 1u)).x;
            float bur = inB.read(uint2(c.x + 1u, c.y - 1u)).x;
            float bdl = inB.read(uint2(c.x - 1u, c.y + 1u)).x;
            float bdr = inB.read(uint2(c.x + 1u, c.y + 1u)).x;
            float lap = (12.0f * bc - 2.0f * (bl + br + bu + bd) - (bul + bur + bdl + bdr)) * (1.0f / 16.0f);
            n += p.weightLap * lap;
        }
        if (p.weightGauss > 1e-6f) {
            n += p.weightGauss * bc;
        }
        outN.write(half4(half(n), 0.0h, 0.0h, 0.0h), gid);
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

    /// Pass 4: hardware bilinear sample of unit-std grain + Snapseed symmetric per-channel
    /// luminance envelope + monochrome sRGB composite (preserving HDR headroom > 1.0).
    kernel void grainComposite(
        texture2d<half, access::read> inTex [[texture(0)]],
        texture2d<half, access::sample> grainTex [[texture(1)]],
        texture2d<half, access::write> outTex [[texture(2)]],
        constant CompositeParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
        float4 pix = float4(inTex.read(gid));
        float3 lin = pix.rgb;
        float3 clamped = clamp(lin, 0.0f, 1.0f);
        float3 enc = linearToSRGB(clamped);

        // Exact world-space grid coordinate for pixel center (gid + outOrigin + 0.5).
        float2 worldCenter = float2(gid) + p.outOrigin + 0.5f;
        float2 gridPos = worldCenter * p.invGridStep - 0.5f;
        float2 localTex = (gridPos - p.gridOrigin) + 0.5f;
        float2 uv = localTex / float2(grainTex.get_width(), grainTex.get_height());

        constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
        float n = float(grainTex.sample(linSamp, uv).x);

        // Exact symmetric per-channel Snapseed envelope measured on 21-step grey ramp:
        // 0.27 at pure black/white, rising smoothly to 1.00 across 0.155..0.845.
        float3 dEdge = min(enc, 1.0f - enc);
        float3 u = clamp(dEdge * (1.0f / 0.155f), 0.0f, 1.0f);
        float3 env = 0.27f + 0.73f * (u * u * (3.0f - 2.0f * u));

        float3 encOut = clamp(enc + env * (p.amplitude * n), 0.0f, 1.0f);
        float3 linOut = sRGBToLinear(encOut) + max(lin - 1.0f, 0.0f);
        outTex.write(half4(half3(linOut), half(pix.a)), gid);
    }
    """

    private static let pipelineLock = NSLock()
    private static var cachedPipelines: [ObjectIdentifier: Pipelines] = [:]

    private static func pipelines(for device: MTLDevice) -> Pipelines? {
        let key = ObjectIdentifier(device)
        pipelineLock.lock()
        if let hit = cachedPipelines[key] {
            pipelineLock.unlock()
            return hit
        }
        pipelineLock.unlock()

        guard let library = try? device.makeLibrary(source: metalSource, options: nil),
              let fRaw  = library.makeFunction(name: "grainRawNoise"),
              let fH    = library.makeFunction(name: "grainHorizBlur"),
              let fV    = library.makeFunction(name: "grainVertBlur"),
              let fMix  = library.makeFunction(name: "grainLapMix"),
              let fComp = library.makeFunction(name: "grainComposite"),
              let pRaw  = try? device.makeComputePipelineState(function: fRaw),
              let pH    = try? device.makeComputePipelineState(function: fH),
              let pV    = try? device.makeComputePipelineState(function: fV),
              let pMix  = try? device.makeComputePipelineState(function: fMix),
              let pComp = try? device.makeComputePipelineState(function: fComp) else {
            return nil
        }
        let bundle = Pipelines(rawNoise: pRaw, horizBlur: pH, vertBlur: pV, lapMix: pMix, composite: pComp)
        pipelineLock.lock()
        cachedPipelines[key] = bundle
        pipelineLock.unlock()
        return bundle
    }

    private static func dispatch(_ encoder: MTLComputeCommandEncoder,
                                 pipeline: MTLComputePipelineState,
                                 width: Int, height: Int) {
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    private static func makeTempTexture(device: MTLDevice, pixelFormat: MTLPixelFormat,
                                        width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: max(1, width), height: max(1, height), mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = [.shaderRead, .shaderWrite]
        return device.makeTexture(descriptor: desc)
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
              let pipes = pipelines(for: cmdBuf.device) else {
            return
        }

        let device = cmdBuf.device
        let gridStep = max(Float(1.0), (arguments?["gridStep"] as? Float) ?? 1.0)
        let invStep = 1.0 / gridStep
        let radius = max(0, (arguments?["radius"] as? Int) ?? 0)
        let taps = (arguments?["taps"] as? [Float]) ?? [1.0]
        let weightLap = (arguments?["weightLap"] as? Float) ?? 1.0
        let weightGauss = (arguments?["weightGauss"] as? Float) ?? 0.0
        let amplitude = (arguments?["amplitude"] as? Float) ?? 0.02
        let salt = (arguments?["salt"] as? UInt32) ?? 1

        let outW = outTex.width
        let outH = outTex.height
        let ox = Float(output.region.origin.x)
        let oy = Float(output.region.origin.y)

        // Exact world-space grid bounds needed to bilinearly sample every pixel in output.region.
        let minGX = Int(floor((ox + 0.5) * invStep - 0.5))
        let minGY = Int(floor((oy + 0.5) * invStep - 0.5))
        let maxGX = Int(floor((ox + Float(outW - 1) + 0.5) * invStep - 0.5)) + 1
        let maxGY = Int(floor((oy + Float(outH - 1) + 0.5) * invStep - 0.5)) + 1

        let nW = max(1, maxGX - minGX + 1)
        let nH = max(1, maxGY - minGY + 1)
        let bW = nW + 2
        let bH = nH + 2
        let bOriginX = Int32(minGX - 1)
        let bOriginY = Int32(minGY - 1)

        guard let texB = makeTempTexture(device: device, pixelFormat: .r32Float, width: bW, height: bH),
              let texN = makeTempTexture(device: device, pixelFormat: .r16Float, width: nW, height: nH),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            return
        }

        if radius == 0 {
            var bp = BlurParams(gridOrigin: SIMD2<Int32>(bOriginX, bOriginY), radius: 0, salt: salt)
            encoder.setComputePipelineState(pipes.rawNoise)
            encoder.setTexture(texB, index: 0)
            encoder.setBytes(&bp, length: MemoryLayout<BlurParams>.stride, index: 0)
            dispatch(encoder, pipeline: pipes.rawNoise, width: bW, height: bH)
        } else {
            let hW = bW
            let hH = bH + 2 * radius
            guard let texH = makeTempTexture(device: device, pixelFormat: .r32Float, width: hW, height: hH) else {
                encoder.endEncoding()
                return
            }
            // Pass 1: horizontal Gaussian blur of world-space white noise -> texH
            var bpH = BlurParams(gridOrigin: SIMD2<Int32>(bOriginX, bOriginY - Int32(radius)),
                                 radius: Int32(radius), salt: salt)
            encoder.setComputePipelineState(pipes.horizBlur)
            encoder.setTexture(texH, index: 0)
            encoder.setBytes(&bpH, length: MemoryLayout<BlurParams>.stride, index: 0)
            taps.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    encoder.setBytes(base, length: raw.count, index: 1)
                }
            }
            dispatch(encoder, pipeline: pipes.horizBlur, width: hW, height: hH)

            // Pass 2: vertical Gaussian blur texH -> texB
            var bpV = BlurParams(gridOrigin: SIMD2<Int32>(bOriginX, bOriginY),
                                 radius: Int32(radius), salt: salt)
            encoder.setComputePipelineState(pipes.vertBlur)
            encoder.setTexture(texH, index: 0)
            encoder.setTexture(texB, index: 1)
            encoder.setBytes(&bpV, length: MemoryLayout<BlurParams>.stride, index: 0)
            taps.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    encoder.setBytes(base, length: raw.count, index: 1)
                }
            }
            dispatch(encoder, pipeline: pipes.vertBlur, width: bW, height: bH)
        }

        // Pass 3: 3×3 Binomial Laplacian + Texture mix -> unit-std texN
        var mp = MixParams(weightLap: weightLap, weightGauss: weightGauss)
        encoder.setComputePipelineState(pipes.lapMix)
        encoder.setTexture(texB, index: 0)
        encoder.setTexture(texN, index: 1)
        encoder.setBytes(&mp, length: MemoryLayout<MixParams>.stride, index: 0)
        dispatch(encoder, pipeline: pipes.lapMix, width: nW, height: nH)

        // Pass 4: hardware bilinear upsample + symmetric per-channel envelope -> outTex
        var cp = CompositeParams(
            outOrigin: SIMD2<Float>(ox, oy),
            gridOrigin: SIMD2<Float>(Float(minGX), Float(minGY)),
            invGridStep: invStep,
            amplitude: amplitude
        )
        encoder.setComputePipelineState(pipes.composite)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(texN, index: 1)
        encoder.setTexture(outTex, index: 2)
        encoder.setBytes(&cp, length: MemoryLayout<CompositeParams>.stride, index: 0)
        dispatch(encoder, pipeline: pipes.composite, width: outW, height: outH)

        encoder.endEncoding()
    }

    /// Applies exact Snapseed 4.2.6 band-pass emulsion film grain to `image` on the GPU.
    static func apply(to image: CIImage, sizeNorm: Double, amplitude: Double,
                      texture: Double, unit: Double, animate: Bool) -> CIImage {
        guard amplitude > 0 else { return image }
        let spec = SnapseedGrain.kernelSpec(sizeNorm: sizeNorm, texture: texture, unit: unit)
        let salt: UInt32 = animate ? UInt32.random(in: 1...UInt32.max) : 1
        let args: [String: Any] = [
            "gridStep": spec.gridStep,
            "radius": spec.radius,
            "taps": spec.taps,
            "weightLap": spec.weightLap,
            "weightGauss": spec.weightGauss,
            "amplitude": Float(amplitude),
            "salt": salt,
        ]
        return (try? apply(withExtent: image.extent, inputs: [image], arguments: args)) ?? image
    }
}
