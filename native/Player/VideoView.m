// SPDX-License-Identifier: GPL-3.0-or-later
#import "VideoView.h"
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <CoreVideo/CoreVideo.h>
#import <OpenGL/CGLIOSurface.h>
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include <mpv/render_gl.h>
#include <OpenGL/gl3.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <math.h>
#include "../mpv-filter/iive_profile.h"
#include "RenderDiagnostics.h"

#define IIVE_EDR_SLOT_COUNT 3

typedef struct {
    float maxHeadroom;
    float kneeStart;
    float exposureScale;
    uint32_t flipY;
} IIVEVideoViewEDRUniforms;

static NSString *const kIIVEVideoViewEDRShaderSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct EDRUniforms { float maxHeadroom; float kneeStart; float exposureScale; uint flipY; };\n"
"inline float3 softKneeEDR(float3 v, float knee, float peak) {\n"
"    float3 pos = max(v, float3(0.0));\n"
"    if (peak <= 1.0001f) return clamp(pos, float3(0.0), float3(1.0));\n"
"    float3 over = max(pos - knee, float3(0.0));\n"
"    float span = max(peak - knee, 1e-4f);\n"
"    float3 compressed = knee + span * (over / (over + span));\n"
"    return select(pos, compressed, pos > knee);\n"
"}\n"
"kernel void iivePresentEDR(texture2d<half, access::read> src [[texture(0)]],\n"
"                           texture2d<half, access::write> dst [[texture(1)]],\n"
"                           constant EDRUniforms &u [[buffer(0)]],\n"
"                           uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;\n"
"    uint srcX = min(gid.x, src.get_width() - 1);\n"
"    uint rawY = min(gid.y, src.get_height() - 1);\n"
"    uint srcY = u.flipY ? (src.get_height() - 1 - rawY) : rawY;\n"
"    float4 px = float4(src.read(uint2(srcX, srcY)));\n"
"    float3 mapped = softKneeEDR(px.rgb * u.exposureScale, u.kneeStart, u.maxHeadroom);\n"
"    dst.write(half4(half3(mapped), half(px.a)), gid);\n"
"}\n";
@interface IIVEOpenGLHostView : NSOpenGLView
@end

@implementation IIVEOpenGLHostView
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)preservesContentDuringLiveResize { return YES; }
@end

@interface VideoView () {
    IIVEOpenGLHostView *_glView;
    mpv_render_context *_render;
    dispatch_queue_t _queue;
    dispatch_source_t _updates;
    atomic_int _pixelWidth, _pixelHeight;
    atomic_bool _redraw;
    atomic_bool _windowTransition;
    atomic_bool _inLiveResize;
    atomic_bool _renderingFrame;
    atomic_bool _swapIntervalUpdateNeeded;
    atomic_uint_fast64_t _renders;
    atomic_uint_fast64_t _armedMediaEpoch;
    CFTimeInterval _lastLiveReshapeTime;
    NSPoint _mouseDownPoint;
    BOOL _mouseDragged;
    int _scrollAxis;
    double _accumulatedMagnification;
    dispatch_block_t _pendingSingleClick;
    atomic_bool _sampleLuminance;
    _Atomic(double) _presentationLuminance;
    GLuint _lumaFBO, _lumaColor, _lumaPBO;
    GLsync _lumaFence;
    double _lastLumaRead;
    BOOL _lumaUnavailable;
    NSLock *_timingLock;
    struct iive_render_diagnostics _renderDiagnostics;
    struct iive_latency_window _lumaPollLatency;
    double _lumaPollMaxMS;
    uint64_t _reportedSlowCount;
    struct iive_latency_window _drawLatency, _swapLatency, _contextWaitLatency;
    double _drawMaxMS, _swapMaxMS, _contextWaitMaxMS, _submitGapMaxMS, _lastSubmitTime, _lastSubmitGapMS;
    struct iive_submit_probe _mediaSubmitProbe;
    BOOL _edrSurfaceAvailable;
    BOOL _edrPresenterInitialized;
    atomic_bool _edrSurfaceEnabled;
    _Atomic(double) _edrHeadroom;
    _Atomic(double) _edrPeakNits;
    id<MTLDevice> _mtlDevice;
    id<MTLCommandQueue> _mtlQueue;
    id<MTLComputePipelineState> _edrPipeline;
    CAMetalLayer *_edrLayer;
    CAMetalLayer *_gpuNextLayer;
    atomic_bool _metalGPUNextActive;
    CGSize _lastGPUNextDrawableSize;
    double _lastGPUNextDisplayFPS;
    CADisplayLink *_vrrDisplayLink API_AVAILABLE(macos(14.0));
    double _preferredContentFPS;
    BOOL _contentPaused;
    double _activeVRRTargetFPS;
    dispatch_queue_t _edrPresentQueue;
    CVPixelBufferRef _edrBuffers[IIVE_EDR_SLOT_COUNT];
    GLuint _edrGLTextures[IIVE_EDR_SLOT_COUNT];
    GLuint _edrGLFBOs[IIVE_EDR_SLOT_COUNT];
    id<MTLTexture> _edrMTLTextures[IIVE_EDR_SLOT_COUNT];
    int _edrSlotWidth;
    int _edrSlotHeight;
    int _edrSlotIndex;

}
@end
static NSString *const kIIVEMetalLayerDidResizeNotification = @"IIVEMetalLayerDidResize";
static NSString *const kIIVEMetalLayerNeedsRedrawNotification = @"IIVEMetalLayerNeedsRedraw";
static NSString *const kIIVEMetalLayerDidChangeDisplayFPSNotification = @"IIVEMetalLayerDidChangeDisplayFPS";
static void *resolveGL(void *ctx,const char *name){return dlsym(RTLD_DEFAULT,name);}
static void update(void *ctx){dispatch_source_merge_data((__bridge dispatch_source_t)ctx,1);}
@implementation VideoView
- (nullable NSOpenGLContext *)glContext {
    return _glView.openGLContext;
}
- (BOOL)ensureOpenGLHostView {
    if (_glView && _glView.openGLContext) {
        if (!_edrPresenterInitialized) {
            _edrPresenterInitialized = YES;
            _edrSurfaceAvailable = [self setupMetalEDRPresenter];
            [self syncEDRLayerGeometry];
        }
        return YES;
    }
    // Standard nonlinear RGBA8 OpenGL drawable for SDR; native CAMetalLayer
    // (Extended Linear Display P3 RGBA16F via zero-copy IOSurface) handles HDR/EDR.
    NSOpenGLPixelFormatAttribute attrs[] = {
        NSOpenGLPFAOpenGLProfile, NSOpenGLProfileVersion3_2Core,
        NSOpenGLPFAAccelerated, NSOpenGLPFADoubleBuffer, 0
    };
    NSOpenGLPixelFormat *fmt = [[NSOpenGLPixelFormat alloc] initWithAttributes:attrs];
    if (!fmt) return NO;
    IIVEOpenGLHostView *host = [[IIVEOpenGLHostView alloc] initWithFrame:self.bounds pixelFormat:fmt];
    if (!host || !host.openGLContext) return NO;
    host.wantsBestResolutionOpenGLSurface = YES;
    host.wantsExtendedDynamicRangeOpenGLSurface = NO;
    host.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self addSubview:host positioned:NSWindowBelow relativeTo:nil];
    _glView = host;
    if (!_edrPresenterInitialized) {
        _edrPresenterInitialized = YES;
        _edrSurfaceAvailable = [self setupMetalEDRPresenter];
    }
    [self syncEDRLayerGeometry];
    return YES;
}
- (BOOL)setupMetalEDRPresenter {
    if (!_mtlDevice) _mtlDevice = MTLCreateSystemDefaultDevice();
    if (!_mtlDevice) return NO;
    _mtlQueue = [_mtlDevice newCommandQueue];
    if (!_mtlQueue) return NO;
    NSError *err = nil;
    id<MTLLibrary> lib = [_mtlDevice newLibraryWithSource:kIIVEVideoViewEDRShaderSource options:nil error:&err];
    id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"iivePresentEDR"] : nil;
    if (!fn) {
        NSLog(@"IIVE Metal EDR shader compile failed: %@", err);
        return NO;
    }
    _edrPipeline = [_mtlDevice newComputePipelineStateWithFunction:fn error:&err];
    if (!_edrPipeline) {
        NSLog(@"IIVE Metal EDR pipeline creation failed: %@", err);
        return NO;
    }
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = _mtlDevice;
    layer.pixelFormat = MTLPixelFormatRGBA16Float;
    layer.framebufferOnly = NO;
    layer.maximumDrawableCount = IIVE_EDR_SLOT_COUNT;
    layer.wantsExtendedDynamicRangeContent = YES;
    layer.opaque = YES;
    layer.hidden = YES;
    layer.zPosition = 1;
    layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
    if (!cs) cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB);
    if (cs) {
        layer.colorspace = cs;
        CGColorSpaceRelease(cs);
    }
    _edrLayer = layer;
    return YES;
}
- (void)syncEDRLayerGeometry {
    CGFloat scale = self.window.backingScaleFactor > 0 ? self.window.backingScaleFactor : (NSScreen.mainScreen.backingScaleFactor > 0 ? NSScreen.mainScreen.backingScaleFactor : 2.0);
    if (_edrLayer) {
        if (self.layer && _edrLayer.superlayer != self.layer) {
            [self.layer addSublayer:_edrLayer];
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _edrLayer.frame = self.bounds;
        _edrLayer.contentsScale = scale;
        [CATransaction commit];
    }
    if (_gpuNextLayer) {
        if (self.layer && _gpuNextLayer.superlayer != self.layer) {
            [self.layer addSublayer:_gpuNextLayer];
        }
        NSRect backing = [self convertRectToBacking:self.bounds];
        CGSize targetDrawable = CGSizeMake(MAX((CGFloat)1.0, floor(backing.size.width)),
                                           MAX((CGFloat)1.0, floor(backing.size.height)));
        BOOL sizeChanged = !CGSizeEqualToSize(_lastGPUNextDrawableSize, targetDrawable);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _gpuNextLayer.frame = self.bounds;
        _gpuNextLayer.contentsScale = scale;
        // Only set drawableSize before mpv's Vulkan swapchain owns the layer;
        // once active, context_metal_wid updates swapchain + drawableSize on the VO thread
        // between frames so nextDrawable() never mismatches VkRenderPass dimensions.
        if (sizeChanged && !atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
            _gpuNextLayer.drawableSize = targetDrawable;
        }
        if (sizeChanged) {
            _lastGPUNextDrawableSize = targetDrawable;
        }
        [CATransaction commit];
        if (sizeChanged && atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
            [NSNotificationCenter.defaultCenter postNotificationName:kIIVEMetalLayerDidResizeNotification
                                                              object:_gpuNextLayer
                                                            userInfo:@{@"w": @((int)targetDrawable.width),
                                                                       @"h": @((int)targetDrawable.height)}];
        }
        if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
            [self updateProMotionDisplayLink];
            if (_activeVRRTargetFPS <= 0.0) {
                NSScreen *screen = self.window.screen ?: NSScreen.mainScreen;
                double fps = 60.0;
                if (@available(macOS 12.0, *)) {
                    NSInteger maxFPS = screen.maximumFramesPerSecond;
                    if (maxFPS >= 24 && maxFPS <= 240) fps = (double)maxFPS;
                }
                if (fabs(fps - _lastGPUNextDisplayFPS) > 0.5) {
                    _lastGPUNextDisplayFPS = fps;
                    [NSNotificationCenter.defaultCenter postNotificationName:kIIVEMetalLayerDidChangeDisplayFPSNotification
                                                                      object:_gpuNextLayer
                                                                    userInfo:@{@"fps": @(fps)}];
                }
            }
        }
    }
}
- (instancetype)initWithFrame:(NSRect)frame {
    // Pure NSView host: default vo=gpu-next runs on a lightweight CAMetalLayer with
    // zero CGL context allocation. OpenGL + Metal EDR presenter are lazily created
    // only if startRenderer: is invoked for OpenGL compatibility / fallback mode.
    self = [super initWithFrame:frame];
    if (self) {
        atomic_store(&_edrSurfaceEnabled, false);
        atomic_store(&_edrHeadroom, 1.0);
        atomic_store(&_edrPeakNits, 203.0);
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        self.layerContentsPlacement = NSViewLayerContentsPlacementScaleAxesIndependently;
        _queue = dispatch_queue_create("org.iive.render", DISPATCH_QUEUE_SERIAL);
        _edrPresentQueue = dispatch_queue_create("org.iive.edr.present", DISPATCH_QUEUE_SERIAL);
        _timingLock = [NSLock new];
        atomic_store(&_presentationLuminance, NAN);
    }
    return self;
}
- (void)layout {
    [super layout];
    if (_glView) {
        _glView.frame = self.bounds;
    }
    [self syncEDRLayerGeometry];
    if (_glView && !atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        [self reshape];
    }
}
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    if (_glView && !atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        [self reshape];
    } else {
        [self updatePixelSize];
    }
}
- (BOOL)preservesContentDuringLiveResize {
    return YES;
}
- (BOOL)mouseDownCanMoveWindow {
    // Return NO so AppKit delivers mouseDown/mouseDragged/mouseUp to VideoView;
    // window dragging is initiated explicitly in mouseDragged: after a 3pt threshold.
    return NO;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}
- (BOOL)acceptsFirstResponder {
    return YES;
}
- (void)cancelPendingSingleClick {
    if(_pendingSingleClick) {
        dispatch_block_cancel(_pendingSingleClick);
        _pendingSingleClick=nil;
    }
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    return self.contextMenuProvider ? self.contextMenuProvider() : [super menuForEvent:event];
}
- (void)mouseDown:(NSEvent *)event {
    if (event.modifierFlags & NSEventModifierFlagControl) {
        NSMenu *menu = [self menuForEvent:event];
        if (menu) [NSMenu popUpContextMenu:menu withEvent:event forView:self];
        return;
    }
    if(self.window && self.window.firstResponder != self) {
        [self.window makeFirstResponder:self];
    }
    _mouseDownPoint=event.locationInWindow;
    _mouseDragged=NO;
    if(event.clickCount>=2) {
        [self cancelPendingSingleClick];
    }
}
- (void)mouseDragged:(NSEvent *)event {
    NSPoint cur=event.locationInWindow;
    if(hypot(cur.x-_mouseDownPoint.x,cur.y-_mouseDownPoint.y)>3.0) {
        _mouseDragged=YES;
        [self cancelPendingSingleClick];
        if(self.window && !(self.window.styleMask & NSWindowStyleMaskFullScreen)) {
            [self.window performWindowDragWithEvent:event];
        }
    }
}
- (void)mouseUp:(NSEvent *)event {
    if(_mouseDragged)return;
    if(event.clickCount>=2) {
        [self cancelPendingSingleClick];
        if(self.onDoubleClick)self.onDoubleClick();
    } else if(event.clickCount==1) {
        [self cancelPendingSingleClick];
        __weak VideoView *weakSelf=self;
        dispatch_block_t block=dispatch_block_create(0,^{
            VideoView *strongSelf=weakSelf;
            if(!strongSelf)return;
            strongSelf->_pendingSingleClick=nil;
            if(strongSelf.onSingleClick)strongSelf.onSingleClick();
        });
        _pendingSingleClick=block;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.20*NSEC_PER_SEC)),dispatch_get_main_queue(),block);
    }
}
- (void)scrollWheel:(NSEvent *)event {
    if(event.phase==NSEventPhaseBegan) {
        _scrollAxis=0;
    }
    double dx=event.scrollingDeltaX;
    double dy=event.scrollingDeltaY;
    if(_scrollAxis==0 && (fabs(dx)>0.08 || fabs(dy)>0.08)) {
        _scrollAxis=fabs(dx)>fabs(dy)*1.15?2:1;
    }
    if(_scrollAxis==2 && event.hasPreciseScrollingDeltas) {
        // Ignore momentum phase for horizontal seek so releasing fingers stops scrubbing immediately.
        if(event.momentumPhase==NSEventPhaseNone && fabs(dx)>0.15) {
            if(self.onScrollSeek)self.onScrollSeek(dx * 0.14);
        }
    } else if((_scrollAxis==1 || !event.hasPreciseScrollingDeltas) && fabs(dy)>fabs(dx) && fabs(dy)>0.05) {
        double scale=event.hasPreciseScrollingDeltas?0.18:1.5;
        if(self.onScrollVolume)self.onScrollVolume(dy*scale);
    } else {
        [super scrollWheel:event];
    }
    if(event.phase==NSEventPhaseEnded || event.phase==NSEventPhaseCancelled) {
        _scrollAxis=0;
    }
}
- (void)magnifyWithEvent:(NSEvent *)event {
    if(event.phase==NSEventPhaseBegan) {
        _accumulatedMagnification=0;
    }
    _accumulatedMagnification+=event.magnification;
    if(fabs(_accumulatedMagnification)>=0.22) {
        double delta=_accumulatedMagnification;
        _accumulatedMagnification=0;
        if(self.onMagnify)self.onMagnify(delta);
    }
    if(event.phase==NSEventPhaseEnded || event.phase==NSEventPhaseCancelled) {
        _accumulatedMagnification=0;
    }
}
- (BOOL)startRenderer:(mpv_handle *)mpv {
    if (![self ensureOpenGLHostView]) return NO;
    NSOpenGLContext *glCtx = self.glContext;
    if (!glCtx) return NO;
    [glCtx setView:_glView];[glCtx update];
    [glCtx makeCurrentContext];GLint interval=1;[glCtx setValues:&interval forParameter:NSOpenGLContextParameterSwapInterval];
    [NSOpenGLContext clearCurrentContext];
    __block int result;
    dispatch_sync(_queue,^{
        [glCtx makeCurrentContext];
        mpv_opengl_init_params gl={.get_proc_address=resolveGL};
        int advanced=1;
        mpv_render_param params[]={{MPV_RENDER_PARAM_API_TYPE,MPV_RENDER_API_TYPE_OPENGL},{MPV_RENDER_PARAM_OPENGL_INIT_PARAMS,&gl},{MPV_RENDER_PARAM_ADVANCED_CONTROL,&advanced},{0}};
        result=mpv_render_context_create(&self->_render,mpv,params);
        [NSOpenGLContext clearCurrentContext];
    });
    if(result<0)return NO;
    _updates=dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD,0,0,_queue);
    __weak VideoView *weakSelf=self;
    dispatch_source_set_event_handler(_updates,^{[weakSelf renderFrame];});
    dispatch_resume(_updates);
    mpv_render_context_set_update_callback(_render,update,(__bridge void *)_updates);
    [self reshape];return YES;
}
- (void)viewWillStartLiveResize {
    [super viewWillStartLiveResize];
    atomic_store(&_inLiveResize,true);
    atomic_store(&_swapIntervalUpdateNeeded,true);
    _lastLiveReshapeTime=0;
}
- (void)viewDidEndLiveResize {
    [super viewDidEndLiveResize];
    atomic_store(&_inLiveResize,false);
    atomic_store(&_swapIntervalUpdateNeeded,true);
    _lastLiveReshapeTime=0;
    [self reshape];
}
- (void)reshape {
    if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire) || !_glView) {
        [self updatePixelSize];
        return;
    }
    // Fullscreen animates geometry repeatedly. Defer expensive drawable updates
    // until the transition ends, instead of waiting on the GPU from AppKit.
    if(atomic_load(&_windowTransition)) {
        [self updatePixelSize];
        return;
    }
    CGLContextObj gl=self.glContext.CGLContextObj;
    if(atomic_load(&_inLiveResize)) {
        CFTimeInterval now=CACurrentMediaTime();
        // Throttle OpenGL drawable reallocation during live window dragging to ~30 Hz
        // and skip if _queue is actively rendering so the main thread never stalls on CGLLockContext.
        if(now - _lastLiveReshapeTime < 0.033 || atomic_load(&_renderingFrame)) {
            return;
        }
        _lastLiveReshapeTime=now;
        if(gl)CGLLockContext(gl);
        [_glView reshape];
        if(gl)CGLUnlockContext(gl);
        [self updatePixelSize];
        return;
    }
    if(gl)CGLLockContext(gl);
    [_glView reshape];
    if(gl)CGLUnlockContext(gl);
    [self updatePixelSize];
}
- (void)updatePixelSize {
    [self syncEDRLayerGeometry];
    NSRect size=[self convertRectToBacking:self.bounds];
    atomic_store(&_pixelWidth,MAX(1,(int)size.size.width));atomic_store(&_pixelHeight,MAX(1,(int)size.size.height));
    atomic_store(&_redraw,true);
    if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        if (_gpuNextLayer) {
            [NSNotificationCenter.defaultCenter postNotificationName:kIIVEMetalLayerNeedsRedrawNotification object:_gpuNextLayer];
        }
    } else if (_updates) {
        dispatch_source_merge_data(_updates,1);
    }
}
- (void)drawRect:(NSRect)rect {
    atomic_store(&_redraw,true);
    if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        if (_gpuNextLayer) {
            [NSNotificationCenter.defaultCenter postNotificationName:kIIVEMetalLayerNeedsRedrawNotification object:_gpuNextLayer];
        }
    } else if (_updates) {
        dispatch_source_merge_data(_updates,1);
    }
}
- (void)renderFrame {
    NSOpenGLContext *glCtx = self.glContext;
    if(!_render || !glCtx || atomic_load(&_windowTransition))return;
    // Lock-free epoch capture before rendering: avoids acquiring _timingLock twice per frame.
    uint64_t observedEpoch=atomic_load_explicit(&_armedMediaEpoch,memory_order_acquire);
    double renderBegan=observedEpoch?NSProcessInfo.processInfo.systemUptime:0;
    atomic_store(&_renderingFrame,true);
    struct iive_render_event event={0};
    double phaseStart=iive_profile_seconds();
    [glCtx makeCurrentContext];
    event.ms[IIVE_CURRENT]=(iive_profile_seconds()-phaseStart)*1000;
    CGLContextObj context=glCtx.CGLContextObj;
    double contextWaitStart=iive_profile_seconds();
    CGLLockContext(context);
    double contextWaitMS=(iive_profile_seconds()-contextWaitStart)*1000;
    if(atomic_exchange(&_swapIntervalUpdateNeeded,false)) {
        // Disable VSync blocking during live window resize so flushBuffer never stalls
        // the main thread's CGLLockContext in -[VideoView reshape].
        GLint interval=atomic_load(&_inLiveResize)?0:1;
        [glCtx setValues:&interval forParameter:NSOpenGLContextParameterSwapInterval];
    }
    event.ms[IIVE_CONTEXT_WAIT]=contextWaitMS;
    if(atomic_load_explicit(&_sampleLuminance,memory_order_relaxed)) {
        phaseStart=iive_profile_seconds();
        [self collectPresentationLuminance];
        event.ms[IIVE_LUMA_COLLECT]=(iive_profile_seconds()-phaseStart)*1000;
    }
    double drawMS=NAN,swapMS=NAN;
    phaseStart=iive_profile_seconds();
    uint64_t flags=mpv_render_context_update(_render);
    mpv_render_frame_info frameInfo={0};
    BOOL freshMediaFrame=NO;
    if(observedEpoch && (flags&MPV_RENDER_UPDATE_FRAME)) {
        mpv_render_param query={MPV_RENDER_PARAM_NEXT_FRAME_INFO,&frameInfo};
        freshMediaFrame=mpv_render_context_get_info(_render,query)>=0 &&
            (frameInfo.flags&MPV_RENDER_FRAME_INFO_PRESENT) &&
            !(frameInfo.flags&(MPV_RENDER_FRAME_INFO_REDRAW|MPV_RENDER_FRAME_INFO_REPEAT));
    }
    event.ms[IIVE_UPDATE]=(iive_profile_seconds()-phaseStart)*1000;
    int w=atomic_load(&_pixelWidth),h=atomic_load(&_pixelHeight);
    // Consume the explicit redraw request even when mpv also reports a frame.
    BOOL redraw=atomic_exchange(&_redraw,false);
    event.redraw=redraw;event.mpv_frame=(flags&MPV_RENDER_UPDATE_FRAME)!=0;
    id<MTLTexture> edrTextureToPresent = nil;
    int edrPresentW = 0, edrPresentH = 0;
    if((flags&MPV_RENDER_UPDATE_FRAME)||redraw) {
        BOOL useEDR = atomic_load_explicit(&_edrSurfaceEnabled, memory_order_acquire) && _edrSurfaceAvailable && _edrLayer != nil;
        if (useEDR && [self ensureEDRSlotsForWidth:w height:h context:context]) {
            int slot = _edrSlotIndex;
            _edrSlotIndex = (_edrSlotIndex + 1) % IIVE_EDR_SLOT_COUNT;
            mpv_opengl_fbo fbo={.fbo=(int)_edrGLFBOs[slot],.w=w,.h=h,.internal_format=GL_RGBA16F};
            // FLIP_Y=0 writes top-of-video to IOSurface row 0, matching Metal's top-left origin.
            int flip=0,blockForTargetTime=0;
            mpv_render_param params[]={
                {MPV_RENDER_PARAM_OPENGL_FBO,&fbo},
                {MPV_RENDER_PARAM_FLIP_Y,&flip},
                {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,&blockForTargetTime},
                {0}
            };
            double drawStart=iive_profile_seconds();
            if(mpv_render_context_render(_render,params)>=0){
                drawMS=(iive_profile_seconds()-drawStart)*1000;
                if(atomic_load_explicit(&_sampleLuminance,memory_order_relaxed)) {
                    phaseStart=iive_profile_seconds();
                    [self samplePresentationLuminanceFromFBO:_edrGLFBOs[slot]];
                    event.ms[IIVE_LUMA_ENQUEUE]=(iive_profile_seconds()-phaseStart)*1000;
                }
                double swapStart=iive_profile_seconds();
                GLsync fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
                glFlush();
                if (fence) {
                    // Non-blocking fast path first; fall back to bounded 4ms wait only if GL is still writing.
                    if (glClientWaitSync(fence, 0, 0) == GL_TIMEOUT_EXPIRED) {
                        glClientWaitSync(fence, GL_SYNC_FLUSH_COMMANDS_BIT, 4000000ULL);
                    }
                    glDeleteSync(fence);
                }
                edrTextureToPresent = _edrMTLTextures[slot];
                edrPresentW = w;
                edrPresentH = h;
                swapMS=(iive_profile_seconds()-swapStart)*1000;
                phaseStart=iive_profile_seconds();
                mpv_render_context_report_swap(_render);
                event.ms[IIVE_REPORT_SWAP]=(iive_profile_seconds()-phaseStart)*1000;
                event.serial=atomic_fetch_add(&_renders,1)+1;
            }
        } else {
            mpv_opengl_fbo fbo={.fbo=0,.w=w,.h=h};
            int flip=1,blockForTargetTime=0;
            mpv_render_param params[]={
                {MPV_RENDER_PARAM_OPENGL_FBO,&fbo},
                {MPV_RENDER_PARAM_FLIP_Y,&flip},
                {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,&blockForTargetTime},
                {0}
            };
            double drawStart=iive_profile_seconds();
            if(mpv_render_context_render(_render,params)>=0){
                drawMS=(iive_profile_seconds()-drawStart)*1000;
                if(atomic_load_explicit(&_sampleLuminance,memory_order_relaxed)) {
                    phaseStart=iive_profile_seconds();
                    [self samplePresentationLuminanceFromFBO:0];
                    event.ms[IIVE_LUMA_ENQUEUE]=(iive_profile_seconds()-phaseStart)*1000;
                }
                double swapStart=iive_profile_seconds();
                [glCtx flushBuffer];
                swapMS=(iive_profile_seconds()-swapStart)*1000;
                phaseStart=iive_profile_seconds();
                mpv_render_context_report_swap(_render);
                event.ms[IIVE_REPORT_SWAP]=(iive_profile_seconds()-phaseStart)*1000;
                event.serial=atomic_fetch_add(&_renders,1)+1;
            }
        }
    }
    CGLUnlockContext(context);[NSOpenGLContext clearCurrentContext];
    atomic_store(&_renderingFrame,false);
    if (edrTextureToPresent && _edrPresentQueue) {
        __weak VideoView *weakSelf = self;
        dispatch_async(_edrPresentQueue, ^{
            [weakSelf presentMetalEDRTexture:edrTextureToPresent width:edrPresentW height:edrPresentH];
        });
    }
    if(isfinite(drawMS)) {
        double submitted=iive_profile_seconds();
        // Match the player snapshot clock, independently of duration timing.
        event.time_s=NSProcessInfo.processInfo.systemUptime;
        [_timingLock lock];
        if(observedEpoch) {
            iive_submit_probe_finish(&_mediaSubmitProbe,observedEpoch,renderBegan,event.time_s,freshMediaFrame);
            if(_mediaSubmitProbe.first!=0)atomic_store_explicit(&_armedMediaEpoch,0,memory_order_release);
        }
        iive_latency_add(&_drawLatency,drawMS);iive_latency_add(&_swapLatency,swapMS);
        iive_latency_add(&_contextWaitLatency,contextWaitMS);
        _drawMaxMS=fmax(_drawMaxMS,drawMS);_swapMaxMS=fmax(_swapMaxMS,swapMS);
        _contextWaitMaxMS=fmax(_contextWaitMaxMS,contextWaitMS);
        _lastSubmitGapMS=_lastSubmitTime>0?(submitted-_lastSubmitTime)*1000:0;
        _submitGapMaxMS=fmax(_submitGapMaxMS,_lastSubmitGapMS);_lastSubmitTime=submitted;
        event.gap_ms=_lastSubmitGapMS;
        event.ms[IIVE_DRAW]=drawMS;event.ms[IIVE_SWAP]=swapMS;
        iive_render_record(&_renderDiagnostics,event);
        [_timingLock unlock];
        if(iive_profile_enabled())fprintf(stderr,"IIVE_PROFILE {\"stage\":\"render\",\"event\":\"submit\",\"time_s\":%.9f,\"draw_ms\":%.6f,\"swap_ms\":%.6f}\n",iive_profile_seconds(),drawMS,swapMS);
    }
}
- (NSSize)pixelSize { return NSMakeSize(atomic_load(&_pixelWidth),atomic_load(&_pixelHeight)); }
- (void)beginMediaRenderObservation:(uint64_t)epoch {
    [_timingLock lock];
    _mediaSubmitProbe=(struct iive_submit_probe){.epoch=epoch,.armed=NSProcessInfo.processInfo.systemUptime};
    atomic_store_explicit(&_armedMediaEpoch,epoch,memory_order_release);
    [_timingLock unlock];
}
- (NSDictionary *)mediaRenderObservation {
    [_timingLock lock];
    uint64_t epoch=_mediaSubmitProbe.epoch;
    double armed=_mediaSubmitProbe.armed,submitted=_mediaSubmitProbe.first;
    [_timingLock unlock];
    return @{@"epoch":@(epoch),@"armed_at_s":@(armed),@"fresh_submit_s":submitted>0?@(submitted):NSNull.null};
}
- (uint64_t)renderCount{return atomic_load(&_renders);}
- (void)resetRenderTiming {
    [_timingLock lock];
    iive_latency_reset(&_drawLatency);
    iive_latency_reset(&_swapLatency);
    iive_latency_reset(&_contextWaitLatency);
    memset(&_renderDiagnostics,0,sizeof(_renderDiagnostics));_reportedSlowCount=0;
    iive_latency_reset(&_lumaPollLatency);_lumaPollMaxMS=0;
    _drawMaxMS=_swapMaxMS=_contextWaitMaxMS=_submitGapMaxMS=_lastSubmitTime=_lastSubmitGapMS=0;
    [_timingLock unlock];
}
- (NSDictionary *)renderTiming {
    // Copy bounded plain data and consume the event cursor under the lock.
    // Sorting and Foundation allocations must never hold up the render queue.
    [_timingLock lock];
    struct iive_render_diagnostics diagnostics=_renderDiagnostics;
    struct iive_latency_window drawLatency=_drawLatency,swapLatency=_swapLatency;
    struct iive_latency_window contextWaitLatency=_contextWaitLatency,lumaPollLatency=_lumaPollLatency;
    double drawMaxMS=_drawMaxMS,swapMaxMS=_swapMaxMS,contextWaitMaxMS=_contextWaitMaxMS;
    double submitGapMaxMS=_submitGapMaxMS,lastSubmitGapMS=_lastSubmitGapMS,lumaPollMaxMS=_lumaPollMaxMS;
    uint64_t unread=diagnostics.slow_count-_reportedSlowCount;
    _reportedSlowCount=diagnostics.slow_count;
    [_timingLock unlock];

    NSMutableDictionary *result=[NSMutableDictionary dictionaryWithDictionary:@{@"samples":@(drawLatency.count)}];
    double p50,p95;
    if(iive_latency_read(&drawLatency,&p50,&p95)){result[@"draw_p50_ms"]=@(p50);result[@"draw_p95_ms"]=@(p95);}
    if(iive_latency_read(&swapLatency,&p50,&p95)){result[@"swap_p50_ms"]=@(p50);result[@"swap_p95_ms"]=@(p95);}
    if(iive_latency_read(&contextWaitLatency,&p50,&p95))result[@"context_wait_p95_ms"]=@(p95);
    if(drawLatency.count) {
        result[@"draw_max_ms"]=@(drawMaxMS);result[@"swap_max_ms"]=@(swapMaxMS);
        result[@"context_wait_max_ms"]=@(contextWaitMaxMS);
        // Submission intervals include intentional pause/seek/occlusion gaps.
        // They are evidence for correlation, not an independent dropped-frame counter.
        result[@"submit_gap_max_ms"]=@(submitGapMaxMS);result[@"last_submit_gap_ms"]=@(lastSubmitGapMS);
    }
    static NSString *const names[]={@"make_current",@"context_wait",@"update",@"draw",
        @"luma_collect",@"luma_enqueue",@"swap",@"report_swap"};
    for(int i=0;i<IIVE_RENDER_PHASES;i++) {
        if(iive_latency_read(&diagnostics.phases[i],&p50,&p95)) {
            result[[names[i] stringByAppendingString:@"_p95_ms"]]=@(p95);
            result[[names[i] stringByAppendingString:@"_max_ms"]]=@(diagnostics.maxima[i]);
        }
    }
    if(iive_latency_read(&lumaPollLatency,&p50,&p95)) {
        result[@"luma_poll_p95_ms"]=@(p95);result[@"luma_poll_max_ms"]=@(lumaPollMaxMS);
    }
    // The single session snapshot consumer forwards these to UI/recording.
    // Emit each event once rather than repeating the full ring at 4 Hz.
    unsigned count=(unsigned)MIN(unread,diagnostics.count);
    NSMutableArray *events=[NSMutableArray arrayWithCapacity:count];
    for(unsigned n=0;n<count;n++) {
        unsigned index=(diagnostics.next+IIVE_SLOW_FRAMES-count+n)%IIVE_SLOW_FRAMES;
        struct iive_render_event e=diagnostics.slow[index];
        NSMutableDictionary *item=[@{@"time_s":@(e.time_s),@"frame_serial":@(e.serial),
            @"submit_gap_ms":@(e.gap_ms),@"explicit_redraw":@(e.redraw),@"mpv_frame":@(e.mpv_frame)} mutableCopy];
        for(int i=0;i<IIVE_RENDER_PHASES;i++)if(isfinite(e.ms[i]))
            item[[names[i] stringByAppendingString:@"_ms"]]=@(e.ms[i]);
        [events addObject:item];
    }
    result[@"slow_frame_count"]=@(diagnostics.slow_count);
    result[@"slow_frames"]=events;
    result[@"slow_frames_overwritten"]=@(unread-count);
    result[@"slow_event_clock"]=@"system-uptime";
    return result;
}
- (void)setLuminanceSamplingEnabled:(BOOL)enabled {
    if(atomic_exchange(&_sampleLuminance,enabled)==enabled)return;
    if(!enabled)atomic_store(&_presentationLuminance,NAN);
    atomic_store(&_redraw,true);if(_updates)dispatch_source_merge_data(_updates,1);
}
- (double)presentationLuminance { return atomic_load(&_sampleLuminance)?atomic_load(&_presentationLuminance):NAN; }
// Render-queue only. Readback uses one tiny PBO and a zero-timeout fence probe;
// never wait for the GPU and never decode another video just to theme the UI.
- (void)collectPresentationLuminance {
    if(!atomic_load(&_sampleLuminance) || _lumaUnavailable || atomic_load(&_inLiveResize))return;
    if(_lumaFence) {
        GLenum status=glClientWaitSync(_lumaFence,0,0);
        if(status==GL_TIMEOUT_EXPIRED)return;
        glDeleteSync(_lumaFence);_lumaFence=NULL;
        if(status==GL_WAIT_FAILED){_lumaUnavailable=YES;return;}
        GLint pack=0;glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING,&pack);
        glBindBuffer(GL_PIXEL_PACK_BUFFER,_lumaPBO);
        const uint8_t *pixels=glMapBufferRange(GL_PIXEL_PACK_BUFFER,0,16*9*4,GL_MAP_READ_BIT);
        if(pixels) {
            double total=0;
            for(int i=0;i<16*9;i++)total+=0.2126*pixels[i*4]+0.7152*pixels[i*4+1]+0.0722*pixels[i*4+2];
            if(glUnmapBuffer(GL_PIXEL_PACK_BUFFER))atomic_store(&_presentationLuminance,total/(16*9*255));
        }
        glBindBuffer(GL_PIXEL_PACK_BUFFER,pack);
    }
}
// This timer only collects a pending PBO. It must not run mpv update/render or
// cause an extra presentation. Normal frames also collect completed readbacks.
- (void)pollPresentationLuminance {
    NSOpenGLContext *glCtx = self.glContext;
    if(!_render || !glCtx || !_lumaFence || !atomic_load(&_sampleLuminance) ||
       atomic_load(&_windowTransition) || atomic_load(&_inLiveResize))return;
    double start=iive_profile_seconds();
    atomic_store(&_renderingFrame,true);
    [glCtx makeCurrentContext];
    CGLContextObj context=glCtx.CGLContextObj;
    CGLLockContext(context);
    [self collectPresentationLuminance];
    CGLUnlockContext(context);[NSOpenGLContext clearCurrentContext];
    atomic_store(&_renderingFrame,false);
    double ms=(iive_profile_seconds()-start)*1000;
    [_timingLock lock];
    iive_latency_add(&_lumaPollLatency,ms);_lumaPollMaxMS=fmax(_lumaPollMaxMS,ms);
    [_timingLock unlock];
}
- (void)samplePresentationLuminanceFromFBO:(GLuint)sourceFBO {
    if(!atomic_load(&_sampleLuminance) || _lumaUnavailable || atomic_load(&_inLiveResize) || _lumaFence)return;
    double now=CACurrentMediaTime();
    if(now-_lastLumaRead<2)return;
    _lastLumaRead=now;
    GLint pack=0;glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING,&pack);
    GLint readFBO=0,drawFBO=0,readBuffer=0,renderbuffer=0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING,&readFBO);glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING,&drawFBO);
    glGetIntegerv(GL_READ_BUFFER,&readBuffer);glGetIntegerv(GL_RENDERBUFFER_BINDING,&renderbuffer);
    if(!_lumaFBO) {
        glGenFramebuffers(1,&_lumaFBO);glGenRenderbuffers(1,&_lumaColor);glGenBuffers(1,&_lumaPBO);
        glBindRenderbuffer(GL_RENDERBUFFER,_lumaColor);glRenderbufferStorage(GL_RENDERBUFFER,GL_RGBA8,16,9);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER,_lumaFBO);
        glFramebufferRenderbuffer(GL_DRAW_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_RENDERBUFFER,_lumaColor);
        _lumaUnavailable=glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE;
        glBindBuffer(GL_PIXEL_PACK_BUFFER,_lumaPBO);glBufferData(GL_PIXEL_PACK_BUFFER,16*9*4,NULL,GL_STREAM_READ);
    }
    if(!_lumaUnavailable) {
        GLboolean scissor=glIsEnabled(GL_SCISSOR_TEST),srgb=glIsEnabled(GL_FRAMEBUFFER_SRGB);
        glDisable(GL_SCISSOR_TEST);glDisable(GL_FRAMEBUFFER_SRGB);
        glBindFramebuffer(GL_READ_FRAMEBUFFER,sourceFBO);
        glReadBuffer(sourceFBO ? GL_COLOR_ATTACHMENT0 : GL_BACK);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER,_lumaFBO);
        glBlitFramebuffer(0,0,atomic_load(&_pixelWidth),atomic_load(&_pixelHeight),0,0,16,9,GL_COLOR_BUFFER_BIT,GL_LINEAR);
        glBindFramebuffer(GL_READ_FRAMEBUFFER,_lumaFBO);glReadBuffer(GL_COLOR_ATTACHMENT0);
        glBindBuffer(GL_PIXEL_PACK_BUFFER,_lumaPBO);
        GLenum keys[]={GL_PACK_ALIGNMENT,GL_PACK_ROW_LENGTH,GL_PACK_SKIP_ROWS,GL_PACK_SKIP_PIXELS};
        GLint values[4];
        for(int i=0;i<4;i++){glGetIntegerv(keys[i],&values[i]);glPixelStorei(keys[i],i==0?1:0);}
        glReadPixels(0,0,16,9,GL_RGBA,GL_UNSIGNED_BYTE,0);
        for(int i=0;i<4;i++)glPixelStorei(keys[i],values[i]);
        _lumaFence=glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE,0);
        if(!_lumaFence)_lumaUnavailable=YES;
        else {
            // A paused video may produce no next frame. Collect once later without
            // requesting another mpv render or blocking the main thread.
            __weak VideoView *weakSelf=self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,100*NSEC_PER_MSEC),_queue,^{[weakSelf pollPresentationLuminance];});
        }
        if(scissor)glEnable(GL_SCISSOR_TEST);
        if(srgb)glEnable(GL_FRAMEBUFFER_SRGB);
    }
    glBindBuffer(GL_PIXEL_PACK_BUFFER,pack);glBindRenderbuffer(GL_RENDERBUFFER,renderbuffer);
    glBindFramebuffer(GL_READ_FRAMEBUFFER,readFBO);glReadBuffer(readBuffer);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER,drawFBO);
}
- (void)destroyLuminanceSampler {
    if(_lumaFence)glDeleteSync(_lumaFence);
    if(_lumaPBO)glDeleteBuffers(1,&_lumaPBO);
    if(_lumaFBO)glDeleteFramebuffers(1,&_lumaFBO);
    if(_lumaColor)glDeleteRenderbuffers(1,&_lumaColor);
    _lumaFence=NULL;_lumaPBO=_lumaFBO=_lumaColor=0;_lumaUnavailable=NO;_lastLumaRead=0;
    atomic_store(&_presentationLuminance,NAN);
}
- (void)prepareForWindowTransition:(void (^)(void))completion {
    // Finish the current GL frame off the main thread. During the subsequent
    // AppKit resize, reshape can acquire the context without competing draws.
    atomic_store(&_windowTransition,true);
    if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        dispatch_async(dispatch_get_main_queue(), completion);
        return;
    }
    dispatch_async(_queue,^{dispatch_async(dispatch_get_main_queue(),completion);});
}
- (void)finishWindowTransition {
    if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        atomic_store(&_windowTransition, false);
        [self updatePixelSize];
        if (_gpuNextLayer) {
            int w = atomic_load(&_pixelWidth);
            int h = atomic_load(&_pixelHeight);
            [NSNotificationCenter.defaultCenter postNotificationName:kIIVEMetalLayerDidResizeNotification
                                                              object:_gpuNextLayer
                                                            userInfo:@{@"w": @(w), @"h": @(h)}];
            [NSNotificationCenter.defaultCenter postNotificationName:kIIVEMetalLayerNeedsRedrawNotification object:_gpuNextLayer];
        }
        return;
    }
    // The same context now targets another NSWindow's drawable. Preserve all
    // mpv GPU resources, but explicitly refresh the surface before drawing.
    NSOpenGLContext *glCtx = self.glContext;
    if (_glView && glCtx) {
        CGLContextObj gl = glCtx.CGLContextObj;
        if (gl) CGLLockContext(gl);
        [glCtx setView:_glView];
        [glCtx update];
        [_glView reshape];
        if (gl) CGLUnlockContext(gl);
    }
    [self updatePixelSize];
    atomic_store(&_windowTransition,false);
    atomic_store(&_redraw,true);
    if(_updates)dispatch_source_merge_data(_updates,1);
}
- (void)destroyEDRSlotsGL {
    if (_edrPresentQueue) {
        dispatch_sync(_edrPresentQueue, ^{});
    }
    for (int i = 0; i < IIVE_EDR_SLOT_COUNT; i++) {
        if (_edrGLFBOs[i]) { glDeleteFramebuffers(1, &_edrGLFBOs[i]); _edrGLFBOs[i] = 0; }
        if (_edrGLTextures[i]) { glDeleteTextures(1, &_edrGLTextures[i]); _edrGLTextures[i] = 0; }
        _edrMTLTextures[i] = nil;
        if (_edrBuffers[i]) { CVPixelBufferRelease(_edrBuffers[i]); _edrBuffers[i] = NULL; }
    }
    _edrSlotWidth = 0;
    _edrSlotHeight = 0;
    _edrSlotIndex = 0;
}
- (BOOL)ensureEDRSlotsForWidth:(int)w height:(int)h context:(CGLContextObj)context {
    if (w <= 0 || h <= 0 || !_mtlDevice || !context) return NO;
    if (_edrSlotWidth == w && _edrSlotHeight == h && _edrGLFBOs[0] && _edrMTLTextures[0]) return YES;
    [self destroyEDRSlotsGL];
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferOpenGLCompatibilityKey: @YES,
    };
    GLint prevDrawFBO = 0, prevTex = 0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &prevDrawFBO);
    glGetIntegerv(GL_TEXTURE_BINDING_RECTANGLE, &prevTex);
    for (int i = 0; i < IIVE_EDR_SLOT_COUNT; i++) {
        CVPixelBufferRef pb = NULL;
        if (CVPixelBufferCreate(kCFAllocatorDefault, (size_t)w, (size_t)h, kCVPixelFormatType_64RGBAHalf, (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess || !pb) {
            glBindTexture(GL_TEXTURE_RECTANGLE, (GLuint)prevTex);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prevDrawFBO);
            [self destroyEDRSlotsGL];
            return NO;
        }
        IOSurfaceRef surface = CVPixelBufferGetIOSurface(pb);
        if (!surface) {
            CVPixelBufferRelease(pb);
            glBindTexture(GL_TEXTURE_RECTANGLE, (GLuint)prevTex);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prevDrawFBO);
            [self destroyEDRSlotsGL];
            return NO;
        }
        GLuint tex = 0, fbo = 0;
        glGenTextures(1, &tex);
        glBindTexture(GL_TEXTURE_RECTANGLE, tex);
        glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        CGLError cglErr = CGLTexImageIOSurface2D(context, GL_TEXTURE_RECTANGLE, GL_RGBA16F, w, h, GL_RGBA, GL_HALF_FLOAT, surface, 0);
        if (cglErr != kCGLNoError) {
            glDeleteTextures(1, &tex);
            CVPixelBufferRelease(pb);
            glBindTexture(GL_TEXTURE_RECTANGLE, (GLuint)prevTex);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prevDrawFBO);
            [self destroyEDRSlotsGL];
            return NO;
        }
        glGenFramebuffers(1, &fbo);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, fbo);
        glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, tex, 0);
        if (glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
            glDeleteFramebuffers(1, &fbo);
            glDeleteTextures(1, &tex);
            CVPixelBufferRelease(pb);
            glBindTexture(GL_TEXTURE_RECTANGLE, (GLuint)prevTex);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prevDrawFBO);
            [self destroyEDRSlotsGL];
            return NO;
        }
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:(NSUInteger)w height:(NSUInteger)h mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        desc.storageMode = MTLStorageModeShared;
        id<MTLTexture> mtlTex = [_mtlDevice newTextureWithDescriptor:desc iosurface:surface plane:0];
        if (!mtlTex) {
            glDeleteFramebuffers(1, &fbo);
            glDeleteTextures(1, &tex);
            CVPixelBufferRelease(pb);
            glBindTexture(GL_TEXTURE_RECTANGLE, (GLuint)prevTex);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prevDrawFBO);
            [self destroyEDRSlotsGL];
            return NO;
        }
        CGColorSpaceRef edrCS = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
        if (!edrCS) edrCS = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB);
        if (edrCS) {
            CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, edrCS, kCVAttachmentMode_ShouldPropagate);
            CGColorSpaceRelease(edrCS);
        }
        _edrBuffers[i] = pb;
        _edrGLTextures[i] = tex;
        _edrGLFBOs[i] = fbo;
        _edrMTLTextures[i] = mtlTex;
    }
    glBindTexture(GL_TEXTURE_RECTANGLE, (GLuint)prevTex);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prevDrawFBO);
    _edrSlotWidth = w;
    _edrSlotHeight = h;
    return YES;
}

- (BOOL)isMetalGPUNextActive {
    return atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire) ? YES : NO;
}
- (nullable id)prepareMetalGPUNextLayer {
    id<MTLDevice> dev = _mtlDevice ?: MTLCreateSystemDefaultDevice();
    if (!dev) return nil;
    if (!_gpuNextLayer) {
        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = dev;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.maximumDrawableCount = 3;
        layer.opaque = YES;
        layer.zPosition = 2;
        layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
        _gpuNextLayer = layer;
    }
    _lastGPUNextDrawableSize = CGSizeZero;
    atomic_store_explicit(&_metalGPUNextActive, true, memory_order_release);
    if (_edrLayer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _edrLayer.hidden = YES;
        _gpuNextLayer.hidden = NO;
        [CATransaction commit];
    } else {
        _gpuNextLayer.hidden = NO;
    }
    [self syncEDRLayerGeometry];
    NSRect size = [self convertRectToBacking:self.bounds];
    atomic_store(&_pixelWidth, MAX(1, (int)size.size.width));
    atomic_store(&_pixelHeight, MAX(1, (int)size.size.height));
    return _gpuNextLayer;
}
- (void)vrrDisplayLinkTick:(id)sender {
    (void)sender;
    // Lightweight ProMotion VRR cadence anchor; MoltenVK owns _gpuNextLayer drawables.
}
- (void)stopProMotionDisplayLink {
    if (@available(macOS 14.0, *)) {
        if (_vrrDisplayLink) {
            [_vrrDisplayLink invalidate];
            _vrrDisplayLink = nil;
        }
    }
    _activeVRRTargetFPS = 0.0;
}
static double iiveSelectVRRRefreshRate(double contentFPS, double screenMaxFPS) {
    if (contentFPS <= 24.5) return fmin(screenMaxFPS, 48.0);
    if (contentFPS <= 25.5) return fmin(screenMaxFPS, 50.0);
    if (contentFPS <= 30.5) return fmin(screenMaxFPS, 60.0);
    if (contentFPS <= 48.5) return fmin(screenMaxFPS, 48.0);
    if (contentFPS <= 50.5) return fmin(screenMaxFPS, 50.0);
    if (contentFPS <= 60.5) return fmin(screenMaxFPS, 60.0);
    return fmin(screenMaxFPS, fmax(48.0, round(contentFPS)));
}
- (void)updateProMotionDisplayLink {
    if (![NSThread isMainThread]) {
        __weak VideoView *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf updateProMotionDisplayLink]; });
        return;
    }
    if (!atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire) ||
        _contentPaused || !isfinite(_preferredContentFPS) || _preferredContentFPS < 10.0 || !self.window) {
        [self stopProMotionDisplayLink];
        return;
    }
    if (@available(macOS 14.0, *)) {
        NSScreen *screen = self.window.screen ?: NSScreen.mainScreen;
        double maxFPS = (double)screen.maximumFramesPerSecond;
        if (maxFPS <= 65.0) {
            [self stopProMotionDisplayLink];
            return;
        }
        double target = iiveSelectVRRRefreshRate(_preferredContentFPS, maxFPS);
        if (_vrrDisplayLink && fabs(target - _activeVRRTargetFPS) < 0.5) {
            return;
        }
        if (!_vrrDisplayLink) {
            _vrrDisplayLink = [self displayLinkWithTarget:self selector:@selector(vrrDisplayLinkTick:)];
            [_vrrDisplayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        }
        float minRate = (float)fmax(24.0, target - 1.0);
        float maxRate = (float)fmin(maxFPS, target + 1.0);
        _vrrDisplayLink.preferredFrameRateRange = CAFrameRateRangeMake(minRate, maxRate, (float)target);
        _activeVRRTargetFPS = target;
        if (_gpuNextLayer && fabs(target - _lastGPUNextDisplayFPS) > 0.5) {
            _lastGPUNextDisplayFPS = target;
            [NSNotificationCenter.defaultCenter postNotificationName:kIIVEMetalLayerDidChangeDisplayFPSNotification
                                                              object:_gpuNextLayer
                                                            userInfo:@{@"fps": @(target)}];
        }
    }
}
- (void)setPreferredContentFPS:(double)fps paused:(BOOL)paused {
    double safeFPS = (isfinite(fps) && fps >= 10.0 && fps <= 240.0) ? fps : 0.0;
    if (fabs(safeFPS - _preferredContentFPS) < 0.25 && paused == _contentPaused) {
        return;
    }
    _preferredContentFPS = safeFPS;
    _contentPaused = paused;
    [self updateProMotionDisplayLink];
}
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self updateProMotionDisplayLink];
}
- (void)cancelMetalGPUNextLayer {
    atomic_store_explicit(&_metalGPUNextActive, false, memory_order_release);
    [self stopProMotionDisplayLink];
    if (_gpuNextLayer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _gpuNextLayer.hidden = YES;
        [_gpuNextLayer removeFromSuperlayer];
        [CATransaction commit];
        _gpuNextLayer = nil;
        _lastGPUNextDrawableSize = CGSizeZero;
    }
}
- (void)requestImmediateRedraw {
    atomic_store(&_redraw, true);
    if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        if (_gpuNextLayer) {
            [NSNotificationCenter.defaultCenter postNotificationName:kIIVEMetalLayerNeedsRedrawNotification object:_gpuNextLayer];
        }
    } else if (_updates) {
        dispatch_source_merge_data(_updates, 1);
    }
}
- (void)presentMetalEDRTexture:(id<MTLTexture>)src width:(int)w height:(int)h { @autoreleasepool {
    if (!src || !_edrLayer || !_mtlQueue || !_edrPipeline || !atomic_load_explicit(&_edrSurfaceEnabled, memory_order_acquire)) return;
    CGSize targetSize = CGSizeMake((CGFloat)w, (CGFloat)h);
    if (!CGSizeEqualToSize(_edrLayer.drawableSize, targetSize)) {
        _edrLayer.drawableSize = targetSize;
    }
    id<CAMetalDrawable> drawable = [_edrLayer nextDrawable];
    if (!drawable) return;
    id<MTLCommandBuffer> cmd = [_mtlQueue commandBuffer];
    if (!cmd) return;
    id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
    if (!enc) return;
    double headroom = fmax(1.0, atomic_load_explicit(&_edrHeadroom, memory_order_relaxed));
    // mpv vo_gpu with target-trc=linear & target-peak > 203 satisfies pl_color_space_is_hdr(dst),
    // so dst_range = pl_color_transfer_nominal_peak(PL_COLOR_TRC_LINEAR) = 1.0:
    // the RGBA16F FBO already carries exact Extended Linear light (1.0 = 203 nits SDR white,
    // headroom = peakNits HDR specular). Keep exposureScale = 1.0f so we never double-scale.
    float exposureScale = 1.0f;
    float maxHeadroom = (float)headroom;
    float kneeStart = maxHeadroom > 1.05f ? fmaxf(1.0f, maxHeadroom * 0.90f) : 1.0f;
    IIVEVideoViewEDRUniforms u = { .maxHeadroom = maxHeadroom, .kneeStart = kneeStart, .exposureScale = exposureScale, .flipY = 0 };
    [enc setComputePipelineState:_edrPipeline];
    [enc setTexture:src atIndex:0];
    [enc setTexture:drawable.texture atIndex:1];
    [enc setBytes:&u length:sizeof(u) atIndex:0];
    NSUInteger tw = _edrPipeline.threadExecutionWidth;
    NSUInteger th = MAX((NSUInteger)1, _edrPipeline.maxTotalThreadsPerThreadgroup / MAX(tw, (NSUInteger)1));
    [enc dispatchThreads:MTLSizeMake(drawable.texture.width, drawable.texture.height, 1)
   threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    [enc endEncoding];
    [cmd presentDrawable:drawable];
    [cmd commit];
}}
- (BOOL)supportsExtendedDynamicRangeSurface {
    if (_edrPresenterInitialized) return _edrSurfaceAvailable;
    return (_mtlDevice ?: MTLCreateSystemDefaultDevice()) != nil;
}
- (void)setEDRHeadroom:(double)headroom targetPeakNits:(double)peakNits {
    double safeHeadroom = (isfinite(headroom) && headroom >= 1.0) ? headroom : 1.0;
    double safePeak = (isfinite(peakNits) && peakNits >= 203.0) ? peakNits : 203.0;
    atomic_store_explicit(&_edrHeadroom, safeHeadroom, memory_order_relaxed);
    atomic_store_explicit(&_edrPeakNits, safePeak, memory_order_relaxed);
    if (atomic_load_explicit(&_edrSurfaceEnabled, memory_order_relaxed)) {
        atomic_store(&_redraw, true);
        if (_updates) dispatch_source_merge_data(_updates, 1);
    }
}
- (void)setExtendedDynamicRangeEnabled:(BOOL)enabled {
    if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        atomic_store_explicit(&_edrSurfaceEnabled, false, memory_order_release);
        if (_edrLayer) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            _edrLayer.hidden = YES;
            [CATransaction commit];
        }
        return;
    }
    if (enabled && !_edrPresenterInitialized) {
        _edrPresenterInitialized = YES;
        _edrSurfaceAvailable = [self setupMetalEDRPresenter];
    }
    BOOL next = (enabled && _edrSurfaceAvailable);
    BOOL prev = atomic_exchange_explicit(&_edrSurfaceEnabled, next ? true : false, memory_order_acq_rel);
    [self syncEDRLayerGeometry];
    if (_edrLayer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _edrLayer.hidden = !next;
        [CATransaction commit];
    }
    if (prev == next) return;
    atomic_store(&_redraw, true);
    if (_updates) dispatch_source_merge_data(_updates, 1);
}
- (void)setICCProfileData:(NSData *)data completion:(void (^)(BOOL))completion {
    if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(YES); });
        return;
    }
    NSData *profile=[data copy];
    dispatch_async(_queue, ^{
        BOOL accepted=NO;
        NSOpenGLContext *glCtx = self.glContext;
        if(self->_render && glCtx) {
            [glCtx makeCurrentContext];
            CGLContextObj gl=glCtx.CGLContextObj;CGLLockContext(gl);
            mpv_byte_array bytes={.data=(void *)profile.bytes,.size=profile.length};
            mpv_render_param parameter={MPV_RENDER_PARAM_ICC_PROFILE,&bytes};
            accepted=mpv_render_context_set_parameter(self->_render,parameter)>=0;
            CGLUnlockContext(gl);[NSOpenGLContext clearCurrentContext];
            atomic_store(&self->_redraw,true);
            if(self->_updates)dispatch_source_merge_data(self->_updates,1);
        }
        dispatch_async(dispatch_get_main_queue(), ^{completion(accepted);});
    });
}
- (void)stopRenderer {
    [self cancelPendingSingleClick];
    if (atomic_load_explicit(&_metalGPUNextActive, memory_order_acquire)) {
        [self cancelMetalGPUNextLayer];
        return;
    }
    if(!_render)return;
    mpv_render_context_set_update_callback(_render,NULL,NULL);
    dispatch_source_cancel(_updates);
    NSOpenGLContext *glCtx = self.glContext;
    dispatch_sync(_queue,^{
        if (glCtx) [glCtx makeCurrentContext];
        [self destroyEDRSlotsGL];
        [self destroyLuminanceSampler];
        mpv_render_context_free(self->_render);self->_render=NULL;
        if (glCtx) [NSOpenGLContext clearCurrentContext];
    });
    _updates=nil;
    if (_glView) {
        IIVEOpenGLHostView *host = _glView;
        _glView = nil;
        if ([NSThread isMainThread]) {
            [host removeFromSuperview];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{ [host removeFromSuperview]; });
        }
    }
}
- (void)dealloc {
    [self cancelPendingSingleClick];
    [self stopProMotionDisplayLink];
}
@end

// MARK: - Native macOS System Picture-in-Picture (PIP.framework dynamic bridge)

@protocol IIVEPIPMutablePlaybackState <NSObject>
@property (nonatomic) NSTimeInterval contentDuration;
@property (nonatomic) NSInteger contentType;
- (void)setPlaybackRate:(double)playbackRate elapsedTime:(NSTimeInterval)elapsedTime timeControlStatus:(NSInteger)timeControlStatus;
@end

@protocol IIVEPIPViewController <NSObject>
@property (nonatomic, copy, nullable) NSString *title;
@property (nonatomic, weak, nullable) id delegate;
@property (nonatomic, weak, nullable) NSWindow *replacementWindow;
@property (nonatomic) NSRect replacementRect;
@property (nonatomic) bool playing;
@property (nonatomic) NSSize aspectRatio;
- (void)presentViewControllerAsPictureInPicture:(NSViewController *)viewController;
- (void)dismissViewController:(NSViewController *)viewController;
@optional
- (void)updatePlaybackStateUsingBlock:(void (NS_NOESCAPE ^)(id<IIVEPIPMutablePlaybackState>))updateBlock;
@end

static Class iiveLoadPIPViewControllerClass(void) {
    static Class pipClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!NSClassFromString(@"PIPViewController")) {
            dlopen("/System/Library/PrivateFrameworks/PIP.framework/PIP", RTLD_LAZY);
        }
        pipClass = NSClassFromString(@"PIPViewController");
    });
    return pipClass;
}

@interface IIVESystemPiPController () {
    NSViewController<IIVEPIPViewController> *_pip;
}
@end

@implementation IIVESystemPiPController
+ (BOOL)isSupported {
    return iiveLoadPIPViewControllerClass() != Nil;
}
- (BOOL)ensureController {
    if (_pip) return YES;
    Class cls = iiveLoadPIPViewControllerClass();
    if (!cls) return NO;
    id instance = [[cls alloc] init];
    if (![instance isKindOfClass:[NSViewController class]]) return NO;
    _pip = (NSViewController<IIVEPIPViewController> *)instance;
    _pip.delegate = self;
    return YES;
}
- (BOOL)presentViewController:(NSViewController *)viewController
                  aspectRatio:(NSSize)aspectRatio
                      playing:(BOOL)playing
                        title:(NSString * _Nullable)title
            replacementWindow:(NSWindow * _Nullable)replacementWindow
              replacementRect:(NSRect)replacementRect {
    if (![self ensureController]) return NO;
    if (aspectRatio.width > 0 && aspectRatio.height > 0) {
        _pip.aspectRatio = aspectRatio;
    }
    _pip.playing = playing ? true : false;
    if (title.length > 0) {
        _pip.title = title;
    }
    _pip.replacementWindow = replacementWindow;
    _pip.replacementRect = replacementRect;
    [_pip presentViewControllerAsPictureInPicture:viewController];
    return YES;
}
- (void)setAspectRatio:(NSSize)aspectRatio {
    if (_pip && aspectRatio.width > 0 && aspectRatio.height > 0) {
        _pip.aspectRatio = aspectRatio;
    }
}
- (void)setReplacementWindow:(NSWindow * _Nullable)window rect:(NSRect)rect {
    if (!_pip) return;
    _pip.replacementWindow = window;
    _pip.replacementRect = rect;
}
- (void)updatePlaybackStatePlaying:(BOOL)playing
                              rate:(double)rate
                       elapsedTime:(NSTimeInterval)elapsedTime
                          duration:(NSTimeInterval)duration {
    if (!_pip) return;
    _pip.playing = playing ? true : false;
    if ([_pip respondsToSelector:@selector(updatePlaybackStateUsingBlock:)]) {
        [_pip updatePlaybackStateUsingBlock:^(id<IIVEPIPMutablePlaybackState> state) {
            state.contentType = 1;
            state.contentDuration = isfinite(duration) && duration > 0 ? duration : 0;
            double safeElapsed = isfinite(elapsedTime) && elapsedTime >= 0 ? elapsedTime : 0;
            double safeRate = playing && isfinite(rate) && rate > 0 ? rate : 0;
            [state setPlaybackRate:safeRate elapsedTime:safeElapsed timeControlStatus:(playing ? 2 : 0)];
        }];
    }
}
- (void)dismiss:(NSViewController *)viewController {
    if (_pip && viewController) {
        [_pip dismissViewController:viewController];
    }
}
- (void)pipWillClose:(id)pip {
    if (self.onWillClose) self.onWillClose();
}
- (void)pipDidClose:(id)pip {
    if (self.onDidClose) self.onDidClose();
}
- (void)pipActionPlay:(id)pip {
    if (self.onPlay) self.onPlay();
}
- (void)pipActionPause:(id)pip {
    if (self.onPause) self.onPause();
}
- (void)pipActionStop:(id)pip {
    if (self.onStop) self.onStop();
}
- (void)pipAction:(id)pip skipInterval:(NSTimeInterval)interval {
    if (self.onSkipInterval) self.onSkipInterval(interval);
}
- (void)dealloc {
    _pip.delegate = nil;
    _pip = nil;
}
@end
