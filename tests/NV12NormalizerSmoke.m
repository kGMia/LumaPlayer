// SPDX-License-Identifier: GPL-3.0-or-later
// Opt-in GPU regression & P010 timing check.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import "IIVEApple.h"
#include <math.h>
#include <stdio.h>
#include <stdint.h>

static CVPixelBufferRef make_buffer(size_t w, size_t h, OSType format, BOOL metal) {
    NSDictionary *attrs = metal
        ? @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey:@{},
            (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey:@YES}
        : nil;
    CVPixelBufferRef pixels=NULL;
    CVPixelBufferCreate(NULL,w,h,format,(__bridge CFDictionaryRef)attrs,&pixels);
    return pixels;
}

// Reference model of the exact normalizeNV12 kernel math for both 8-bit NV12 and 10-bit P010.
static int verify_p010_reference_math(void) {
    int failures=0;
    for(int full=0;full<2;full++)for(int left=0;left<2;left++) {
        uint16_t y10_black=full?0:(16*4);
        uint16_t y10_white=full?1023:(235*4);
        float raw_black=(float)(y10_black<<6)/65535.0f;
        float raw_white=(float)(y10_white<<6)/65535.0f;
        float out_black, out_white;
        if(full) {
            out_black=(16.0f+((raw_black*(65535.0f/64.0f))/1023.0f)*219.0f)/255.0f;
            out_white=(16.0f+((raw_white*(65535.0f/64.0f))/1023.0f)*219.0f)/255.0f;
        } else {
            out_black=raw_black*(257.0f/256.0f);
            out_white=raw_white*(257.0f/256.0f);
        }
        int oy0=(int)lrintf(out_black*255.0f);
        int oy1=(int)lrintf(out_white*255.0f);
        if(abs(oy0-16)>0 || abs(oy1-235)>0) failures++;

        float uv0_raw=(float)((32*4)<<6)/65535.0f;
        float uv1_raw=(float)((224*4)<<6)/65535.0f;
        float sampled_uv = left ? (uv0_raw*0.75f + uv1_raw*0.25f) : uv0_raw;
        float out_uv;
        if(full) {
            float code10 = sampled_uv*(65535.0f/64.0f);
            out_uv = (128.0f + (code10 - 512.0f)*(224.0f/1023.0f))/255.0f;
        } else {
            out_uv = sampled_uv*(257.0f/256.0f);
        }
        double chroma10=left?(32*4)*0.75+(224*4)*0.25:(32*4);
        double expectedChroma=full?(128.0+(chroma10-512.0)*(224.0/1023.0)):(chroma10/4.0);
        if(fabs(out_uv*255.0 - expectedChroma) > 0.05) failures++;
    }
    // Verify exact BT.601 -> BT.709 YCbCr matrix math on pure Red (1,0,0), Green (0,1,0), and Gray (0.5,0.5,0.5).
    struct { double r, g, b; } samples[3] = {{1,0,0}, {0,1,0}, {0.5,0.5,0.5}};
    for (int i = 0; i < 3; i++) {
        double r = samples[i].r, g = samples[i].g, b = samples[i].b;
        double y601 = 0.299 * r + 0.587 * g + 0.114 * b;
        double cb601 = (b - y601) / 1.772;
        double cr601 = (r - y601) / 1.402;
        double y709 = y601 - 0.11818787 * cb601 - 0.21268507 * cr601;
        double cb709 = 1.01863972 * cb601 + 0.11461795 * cr601;
        double cr709 = 0.07504945 * cb601 + 1.02532707 * cr601;
        double expY = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        double expCb = (b - expY) / 1.8556;
        double expCr = (r - expY) / 1.5748;
        if (fabs(y709 - expY) > 1e-6 || fabs(cb709 - expCb) > 1e-6 || fabs(cr709 - expCr) > 1e-6) failures++;
    }
    return failures;
}

static int test_nv12_8bit(void *engine) {
    int failures=0;
    for(int full=0;full<2;full++)for(int left=0;left<2;left++) {
        CVPixelBufferRef source=make_buffer(4,2,full?kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,YES);
        CVPixelBufferRef output=make_buffer(4,2,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,YES);
        if(!source || !output){if(source)CVPixelBufferRelease(source);if(output)CVPixelBufferRelease(output);failures++;continue;}
        CVPixelBufferLockBaseAddress(source,0);
        uint8_t *y=CVPixelBufferGetBaseAddressOfPlane(source,0),*uv=CVPixelBufferGetBaseAddressOfPlane(source,1);
        size_t stride=CVPixelBufferGetBytesPerRowOfPlane(source,0);
        for(int row=0;row<2;row++)for(int col=0;col<4;col++)y[row*stride+col]=full?(col?255:0):(col?235:16);
        uv[0]=32;uv[1]=128;uv[2]=224;uv[3]=128;
        CVPixelBufferUnlockBaseAddress(source,0);
        CVBufferSetAttachment(source,kCVImageBufferChromaLocationTopFieldKey,left?kCVImageBufferChromaLocation_Left:kCVImageBufferChromaLocation_Center,kCVAttachmentMode_ShouldPropagate);
        if(!iive_nv12_normalize(engine,source,output,full,left))failures++;
        else {
            CVPixelBufferLockBaseAddress(output,kCVPixelBufferLock_ReadOnly);
            uint8_t *oy=CVPixelBufferGetBaseAddressOfPlane(output,0),*ouv=CVPixelBufferGetBaseAddressOfPlane(output,1);
            double chroma=left?32*0.75+224*0.25:32;
            double last=224;
            if(full){chroma=128+(chroma-128)*224.0/255;last=128+(last-128)*224.0/255;}
            if(abs(oy[0]-16)>1 || abs(oy[1]-235)>1 || fabs(ouv[0]-chroma)>1 ||
               fabs(ouv[2]-last)>1 || abs(ouv[1]-128)>1 || abs(ouv[3]-128)>1)failures++;
            CVPixelBufferUnlockBaseAddress(output,kCVPixelBufferLock_ReadOnly);
            CFTypeRef inputTag=CVBufferCopyAttachment(source,kCVImageBufferChromaLocationTopFieldKey,NULL);
            CFTypeRef outputTag=CVBufferCopyAttachment(output,kCVImageBufferChromaLocationTopFieldKey,NULL);
            CFTypeRef outputBottomTag=CVBufferCopyAttachment(output,kCVImageBufferChromaLocationBottomFieldKey,NULL);
            if(!inputTag || !CFEqual(inputTag,left?kCVImageBufferChromaLocation_Left:kCVImageBufferChromaLocation_Center) ||
               !outputTag || !CFEqual(outputTag,kCVImageBufferChromaLocation_Center) ||
               !outputBottomTag || !CFEqual(outputBottomTag,kCVImageBufferChromaLocation_Center))failures++;
            if(inputTag)CFRelease(inputTag);if(outputTag)CFRelease(outputTag);if(outputBottomTag)CFRelease(outputBottomTag);
        }
        CVPixelBufferRelease(source);CVPixelBufferRelease(output);
    }
    // Verify Display P3 primaries and sRGB transfer attachments are preserved across GPU normalization.
    CVPixelBufferRef p3Source=make_buffer(4,2,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,YES);
    CVPixelBufferRef p3Output=make_buffer(4,2,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,YES);
    if(p3Source && p3Output) {
        CVBufferSetAttachment(p3Source,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_P3_D65,kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(p3Source,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_sRGB,kCVAttachmentMode_ShouldPropagate);
        if(!iive_nv12_normalize(engine,p3Source,p3Output,false,true)) failures++;
        else {
            CFTypeRef prim=CVBufferCopyAttachment(p3Output,kCVImageBufferColorPrimariesKey,NULL);
            CFTypeRef trc=CVBufferCopyAttachment(p3Output,kCVImageBufferTransferFunctionKey,NULL);
            if(!prim || !CFEqual(prim,kCVImageBufferColorPrimaries_P3_D65) ||
               !trc || !CFEqual(trc,kCVImageBufferTransferFunction_sRGB)) failures++;
            if(prim)CFRelease(prim);if(trc)CFRelease(trc);
        }
    } else failures++;
    if(p3Source)CVPixelBufferRelease(p3Source);
    if(p3Output)CVPixelBufferRelease(p3Output);
    // Verify BT.601 -> BT.709 GPU conversion on pure Red (R=1,G=0,B=0) limited-range 8-bit NV12:
    // BT.601 limited: Y=81, Cb=90, Cr=240 -> BT.709 limited: Y=63, Cb=102, Cr=240.
    CVPixelBufferRef bt601Src=make_buffer(4,2,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,YES);
    CVPixelBufferRef bt709Dst=make_buffer(4,2,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,YES);
    if(bt601Src && bt709Dst) {
        CVPixelBufferLockBaseAddress(bt601Src,0);
        uint8_t *sy=CVPixelBufferGetBaseAddressOfPlane(bt601Src,0), *suv=CVPixelBufferGetBaseAddressOfPlane(bt601Src,1);
        size_t sStride=CVPixelBufferGetBytesPerRowOfPlane(bt601Src,0);
        for(int r=0;r<2;r++)for(int c=0;c<4;c++) sy[r*sStride+c]=81;
        suv[0]=90; suv[1]=240; suv[2]=90; suv[3]=240;
        CVPixelBufferUnlockBaseAddress(bt601Src,0);
        if(!iive_nv12_normalize_matrix(engine,bt601Src,bt709Dst,false,true,true)) failures++;
        else {
            CVPixelBufferLockBaseAddress(bt709Dst,kCVPixelBufferLock_ReadOnly);
            uint8_t *dy=CVPixelBufferGetBaseAddressOfPlane(bt709Dst,0), *duv=CVPixelBufferGetBaseAddressOfPlane(bt709Dst,1);
            if(abs((int)dy[0]-63)>1 || abs((int)duv[0]-102)>1 || abs((int)duv[1]-240)>1) failures++;
            CVPixelBufferUnlockBaseAddress(bt709Dst,kCVPixelBufferLock_ReadOnly);
            CFTypeRef mat=CVBufferCopyAttachment(bt709Dst,kCVImageBufferYCbCrMatrixKey,NULL);
            if(!mat || !CFEqual(mat,kCVImageBufferYCbCrMatrix_ITU_R_709_2)) failures++;
            if(mat)CFRelease(mat);
        }
    } else failures++;
    if(bt601Src)CVPixelBufferRelease(bt601Src);
    if(bt709Dst)CVPixelBufferRelease(bt709Dst);
    return failures;
}

static int test_p010_10bit(void *engine) {
    int failures=0;
    for(int full=0;full<2;full++)for(int left=0;left<2;left++) {
        CVPixelBufferRef source=make_buffer(4,2,full?kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,YES);
        CVPixelBufferRef output=make_buffer(4,2,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,YES);
        if(!source || !output){if(source)CVPixelBufferRelease(source);if(output)CVPixelBufferRelease(output);failures++;continue;}
        CVPixelBufferLockBaseAddress(source,0);
        uint8_t *yBytes=CVPixelBufferGetBaseAddressOfPlane(source,0),*uvBytes=CVPixelBufferGetBaseAddressOfPlane(source,1);
        size_t yStride=CVPixelBufferGetBytesPerRowOfPlane(source,0);
        for(int row=0;row<2;row++) {
            uint16_t *yRow=(uint16_t *)(yBytes + row*yStride);
            for(int col=0;col<4;col++) {
                uint16_t code10=full?(col?1023:0):(col?(235*4):(16*4));
                yRow[col]=(uint16_t)(code10 << 6);
            }
        }
        uint16_t *uv=(uint16_t *)uvBytes;
        uv[0]=(uint16_t)((32*4) << 6);
        uv[1]=(uint16_t)((128*4) << 6);
        uv[2]=(uint16_t)((224*4) << 6);
        uv[3]=(uint16_t)((128*4) << 6);
        CVPixelBufferUnlockBaseAddress(source,0);
        CVBufferSetAttachment(source,kCVImageBufferChromaLocationTopFieldKey,left?kCVImageBufferChromaLocation_Left:kCVImageBufferChromaLocation_Center,kCVAttachmentMode_ShouldPropagate);
        if(!iive_nv12_normalize(engine,source,output,full,left))failures++;
        else {
            CVPixelBufferLockBaseAddress(output,kCVPixelBufferLock_ReadOnly);
            uint8_t *oy=CVPixelBufferGetBaseAddressOfPlane(output,0),*ouv=CVPixelBufferGetBaseAddressOfPlane(output,1);
            double chroma10=left?(32*4)*0.75+(224*4)*0.25:(32*4);
            double last10=224*4;
            double expectedChroma=full?(128.0+(chroma10-512.0)*(224.0/1023.0)):(chroma10/4.0);
            double expectedLast=full?(128.0+(last10-512.0)*(224.0/1023.0)):(last10/4.0);
            if(abs(oy[0]-16)>1 || abs(oy[1]-235)>1 || fabs(ouv[0]-expectedChroma)>1.5 ||
               fabs(ouv[2]-expectedLast)>1.5 || abs(ouv[1]-128)>1 || abs(ouv[3]-128)>1) {
                fprintf(stderr,"P010 mismatch (full=%d,left=%d): oy=[%d,%d] ouv=[%d,%d,%d,%d] expectedChroma=%.1f expectedLast=%.1f\n",
                        full,left,oy[0],oy[1],ouv[0],ouv[1],ouv[2],ouv[3],expectedChroma,expectedLast);
                failures++;
            }
            CVPixelBufferUnlockBaseAddress(output,kCVPixelBufferLock_ReadOnly);
        }
        CVPixelBufferRelease(source);CVPixelBufferRelease(output);
    }
    return failures;
}

static void measure_p010_latency(void *engine, size_t w, size_t h, const char *label) {
    BOOL useMetal = (engine != NULL);
    CVPixelBufferRef source=make_buffer(w,h,kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,useMetal);
    CVPixelBufferRef dest=make_buffer(w,h,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,useMetal);
    if(!source || !dest) {
        if(source)CVPixelBufferRelease(source);
        if(dest)CVPixelBufferRelease(dest);
        return;
    }
    int iters=12;
    double gpuMs=-1.0;
    if(engine) {
        for(int i=0;i<3;i++) iive_nv12_normalize(engine,source,dest,false,true);
        CFTimeInterval t0=CACurrentMediaTime();
        for(int i=0;i<iters;i++) {
            iive_nv12_normalize(engine,source,dest,false,true);
        }
        gpuMs=(CACurrentMediaTime()-t0)*1000.0/iters;
    }

    CFTimeInterval t1=CACurrentMediaTime();
    for(int i=0;i<iters;i++) {
        CVPixelBufferLockBaseAddress(source,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferLockBaseAddress(dest,0);
        for(int p=0;p<2;p++) {
            size_t pw=CVPixelBufferGetWidthOfPlane(source,p)*(p==1?2:1);
            size_t ph=CVPixelBufferGetHeightOfPlane(source,p);
            const uint8_t *srcBase=CVPixelBufferGetBaseAddressOfPlane(source,p);
            uint8_t *dstBase=CVPixelBufferGetBaseAddressOfPlane(dest,p);
            size_t srcStride=CVPixelBufferGetBytesPerRowOfPlane(source,p);
            size_t dstStride=CVPixelBufferGetBytesPerRowOfPlane(dest,p);
            for(size_t r=0;r<ph;r++) {
                const uint16_t *sRow=(const uint16_t *)(srcBase+r*srcStride);
                uint8_t *dRow=dstBase+r*dstStride;
                for(size_t c=0;c<pw;c++) dRow[c]=(uint8_t)(sRow[c]>>8);
            }
        }
        CVPixelBufferUnlockBaseAddress(dest,0);
        CVPixelBufferUnlockBaseAddress(source,kCVPixelBufferLock_ReadOnly);
    }
    double cpuMs=(CACurrentMediaTime()-t1)*1000.0/iters;

    CFTimeInterval t2=CACurrentMediaTime();
    for(int i=0;i<iters;i++) {
        CVPixelBufferRef retained=CVPixelBufferRetain(source);
        CVPixelBufferRelease(retained);
    }
    double zeroCopyMs=(CACurrentMediaTime()-t2)*1000.0/iters;

    if(gpuMs>=0) {
        printf("P010 %s (%zux%zu) input_ms: shared-p010=%.4f ms | metal-normalized=%.3f ms | cpu-copy=%.3f ms\n",
               label,w,h,zeroCopyMs,gpuMs,cpuMs);
    } else {
        printf("P010 %s (%zux%zu) input_ms: shared-p010=%.4f ms | cpu-copy=%.3f ms (GPU device restricted in CLI sandbox)\n",
               label,w,h,zeroCopyMs,cpuMs);
    }
    CVPixelBufferRelease(source);
    CVPixelBufferRelease(dest);
}


// Independent RGB round-trip reference, including colored horizontal/vertical edges.
static double bounded(double v,double lo,double hi){return fmin(hi,fmax(lo,v));}
static double edgeChroma(int x,int y,int channel,bool full,bool ten) {
    int maxCode=ten?1023:255,mid=ten?512:128;
    int offset=((x+y+channel)%2 ? 1:-1)*(ten?180:45);
    return (mid+offset-mid)/(double)(full?maxCode:(ten?896:224));
}
static double edgeSample(double x,double y,int channel,bool full,bool ten) {
    x=bounded(x,0,3);y=bounded(y,0,1);
    int a=(int)floor(x),b=(int)floor(y),c=MIN(3,a+1),d=MIN(1,b+1);
    double fx=x-a,fy=y-b;
    return (1-fy)*((1-fx)*edgeChroma(a,b,channel,full,ten)+fx*edgeChroma(c,b,channel,full,ten))+
           fy*((1-fx)*edgeChroma(a,d,channel,full,ten)+fx*edgeChroma(c,d,channel,full,ten));
}
static void reference709(double y,double cb,double cr,double *oy,double *ocb,double *ocr) {
    double r=y+1.402*cr,b=y+1.772*cb,g=(y-0.299*r-0.114*b)/0.587;
    *oy=0.2126*r+0.7152*g+0.0722*b;
    *ocb=(b-*oy)/1.8556;*ocr=(r-*oy)/1.5748;
}
static int test_bt601_edges(void *engine) {
    int failures=0;
    for(int ten=0;ten<2;ten++)for(int full=0;full<2;full++)for(int left=0;left<2;left++) {
        OSType format=ten?(full?kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange):
                         (full?kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
        CVPixelBufferRef src=make_buffer(8,4,format,YES),dst=make_buffer(8,4,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,YES);
        if(!src||!dst){if(src)CFRelease(src);if(dst)CFRelease(dst);failures++;continue;}
        CVPixelBufferLockBaseAddress(src,0);
        for(int y=0;y<4;y++)for(int x=0;x<8;x++) {
            uint8_t *row=CVPixelBufferGetBaseAddressOfPlane(src,0)+y*CVPixelBufferGetBytesPerRowOfPlane(src,0);
            int value=(ten?300:75)+x*(ten?24:6)+y*(ten?16:4);
            if(ten)((uint16_t*)row)[x]=value<<6;else row[x]=value;
        }
        for(int y=0;y<2;y++)for(int x=0;x<4;x++)for(int c=0;c<2;c++) {
            uint8_t *row=CVPixelBufferGetBaseAddressOfPlane(src,1)+y*CVPixelBufferGetBytesPerRowOfPlane(src,1);
            int value=(ten?512:128)+((x+y+c)%2?1:-1)*(ten?180:45);
            if(ten)((uint16_t*)row)[x*2+c]=value<<6;else row[x*2+c]=value;
        }
        CVPixelBufferUnlockBaseAddress(src,0);
        if(!iive_nv12_normalize_matrix(engine,src,dst,full,left,true)){failures++;CFRelease(src);CFRelease(dst);continue;}
        CVPixelBufferLockBaseAddress(dst,kCVPixelBufferLock_ReadOnly);
        for(int y=0;y<4;y++)for(int x=0;x<8;x++) {
            double raw=(ten?300:75)+x*(ten?24:6)+y*(ten?16:4);
            double yn=full?raw/(ten?1023:255):(raw-(ten?64:16))/(ten?876:219);
            double u=edgeSample((x+.5)/2-.5+(left?.25:0),(y+.5)/2-.5,0,full,ten);
            double v=edgeSample((x+.5)/2-.5+(left?.25:0),(y+.5)/2-.5,1,full,ten),oy,ou,ov;
            reference709(yn,u,v,&oy,&ou,&ov);
            uint8_t *row=CVPixelBufferGetBaseAddressOfPlane(dst,0)+y*CVPixelBufferGetBytesPerRowOfPlane(dst,0);
            if(fabs(row[x]-(16+219*bounded(oy,0,1)))>1.1)failures++;
        }
        for(int y=0;y<2;y++)for(int x=0;x<4;x++) {
            double u=edgeSample(x+(left?.25:0),y,0,full,ten),v=edgeSample(x+(left?.25:0),y,1,full,ten),oy,ou,ov;
            reference709(.5,u,v,&oy,&ou,&ov);
            uint8_t *row=CVPixelBufferGetBaseAddressOfPlane(dst,1)+y*CVPixelBufferGetBytesPerRowOfPlane(dst,1);
            if(fabs(row[x*2]-(128+224*bounded(ou,-.5,.5)))>1.1 || fabs(row[x*2+1]-(128+224*bounded(ov,-.5,.5)))>1.1)failures++;
        }
        CVPixelBufferUnlockBaseAddress(dst,kCVPixelBufferLock_ReadOnly);
        CFRelease(src);CFRelease(dst);
    }
    printf("BT.601 colored edges NV12/P010 × limited/full × center/left: %s (%d failures)\n",failures?"FAIL":"PASS",failures);
    return failures;
}

int main(void) { @autoreleasepool {
    int mathFailures=verify_p010_reference_math();
    printf("P010 10-bit reference quantization/chroma math: %s (%d failures)\n",mathFailures?"FAIL":"PASS",mathFailures);
    void *engine=iive_nv12_create();
    if(!engine) {
        measure_p010_latency(NULL,1920,1080,"1080p");
        measure_p010_latency(NULL,3840,2160,"4K");
        return mathFailures?1:0;
    }
    int failures8=test_nv12_8bit(engine);
    int failures10=test_p010_10bit(engine);
    int failures=mathFailures+failures8+failures10+test_bt601_edges(engine);
    printf("NV12 8-bit limited/full × centered/left: %s (%d failures)\n",failures8?"FAIL":"PASS",failures8);
    printf("P010 10-bit limited/full × centered/left: %s (%d failures)\n",failures10?"FAIL":"PASS",failures10);
    if(!failures) {
        measure_p010_latency(engine,1920,1080,"1080p");
        measure_p010_latency(engine,3840,2160,"4K");
    }
    iive_nv12_destroy(engine);
    return failures?1:0;
}}
