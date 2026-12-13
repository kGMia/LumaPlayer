import Foundation
import Metal

public enum BackwardWarpError: Error {
    case shaderNotFound
    case pipelineCompilationFailed(String)
}

/// Compiles and dispatches the rifeBackwardWarp Metal kernel.
public final class BackwardWarpKernel {
    public let pipeline: MTLComputePipelineState
    /// Same warp but writes a packed fp16 RGB MTLBuffer instead of an RGBA texture.
    /// Used for the FINAL full-res warps so we can feed rifeBlendAndPack directly.
    public let bufferPipeline: MTLComputePipelineState
    /// Fused intermediate-stage warp: reads accFlow directly and writes warped0/warped1 + wf0/wf1 buffers.
    public let stageDirectPipeline: MTLComputePipelineState

    public init(device: MTLDevice) throws {
        let library: MTLLibrary
        do {
            library = try device.makeDefaultLibrary(bundle: Bundle.module)
        } catch {
            throw BackwardWarpError.pipelineCompilationFailed("library load failed: \(error)")
        }
        var fallbackLibraries: [String: MTLLibrary] = [:]
        let function = try loadMetalFunction("rifeBackwardWarp", source: "BackwardWarp", library: library, device: device, cache: &fallbackLibraries)
        let bufFunction = try loadMetalFunction("rifeBackwardWarpToBuffer", source: "BackwardWarp", library: library, device: device, cache: &fallbackLibraries)
        let stageDirectFunction = try loadMetalFunction("rifeBackwardWarpStageDirect", source: "BackwardWarp", library: library, device: device, cache: &fallbackLibraries)
        do {
            self.pipeline = try device.makeComputePipelineState(function: function)
            self.bufferPipeline = try device.makeComputePipelineState(function: bufFunction)
            self.stageDirectPipeline = try device.makeComputePipelineState(function: stageDirectFunction)
        } catch {
            throw BackwardWarpError.pipelineCompilationFailed(String(describing: error))
        }
    }

    /// Encodes the warp into the given encoder. Caller is responsible for setting up textures and dispatch.
    public func encode(into encoder: MTLComputeCommandEncoder,
                       source: MTLTexture,
                       flow: MTLTexture,
                       output: MTLTexture) {
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(flow, index: 1)
        encoder.setTexture(output, index: 2)

        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        let tg = MTLSize(width: w, height: h, depth: 1)
        let groups = MTLSize(
            width: (output.width + w - 1) / w,
            height: (output.height + h - 1) / h,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
    }

    /// Encodes the buffer-output warp variant. The output buffer is an fp16 NHWC RGB
    /// buffer of shape [1, H, W, 3]. Caller passes (W, H) since it's not derivable
    /// from a buffer.
    public func encodeToBuffer(into encoder: MTLComputeCommandEncoder,
                                source: MTLTexture,
                                flow: MTLTexture,
                                output: MTLBuffer,
                                width: Int,
                                height: Int) {
        encoder.setComputePipelineState(bufferPipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(flow, index: 1)
        encoder.setBuffer(output, offset: 0, index: 0)
        var dim: SIMD2<UInt32> = SIMD2(UInt32(width), UInt32(height))
        encoder.setBytes(&dim, length: MemoryLayout<SIMD2<UInt32>>.size, index: 1)

        let w = bufferPipeline.threadExecutionWidth
        let h = max(1, bufferPipeline.maxTotalThreadsPerThreadgroup / w)
        let tg = MTLSize(width: w, height: h, depth: 1)
        let groups = MTLSize(
            width: (width + w - 1) / w,
            height: (height + h - 1) / h,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
    }

    /// Encodes the fused intermediate-stage warp (reads accFlow directly, writes warped0/warped1 RGB + wf0/wf1 4-ch buffers).
    public func encodeStageDirect(into encoder: MTLComputeCommandEncoder,
                                  src0: MTLTexture,
                                  src1: MTLTexture,
                                  f0: MTLTexture,
                                  f1: MTLTexture,
                                  accFlow: MTLBuffer,
                                  warped0: MTLBuffer,
                                  warped1: MTLBuffer,
                                  wf0: MTLBuffer,
                                  wf1: MTLBuffer,
                                  width: Int,
                                  height: Int) {
        encoder.setComputePipelineState(stageDirectPipeline)
        encoder.setTexture(src0, index: 0)
        encoder.setTexture(src1, index: 1)
        encoder.setTexture(f0, index: 2)
        encoder.setTexture(f1, index: 3)
        encoder.setBuffer(accFlow, offset: 0, index: 0)
        encoder.setBuffer(warped0, offset: 0, index: 1)
        encoder.setBuffer(warped1, offset: 0, index: 2)
        encoder.setBuffer(wf0, offset: 0, index: 3)
        encoder.setBuffer(wf1, offset: 0, index: 4)
        var dim: SIMD2<UInt32> = SIMD2(UInt32(width), UInt32(height))
        encoder.setBytes(&dim, length: MemoryLayout<SIMD2<UInt32>>.size, index: 5)

        let w = stageDirectPipeline.threadExecutionWidth
        let h = max(1, stageDirectPipeline.maxTotalThreadsPerThreadgroup / w)
        let tg = MTLSize(width: w, height: h, depth: 1)
        let groups = MTLSize(
            width: (width + w - 1) / w,
            height: (height + h - 1) / h,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
    }
}

/// Compiles and exposes the BGRA↔RGB conversion kernels and supporting helpers.
public final class ConversionKernels {
    public let accumulateFlowMask: MTLComputePipelineState
    public let reprojectFlowMask: MTLComputePipelineState
    public let blendToNV12: MTLComputePipelineState
    public let blendToP010: MTLComputePipelineState
    public let finalWarpBlendToNV12: MTLComputePipelineState
    public let finalWarpBlendToP010: MTLComputePipelineState
    public let finalWarpBlendToBGRA: MTLComputePipelineState
    public let nv12ToRGB: MTLComputePipelineState
    public let p010ToRGB: MTLComputePipelineState
    public let bgraToRGB: MTLComputePipelineState
    public let rgbToBGRA: MTLComputePipelineState
    /// Split a [1,H,W,4] fp16 flow buffer into two RG16Float textures.
    public let flowSplit: MTLComputePipelineState
    /// Expand a packed fp16 RGB MTLBuffer into an RGBA16Float texture (alpha=1).
    public let rgbBufToRGBATex: MTLComputePipelineState
    /// Pack an RGBA16Float texture into a fp16 RGB MTLBuffer (drops alpha).
    public let rgbaTexToRGBBuf: MTLComputePipelineState
    /// Fused BGRA8 texture → fp16 RGB buffer at downsampled resolution (balanced tier only).
    public let bgraDownsampleToRGB: MTLComputePipelineState
    /// Fused blend + sigmoid + RGB→BGRA pack (full res, replaces blendExecutable+rgbToBGRA pair).
    public let blendAndPack: MTLComputePipelineState
    public let blendUpsampleMaskAndPackCropped: MTLComputePipelineState
    /// Fused bilinear upsample + flow split (balanced tier final flow).
    public let flowUpsampleSplit: MTLComputePipelineState
    /// Fused mask-upsample + blend + RGB→BGRA pack (balanced tier final blend).
    public let blendUpsampleMaskAndPack: MTLComputePipelineState
    /// Expand a packed fp16 4-channel buffer → RGBA16Float texture (v4.26 encoder feature buf→tex).
    public let rgba4BufToRGBATex: MTLComputePipelineState
    /// Pack an RGBA16Float texture → fp16 4-channel buffer (v4.26 warped feature tex→buf).
    public let rgbaTexTo4ChBuf: MTLComputePipelineState

    public init(device: MTLDevice) throws {
        let library: MTLLibrary
        do {
            library = try device.makeDefaultLibrary(bundle: Bundle.module)
        } catch {
            throw BackwardWarpError.pipelineCompilationFailed("library load failed: \(error)")
        }
        guard let f1  = library.makeFunction(name: "rifeBGRAToRGB"),
              let f2  = library.makeFunction(name: "rifeRGBToBGRA"),
              let f3  = library.makeFunction(name: "rifeFlowSplit"),
              let f4  = library.makeFunction(name: "rifeRGBBufToRGBATex"),
              let f5  = library.makeFunction(name: "rifeRGBATexToRGBBuf"),
              let f6  = library.makeFunction(name: "rifeBGRADownsampleToRGB"),
              let f7  = library.makeFunction(name: "rifeBlendAndPack"),
              let f8  = library.makeFunction(name: "rifeFlowUpsampleSplit"),
              let f9  = library.makeFunction(name: "rifeBlendUpsampleMaskAndPack"),
              let f10 = library.makeFunction(name: "rife4ChBufToRGBATex"),
              let f11 = library.makeFunction(name: "rifeRGBATexTo4ChBuf") else {
            throw BackwardWarpError.shaderNotFound
        }
        guard let accumulate = library.makeFunction(name: "rifeAccumulateFlowMaskRNA") else {
            throw BackwardWarpError.shaderNotFound
        }
        self.accumulateFlowMask = try device.makeComputePipelineState(function: accumulate)
        var fallbackLibraries: [String: MTLLibrary] = [:]
        let nv12 = try loadMetalFunction("rifeNV12ToRGB", source: "NV12Input", library: library, device: device, cache: &fallbackLibraries)
        let p010 = try loadMetalFunction("rifeP010ToRGB", source: "NV12Input", library: library, device: device, cache: &fallbackLibraries)
        let nv12Out = try loadMetalFunction("rifeBlendToNV12", source: "NV12Output", library: library, device: device, cache: &fallbackLibraries)
        let p010Out = try loadMetalFunction("rifeBlendToP010", source: "NV12Output", library: library, device: device, cache: &fallbackLibraries)
        let finalNV12 = try loadMetalFunction("rifeFinalWarpBlendToNV12", source: "NV12Output", library: library, device: device, cache: &fallbackLibraries)
        let finalP010 = try loadMetalFunction("rifeFinalWarpBlendToP010", source: "NV12Output", library: library, device: device, cache: &fallbackLibraries)
        let finalBGRA = try loadMetalFunction("rifeFinalWarpBlendToBGRA", source: "BackwardWarp", library: library, device: device, cache: &fallbackLibraries)
        let reproject = try loadMetalFunction("rifeReprojectFlowMask", source: "BackwardWarp", library: library, device: device, cache: &fallbackLibraries)
        self.reprojectFlowMask = try device.makeComputePipelineState(function: reproject)
        self.blendToNV12 = try device.makeComputePipelineState(function: nv12Out)
        self.blendToP010 = try device.makeComputePipelineState(function: p010Out)
        self.finalWarpBlendToNV12 = try device.makeComputePipelineState(function: finalNV12)
        self.finalWarpBlendToP010 = try device.makeComputePipelineState(function: finalP010)
        self.finalWarpBlendToBGRA = try device.makeComputePipelineState(function: finalBGRA)
        self.nv12ToRGB = try device.makeComputePipelineState(function: nv12)
        self.p010ToRGB = try device.makeComputePipelineState(function: p010)
        self.bgraToRGB = try device.makeComputePipelineState(function: f1)
        self.rgbToBGRA = try device.makeComputePipelineState(function: f2)
        self.flowSplit = try device.makeComputePipelineState(function: f3)
        self.rgbBufToRGBATex = try device.makeComputePipelineState(function: f4)
        self.rgbaTexToRGBBuf = try device.makeComputePipelineState(function: f5)
        self.bgraDownsampleToRGB = try device.makeComputePipelineState(function: f6)
        self.blendAndPack = try device.makeComputePipelineState(function: f7)
        guard let croppedMask = library.makeFunction(name: "rifeBlendUpsampleMaskAndPackCropped") else {
            throw BackwardWarpError.shaderNotFound
        }
        self.blendUpsampleMaskAndPackCropped = try device.makeComputePipelineState(function: croppedMask)
        self.flowUpsampleSplit = try device.makeComputePipelineState(function: f8)
        self.blendUpsampleMaskAndPack = try device.makeComputePipelineState(function: f9)
        self.rgba4BufToRGBATex = try device.makeComputePipelineState(function: f10)
        self.rgbaTexTo4ChBuf = try device.makeComputePipelineState(function: f11)
    }
}

/// Older baseline metallibs omit newer kernels when the optional offline Metal toolchain
/// is absent. Compile the tracked `.metal` resource once per source file and device context.
private func loadMetalFunction(_ name: String,
                               source: String,
                               library: MTLLibrary,
                               device: MTLDevice,
                               cache: inout [String: MTLLibrary]) throws -> MTLFunction {
    if let function = library.makeFunction(name: name) { return function }
    if let cachedLib = cache[source], let function = cachedLib.makeFunction(name: name) {
        return function
    }
    guard let url = Bundle.module.url(forResource: source, withExtension: "metal") else {
        throw BackwardWarpError.pipelineCompilationFailed("Missing shader resource: \(source).metal (\(name))")
    }
    do {
        let text = try String(contentsOf: url, encoding: .utf8)
        let fallback = try device.makeLibrary(source: text, options: nil)
        cache[source] = fallback
        guard let function = fallback.makeFunction(name: name) else {
            throw BackwardWarpError.shaderNotFound
        }
        return function
    } catch {
        throw BackwardWarpError.pipelineCompilationFailed("\(name): \(error)")
    }
}
