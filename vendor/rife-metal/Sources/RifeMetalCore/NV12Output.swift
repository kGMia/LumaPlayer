import CoreVideo
import Metal

/// An IOSurface output with retained CoreVideo texture wrappers; keep until GPU completion.
public final class NV12Output {
    private let pixels: CVPixelBuffer
    private let wrappers: [CVMetalTexture]
    private let planes: [MTLTexture]
    public let is10Bit: Bool
    public let isBT709: Bool
    public let isLeftChroma: Bool
    public static func makePool(width:Int,height:Int,is10Bit:Bool=false)throws->CVPixelBufferPool {
        guard width>0,height>0,width%2==0,height%2==0 else {throw IFNetError.dimensionsMismatch}
        var pool:CVPixelBufferPool?
        let pxType = is10Bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let attrs:[CFString:Any]=[kCVPixelBufferWidthKey:width,kCVPixelBufferHeightKey:height,
            kCVPixelBufferPixelFormatTypeKey:pxType,
            kCVPixelBufferIOSurfacePropertiesKey:[:],kCVPixelBufferMetalCompatibilityKey:true]
        guard CVPixelBufferPoolCreate(nil,nil,attrs as CFDictionary,&pool)==kCVReturnSuccess,let pool else {throw IFNetError.textureAllocationFailed}
        return pool
    }
    private static func p010UsesBT2020(_ pixels: CVPixelBuffer) -> Bool {
        let matrix = CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, nil) as? String
        if matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String { return true }
        if matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String { return false }
        let trc = CVBufferCopyAttachment(pixels, kCVImageBufferTransferFunctionKey, nil) as? String
        let prim = CVBufferCopyAttachment(pixels, kCVImageBufferColorPrimariesKey, nil) as? String
        let isHDRTrc = (trc == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
                    || (trc == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
        let isBT2020Prim = (prim == kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        return isHDRTrc || isBT2020Prim
    }
    public static func allocate(_ pool:CVPixelBufferPool,is10Bit:Bool=false,source:CVPixelBuffer?=nil)throws->CVPixelBuffer {
        var pixels:CVPixelBuffer?
        // 4x interpolation + Anime Decimate (max_drop=3 -> up to 15 synthesized frames per pair)
        // plus mpv ready queue + vo_gpu_next in-flight surfaces can hold >12 buffers concurrently.
        let limits=[kCVPixelBufferPoolAllocationThresholdKey:36] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,limits,&pixels)==kCVReturnSuccess,let pixels else {throw IFNetError.textureAllocationFailed}
        if let source {
            // Preserve source primaries, transfer function (e.g. HLG vs PQ, Display-P3/sRGB),
            // and HDR static metadata (MDCV/CLLI) before stamping RIFE's output YCbCr/chroma layout.
            CVBufferPropagateAttachments(source, pixels)
        }
        let useBT2020 = is10Bit && p010UsesBT2020(pixels)
        let matrix = useBT2020 ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2
        let defaultPrimaries = useBT2020 ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2
        let defaultTransfer = useBT2020 ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2
        CVBufferSetAttachment(pixels,kCVImageBufferYCbCrMatrixKey,matrix,.shouldPropagate)
        if !CVBufferHasAttachment(pixels,kCVImageBufferColorPrimariesKey) {
            CVBufferSetAttachment(pixels,kCVImageBufferColorPrimariesKey,defaultPrimaries,.shouldPropagate)
        }
        if !CVBufferHasAttachment(pixels,kCVImageBufferTransferFunctionKey) {
            CVBufferSetAttachment(pixels,kCVImageBufferTransferFunctionKey,defaultTransfer,.shouldPropagate)
        }
        let sourceChromaLoc = CVBufferCopyAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
        let chromaLoc: CFString
        if is10Bit {
            chromaLoc = (sourceChromaLoc == kCVImageBufferChromaLocation_Center as String)
                ? kCVImageBufferChromaLocation_Center
                : kCVImageBufferChromaLocation_Left
        } else {
            chromaLoc = (sourceChromaLoc == kCVImageBufferChromaLocation_Left as String)
                ? kCVImageBufferChromaLocation_Left
                : kCVImageBufferChromaLocation_Center
        }
        CVBufferSetAttachment(pixels,kCVImageBufferChromaLocationTopFieldKey,chromaLoc,.shouldPropagate)
        CVBufferSetAttachment(pixels,kCVImageBufferChromaLocationBottomFieldKey,chromaLoc,.shouldPropagate)
        return pixels
    }
    public init(_ pixels:CVPixelBuffer,cache:CVMetalTextureCache)throws {
        let fmt = CVPixelBufferGetPixelFormatType(pixels)
        let b10 = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        guard (fmt==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || b10),
              CVPixelBufferGetWidth(pixels)%2==0,CVPixelBufferGetHeight(pixels)%2==0 else {throw IFNetError.dimensionsMismatch}
        self.pixels=pixels
        self.is10Bit=b10
        self.isBT709 = !b10 || !Self.p010UsesBT2020(pixels)
        let chromaLoc = CVBufferCopyAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
        self.isLeftChroma = b10
            ? (chromaLoc != kCVImageBufferChromaLocation_Center as String)
            : (chromaLoc == kCVImageBufferChromaLocation_Left as String)
        var refs:[CVMetalTexture]=[],textures:[MTLTexture]=[]
        for i in 0..<2 {
            var ref:CVMetalTexture?
            let attrs=[kCVMetalTextureUsage:MTLTextureUsage.shaderWrite.rawValue] as CFDictionary
            let pxFmt:MTLPixelFormat = b10 ? (i==0 ? .r16Unorm : .rg16Unorm) : (i==0 ? .r8Unorm : .rg8Unorm)
            let code=CVMetalTextureCacheCreateTextureFromImage(nil,cache,pixels,attrs,pxFmt,
                CVPixelBufferGetWidthOfPlane(pixels,i),CVPixelBufferGetHeightOfPlane(pixels,i),i,&ref)
            guard code==kCVReturnSuccess,let ref,let tex=CVMetalTextureGetTexture(ref) else {throw IFNetError.textureAllocationFailed}
            refs.append(ref);textures.append(tex)
        }
        wrappers=refs;planes=textures
    }
    public func encode(_ enc:MTLComputeCommandEncoder,pipeline:MTLComputePipelineState,
                       previous:MTLBuffer,current:MTLBuffer,mask:MTLBuffer,
                       width:Int,height:Int,maskWidth:Int,maskHeight:Int) {
        enc.setComputePipelineState(pipeline)
        enc.setBuffer(previous,offset:0,index:0);enc.setBuffer(current,offset:0,index:1);enc.setBuffer(mask,offset:0,index:2)
        var full=SIMD2<UInt32>(UInt32(width),UInt32(height)),internalSize=SIMD2<UInt32>(UInt32(maskWidth),UInt32(maskHeight))
        enc.setBytes(&full,length:MemoryLayout<SIMD2<UInt32>>.stride,index:3)
        enc.setBytes(&internalSize,length:MemoryLayout<SIMD2<UInt32>>.stride,index:4)
        enc.setTexture(planes[0],index:0);enc.setTexture(planes[1],index:1)
        let w=pipeline.threadExecutionWidth,h=max(1,pipeline.maxTotalThreadsPerThreadgroup/w)
        enc.dispatchThreads(MTLSize(width:planes[1].width,height:planes[1].height,depth:1),threadsPerThreadgroup:MTLSize(width:w,height:h,depth:1))
    }
    public func encodeFinalWarpBlend(_ enc:MTLComputeCommandEncoder,pipeline:MTLComputePipelineState,
                                     src0:MTLTexture,src1:MTLTexture,
                                     flow:MTLBuffer,mask:MTLBuffer,
                                     fullWidth:Int,fullHeight:Int,intWidth:Int,intHeight:Int,valueScale:Float,
                                     splitX:UInt32=0,timestep:Float=0.5,drbaStrength:Float=0.0) {
        enc.setComputePipelineState(pipeline)
        enc.setTexture(src0,index:0);enc.setTexture(src1,index:1)
        enc.setTexture(planes[0],index:2);enc.setTexture(planes[1],index:3)
        enc.setBuffer(flow,offset:0,index:0);enc.setBuffer(mask,offset:0,index:1)
        var full=SIMD2<UInt32>(UInt32(fullWidth),UInt32(fullHeight))
        var internalSize=SIMD2<UInt32>(UInt32(intWidth),UInt32(intHeight))
        var scale=valueScale
        var split=splitX
        var drba=SIMD2<Float>(timestep,drbaStrength)
        enc.setBytes(&full,length:MemoryLayout<SIMD2<UInt32>>.stride,index:2)
        enc.setBytes(&internalSize,length:MemoryLayout<SIMD2<UInt32>>.stride,index:3)
        enc.setBytes(&scale,length:MemoryLayout<Float>.stride,index:4)
        enc.setBytes(&split,length:MemoryLayout<UInt32>.stride,index:5)
        enc.setBytes(&drba,length:MemoryLayout<SIMD2<Float>>.stride,index:6)
        if is10Bit {
            var outputFlags: UInt32 = (isBT709 ? 1 : 0) | (isLeftChroma ? 2 : 0)
            enc.setBytes(&outputFlags,length:MemoryLayout<UInt32>.stride,index:7)
        } else {
            var isLeft: UInt32 = isLeftChroma ? 1 : 0
            enc.setBytes(&isLeft,length:MemoryLayout<UInt32>.stride,index:7)
        }
        let w=pipeline.threadExecutionWidth,h=max(1,pipeline.maxTotalThreadsPerThreadgroup/w)
        enc.dispatchThreads(MTLSize(width:planes[1].width,height:planes[1].height,depth:1),threadsPerThreadgroup:MTLSize(width:w,height:h,depth:1))
    }
}
