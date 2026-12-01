// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import "IIVEApple.h"
#include "NV12NormalizeLibrary.h"

#include "NV12NormalizeSource.h"

@interface IIVENormalizer : NSObject
@property id<MTLDevice> device;
@property id<MTLCommandQueue> queue;
@property id<MTLComputePipelineState> pipeline;
@property CVMetalTextureCacheRef textures;
@property uint64_t frameCount;
@end
@implementation IIVENormalizer
- (void)dealloc {
    if (_textures) {
        CVMetalTextureCacheFlush(_textures, 0);
        CFRelease(_textures);
    }
}
@end

static id<MTLComputePipelineState> cachedNormalizePipeline(id<MTLDevice> device) {
    static NSLock *cacheLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cacheLock = [NSLock new]; });
    static uint64_t cachedRegistryID = 0;
    static id<MTLComputePipelineState> cachedPipeline = nil;
    [cacheLock lock];
    if (cachedPipeline && cachedRegistryID == device.registryID) {
        id<MTLComputePipelineState> result = cachedPipeline;
        [cacheLock unlock];
        return result;
    }
    [cacheLock unlock];

    // Prefer the build-time library; runtime fallback comes from the same .metal file.
    dispatch_data_t bytes = dispatch_data_create(iive_nv12_library, sizeof(iive_nv12_library), NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    id<MTLLibrary> library = [device newLibraryWithData:bytes error:nil];
    if (!library) {
        library = [device newLibraryWithSource:[NSString stringWithUTF8String:iive_nv12_source] options:nil error:nil];
    }
    id<MTLFunction> function = [library newFunctionWithName:@"normalizeNV12"];
    if (!function) return nil;
    id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function error:nil];
    if (!pipeline) return nil;

    [cacheLock lock];
    cachedRegistryID = device.registryID;
    cachedPipeline = pipeline;
    [cacheLock unlock];
    return pipeline;
}

static void propagateAttachmentOrDefault(CVPixelBufferRef source, CVPixelBufferRef destination, CFStringRef key, CFStringRef fallback) {
    CFTypeRef value = CVBufferCopyAttachment(source, key, NULL);
    CVBufferSetAttachment(destination, key, value ? value : fallback, kCVAttachmentMode_ShouldPropagate);
    if (value) CFRelease(value);
}

void *iive_nv12_create(void) { @autoreleasepool {
    IIVENormalizer *engine=[IIVENormalizer new];
    engine.device=MTLCreateSystemDefaultDevice();
    if(!engine.device)return NULL;
    engine.queue=[engine.device newCommandQueue];
    engine.pipeline=cachedNormalizePipeline(engine.device);
    CVMetalTextureCacheRef textures=NULL;
    if(!engine.queue || !engine.pipeline || CVMetalTextureCacheCreate(NULL,NULL,engine.device,NULL,&textures)!=kCVReturnSuccess)return NULL;
    engine.textures=textures;
    return (__bridge_retained void *)engine;
}}

bool iive_nv12_normalize(void *handle,CVPixelBufferRef source,CVPixelBufferRef destination,bool fullRange,bool leftChroma) {
    return iive_nv12_normalize_matrix(handle,source,destination,fullRange,leftChroma,false);
}

bool iive_nv12_normalize_matrix(void *handle,CVPixelBufferRef source,CVPixelBufferRef destination,bool fullRange,bool leftChroma,bool bt601Matrix) { @autoreleasepool {
    if(!handle || !source || !destination || source==destination)return false;
    IIVENormalizer *engine=(__bridge IIVENormalizer *)handle;
    size_t w=CVPixelBufferGetWidth(source),h=CVPixelBufferGetHeight(source);
    OSType sourceFmt=CVPixelBufferGetPixelFormatType(source);
    OSType expected8=fullRange?kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    OSType expected10=fullRange?kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    bool tenBit=(sourceFmt==expected10);
    if(!w || !h || w%2 || h%2 || (sourceFmt!=expected8 && !tenBit) ||
       CVPixelBufferGetPixelFormatType(destination)!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
       CVPixelBufferGetWidth(destination)!=w || CVPixelBufferGetHeight(destination)!=h ||
       CVPixelBufferGetPlaneCount(source)!=2 || CVPixelBufferGetPlaneCount(destination)!=2 ||
       !CVPixelBufferGetIOSurface(source) || !CVPixelBufferGetIOSurface(destination))return false;
    engine.frameCount++;
    if((engine.frameCount & 63) == 0) {
        CVMetalTextureCacheFlush(engine.textures, 0);
    }
    CVMetalTextureRef refs[4]={0};
    id<MTLTexture> textures[4];
    bool ok=true;
    for(int i=0;i<4;i++) {
        CVPixelBufferRef pixels=i<2?source:destination;
        int plane=i%2;
        bool isSource=(i<2);
        MTLPixelFormat mtlFmt;
        if(isSource && tenBit) {
            mtlFmt=plane?MTLPixelFormatRG16Unorm:MTLPixelFormatR16Unorm;
        } else {
            mtlFmt=plane?MTLPixelFormatRG8Unorm:MTLPixelFormatR8Unorm;
        }
        NSDictionary *attrs=@{(__bridge NSString *)kCVMetalTextureUsage:@(isSource?MTLTextureUsageShaderRead:MTLTextureUsageShaderWrite)};
        CVReturn result=CVMetalTextureCacheCreateTextureFromImage(NULL,engine.textures,pixels,(__bridge CFDictionaryRef)attrs,
            mtlFmt,
            CVPixelBufferGetWidthOfPlane(pixels,plane),CVPixelBufferGetHeightOfPlane(pixels,plane),plane,&refs[i]);
        if(result!=kCVReturnSuccess || !refs[i] || !(textures[i]=CVMetalTextureGetTexture(refs[i]))){ok=false;break;}
    }
    if(ok) {
        id<MTLCommandBuffer> command=[engine.queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder=[command computeCommandEncoder];
        if(!command || !encoder)ok=false;
        else {
            command.label=bt601Matrix?@"IIVE NV12/P010 BT.601->BT.709 normalization":@"IIVE NV12/P010 range/chroma normalization";
            [encoder setComputePipelineState:engine.pipeline];
            for(int i=0;i<4;i++)[encoder setTexture:textures[i] atIndex:i];
            uint32_t options[4]={fullRange?1u:0u,leftChroma?1u:0u,tenBit?1u:0u,bt601Matrix?1u:0u};
            [encoder setBytes:options length:sizeof(options) atIndex:0];
            NSUInteger x=engine.pipeline.threadExecutionWidth;
            NSUInteger y=MIN(8,engine.pipeline.maxTotalThreadsPerThreadgroup/x);
            [encoder dispatchThreads:MTLSizeMake(w,h,1) threadsPerThreadgroup:MTLSizeMake(x,y,1)];
            [encoder endEncoding];[command commit];[command waitUntilCompleted];
            ok=command.status==MTLCommandBufferStatusCompleted;
        }
    }
    // Keep all CVMetalTexture wrappers alive until GPU completion.
    for(int i=0;i<4;i++)if(refs[i])CFRelease(refs[i]);
    if(ok) {
        CVBufferSetAttachment(destination,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
        propagateAttachmentOrDefault(source,destination,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2);
        propagateAttachmentOrDefault(source,destination,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2);
        CVBufferSetAttachment(destination,kCVImageBufferChromaLocationTopFieldKey,kCVImageBufferChromaLocation_Center,kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(destination,kCVImageBufferChromaLocationBottomFieldKey,kCVImageBufferChromaLocation_Center,kCVAttachmentMode_ShouldPropagate);
    }
    return ok;
}}
void iive_nv12_destroy(void *handle) { if(handle){id released=CFBridgingRelease(handle);(void)released;} }
