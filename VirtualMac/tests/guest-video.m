// Exercise public VideoToolbox sessions in a macOS guest. CPU time is for
// this process only. Neither host services nor guest XPC workers are included.
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <stdatomic.h>
#include <time.h>

enum { Frames = 8 };
typedef struct {
    CMSampleBufferRef samples[Frames];
    atomic_int count, dropped, error;
    size_t width, height;
} Output;

static void encoded(void *ctx, void *source, OSStatus status,
                    VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    (void)source;
    Output *out = ctx;
    if (flags & kVTEncodeInfo_FrameDropped) out->dropped++;
    if (status) out->error = status;
    if (status || !sample || !CMSampleBufferDataIsReady(sample)) return;
    int i = out->count++;
    if (i < Frames) out->samples[i] = (CMSampleBufferRef)CFRetain(sample);
}

static void decoded(void *ctx, void *source, OSStatus status, VTDecodeInfoFlags flags,
                    CVImageBufferRef image, CMTime pts, CMTime duration) {
    (void)source; (void)pts; (void)duration;
    Output *out = ctx;
    if (flags & kVTDecodeInfo_FrameDropped) out->dropped++;
    if (status) out->error = status;
    if (!status && image && CVPixelBufferGetWidth(image) == out->width &&
        CVPixelBufferGetHeight(image) == out->height) out->count++;
}

static NSString *property(VTSessionRef session, CFStringRef key) {
    CFTypeRef value = NULL;
    OSStatus rc = VTSessionCopyProperty(session, key, NULL, &value);
    id obj = CFBridgingRelease(value);
    if (rc == kVTPropertyNotSupportedErr) return @"unsupported";
    if (rc) return [NSString stringWithFormat:@"error(%d)", (int)rc];
    if (!obj) return @"absent";
    if (CFGetTypeID((__bridge CFTypeRef)obj) == CFBooleanGetTypeID())
        return [obj boolValue] ? @"true" : @"false";
    if (key == kVTCompressionPropertyKey_EncoderID && [obj isKindOfClass:NSString.class])
        return obj;
    return @"unexpected-type";
}

// Check the bitstream profile, since accepting ProfileLevel alone isn't proof.
static int profileID(CMFormatDescriptionRef desc, BOOL hevc) {
    NSDictionary *atoms = (__bridge NSDictionary *)CMFormatDescriptionGetExtension(
        desc, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    NSData *config = atoms[hevc ? @"hvcC" : @"avcC"];
    if (![config isKindOfClass:NSData.class] || config.length < 2) return -1;
    return ((const uint8_t *)config.bytes)[1] & (hevc ? 31 : 255);
}

static CVPixelBufferRef frame(size_t w, size_t h, OSType format, int index) {
    CVPixelBufferRef b = NULL;
    NSDictionary *attrs = @{(__bridge id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    CVReturn rc = CVPixelBufferCreate(NULL, w, h, format, (__bridge CFDictionaryRef)attrs, &b);
    if (rc || !b || CVPixelBufferLockBaseAddress(b, 0)) {
        if (b) CVPixelBufferRelease(b);
        return NULL;
    }
    BOOL ten = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    for (size_t p = 0; p < 2; p++) {
        uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(b, p);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(b, p);
        for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(b, p); y++) {
            uint8_t *line = base + stride * y;
            unsigned level = p ? 128 : 32 + (y / 8 + index * 12) % 180;
            if (ten) {
                for (size_t x = 0; x < w; x++) ((uint16_t *)line)[x] = level << 8;
            } else {
                memset(line, level, w);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(b, 0);
    return b;
}

static double seconds(clockid_t clock) {
    struct timespec t;
    clock_gettime(clock, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static BOOL result(const char *op, BOOL strict, OSStatus creation, OSStatus status, Output *out,
                   NSString *hw, double start, double cpu) {
    double wall = seconds(CLOCK_MONOTONIC) - start;
    printf("%s %s create=%d status=%d callback=%d frames=%d dropped=%d hw=%s wall_ms=%.2f cpu_ms=%.2f\n",
           op, strict ? "require" : "allow", (int)creation, (int)status, out->error, out->count,
           out->dropped, hw.UTF8String, wall * 1000,
           (seconds(CLOCK_PROCESS_CPUTIME_ID) - cpu) * 1000);
    BOOL valid = !status && !out->error && out->count == Frames && !out->dropped;
    return valid && !(strict && [hw isEqual:@"false"]);
}

static BOOL decode(Output *input, BOOL strict) {
    Output out = {.width=input->width, .height=input->height};
    VTDecompressionOutputCallbackRecord cb = {decoded, &out};
    VTDecompressionSessionRef dec = NULL;
    CFStringRef key = strict ? kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder
                             : kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder;
    NSDictionary *spec = @{(__bridge id)key:@YES};
    double start = seconds(CLOCK_MONOTONIC), cpu = seconds(CLOCK_PROCESS_CPUTIME_ID);
    OSStatus rc = VTDecompressionSessionCreate(NULL,
        CMSampleBufferGetFormatDescription(input->samples[0]),
        (__bridge CFDictionaryRef)spec, NULL, &cb, &dec);
    OSStatus creation = rc;
    NSString *hw = @"no-session";
    if (dec) {
        for (int i = 0; !rc && i < Frames; i++)
            rc = VTDecompressionSessionDecodeFrame(dec, input->samples[i], 0, NULL, NULL);
        OSStatus finish = VTDecompressionSessionFinishDelayedFrames(dec);
        OSStatus wait = VTDecompressionSessionWaitForAsynchronousFrames(dec);
        rc = rc ?: finish ?: wait;
        hw = property(dec, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder);
        VTDecompressionSessionInvalidate(dec);
        CFRelease(dec);
    }
    return result("decode", strict, creation, rc, &out, hw, start, cpu);
}

static BOOL encode(Output *out, CMVideoCodecType codec, CFStringRef profile, OSType fmt,
                   BOOL strict, NSDictionary *names) {
    VTCompressionSessionRef enc = NULL;
    CFStringRef key = strict ? kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder
                             : kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder;
    NSDictionary *spec = @{(__bridge id)key:@YES};
    double start = seconds(CLOCK_MONOTONIC), cpu = seconds(CLOCK_PROCESS_CPUTIME_ID);
    OSStatus rc = VTCompressionSessionCreate(NULL, (int)out->width, (int)out->height,
        codec, (__bridge CFDictionaryRef)spec, NULL, NULL, encoded, out, &enc);
    OSStatus creation = rc;
    NSString *hw = @"no-session";
    if (enc) {
        if (!rc) rc = VTSessionSetProperty(enc, kVTCompressionPropertyKey_ProfileLevel, profile);
        for (int i = 0; !rc && i < Frames; i++) {
            CVPixelBufferRef b = frame(out->width, out->height, fmt, i);
            if (!b) { fprintf(stderr, "Cannot allocate input frame\n"); exit(1); }
            rc = VTCompressionSessionEncodeFrame(enc, b, CMTimeMake(i,30), CMTimeMake(1,30),
                                                  NULL, NULL, NULL);
            CVPixelBufferRelease(b);
        }
        OSStatus finish = VTCompressionSessionCompleteFrames(enc, kCMTimeInvalid);
        if (!rc) rc = finish;
        hw = property(enc, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder);
        NSString *eid = property(enc, kVTCompressionPropertyKey_EncoderID);
        printf("id=%s name=%s ", eid.UTF8String, [names[eid] UTF8String] ?: "unlisted");
        VTCompressionSessionInvalidate(enc);
        CFRelease(enc);
    }
    return result("encode", strict, creation, rc, out, hw, start, cpu);
}

static BOOL test(size_t width, CMVideoCodecType codec, CFStringRef profile,
                 OSType format, int expected, NSDictionary *names, BOOL require) {
    size_t height = width == 1280 ? 720 : 1080;
    printf("\n%zux%zu %s %c%c%c%c advertised_decode=%d\n", width, height,
           [(__bridge NSString *)profile UTF8String], format >> 24, (format >> 16) & 255,
           (format >> 8) & 255, format & 255, VTIsHardwareDecodeSupported(codec));
    BOOL ok = YES;
    for (int strict = 0; strict <= 1; strict++) {
        Output out = {.width=width, .height=height};
        BOOL completed = encode(&out, codec, profile, format, strict, names);
        if (completed) {
            int actual = profileID(CMSampleBufferGetFormatDescription(out.samples[0]),
                                   codec == kCMVideoCodecType_HEVC);
            printf("profile_id=%d expected=%d\n", actual, expected);
            if (actual != expected) ok = NO;
            // Decode the same samples twice, even if a hardware encoder is unavailable.
            if (!strict) {
                BOOL normal = decode(&out, NO);
                BOOL hardware = decode(&out, YES);
                if (!normal || (require && !hardware)) ok = NO;
            }
        } else if (!strict || require) ok = NO;
        for (int i = 0; i < Frames; i++) if (out.samples[i]) CFRelease(out.samples[i]);
    }
    return ok;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        BOOL require = argc == 2 && !strcmp(argv[1], "--require-hardware");
        if (argc != 1 && !require) {
            fprintf(stderr, "usage: %s [--require-hardware]\n", argv[0]);
            return 64;
        }
        CFArrayRef list = NULL;
        OSStatus rc = VTCopyVideoEncoderList(NULL, &list);
        if (rc || !list) { fprintf(stderr, "encoder list failed (%d)\n", (int)rc); return 1; }
        NSMutableDictionary *names = [NSMutableDictionary dictionary];
        for (NSDictionary *entry in CFBridgingRelease(list)) {
            NSNumber *codec = entry[(__bridge id)kVTVideoEncoderList_CodecType];
            if (codec.unsignedIntValue != kCMVideoCodecType_H264 &&
                codec.unsignedIntValue != kCMVideoCodecType_HEVC) continue;
            NSString *eid = entry[(__bridge id)kVTVideoEncoderList_EncoderID];
            NSString *name = entry[(__bridge id)kVTVideoEncoderList_EncoderName];
            NSNumber *hw = entry[(__bridge id)kVTVideoEncoderList_IsHardwareAccelerated];
            if (eid && name) names[eid] = name;
            printf("listed=%s hardware=%s\n", eid.UTF8String ?: "unknown",
                   hw ? (hw.boolValue ? "true" : "false") : "absent");
        }
        BOOL ok = YES;
        for (int w = 1280; w <= 1920; w += 640) {
            for (int full = 0; full <= 1; full++) {
                OSType fmt = full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                  : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
                ok &= test(w, kCMVideoCodecType_H264, kVTProfileLevel_H264_Baseline_AutoLevel, fmt, 66, names, require);
                ok &= test(w, kCMVideoCodecType_H264, kVTProfileLevel_H264_Main_AutoLevel, fmt, 77, names, require);
                ok &= test(w, kCMVideoCodecType_H264, kVTProfileLevel_H264_High_AutoLevel, fmt, 100, names, require);
                ok &= test(w, kCMVideoCodecType_HEVC, kVTProfileLevel_HEVC_Main_AutoLevel, fmt, 1, names, require);
            }
            ok &= test(w, kCMVideoCodecType_HEVC, kVTProfileLevel_HEVC_Main10_AutoLevel,
                       kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 2, names, require);
        }
        return ok ? 0 : 1;
    }
}
