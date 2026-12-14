import CoreVideo
import Metal

/// Retains both CVMetalTexture wrappers until synchronous stream inference completes.
/// NV12 is video-range BT.709 with centered or left-sited 4:2:0 chroma; values remain gamma encoded.
public final class StreamInput {
    private let textures: [MTLTexture]
    private let wrappers: [CVMetalTexture]
    private let pixels: CVPixelBuffer
    private let nv12: Bool
    private let p010: Bool
    private let p010IsBT709: Bool
    private let uvXOffset: Float
    public init(_ pixels: CVPixelBuffer, cache: CVMetalTextureCache) throws {
        self.pixels = pixels
        let fmt = CVPixelBufferGetPixelFormatType(pixels)
        nv12 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        p010 = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        if nv12 || p010 {
            let chromaLoc = CVBufferCopyAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
            let matrix = CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, nil) as? String
            let isLeft: Bool
            if nv12 {
                isLeft = (chromaLoc == kCVImageBufferChromaLocation_Left as String)
                let validChroma = (chromaLoc == kCVImageBufferChromaLocation_Center as String) || isLeft
                guard CVPixelBufferGetPlaneCount(pixels) == 2,
                      matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String,
                      validChroma else {
                    throw IFNetError.commandBufferFailed("NV12 input requires BT.709 matrix and centered/left chroma attachments")
                }
                p010IsBT709 = false
            } else {
                guard CVPixelBufferGetPlaneCount(pixels) == 2 else {
                    throw IFNetError.commandBufferFailed("P010 input requires 2 planes")
                }
                // Untagged VideoToolbox SDR P010 buffers omit YCbCrMatrix/ChromaLocation.
                // Treat P010 as BT.2020 only when explicitly tagged BT.2020 or paired with
                // HDR transfer (PQ/HLG) / BT.2020 primaries; otherwise default to BT.709 + Left.
                let isBT2020: Bool
                if matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String {
                    isBT2020 = true
                } else if matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String {
                    isBT2020 = false
                } else {
                    let trc = CVBufferCopyAttachment(pixels, kCVImageBufferTransferFunctionKey, nil) as? String
                    let prim = CVBufferCopyAttachment(pixels, kCVImageBufferColorPrimariesKey, nil) as? String
                    let isHDRTrc = (trc == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
                                || (trc == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
                    let isBT2020Prim = (prim == kCVImageBufferColorPrimaries_ITU_R_2020 as String)
                    isBT2020 = isHDRTrc || isBT2020Prim
                }
                p010IsBT709 = !isBT2020
                isLeft = (chromaLoc != kCVImageBufferChromaLocation_Center as String)
            }
            uvXOffset = isLeft ? 0.25 : 0.0
            var refs: [CVMetalTexture] = []
            var planes: [MTLTexture] = []
            for plane in 0..<2 {
                var ref: CVMetalTexture?
                let pxFmt: MTLPixelFormat = p010
                    ? (plane == 0 ? .r16Unorm : .rg16Unorm)
                    : (plane == 0 ? .r8Unorm : .rg8Unorm)
                let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixels, nil,
                    pxFmt,
                    CVPixelBufferGetWidthOfPlane(pixels, plane), CVPixelBufferGetHeightOfPlane(pixels, plane), plane, &ref)
                guard status == kCVReturnSuccess, let ref, let texture = CVMetalTextureGetTexture(ref) else {
                    throw IFNetError.commandBufferFailed("YUV Metal plane unavailable: \(status)")
                }
                refs.append(ref); planes.append(texture)
            }
            wrappers = refs; textures = planes
        } else {
            p010IsBT709 = false
            uvXOffset = 0.0
            wrappers = []
            textures = [try PixelBufferConvert.makeTexture(from: pixels, textureCache: cache)]
        }
    }
    public func encode(_ encoder: MTLComputeCommandEncoder, kernels: ConversionKernels,
                       output: MTLBuffer, width: Int, height: Int, inverseScale: Float = 1) {
        let pipeline = p010 ? kernels.p010ToRGB : (nv12 ? kernels.nv12ToRGB : (inverseScale == 1 ? kernels.bgraToRGB : kernels.bgraDownsampleToRGB))
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(textures[0], index: 0)
        if nv12 || p010 { encoder.setTexture(textures[1], index: 1) }
        encoder.setBuffer(output, offset: 0, index: 0)
        var scale = inverseScale
        var size = SIMD2<UInt32>(UInt32(width), UInt32(height))
        encoder.setBytes(&scale, length: MemoryLayout<Float>.size, index: 1)
        encoder.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.size, index: 2)
        if p010 {
            var uvParams = SIMD2<Float>(uvXOffset, p010IsBT709 ? 1.0 : 0.0)
            encoder.setBytes(&uvParams, length: MemoryLayout<SIMD2<Float>>.size, index: 3)
        } else if nv12 {
            var offset = uvXOffset
            encoder.setBytes(&offset, length: MemoryLayout<Float>.size, index: 3)
        }
        let w = pipeline.threadExecutionWidth, h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }
}
