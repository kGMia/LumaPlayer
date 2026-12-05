// SPDX-License-Identifier: GPL-3.0-or-later
// Real-machine A/B benchmark harness comparing vo=gpu-next (Metal/Vulkan metalwid)
// vs vo=libmpv (OpenGL + Metal EDR) using Luma Player's production VideoView.m.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import "VideoView.h"
#include <mpv/client.h>
#include <sys/resource.h>
#include <libproc.h>
#include <unistd.h>
#include <math.h>
#include <signal.h>
#include <execinfo.h>

static void crash_handler(int sig) {
    void *frames[32];
    int n = backtrace(frames, 32);
    fprintf(stderr, "[bench] CRASH signal=%d\n", sig);
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
    _exit(128 + sig);
}

static double now_ms(void) {
    return NSProcessInfo.processInfo.systemUptime * 1000.0;
}

static double proc_cpu_seconds(void) {
    struct rusage u = {0};
    if (getrusage(RUSAGE_SELF, &u) != 0) return 0.0;
    return u.ru_utime.tv_sec + u.ru_utime.tv_usec / 1e6 + u.ru_stime.tv_sec + u.ru_stime.tv_usec / 1e6;
}

static double proc_phys_mib(void) {
    struct rusage_info_v2 ri = {0};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V2, (rusage_info_t *)&ri) != 0) return 0.0;
    return (double)ri.ri_phys_footprint / (1024.0 * 1024.0);
}

static void pump_appkit(double seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    NSEvent *ev;
    while ((ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                    untilDate:until
                                       inMode:NSDefaultRunLoopMode
                                      dequeue:YES])) {
        [NSApp sendEvent:ev];
        until = [NSDate distantPast];
    }
    [NSApp updateWindows];
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.002]];
}

int main(int argc, const char *argv[]) {
    signal(SIGSEGV, crash_handler);
    signal(SIGABRT, crash_handler);
    signal(SIGBUS, crash_handler);
    @autoreleasepool {
        if (argc < 5) {
            fprintf(stderr, "Usage: renderer_ab_bench <renderer:gpu-next|opengl> <hwdec:no|auto> <hdr:0|1> <video_path> [shader_cache_dir] [resize_stress:0|1] [duration_sec] [vf_spec]\n");
            return 2;
        }
        NSString *renderer = @(argv[1]);
        NSString *hwdec = @(argv[2]);
        BOOL hdrMode = atoi(argv[3]) != 0;
        NSString *videoPath = @(argv[4]);
        NSString *cacheDir = (argc >= 6 && strlen(argv[5]) > 0) ? @(argv[5]) : nil;
        BOOL resizeStress = (argc >= 7 && atoi(argv[6]) != 0);
        double measureSeconds = (argc >= 8 && atof(argv[7]) > 0.5) ? atof(argv[7]) : 3.5;
        NSString *vfSpec = (argc >= 9 && strlen(argv[8]) > 0) ? @(argv[8]) : nil;

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];

        NSRect frame = NSMakeRect(120, 120, 960, 540);
        NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                    styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable)
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        win.releasedWhenClosed = NO;
        win.title = [NSString stringWithFormat:@"Luma A/B Bench (%@)", renderer];
        VideoView *view = [[VideoView alloc] initWithFrame:NSMakeRect(0, 0, 960, 540)];
        view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        win.contentView = view;
        [win makeKeyAndOrderFront:nil];
        [win displayIfNeeded];
        // Pump AppKit/CoreAnimation so NSWindow, CALayer, and NSOpenGLContext are fully backed by WindowServer.
        for (int i = 0; i < 5; i++) pump_appkit(0.01);

        BOOL isGPUNext = [renderer isEqualToString:@"gpu-next"];
        double t0 = now_ms();

        mpv_handle *mpv = mpv_create();
        if (!mpv) { fprintf(stderr, "[bench] mpv_create failed\n"); return 1; }

        mpv_set_option_string(mpv, "config", "no");
        mpv_set_option_string(mpv, "terminal", "no");
        mpv_set_option_string(mpv, "ao", "null");
        mpv_set_option_string(mpv, "audio", "no");
        mpv_set_option_string(mpv, "pause", "no");
        mpv_set_option_string(mpv, "idle", "yes");
        mpv_set_option_string(mpv, "keep-open", "yes");
        mpv_set_option_string(mpv, "loop-file", "inf");
        mpv_set_option_string(mpv, "hwdec", hwdec.UTF8String);
        mpv_set_option_string(mpv, "hwdec-codecs", "all");
        mpv_set_option_string(mpv, "scale", "spline36");
        mpv_set_option_string(mpv, "cscale", "spline36");
        mpv_set_option_string(mpv, "dscale", "mitchell");
        mpv_set_option_string(mpv, "correct-downscaling", "yes");
        mpv_set_option_string(mpv, "linear-downscaling", "yes");
        mpv_set_option_string(mpv, "sigmoid-upscaling", "yes");
        mpv_set_option_string(mpv, "fbo-format", "rgba16f");
        mpv_set_option_string(mpv, "tone-mapping", isGPUNext ? "spline" : "bt.2390");
        mpv_set_option_string(mpv, "hdr-compute-peak", "no");
        mpv_set_option_string(mpv, "gamut-mapping-mode", isGPUNext ? "perceptual" : "desaturate");
        if (vfSpec) {
            mpv_set_option_string(mpv, "vf", vfSpec.UTF8String);
        }

        if (isGPUNext) {
            id metalLayer = [view prepareMetalGPUNextLayer];
            if (!metalLayer) { fprintf(stderr, "[bench] prepareMetalGPUNextLayer failed (no Metal device)\n"); return 1; }
            pump_appkit(0.01);
            int64_t wid = (int64_t)(intptr_t)(__bridge void *)metalLayer;
            mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &wid);
            mpv_set_option_string(mpv, "vo", "gpu-next");
            mpv_set_option_string(mpv, "gpu-api", "vulkan");
            mpv_set_option_string(mpv, "gpu-context", "metalwid");
            mpv_set_option_string(mpv, "swapchain-depth", "3");
            mpv_set_option_string(mpv, "hwdec-interop", "auto");
            if (cacheDir) {
                mpv_set_option_string(mpv, "gpu-shader-cache", "yes");
                mpv_set_option_string(mpv, "gpu-shader-cache-dir", cacheDir.UTF8String);
            } else {
                mpv_set_option_string(mpv, "gpu-shader-cache", "no");
            }
            if (hdrMode) {
                mpv_set_option_string(mpv, "target-colorspace-hint", "yes");
                mpv_set_option_string(mpv, "target-peak", "1000");
            } else {
                mpv_set_option_string(mpv, "target-colorspace-hint", "no");
            }
        } else {
            mpv_set_option_string(mpv, "vo", "libmpv");
            if (hdrMode) {
                mpv_set_option_string(mpv, "target-prim", "display-p3");
                mpv_set_option_string(mpv, "target-trc", "linear");
                mpv_set_option_string(mpv, "target-peak", "1000");
            }
        }

        mpv_request_log_messages(mpv, "error");
        int initRes = mpv_initialize(mpv);
        if (initRes < 0) {
            fprintf(stderr, "[bench] mpv_initialize failed: %s\n", mpv_error_string(initRes));
            return 1;
        }
        if (!isGPUNext) {
            if (![view startRenderer:mpv]) {
                fprintf(stderr, "[bench] startRenderer failed\n");
                return 1;
            }
            if (hdrMode) {
                [view setEDRHeadroom:4.9 targetPeakNits:1000.0];
                [view setExtendedDynamicRangeEnabled:YES];
            }
            pump_appkit(0.01);
        }
        double tInitDone = now_ms();

        const char *cmd[] = {"loadfile", videoPath.UTF8String, "replace", NULL};
        int cmdRes = mpv_command(mpv, cmd);
        if (cmdRes < 0) {
            fprintf(stderr, "[bench] loadfile failed: %s\n", mpv_error_string(cmdRes));
            return 1;
        }

        BOOL restarted = NO;
        double tFirstFrame = 0.0;
        double deadline = now_ms() + 12000.0;
        while (!restarted && now_ms() < deadline) {
            @autoreleasepool {
                pump_appkit(0.005);
                while (1) {
                    mpv_event *e = mpv_wait_event(mpv, 0);
                    if (e->event_id == MPV_EVENT_NONE) break;
                    if (e->event_id == MPV_EVENT_LOG_MESSAGE) {
                        mpv_event_log_message *msg = e->data;
                        fprintf(stderr, "[mpv/%s] %s", msg->prefix ?: "", msg->text ?: "");
                    } else if (e->event_id == MPV_EVENT_END_FILE) {
                        mpv_event_end_file *ef = e->data;
                        if (ef && ef->reason == MPV_END_FILE_REASON_ERROR) {
                            fprintf(stderr, "[bench] END_FILE error: %s\n", mpv_error_string(ef->error));
                            return 1;
                        }
                    } else if (e->event_id == MPV_EVENT_PLAYBACK_RESTART) {
                        restarted = YES;
                        tFirstFrame = now_ms();
                    }
                }
                if (!restarted) {
                    double tp = -1;
                    if (mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &tp) >= 0 && isfinite(tp) && tp > 0.01) {
                        restarted = YES;
                        tFirstFrame = now_ms();
                    }
                }
            }
        }
        if (!restarted) {
            fprintf(stderr, "[bench] Timed out waiting for first frame (renderer=%s)\n", renderer.UTF8String);
            return 1;
        }

        double cpuStart = proc_cpu_seconds();
        double wallStart = now_ms();
        uint64_t rendersStart = [view renderCount];
        double vfFpsSum = 0.0;
        int vfFpsSamples = 0;
        double maxPhysMiB = proc_phys_mib();

        NSArray<NSValue *> *stressSizes = @[
            [NSValue valueWithSize:NSMakeSize(320, 180)],
            [NSValue valueWithSize:NSMakeSize(400, 225)],
            [NSValue valueWithSize:NSMakeSize(280, 158)],
            [NSValue valueWithSize:NSMakeSize(1280, 720)],
            [NSValue valueWithSize:NSMakeSize(360, 202)],
            [NSValue valueWithSize:NSMakeSize(960, 540)],
        ];
        int stressIdx = 0;
        double nextStress = wallStart + 300.0;

        while (now_ms() - wallStart < measureSeconds * 1000.0) {
            @autoreleasepool {
                pump_appkit(0.015);
                while (1) {
                    mpv_event *e = mpv_wait_event(mpv, 0);
                    if (e->event_id == MPV_EVENT_NONE) break;
                    if (e->event_id == MPV_EVENT_LOG_MESSAGE) {
                        mpv_event_log_message *msg = e->data;
                        fprintf(stderr, "[mpv/%s] %s", msg->prefix ?: "", msg->text ?: "");
                    }
                }
                double cur = now_ms();
                if (resizeStress && cur >= nextStress) {
                    NSSize sz = [stressSizes[stressIdx % stressSizes.count] sizeValue];
                    [win setContentSize:sz];
                    [view layout];
                    [view requestImmediateRedraw];
                    stressIdx++;
                    nextStress = cur + 300.0;
                }
                double vfps = 0;
                if (mpv_get_property(mpv, "estimated-vf-fps", MPV_FORMAT_DOUBLE, &vfps) >= 0 && isfinite(vfps) && vfps > 1.0) {
                    vfFpsSum += vfps;
                    vfFpsSamples++;
                }
                double m = proc_phys_mib();
                if (m > maxPhysMiB) maxPhysMiB = m;
            }
        }

        double cpuEnd = proc_cpu_seconds();
        double wallSec = (now_ms() - wallStart) / 1000.0;
        double cpuPct = (cpuEnd - cpuStart) / wallSec * 100.0;
        double avgVfFps = vfFpsSamples > 0 ? (vfFpsSum / vfFpsSamples) : 0.0;
        uint64_t rendersEnd = [view renderCount];
        double glRenderFps = isGPUNext ? 0.0 : ((double)(rendersEnd - rendersStart) / wallSec);

        int64_t drops = 0;
        mpv_get_property(mpv, "frame-drop-count", MPV_FORMAT_INT64, &drops);
        double dispFps = 0;
        mpv_get_property(mpv, "display-fps", MPV_FORMAT_DOUBLE, &dispFps);
        char *hwdecCur = mpv_get_property_string(mpv, "hwdec-current");

        printf("RESULT|renderer=%s|hwdec=%s|hdr=%d|stress=%d|init_ms=%.1f|first_ms=%.1f|vf_fps=%.2f|gl_fps=%.2f|disp_fps=%.1f|drops=%lld|cpu_pct=%.1f|peak_mib=%.1f\n",
               renderer.UTF8String,
               hwdecCur ? hwdecCur : "no",
               hdrMode ? 1 : 0,
               resizeStress ? 1 : 0,
               tInitDone - t0,
               tFirstFrame - t0,
               avgVfFps,
               glRenderFps,
               dispFps,
               (long long)drops,
               cpuPct,
               maxPhysMiB);
        fflush(stdout);

        if (hwdecCur) mpv_free(hwdecCur);
        [view stopRenderer];
        mpv_terminate_destroy(mpv);
        [win close];
        return 0;
    }
}
