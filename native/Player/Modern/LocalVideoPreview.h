// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
NS_ASSUME_NONNULL_BEGIN
@interface IIVELocalPreviewFrame : NSObject
@property(nonatomic, readonly) CGImageRef image;
@property(nonatomic, readonly) double seconds;
- (instancetype)initWithImage:(CGImageRef)image seconds:(double)seconds;
@end
// One utility-queue reader per timeline, with one open local MKV/WebM decoder.
// read/close must be serialized; cancel is atomic and terminal for this instance.
@interface IIVELocalVideoPreview : NSObject
- (nullable IIVELocalPreviewFrame *)readPath:(NSString *)path seconds:(double)seconds;
/// Fast I-frame-only seek & decode (sets AVDISCARD_NONKEY to skip P/B frames, 3-5x faster for chapter/intro analysis).
- (nullable IIVELocalPreviewFrame *)readKeyframePath:(NSString *)path seconds:(double)seconds;
- (void)close;
- (void)cancel;
/// Fast header-only libavformat video dimension probe (supports MKV, WebM, MP4, TS, etc.).
+ (BOOL)probeVideoDimensionsForPath:(NSString *)path width:(int32_t *)outWidth height:(int32_t *)outHeight;
/// Fast header-only libavformat container duration probe in seconds (returns 0 if unknown).
+ (double)probeVideoDurationForPath:(NSString *)path;
@end
NS_ASSUME_NONNULL_END
