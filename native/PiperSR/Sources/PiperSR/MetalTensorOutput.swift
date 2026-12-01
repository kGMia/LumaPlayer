import CoreML
import CoreVideo
import Metal

/// Serial converter. Copies Core ML's CPU-accessible tensor into one reusable
/// shared buffer; this does not claim zero-copy access to Core ML's GPU storage.
final class MetalTensorOutput {
    private let device:MTLDevice
    private let queue:MTLCommandQueue
    private let pipeline:MTLComputePipelineState
    private let cache:CVMetalTextureCache
    private let invalid:MTLBuffer
    private var upload:MTLBuffer?
    private var frames=0

    init() throws {
        guard let device=MTLCreateSystemDefaultDevice(),let queue=device.makeCommandQueue(),
              let invalid=device.makeBuffer(length:4,options:.storageModeShared) else { throw PiperError("Metal output unavailable") }
        self.device=device;self.queue=queue;self.invalid=invalid
        // Independent pointwise RGB quantization. Core Image still performs the
        // sRGB -> BT709 conversion after this pass; no transfer function shortcut.
        let source="""
        #include <metal_stdlib>
        using namespace metal;
        kernel void unpack(device const float *input [[buffer(0)]],
                           constant uint4 &strides [[buffer(1)]],
                           device atomic_uint *invalid [[buffer(2)]],
                           texture2d<float, access::write> output [[texture(0)]],
                           uint2 p [[thread_position_in_grid]]) {
            if (p.x >= output.get_width() || p.y >= output.get_height()) return;
            uint index=p.y*strides.y+p.x*strides.z;
            float3 value=float3(input[index],input[index+strides.x],input[index+2*strides.x]);
            if (!all(isfinite(value))) {
                atomic_store_explicit(invalid,1u,memory_order_relaxed);
                value=float3(0);
            }
            value=floor(clamp(value,0.0f,1.0f)*255.0f+0.5f)/255.0f;
            output.write(float4(value,1.0f),p);
        }
        """
        let options=MTLCompileOptions();options.mathMode = .safe
        guard let function=try device.makeLibrary(source:source,options:options).makeFunction(name:"unpack") else { throw PiperError("Missing unpack kernel") }
        pipeline=try device.makeComputePipelineState(function:function)
        var created:CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil,nil,device,nil,&created)==kCVReturnSuccess,let created else { throw PiperError("Metal texture cache unavailable") }
        cache=created
    }

    func convert(_ array:MLMultiArray,to pixels:CVPixelBuffer)throws {
        let w=CVPixelBufferGetWidth(pixels),h=CVPixelBufferGetHeight(pixels)
        guard array.dataType == .float32,array.shape.map(\.intValue)==[1,3,h,w],
              CVPixelBufferGetPixelFormatType(pixels)==kCVPixelFormatType_32BGRA else { throw PiperError("Unexpected output conversion format") }
        let s=array.strides.map(\.intValue)
        guard s.count==4,s.allSatisfy({$0>0 && $0<=Int(UInt32.max)}),w<=3840,h<=3840 else { throw PiperError("Unsupported tensor strides") }
        let count=2*s[1]+(h-1)*s[2]+(w-1)*s[3]+1
        guard count>0,count<=w*h*12 else { throw PiperError("Excessive tensor padding") }
        let length=count*MemoryLayout<Float>.stride
        if upload == nil || upload!.length<length { upload=device.makeBuffer(length:length,options:.storageModeShared) }
        guard let upload else { throw PiperError("Tensor upload allocation failed") }
        upload.contents().copyMemory(from:array.dataPointer,byteCount:length)
        invalid.contents().storeBytes(of:UInt32(0),as:UInt32.self)
        var ref:CVMetalTexture?
        let attributes=[kCVMetalTextureUsage:MTLTextureUsage.shaderWrite.rawValue] as CFDictionary
        guard CVMetalTextureCacheCreateTextureFromImage(nil,cache,pixels,attributes,.bgra8Unorm,w,h,0,&ref)==kCVReturnSuccess,
              let ref,let texture=CVMetalTextureGetTexture(ref),let command=queue.makeCommandBuffer(),
              let encoder=command.makeComputeCommandEncoder() else { throw PiperError("Metal output binding failed") }
        defer { withExtendedLifetime((array,pixels,ref,texture,upload)) {} }
        var strides=SIMD4<UInt32>(UInt32(s[1]),UInt32(s[2]),UInt32(s[3]),0)
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(upload,offset:0,index:0)
        encoder.setBytes(&strides,length:MemoryLayout.size(ofValue:strides),index:1)
        encoder.setBuffer(invalid,offset:0,index:2)
        encoder.setTexture(texture,index:0)
        let x=pipeline.threadExecutionWidth,y=max(1,pipeline.maxTotalThreadsPerThreadgroup/x)
        encoder.dispatchThreads(MTLSize(width:w,height:h,depth:1),threadsPerThreadgroup:MTLSize(width:x,height:y,depth:1))
        encoder.endEncoding();command.commit();command.waitUntilCompleted()
        guard command.status == .completed else { throw command.error ?? PiperError("Metal conversion failed") }
        guard invalid.contents().load(as:UInt32.self)==0 else { throw PiperError("Nonfinite output") }
        frames+=1
        if frames%64==0 { CVMetalTextureCacheFlush(cache,0) }
    }
}
