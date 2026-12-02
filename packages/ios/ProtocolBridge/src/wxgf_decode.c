#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <stdbool.h>
#include <stdint.h>

enum { MAX_EDGE = 16384, PREVIEW_EDGE = 1440, LONG_PREVIEW_EDGE = 4096, MAX_SAMPLE = 13 * 1024 * 1024 };

static bool matching_edge(size_t actual, uint32_t canvas) {
    return actual >= canvas && actual <= canvas + (canvas & 1u) && actual <= MAX_EDGE;
}

static void decoded(void *ref, void *frame, OSStatus status, VTDecodeInfoFlags flags,
                    CVImageBufferRef image, CMTime pts, CMTime duration) {
    (void)frame; (void)pts; (void)duration;
    CVPixelBufferRef *result = ref;
    if (status == noErr && !(flags & kVTDecodeInfo_FrameDropped) && image && !*result)
        *result = CVPixelBufferRetain(image);
}

// Box scaling keeps the RGB buffer bounded and does not expose the native
// decoder's padded row layout or metadata to Rust.
static bool copy_rgb(CVPixelBufferRef image, uint32_t w, uint32_t h, uint8_t *rgb,
                     size_t capacity, uint32_t *out_w, uint32_t *out_h) {
    const size_t width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image);
    if (!matching_edge(width, w) || !matching_edge(height, h)
        || CVPixelBufferGetPixelFormatType(image) != kCVPixelFormatType_32BGRA
        || CVPixelBufferIsPlanar(image)) return false;
    const size_t longest = width > height ? width : height;
    const size_t shortest = width < height ? width : height;
    const size_t max_long = (longest > shortest * 2) ? LONG_PREVIEW_EDGE : PREVIEW_EDGE;
    const size_t max_short = PREVIEW_EDGE;
    size_t scaled_w = width;
    size_t scaled_h = height;
    if (longest > max_long || shortest > max_short) {
        double s_long = (double)max_long / (double)longest;
        double s_short = (double)max_short / (double)shortest;
        double scale = s_long < s_short ? s_long : s_short;
        scaled_w = (size_t)(width * scale);
        scaled_h = (size_t)(height * scale);
    }
    if (!scaled_w) scaled_w = 1;
    if (!scaled_h) scaled_h = 1;
    while (scaled_w * scaled_h * 3 > capacity && (scaled_w > 1 || scaled_h > 1)) {
        scaled_w = scaled_w * 3 / 4;
        scaled_h = scaled_h * 3 / 4;
        if (!scaled_w) scaled_w = 1;
        if (!scaled_h) scaled_h = 1;
    }
    if (scaled_w * scaled_h * 3 > capacity ||
        CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return false;
    const uint8_t *base = CVPixelBufferGetBaseAddress(image);
    const size_t stride = CVPixelBufferGetBytesPerRow(image);
    if (!base || stride < width * 4 || stride > SIZE_MAX / height) {
        CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
        return false;
    }
    for (size_t y = 0; y < scaled_h; ++y) {
        const size_t y0 = y * height / scaled_h, y1 = (y + 1) * height / scaled_h;
        for (size_t x = 0; x < scaled_w; ++x) {
            const size_t x0 = x * width / scaled_w, x1 = (x + 1) * width / scaled_w;
            unsigned r = 0, g = 0, b = 0;
            for (size_t sy = y0; sy < y1; ++sy)
                for (size_t sx = x0; sx < x1; ++sx) {
                    const uint8_t *pixel = base + sy * stride + sx * 4;
                    b += pixel[0]; g += pixel[1]; r += pixel[2];
                }
            const size_t n = (y1 - y0) * (x1 - x0);
            *rgb++ = (uint8_t)(r / n); *rgb++ = (uint8_t)(g / n); *rgb++ = (uint8_t)(b / n);
        }
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    *out_w = (uint32_t)scaled_w;
    *out_h = (uint32_t)scaled_h;
    return true;
}

// Called synchronously with checked parameter sets and one complete, sized
// random-access picture. All CF objects and decoder work end before return.
int xm_decode_wxgf_still(const uint8_t *const *sets, const size_t *sizes, size_t set_count,
                        const uint8_t *sample, size_t sample_size, uint32_t width, uint32_t height,
                        uint8_t *rgb, size_t capacity, uint32_t *out_w, uint32_t *out_h) {
    if (!sets || !sizes || set_count < 3 || set_count > 32 || !sample || !sample_size
        || sample_size > MAX_SAMPLE || !width || !height || width > MAX_EDGE || height > MAX_EDGE
        || !rgb || !out_w || !out_h) return 0;

    bool success = false;
    CMVideoFormatDescriptionRef format = NULL;
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef frame = NULL;
    VTDecompressionSessionRef session = NULL;
    CVPixelBufferRef pixels = NULL;
    CFNumberRef pixel_type = NULL;
    CFDictionaryRef attributes = NULL;
    VTDecompressionOutputCallbackRecord callback = { decoded, &pixels };
    const int32_t bgra = kCVPixelFormatType_32BGRA;
    if (CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, set_count, sets, sizes,
                                                           4, NULL, &format) != noErr) goto end;
    const CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format);
    if (dimensions.width < 1 || dimensions.height < 1
        || !matching_edge((size_t)dimensions.width, width)
        || !matching_edge((size_t)dimensions.height, height)) goto end;
    pixel_type = CFNumberCreate(NULL, kCFNumberSInt32Type, &bgra);
    if (!pixel_type) goto end;
    const void *keys[] = { kCVPixelBufferPixelFormatTypeKey };
    const void *values[] = { pixel_type };
    attributes = CFDictionaryCreate(NULL, keys, values, 1,
                                    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!attributes || VTDecompressionSessionCreate(NULL, format, NULL, attributes,
                                                     &callback, &session) != noErr) goto end;
    // Keep the borrowed Rust sample alive until the session is drained.
    if (CMBlockBufferCreateWithMemoryBlock(NULL, (void *)sample, sample_size, kCFAllocatorNull,
                                          NULL, 0, sample_size, 0, &block) != kCMBlockBufferNoErr) goto end;
    if (CMSampleBufferCreateReady(NULL, block, format, 1, 0, NULL,
                                  1, &sample_size, &frame) != noErr) goto end;
    const OSStatus decode_status = VTDecompressionSessionDecodeFrame(session, frame, 0, NULL, NULL);
    const OSStatus wait_status = VTDecompressionSessionWaitForAsynchronousFrames(session);
    if (decode_status == noErr && wait_status == noErr && pixels)
        success = copy_rgb(pixels, width, height, rgb, capacity, out_w, out_h);
end:
    if (session) { VTDecompressionSessionInvalidate(session); CFRelease(session); }
    if (pixels) CVPixelBufferRelease(pixels);
    if (frame) CFRelease(frame);
    if (block) CFRelease(block);
    if (attributes) CFRelease(attributes);
    if (pixel_type) CFRelease(pixel_type);
    if (format) CFRelease(format);
    return success ? 1 : 0;
}
