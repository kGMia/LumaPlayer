import Foundation
import CoreML
import CoreVideo
import CoreImage
import Accelerate

public struct PiperError: Error, CustomStringConvertible {
    public let description: String
    public init(_ text:String) { description=text }
}

/// Single-owner, synchronous SDR prototype. Never processes two frames concurrently.
public final class PiperModel {
    public let width:Int, height:Int
    public private(set) var timings:[String:Double]=[:]
    private let model:MLModel
    private let compiled:URL
    private let input:MLMultiArray
    private let provider:MLDictionaryFeatureProvider
    private let staging:CVPixelBuffer
    private let rgbOutput:CVPixelBuffer
    private let pool:CVPixelBufferPool
    private var planarBytes:Data
    private let metalOutput:MetalTensorOutput?
    private let context=CIContext(options:[.cacheIntermediates:false])
    private let sRGB=CGColorSpace(name:CGColorSpace.sRGB)!
    private let bt709=CGColorSpace(name:CGColorSpace.itur_709)!

    public init(url:URL,width:Int,height:Int,cpuOutput:Bool=false) throws {
        guard [(640,360),(1280,720)].contains(where:{$0 == (width,height)}) else { throw PiperError("Prototype accepts 360p or 720p landscape only") }
        self.width=width;self.height=height
        planarBytes=Data(repeating:255,count:cpuOutput ? width*height*16:0)
        metalOutput=cpuOutput ? nil:try MetalTensorOutput()
        compiled=try MLModel.compileModel(at:url)
        do {
            let config=MLModelConfiguration();config.computeUnits = .cpuAndGPU
            model=try MLModel(contentsOf:compiled,configuration:config)
            guard model.modelDescription.inputDescriptionsByName["input"]?.multiArrayConstraint?.dataType == .float32,
                  model.modelDescription.outputDescriptionsByName["clip_0"] != nil else { throw PiperError("Unexpected model interface") }
            input=try MLMultiArray(shape:[1,3,NSNumber(value:height),NSNumber(value:width)],dataType:.float32)
            guard input.strides.map(\.intValue)==[3*width*height,width*height,width,1] else { throw PiperError("Input strides changed") }
            provider=try MLDictionaryFeatureProvider(dictionary:["input":MLFeatureValue(multiArray:input)])
            staging=try Self.buffer(width,height);rgbOutput=try Self.buffer(width*2,height*2)
            var p:CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil,nil,Self.attributes(width*2,height*2) as CFDictionary,&p)==kCVReturnSuccess,let p else { throw PiperError("Output pool allocation failed") }
            pool=p
        } catch { try? FileManager.default.removeItem(at:compiled);throw error }
    }
    deinit { try? FileManager.default.removeItem(at:compiled) }
    private static func attributes(_ w:Int,_ h:Int)->[String:Any] {
        [kCVPixelBufferWidthKey as String:w,kCVPixelBufferHeightKey as String:h,
         kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
         kCVPixelBufferIOSurfacePropertiesKey as String:[:],kCVPixelBufferMetalCompatibilityKey as String:true]
    }
    private static func buffer(_ w:Int,_ h:Int)throws->CVPixelBuffer {
        var p:CVPixelBuffer?
        guard CVPixelBufferCreate(nil,w,h,kCVPixelFormatType_32BGRA,attributes(w,h) as CFDictionary,&p)==kCVReturnSuccess,let p else { throw PiperError("Pixel allocation failed") }
        return p
    }
    public func process(_ source:CVPixelBuffer)throws->CVPixelBuffer {
        guard CVPixelBufferGetWidth(source)==width,CVPixelBufferGetHeight(source)==height,
              CVPixelBufferGetPixelFormatType(source)==kCVPixelFormatType_32BGRA else { throw PiperError("Decoded frame format changed") }
        let start=ProcessInfo.processInfo.systemUptime
        // Explicitly convert decoded BT.709 RGB to the model's image-encoded sRGB.
        context.render(CIImage(cvPixelBuffer:source,options:[.colorSpace:bt709]),to:staging,bounds:CGRect(x:0,y:0,width:width,height:height),colorSpace:sRGB)
        guard CVPixelBufferLockBaseAddress(staging,.readOnly)==kCVReturnSuccess else { throw PiperError("Input lock failed") }
        let src=CVPixelBufferGetBaseAddress(staging)!.assumingMemoryBound(to:UInt8.self)
        let stride=CVPixelBufferGetBytesPerRow(staging),plane=width*height
        let dest=input.dataPointer.assumingMemoryBound(to:Float.self)
        for y in 0..<height { for x in 0..<width {
            let i=y*width+x,j=y*stride+x*4
            dest[i]=Float(src[j+2])/255;dest[plane+i]=Float(src[j+1])/255;dest[2*plane+i]=Float(src[j])/255
        }}
        CVPixelBufferUnlockBaseAddress(staging,.readOnly)
        let packed=ProcessInfo.processInfo.systemUptime
        guard let output=try model.prediction(from:provider).featureValue(for:"clip_0")?.multiArrayValue,
              output.dataType == .float32, output.shape.map(\.intValue)==[1,3,height*2,width*2] else { throw PiperError("Invalid model output") }
        let inferred=ProcessInfo.processInfo.systemUptime
        if let metalOutput { try metalOutput.convert(output,to:rgbOutput) }
        else {
        let floats=output.dataPointer.assumingMemoryBound(to:Float.self)
        let strides=output.strides.map(\.intValue)
        guard CVPixelBufferLockBaseAddress(rgbOutput,[])==kCVReturnSuccess else { throw PiperError("Output lock failed") }
        let bytes=CVPixelBufferGetBaseAddress(rgbOutput)!.assumingMemoryBound(to:UInt8.self)
        let row=CVPixelBufferGetBytesPerRow(rgbOutput)
        var finite=true
        for c in 0..<3 { for y in 0..<height*2 { for x in 0..<width*2 {
            if !floats[c*strides[1]+y*strides[2]+x*strides[3]].isFinite { finite=false }
        }}}
        var conversionOK=finite && strides[3]==1
        if conversionOK {
            planarBytes.withUnsafeMutableBytes { storage in
                let plane=width*height*4
                var planes=(0..<4).map { c in vImage_Buffer(data:storage.baseAddress!.advanced(by:c*plane),height:vImagePixelCount(height*2),width:vImagePixelCount(width*2),rowBytes:width*2) }
                for c in 0..<3 {
                    var src=vImage_Buffer(data:UnsafeMutableRawPointer(mutating:floats.advanced(by:c*strides[1])),height:vImagePixelCount(height*2),width:vImagePixelCount(width*2),rowBytes:strides[2]*4)
                    if vImageConvert_PlanarFtoPlanar8(&src,&planes[c],1,0,vImage_Flags(kvImageNoFlags)) != kvImageNoError { conversionOK=false }
                }
                var target=vImage_Buffer(data:bytes,height:vImagePixelCount(height*2),width:vImagePixelCount(width*2),rowBytes:row)
                // Function names describe ARGB, but planes can be permuted to BGRA.
                var b=planes[2],g=planes[1],r=planes[0],a=planes[3]
                if vImageConvert_Planar8toARGB8888(&b,&g,&r,&a,&target,vImage_Flags(kvImageNoFlags)) != kvImageNoError { conversionOK=false }
            }
        }
        CVPixelBufferUnlockBaseAddress(rgbOutput,[])
        guard conversionOK else { throw PiperError("Nonfinite output or unsupported tensor conversion") }
        }
        var pixels:CVPixelBuffer?
        let options=[kCVPixelBufferPoolAllocationThresholdKey as String:6] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,options,&pixels)==kCVReturnSuccess,let pixels else { throw PiperError("Bounded output pool exhausted") }
        context.render(CIImage(cvPixelBuffer:rgbOutput,options:[.colorSpace:sRGB]),to:pixels,bounds:CGRect(x:0,y:0,width:width*2,height:height*2),colorSpace:bt709)
        CVBufferSetAttachment(pixels,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,.shouldPropagate)
        CVBufferSetAttachment(pixels,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,.shouldPropagate)
        let end=ProcessInfo.processInfo.systemUptime
        timings=["pack_color_ms":(packed-start)*1000,"inference_ms":(inferred-packed)*1000,"unpack_color_ms":(end-inferred)*1000,"processing_ms":(end-start)*1000]
        return pixels
    }
}
