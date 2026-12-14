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
@property id<MTLComputePipelineState> lumaSigPipeline;
@property id<MTLBuffer> lumaSigBuffer;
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

static id<MTLLibrary> cachedNormalizeLibrary(id<MTLDevice> device) {
    static NSLock *cacheLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cacheLock = [NSLock new]; });
    static uint64_t cachedRegistryID = 0;
    static id<MTLLibrary> cachedLib = nil;
    [cacheLock lock];
    if (cachedLib && cachedRegistryID == device.registryID) {
        id<MTLLibrary> result = cachedLib;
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
    if (!library) return nil;

    [cacheLock lock];
    cachedRegistryID = device.registryID;
    cachedLib = library;
    [cacheLock unlock];
    return library;
}

static id<MTLComputePipelineState> cachedComputePipeline(id<MTLDevice> device, NSString *name) {
    static NSLock *cacheLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cacheLock = [NSLock new]; });
    static uint64_t cachedRegistryID = 0;
    static NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *cache = nil;
    [cacheLock lock];
    if (cache && cachedRegistryID == device.registryID) {
        id<MTLComputePipelineState> hit = cache[name];
        if (hit) {
            [cacheLock unlock];
            return hit;
        }
    }
    [cacheLock unlock];

    id<MTLLibrary> library = cachedNormalizeLibrary(device);
    id<MTLFunction> function = library ? [library newFunctionWithName:name] : nil;
    if (!function) {
        id<MTLLibrary> srcLib = [device newLibraryWithSource:[NSString stringWithUTF8String:iive_nv12_source] options:nil error:nil];
        function = srcLib ? [srcLib newFunctionWithName:name] : nil;
    }
    if (!function) return nil;
    id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function error:nil];
    if (!pipeline) return nil;

    [cacheLock lock];
    if (!cache || cachedRegistryID != device.registryID) {
        cache = [NSMutableDictionary dictionary];
        cachedRegistryID = device.registryID;
    }
    cache[name] = pipeline;
    [cacheLock unlock];
    return pipeline;
}

static id<MTLComputePipelineState> cachedNormalizePipeline(id<MTLDevice> device) {
    return cachedComputePipeline(device, @"normalizeNV12");
}

static id<MTLDevice> sharedNormalizerDevice(void) {
    static id<MTLDevice> dev = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ dev = MTLCreateSystemDefaultDevice(); });
    return dev;
}

static id<MTLCommandQueue> sharedNormalizerQueue(void) {
    static id<MTLCommandQueue> q = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id<MTLDevice> dev = sharedNormalizerDevice();
        if (dev) q = [dev newCommandQueue];
    });
    return q;
}

__attribute__((constructor))
static void iive_nv12_prewarm_pipelines(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            id<MTLDevice> dev = sharedNormalizerDevice();
            if (!dev) return;
            (void)sharedNormalizerQueue();
            (void)cachedNormalizePipeline(dev);
            (void)cachedComputePipeline(dev, @"extractLumaSignature");
        }
    });
}

static void propagateAttachmentOrDefault(CVPixelBufferRef source, CVPixelBufferRef destination, CFStringRef key, CFStringRef fallback) {
    CFTypeRef value = CVBufferCopyAttachment(source, key, NULL);
    CVBufferSetAttachment(destination, key, value ? value : fallback, kCVAttachmentMode_ShouldPropagate);
    if (value) CFRelease(value);
}

void *iive_nv12_create(void) { @autoreleasepool {
    IIVENormalizer *engine=[IIVENormalizer new];
    engine.device=sharedNormalizerDevice();
    if(!engine.device)return NULL;
    engine.queue=sharedNormalizerQueue();
    engine.pipeline=cachedNormalizePipeline(engine.device);
    engine.lumaSigPipeline=cachedComputePipeline(engine.device, @"extractLumaSignature");
    engine.lumaSigBuffer=[engine.device newBufferWithLength:512 options:MTLResourceStorageModeShared];
    CVMetalTextureCacheRef textures=NULL;
    if(!engine.queue || !engine.pipeline || CVMetalTextureCacheCreate(NULL,NULL,engine.device,NULL,&textures)!=kCVReturnSuccess)return NULL;
    engine.textures=textures;
    return (__bridge_retained void *)engine;
}}

bool iive_nv12_normalize(void *handle,CVPixelBufferRef source,CVPixelBufferRef destination,bool fullRange,bool leftChroma) {
    return iive_nv12_normalize_matrix(handle,source,destination,fullRange,leftChroma,false);
}

bool iive_nv12_normalize_matrix(void *handle,CVPixelBufferRef source,CVPixelBufferRef destination,bool fullRange,bool leftChroma,bool bt601Matrix) {
    return iive_nv12_normalize_matrix_and_sig(handle,source,destination,fullRange,leftChroma,bt601Matrix,NULL);
}

bool iive_nv12_normalize_matrix_and_sig(void *handle,CVPixelBufferRef source,CVPixelBufferRef destination,bool fullRange,bool leftChroma,bool bt601Matrix,uint8_t out_sig[512]) { @autoreleasepool {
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
            if(out_sig && engine.lumaSigPipeline && engine.lumaSigBuffer) {
                uint32_t isBGRA=0;
                [encoder setComputePipelineState:engine.lumaSigPipeline];
                [encoder setTexture:textures[0] atIndex:0];
                [encoder setTexture:textures[1] atIndex:1];
                [encoder setBuffer:engine.lumaSigBuffer offset:0 atIndex:0];
                [encoder setBytes:&isBGRA length:sizeof(isBGRA) atIndex:1];
                NSUInteger tg=MIN((NSUInteger)64,engine.lumaSigPipeline.maxTotalThreadsPerThreadgroup);
                [encoder dispatchThreads:MTLSizeMake(512,1,1) threadsPerThreadgroup:MTLSizeMake(tg,1,1)];
            }
            [encoder endEncoding];[command commit];[command waitUntilCompleted];
            ok=command.status==MTLCommandBufferStatusCompleted;
            if(ok && out_sig && engine.lumaSigPipeline && engine.lumaSigBuffer) {
                memcpy(out_sig,engine.lumaSigBuffer.contents,512);
            }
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
bool iive_nv12_luma_sig(void *handle, CVPixelBufferRef source, uint8_t out_sig[512]) { @autoreleasepool {
    if (!handle || !source || !out_sig || !CVPixelBufferGetIOSurface(source)) return false;
    IIVENormalizer *engine = (__bridge IIVENormalizer *)handle;
    if (!engine.lumaSigPipeline || !engine.lumaSigBuffer || !engine.textures) return false;
    OSType fmt = CVPixelBufferGetPixelFormatType(source);
    MTLPixelFormat mtlFmt, uvFmt = MTLPixelFormatInvalid;
    uint32_t isBGRA = 0;
    size_t w = 0, h = 0, uw = 0, uh = 0;
    if (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange) {
        mtlFmt = MTLPixelFormatR16Unorm;
        uvFmt = MTLPixelFormatRG16Unorm;
        w = CVPixelBufferGetWidthOfPlane(source, 0);
        h = CVPixelBufferGetHeightOfPlane(source, 0);
        uw = CVPixelBufferGetWidthOfPlane(source, 1);
        uh = CVPixelBufferGetHeightOfPlane(source, 1);
    } else if (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
        mtlFmt = MTLPixelFormatR8Unorm;
        uvFmt = MTLPixelFormatRG8Unorm;
        w = CVPixelBufferGetWidthOfPlane(source, 0);
        h = CVPixelBufferGetHeightOfPlane(source, 0);
        uw = CVPixelBufferGetWidthOfPlane(source, 1);
        uh = CVPixelBufferGetHeightOfPlane(source, 1);
    } else if (fmt == kCVPixelFormatType_32BGRA) {
        mtlFmt = MTLPixelFormatBGRA8Unorm;
        isBGRA = 1;
        w = CVPixelBufferGetWidth(source);
        h = CVPixelBufferGetHeight(source);
    } else {
        return false;
    }
    if (w == 0 || h == 0 || (!isBGRA && (uw == 0 || uh == 0))) return false;
    engine.frameCount++;
    if ((engine.frameCount & 63) == 0) {
        CVMetalTextureCacheFlush(engine.textures, 0);
    }
    CVMetalTextureRef texRef = NULL, uvTexRef = NULL;
    NSDictionary *attrs = @{(__bridge NSString *)kCVMetalTextureUsage: @(MTLTextureUsageShaderRead)};
    CVReturn rc = CVMetalTextureCacheCreateTextureFromImage(NULL, engine.textures, source,
        (__bridge CFDictionaryRef)attrs, mtlFmt, w, h, 0, &texRef);
    if (rc != kCVReturnSuccess || !texRef) return false;
    id<MTLTexture> tex = CVMetalTextureGetTexture(texRef);
    id<MTLTexture> uvTex = tex;
    if (!isBGRA) {
        rc = CVMetalTextureCacheCreateTextureFromImage(NULL, engine.textures, source,
            (__bridge CFDictionaryRef)attrs, uvFmt, uw, uh, 1, &uvTexRef);
        if (rc != kCVReturnSuccess || !uvTexRef) {
            CFRelease(texRef);
            return false;
        }
        uvTex = CVMetalTextureGetTexture(uvTexRef);
    }
    bool ok = false;
    if (tex && uvTex) {
        id<MTLCommandBuffer> cmd = [engine.queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
        if (cmd && enc) {
            [enc setComputePipelineState:engine.lumaSigPipeline];
            [enc setTexture:tex atIndex:0];
            [enc setTexture:uvTex atIndex:1];
            [enc setBuffer:engine.lumaSigBuffer offset:0 atIndex:0];
            [enc setBytes:&isBGRA length:sizeof(isBGRA) atIndex:1];
            NSUInteger tg = MIN((NSUInteger)64, engine.lumaSigPipeline.maxTotalThreadsPerThreadgroup);
            [enc dispatchThreads:MTLSizeMake(512, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.status == MTLCommandBufferStatusCompleted) {
                memcpy(out_sig, engine.lumaSigBuffer.contents, 512);
                ok = true;
            }
        }
    }
    if (uvTexRef) CFRelease(uvTexRef);
    CFRelease(texRef);
    return ok;
}}
void iive_nv12_destroy(void *handle) { if(handle){id released=CFBridgingRelease(handle);(void)released;} }
