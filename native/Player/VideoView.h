// SPDX-License-Identifier: GPL-3.0-or-later
#import <AppKit/AppKit.h>
#include <mpv/client.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

NS_ASSUME_NONNULL_BEGIN

@interface VideoView : NSView
@property (nonatomic, copy, nullable) void (^onSingleClick)(void);
@property (nonatomic, copy, nullable) void (^onDoubleClick)(void);
@property (nonatomic, copy, nullable) void (^onScrollVolume)(double delta);
@property (nonatomic, copy, nullable) void (^onScrollSeek)(double deltaSeconds);
@property (nonatomic, copy, nullable) void (^onMagnify)(double magnification);
@property (nonatomic, copy, nullable) NSMenu * _Nullable (^contextMenuProvider)(void);
- (BOOL)startRenderer:(mpv_handle *)mpv;
- (void)stopRenderer;
- (uint64_t)renderCount;
- (NSDictionary *)renderTiming;
- (void)resetRenderTiming;
- (void)beginMediaRenderObservation:(uint64_t)epoch;
- (NSDictionary *)mediaRenderObservation;
- (NSSize)pixelSize;
- (void)setLuminanceSamplingEnabled:(BOOL)enabled;
// Approximate displayed-canvas brightness for chrome only; NaN until sampled.
- (double)presentationLuminance;
- (void)prepareForWindowTransition:(void (^)(void))completion;
- (void)finishWindowTransition;
- (BOOL)supportsExtendedDynamicRangeSurface;
- (void)setExtendedDynamicRangeEnabled:(BOOL)enabled;
- (void)setEDRHeadroom:(double)headroom targetPeakNits:(double)peakNits;
- (void)setICCProfileData:(NSData * _Nullable)data completion:(void (^ _Nonnull)(BOOL accepted))completion;
- (void)requestImmediateRedraw;
- (void)setPreferredContentFPS:(double)fps paused:(BOOL)paused;
@property (nonatomic, readonly) BOOL isMetalGPUNextActive;
- (nullable id)prepareMetalGPUNextLayer;
- (void)cancelMetalGPUNextLayer;
@end

@interface IIVESystemPiPController : NSObject
@property (nonatomic, copy, nullable) void (^onPlay)(void);
@property (nonatomic, copy, nullable) void (^onPause)(void);
@property (nonatomic, copy, nullable) void (^onStop)(void);
@property (nonatomic, copy, nullable) void (^onSkipInterval)(NSTimeInterval interval);
@property (nonatomic, copy, nullable) void (^onWillClose)(void);
@property (nonatomic, copy, nullable) void (^onDidClose)(void);
+ (BOOL)isSupported;
- (BOOL)presentViewController:(NSViewController *)viewController
                  aspectRatio:(NSSize)aspectRatio
                      playing:(BOOL)playing
                        title:(NSString * _Nullable)title
            replacementWindow:(NSWindow * _Nullable)replacementWindow
              replacementRect:(NSRect)replacementRect;
- (void)setAspectRatio:(NSSize)aspectRatio;
- (void)setReplacementWindow:(NSWindow * _Nullable)window rect:(NSRect)rect;
- (void)updatePlaybackStatePlaying:(BOOL)playing
                              rate:(double)rate
                       elapsedTime:(NSTimeInterval)elapsedTime
                          duration:(NSTimeInterval)duration;
- (void)dismiss:(NSViewController *)viewController;
@end

NS_ASSUME_NONNULL_END

#pragma clang diagnostic pop
