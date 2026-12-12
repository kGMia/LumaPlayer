// SPDX-License-Identifier: GPL-3.0-or-later
#import "LocalVideoPreview.h"
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/time.h>
#include <libswscale/swscale.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <math.h>

@implementation IIVELocalPreviewFrame
- (instancetype)initWithImage:(CGImageRef)image seconds:(double)seconds {
    if ((self = [super init])) {
        _image = CGImageRetain(image);
        _seconds = seconds;
    }
    return self;
}
- (void)dealloc { CGImageRelease(_image); }
@end

struct LocalBudget {
    atomic_bool canceled;
    int64_t deadline;
};

static int interrupted(void *opaque) {
    struct LocalBudget *b = opaque;
    return atomic_load(&b->canceled) || av_gettime_relative() >= b->deadline;
}

static int blockNested(AVFormatContext *s, AVIOContext **p, const char *u, int flags, AVDictionary **o) {
    return AVERROR(EACCES);
}

static bool isHDRTransfer(enum AVColorTransferCharacteristic trc) {
    return trc == AVCOL_TRC_SMPTE2084 || trc == AVCOL_TRC_ARIB_STD_B67;
}

static enum AVPixelFormat chooseVideoToolboxFormat(AVCodecContext *ctx, const enum AVPixelFormat *pix_fmts) {
    for (const enum AVPixelFormat *p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) {
            return *p;
        }
    }
    return pix_fmts[0];
}

static NSSet<NSString *> *supportedPreviewExtensions(void) {
    static NSSet<NSString *> *exts = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        exts = [NSSet setWithArray:@[
            @"mkv", @"webm", @"mp4", @"m4v", @"mov",
            @"ts", @"m2ts", @"mts", @"avi", @"flv",
            @"wmv", @"asf", @"mpg", @"mpeg", @"ogv", @"3gp", @"mxf"
        ]];
    });
    return exts;
}

static CGImageRef createScaledThumbnailFromCGImage(CGImageRef source, int targetW, int targetH) {
    if (!source || targetW <= 0 || targetH <= 0) return NULL;
    size_t srcW = CGImageGetWidth(source);
    size_t srcH = CGImageGetHeight(source);
    if ((int)srcW <= targetW && (int)srcH <= targetH) {
        return CGImageRetain(source);
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!space) return NULL;
    CGBitmapInfo bitmapInfo = (CGBitmapInfo)((uint32_t)kCGBitmapByteOrder32Big | (uint32_t)kCGImageAlphaPremultipliedLast);
    CGContextRef ctx = CGBitmapContextCreate(NULL, (size_t)targetW, (size_t)targetH, 8, (size_t)targetW * 4, space, bitmapInfo);
    CGColorSpaceRelease(space);
    if (!ctx) return NULL;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    CGContextDrawImage(ctx, CGRectMake(0, 0, targetW, targetH), source);
    CGImageRef scaled = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return scaled;
}

@implementation IIVELocalVideoPreview {
    struct LocalBudget _budget;
    AVFormatContext *_format;
    AVIOContext *_io;
    AVCodecContext *_decoder;
    AVBufferRef *_hwDeviceCtx;
    struct SwsContext *_scale;
    NSString *_path;
    struct stat _stamp;
    int _stream;
    BOOL _usingHardware;
}

- (void)cancel {
    atomic_store(&_budget.canceled, true);
}

- (void)close {
    sws_freeContext(_scale);
    _scale = NULL;
    avcodec_free_context(&_decoder);
    avformat_close_input(&_format);
    avio_closep(&_io);
    _path = nil;
    _usingHardware = NO;
}

- (void)dealloc {
    [self close];
    if (_hwDeviceCtx) {
        av_buffer_unref(&_hwDeviceCtx);
        _hwDeviceCtx = NULL;
    }
}

- (BOOL)ensureHardwareDeviceContext {
    if (_hwDeviceCtx) return YES;
    return av_hwdevice_ctx_create(&_hwDeviceCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) >= 0;
}

- (BOOL)codecSupportsVideoToolbox:(const AVCodec *)codec {
    if (!codec) return NO;
    for (int i = 0; ; i++) {
        const AVCodecHWConfig *config = avcodec_get_hw_config(codec, i);
        if (!config) break;
        if ((config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
            config->device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)openPath:(NSString *)path stamp:(struct stat)stamp {
    if (_format && [_path isEqual:path] &&
        _stamp.st_dev == stamp.st_dev && _stamp.st_ino == stamp.st_ino &&
        _stamp.st_size == stamp.st_size &&
        _stamp.st_mtimespec.tv_sec == stamp.st_mtimespec.tv_sec &&
        _stamp.st_mtimespec.tv_nsec == stamp.st_mtimespec.tv_nsec) {
        return YES;
    }
    [self close];
    _format = avformat_alloc_context();
    if (!_format) return NO;
    _format->interrupt_callback = (AVIOInterruptCB){ interrupted, &_budget };
    _format->io_open = blockNested;
    _format->probesize = 1024 * 1024;
    _format->max_analyze_duration = AV_TIME_BASE;
    _format->max_streams = 64;

    AVDictionary *options = NULL;
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    int status = avio_open2(&_io, path.fileSystemRepresentation, AVIO_FLAG_READ, &_format->interrupt_callback, &options);
    av_dict_free(&options);
    if (status < 0) {
        [self close];
        return NO;
    }
    _format->pb = _io;
    _format->flags |= AVFMT_FLAG_CUSTOM_IO;

    NSString *ext = path.pathExtension.lowercaseString;
    const AVInputFormat *forcedFormat = nil;
    if ([ext isEqualToString:@"mkv"] || [ext isEqualToString:@"webm"]) {
        forcedFormat = av_find_input_format("matroska");
    }
    status = avformat_open_input(&_format, NULL, forcedFormat, NULL);
    if (status < 0 || avformat_find_stream_info(_format, NULL) < 0) goto failed;

    _stream = -1;
    for (unsigned i = 0; i < _format->nb_streams; i++) {
        AVStream *s = _format->streams[i];
        if (s->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
            !(s->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
            _stream = (int)i;
            break;
        }
    }
    if (_stream < 0) goto failed;

    AVStream *stream = _format->streams[_stream];
    AVCodecParameters *p = stream->codecpar;
    // Delegate rotated streams to the established fallback path so orientation matches playback.
    if (av_dict_get(stream->metadata, "rotate", NULL, 0) ||
        av_packet_side_data_get(p->coded_side_data, p->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX) ||
        p->width <= 0 || p->height <= 0 || (int64_t)p->width * p->height > 33554432) {
        goto failed;
    }

    const AVCodec *codec = avcodec_find_decoder(p->codec_id);
    if (!codec) goto failed;

    BOOL tryHW = [self codecSupportsVideoToolbox:codec] && [self ensureHardwareDeviceContext];
    // For HDR / Dolby Vision streams, only allow in-process extraction when VideoToolbox
    // hardware decoding is available (so CoreVideo handles color conversion accurately).
    BOOL streamIsHDR = isHDRTransfer(p->color_trc) ||
                       av_packet_side_data_get(p->coded_side_data, p->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF) != NULL;
    if (streamIsHDR && !tryHW) {
        goto failed;
    }

    _decoder = avcodec_alloc_context3(codec);
    if (!_decoder) goto failed;
    if (avcodec_parameters_to_context(_decoder, p) < 0) goto failed;
    _decoder->thread_count = 2;
    _decoder->max_pixels = 33554432;

    if (tryHW) {
        _decoder->hw_device_ctx = av_buffer_ref(_hwDeviceCtx);
        _decoder->get_format = chooseVideoToolboxFormat;
        if (avcodec_open2(_decoder, codec, NULL) == 0) {
            _usingHardware = YES;
        } else {
            // Fall back to software decoding for non-HDR streams if VideoToolbox init fails.
            avcodec_free_context(&_decoder);
            if (streamIsHDR) goto failed;
            _decoder = avcodec_alloc_context3(codec);
            if (!_decoder || avcodec_parameters_to_context(_decoder, p) < 0) goto failed;
            _decoder->thread_count = 2;
            _decoder->max_pixels = 33554432;
            if (avcodec_open2(_decoder, codec, NULL) < 0) goto failed;
            _usingHardware = NO;
        }
    } else {
        if (avcodec_open2(_decoder, codec, NULL) < 0) goto failed;
        _usingHardware = NO;
    }

    _path = [path copy];
    _stamp = stamp;
    return YES;

failed:
    [self close];
    return NO;
}

- (void)computeTargetSizeForFrame:(AVFrame *)frame outWidth:(int *)outW outHeight:(int *)outH {
    double displayW = (double)frame->width;
    double displayH = (double)frame->height;
    if (frame->sample_aspect_ratio.num > 0 && frame->sample_aspect_ratio.den > 0 &&
        frame->sample_aspect_ratio.num != frame->sample_aspect_ratio.den) {
        displayW *= (double)frame->sample_aspect_ratio.num / (double)frame->sample_aspect_ratio.den;
    }
    double factor = MIN(320.0 / MAX(1.0, displayW), 180.0 / MAX(1.0, displayH));
    *outW = MAX(1, (int)lrint(displayW * factor));
    *outH = MAX(1, (int)lrint(displayH * factor));
}

- (nullable IIVELocalPreviewFrame *)imageFromVideoToolboxFrame:(AVFrame *)frame seconds:(double)seconds {
    CVPixelBufferRef pb = (CVPixelBufferRef)frame->data[3];
    if (!pb) return nil;
    CGImageRef rawImage = NULL;
    OSStatus status = VTCreateCGImageFromCVPixelBuffer(pb, NULL, &rawImage);
    if (status != noErr || !rawImage) return nil;
    int w = 0, h = 0;
    [self computeTargetSizeForFrame:frame outWidth:&w outHeight:&h];
    CGImageRef thumb = createScaledThumbnailFromCGImage(rawImage, w, h);
    CGImageRelease(rawImage);
    if (!thumb) return nil;
    IIVELocalPreviewFrame *result = [[IIVELocalPreviewFrame alloc] initWithImage:thumb seconds:seconds];
    CGImageRelease(thumb);
    return result;
}

- (nullable IIVELocalPreviewFrame *)imageFromSoftwareFrame:(AVFrame *)frame seconds:(double)seconds {
    if (isHDRTransfer(frame->color_trc) ||
        av_frame_get_side_data(frame, AV_FRAME_DATA_DISPLAYMATRIX) ||
        frame->width <= 0 || frame->height <= 0 ||
        (int64_t)frame->width * frame->height > 33554432) {
        return nil;
    }
    int w = 0, h = 0;
    [self computeTargetSizeForFrame:frame outWidth:&w outHeight:&h];
    _scale = sws_getCachedContext(_scale, frame->width, frame->height, frame->format,
                                  w, h, AV_PIX_FMT_RGBA, SWS_BICUBIC, NULL, NULL, NULL);
    if (!_scale) return nil;
    int matrix = frame->colorspace == AVCOL_SPC_BT709 ? SWS_CS_ITU709 :
        frame->colorspace == AVCOL_SPC_BT2020_NCL ? SWS_CS_BT2020 : SWS_CS_DEFAULT;
    const int *coefficients = sws_getCoefficients(matrix);
    if (sws_setColorspaceDetails(_scale, coefficients, frame->color_range == AVCOL_RANGE_JPEG,
                                 coefficients, 1, 0, 1 << 16, 1 << 16) < 0) {
        return nil;
    }
    NSMutableData *pixels = [NSMutableData dataWithLength:(NSUInteger)w * (NSUInteger)h * 4];
    uint8_t *out[4] = { pixels.mutableBytes };
    int strides[4] = { w * 4 };
    if (sws_scale(_scale, (const uint8_t *const *)frame->data, frame->linesize, 0, frame->height, out, strides) != h) {
        return nil;
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    CGImageRef image = CGImageCreate((size_t)w, (size_t)h, 8, 32, (size_t)w * 4, space,
                                     (CGBitmapInfo)((uint32_t)kCGBitmapByteOrder32Big | (uint32_t)kCGImageAlphaLast),
                                     provider, NULL, false, kCGRenderingIntentDefault);
    IIVELocalPreviewFrame *result = image ? [[IIVELocalPreviewFrame alloc] initWithImage:image seconds:seconds] : nil;
    if (image) CGImageRelease(image);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
    return result;
}

- (nullable IIVELocalPreviewFrame *)imageFromFrame:(AVFrame *)frame seconds:(double)seconds {
    if (av_frame_get_side_data(frame, AV_FRAME_DATA_DISPLAYMATRIX) ||
        frame->width <= 0 || frame->height <= 0 ||
        (int64_t)frame->width * frame->height > 33554432) {
        return nil;
    }
    if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
        IIVELocalPreviewFrame *hwResult = [self imageFromVideoToolboxFrame:frame seconds:seconds];
        if (hwResult) return hwResult;
        // If VideoToolbox -> CGImage fails on an SDR frame, transfer to CPU and fall back to swscale.
        if (!isHDRTransfer(frame->color_trc)) {
            AVFrame *swFrame = av_frame_alloc();
            if (swFrame) {
                IIVELocalPreviewFrame *swResult = nil;
                if (av_hwframe_transfer_data(swFrame, frame, 0) == 0) {
                    av_frame_copy_props(swFrame, frame);
                    swResult = [self imageFromSoftwareFrame:swFrame seconds:seconds];
                }
                av_frame_free(&swFrame);
                return swResult;
            }
        }
        return nil;
    }
    return [self imageFromSoftwareFrame:frame seconds:seconds];
}

- (nullable IIVELocalPreviewFrame *)readPath:(NSString *)path seconds:(double)seconds {
    if (atomic_load(&_budget.canceled) || !isfinite(seconds) || seconds < 0 || seconds > 1e9 ||
        ![path hasPrefix:@"/"] || ![supportedPreviewExtensions() containsObject:path.pathExtension.lowercaseString]) {
        return nil;
    }
    struct stat stamp;
    if (stat(path.fileSystemRepresentation, &stamp) || !S_ISREG(stamp.st_mode)) return nil;
    _budget.deadline = av_gettime_relative() + 2000000;
    if (![self openPath:path stamp:stamp]) return nil;

    AVStream *stream = _format->streams[_stream];
    double start = _format->start_time != AV_NOPTS_VALUE ? (double)_format->start_time / AV_TIME_BASE :
        stream->start_time != AV_NOPTS_VALUE ? stream->start_time * av_q2d(stream->time_base) : 0;
    double target = (seconds + start) / av_q2d(stream->time_base);
    if (!isfinite(target) || target >= 0x1p63 || target <= -0x1p63) {
        [self close];
        return nil;
    }
    if (av_seek_frame(_format, _stream, (int64_t)floor(target), AVSEEK_FLAG_BACKWARD) < 0) {
        [self close];
        return nil;
    }
    avcodec_flush_buffers(_decoder);

    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    IIVELocalPreviewFrame *result = nil;
    bool eof = false;
    if (!packet || !frame) goto done;

    for (int count = 0; count < 4096 && !interrupted(&_budget); count++) {
        int status = avcodec_receive_frame(_decoder, frame);
        if (status == 0) {
            int64_t pts = frame->best_effort_timestamp;
            double actual = pts == AV_NOPTS_VALUE ? NAN : pts * av_q2d(stream->time_base) - start;
            if (isfinite(actual) && actual >= 0 && actual + 0.000001 >= seconds) {
                if (actual - seconds <= 1.75) {
                    result = [self imageFromFrame:frame seconds:actual];
                }
                break;
            }
            av_frame_unref(frame);
            continue;
        }
        if (status != AVERROR(EAGAIN) || eof) break;
        int read = av_read_frame(_format, packet);
        if (read < 0) {
            eof = true;
            if (read == AVERROR_EOF) {
                avcodec_send_packet(_decoder, NULL);
            } else {
                break;
            }
        } else if (packet->stream_index == _stream && avcodec_send_packet(_decoder, packet) < 0) {
            av_packet_unref(packet);
            break;
        }
        av_packet_unref(packet);
    }

done:
    av_packet_free(&packet);
    av_frame_free(&frame);
    if (interrupted(&_budget)) {
        [self close];
        return nil;
    }
    if (!result) [self close];
    return result;
}

- (nullable IIVELocalPreviewFrame *)readKeyframePath:(NSString *)path seconds:(double)seconds {
    if (atomic_load(&_budget.canceled) || !isfinite(seconds) || seconds < 0 || seconds > 1e9 ||
        ![path hasPrefix:@"/"] || ![supportedPreviewExtensions() containsObject:path.pathExtension.lowercaseString]) {
        return nil;
    }
    struct stat stamp;
    if (stat(path.fileSystemRepresentation, &stamp) || !S_ISREG(stamp.st_mode)) return nil;
    _budget.deadline = av_gettime_relative() + 1500000;
    if (![self openPath:path stamp:stamp]) return nil;

    AVStream *stream = _format->streams[_stream];
    double start = _format->start_time != AV_NOPTS_VALUE ? (double)_format->start_time / AV_TIME_BASE :
        stream->start_time != AV_NOPTS_VALUE ? stream->start_time * av_q2d(stream->time_base) : 0;
    double target = (seconds + start) / av_q2d(stream->time_base);
    if (!isfinite(target) || target >= 0x1p63 || target <= -0x1p63) {
        [self close];
        return nil;
    }
    if (av_seek_frame(_format, _stream, (int64_t)floor(target), AVSEEK_FLAG_BACKWARD) < 0) {
        [self close];
        return nil;
    }
    enum AVDiscard prevDiscard = _decoder->skip_frame;
    _decoder->skip_frame = AVDISCARD_NONKEY;
    avcodec_flush_buffers(_decoder);

    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    IIVELocalPreviewFrame *result = nil;
    bool eof = false;
    bool sentKeyframe = false;
    if (!packet || !frame) goto done;

    for (int count = 0; count < 512 && !interrupted(&_budget); count++) {
        int status = avcodec_receive_frame(_decoder, frame);
        if (status == 0) {
            int64_t pts = frame->best_effort_timestamp;
            double actual = pts == AV_NOPTS_VALUE ? seconds : (pts * av_q2d(stream->time_base) - start);
            if (!isfinite(actual) || actual < 0) actual = seconds;
            result = [self imageFromFrame:frame seconds:actual];
            break;
        }
        if (status != AVERROR(EAGAIN) || eof) break;
        if (sentKeyframe) {
            eof = true;
            avcodec_send_packet(_decoder, NULL);
            continue;
        }
        int read = av_read_frame(_format, packet);
        if (read < 0) {
            eof = true;
            if (read == AVERROR_EOF) {
                avcodec_send_packet(_decoder, NULL);
            } else {
                break;
            }
        } else if (packet->stream_index == _stream) {
            if ((packet->flags & AV_PKT_FLAG_KEY) != 0) {
                if (avcodec_send_packet(_decoder, packet) < 0) {
                    av_packet_unref(packet);
                    break;
                }
                sentKeyframe = true;
            }
        }
        av_packet_unref(packet);
    }

done:
    if (_decoder) {
        if (eof) {
            avcodec_flush_buffers(_decoder);
        }
        _decoder->skip_frame = prevDiscard;
    }
    av_packet_free(&packet);
    av_frame_free(&frame);
    if (interrupted(&_budget)) {
        [self close];
        return nil;
    }
    if (!result) [self close];
    return result;
}

+ (BOOL)probeVideoDimensionsForPath:(NSString *)path width:(int32_t *)outWidth height:(int32_t *)outHeight {
    if (!path || ![path hasPrefix:@"/"] || !outWidth || !outHeight) return NO;
    *outWidth = 0;
    *outHeight = 0;
    struct LocalBudget budget = { .canceled = false, .deadline = av_gettime_relative() + 600000 };
    AVFormatContext *fmt = avformat_alloc_context();
    if (!fmt) return NO;
    fmt->interrupt_callback = (AVIOInterruptCB){ interrupted, &budget };
    fmt->io_open = blockNested;
    fmt->probesize = 512 * 1024;
    fmt->max_analyze_duration = AV_TIME_BASE / 2;
    fmt->max_streams = 64;

    AVIOContext *io = NULL;
    AVDictionary *opts = NULL;
    av_dict_set(&opts, "protocol_whitelist", "file", 0);
    int rc = avio_open2(&io, path.fileSystemRepresentation, AVIO_FLAG_READ, &fmt->interrupt_callback, &opts);
    av_dict_free(&opts);
    if (rc < 0) {
        avformat_free_context(fmt);
        return NO;
    }
    fmt->pb = io;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    BOOL ok = NO;
    if (avformat_open_input(&fmt, NULL, NULL, NULL) == 0 && avformat_find_stream_info(fmt, NULL) >= 0) {
        for (unsigned i = 0; i < fmt->nb_streams; i++) {
            AVStream *s = fmt->streams[i];
            if (s->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
                !(s->disposition & AV_DISPOSITION_ATTACHED_PIC) &&
                s->codecpar->width > 0 && s->codecpar->height > 0) {
                *outWidth = s->codecpar->width;
                *outHeight = s->codecpar->height;
                ok = YES;
                break;
            }
        }
    }
    avformat_close_input(&fmt);
    avio_closep(&io);
    return ok;
}

+ (double)probeVideoDurationForPath:(NSString *)path {
    if (!path || ![path hasPrefix:@"/"]) return 0;
    struct LocalBudget budget = { .canceled = false, .deadline = av_gettime_relative() + 600000 };
    AVFormatContext *fmt = avformat_alloc_context();
    if (!fmt) return 0;
    fmt->interrupt_callback = (AVIOInterruptCB){ interrupted, &budget };
    fmt->io_open = blockNested;
    fmt->probesize = 512 * 1024;
    fmt->max_analyze_duration = AV_TIME_BASE / 2;
    fmt->max_streams = 64;

    AVIOContext *io = NULL;
    AVDictionary *opts = NULL;
    av_dict_set(&opts, "protocol_whitelist", "file", 0);
    int rc = avio_open2(&io, path.fileSystemRepresentation, AVIO_FLAG_READ, &fmt->interrupt_callback, &opts);
    av_dict_free(&opts);
    if (rc < 0) {
        avformat_free_context(fmt);
        return 0;
    }
    fmt->pb = io;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    double duration = 0;
    if (avformat_open_input(&fmt, NULL, NULL, NULL) == 0 && avformat_find_stream_info(fmt, NULL) >= 0) {
        if (fmt->duration != AV_NOPTS_VALUE && fmt->duration > 0) {
            duration = (double)fmt->duration / (double)AV_TIME_BASE;
        } else {
            for (unsigned i = 0; i < fmt->nb_streams; i++) {
                AVStream *s = fmt->streams[i];
                if (s->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
                    !(s->disposition & AV_DISPOSITION_ATTACHED_PIC) &&
                    s->duration != AV_NOPTS_VALUE && s->duration > 0) {
                    duration = (double)s->duration * av_q2d(s->time_base);
                    break;
                }
            }
        }
    }
    avformat_close_input(&fmt);
    avio_closep(&io);
    return (isfinite(duration) && duration > 0) ? duration : 0;
}
@end
