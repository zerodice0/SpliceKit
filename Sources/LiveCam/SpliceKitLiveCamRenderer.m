//
//  SpliceKitLiveCamRenderer.m
//  Initializes the Core Image and Metal renderer and draws preview and recording overlays.
//

#import "SpliceKitLiveCamInternal.h"

static NSString * const kSpliceKitLiveCamMetalSource =
@"#include <CoreImage/CoreImage.h>\n"
@"using namespace metal;\n"
@"extern \"C\" { namespace coreimage {\n"
@"[[ stitchable ]] float2 vhsWarp(coreimage::destination dest, float time, float amount) {\n"
@"    float2 c = dest.coord();\n"
@"    float wobble = sin(c.y * 0.028 + time * 6.0) * amount * 18.0;\n"
@"    float jitter = sin(c.y * 0.19 + time * 31.0) * amount * 3.5;\n"
@"    return float2(c.x + wobble + jitter, c.y);\n"
@"}\n"
@"[[ stitchable ]] float2 liquidWarp(coreimage::destination dest, float time, float amount) {\n"
@"    float2 c = dest.coord();\n"
@"    float x = sin(c.y * 0.032 + time * 1.8) * amount * 28.0;\n"
@"    float y = cos(c.x * 0.024 + time * 1.3) * amount * 20.0;\n"
@"    return float2(c.x + x, c.y + y);\n"
@"}\n"
@"[[ stitchable ]] half4 rgbSplit(coreimage::sampler_h image, float dx, float dy) {\n"
@"    float2 c = image.coord();\n"
@"    half4 base = image.sample(c);\n"
@"    half4 red = image.sample(c + float2(dx, dy));\n"
@"    half4 blue = image.sample(c - float2(dx, dy));\n"
@"    return half4(red.r, base.g, blue.b, base.a);\n"
@"}\n"
@"[[ stitchable ]] half4 glitch(coreimage::sampler_h image, float time, float amount) {\n"
@"    float2 c = image.coord();\n"
@"    float band = floor(c.y / 18.0);\n"
@"    float shift = sin(band * 12.7 + time * 24.0) * amount * 36.0;\n"
@"    half4 color = image.sample(c + float2(shift, 0.0));\n"
@"    float swap = fract(band * 0.071 + time * 0.9);\n"
@"    if (swap > 0.84) {\n"
@"        color.rgb = color.bgr;\n"
@"    }\n"
@"    return color;\n"
@"}\n"
@"[[ stitchable ]] half4 thermal(coreimage::sampler_h image) {\n"
@"    float2 c = image.coord();\n"
@"    half4 color = image.sample(c);\n"
@"    half luma = dot(color.rgb, half3(0.299h, 0.587h, 0.114h));\n"
@"    half3 cold = half3(0.04h, 0.10h, 0.50h);\n"
@"    half3 mid = half3(1.0h, 0.48h, 0.02h);\n"
@"    half3 hot = half3(1.0h, 0.96h, 0.62h);\n"
@"    half3 palette = mix(cold, mid, smoothstep(0.12h, 0.58h, luma));\n"
@"    palette = mix(palette, hot, smoothstep(0.56h, 1.0h, luma));\n"
@"    return half4(palette, color.a);\n"
@"}\n"
@"[[ stitchable ]] half4 scanline(coreimage::sampler_h image, float strength, float time) {\n"
@"    float2 c = image.coord();\n"
@"    half4 color = image.sample(c);\n"
@"    float line = 0.62 + 0.38 * sin(c.y * 3.14159 + time * 3.0);\n"
@"    float flicker = 0.96 + 0.04 * sin(time * 21.0);\n"
@"    color.rgb *= half3(mix(1.0, line * flicker, strength));\n"
@"    return color;\n"
@"}\n"
@"[[ stitchable ]] float2 bulgeWarp(coreimage::destination dest, float amount, float width, float height) {\n"
@"    float2 c = dest.coord();\n"
@"    float2 center = float2(width * 0.5, height * 0.5);\n"
@"    float2 delta = c - center;\n"
@"    float radius = length(delta) / max(width, height);\n"
@"    float pull = 1.0 - amount * smoothstep(0.0, 0.8, radius);\n"
@"    return center + delta * pull;\n"
@"}\n"
@"// Joint bilateral mask refinement: re-weights mask samples by RGB similarity to the\n"
@"// guide pixel so the alpha boundary snaps to color edges in the source image.\n"
@"[[ stitchable ]] half4 maskRefine(coreimage::sampler_h mask, coreimage::sampler_h guide, float radius, float colorSigma) {\n"
@"    float2 mc = mask.coord();\n"
@"    float2 gc = guide.coord();\n"
@"    half3 centerRGB = guide.sample(gc).rgb;\n"
@"    half centerA = mask.sample(mc).r;\n"
@"    float invSigma = 1.0 / max(colorSigma * colorSigma, 1e-4);\n"
@"    float wSum = 0.0;\n"
@"    float aSum = 0.0;\n"
@"    for (int dy = -1; dy <= 1; dy++) {\n"
@"        for (int dx = -1; dx <= 1; dx++) {\n"
@"            float2 off = float2(float(dx), float(dy)) * radius;\n"
@"            half3 sRGB = guide.sample(gc + off).rgb;\n"
@"            half sA = mask.sample(mc + off).r;\n"
@"            half3 d = sRGB - centerRGB;\n"
@"            float colorD = float(dot(d, d));\n"
@"            float spatialD = float(dx * dx + dy * dy) * 0.18;\n"
@"            float w = exp(-(colorD * invSigma) - spatialD);\n"
@"            wSum += w;\n"
@"            aSum += w * float(sA);\n"
@"        }\n"
@"    }\n"
@"    half refined = (wSum > 1e-6) ? half(aSum / wSum) : centerA;\n"
@"    return half4(refined, refined, refined, 1.0h);\n"
@"}\n"
@"// Signed morphological op: positive = erode (shrink mask, kills halo);\n"
@"// negative = dilate (grow mask). Output is mixed with original by amount magnitude.\n"
@"[[ stitchable ]] half4 maskChoke(coreimage::sampler_h mask, float amount) {\n"
@"    float2 c = mask.coord();\n"
@"    float radius = abs(amount) * 6.0;\n"
@"    half center = mask.sample(c).r;\n"
@"    half acc = center;\n"
@"    for (int i = 0; i < 8; i++) {\n"
@"        float a = float(i) * 0.7853981633974483;\n"
@"        float2 o = float2(cos(a), sin(a)) * radius;\n"
@"        half s = mask.sample(c + o).r;\n"
@"        acc = (amount >= 0.0) ? min(acc, s) : max(acc, s);\n"
@"    }\n"
@"    return half4(acc, acc, acc, 1.0h);\n"
@"}\n"
@"// Spill suppression: at partial-alpha edge pixels, desaturate toward luma. Removes\n"
@"// color cast (e.g. green/blue room light bleeding into hair) so the comp reads clean.\n"
@"[[ stitchable ]] half4 spillSuppress(coreimage::sampler_h image, coreimage::sampler_h mask, float amount) {\n"
@"    half4 c = image.sample(image.coord());\n"
@"    half a = mask.sample(mask.coord()).r;\n"
@"    half edgeWeight = clamp(4.0h * a * (1.0h - a), 0.0h, 1.0h);\n"
@"    half luma = dot(c.rgb, half3(0.2126h, 0.7152h, 0.0722h));\n"
@"    half3 desat = mix(c.rgb, half3(luma), half(amount) * edgeWeight);\n"
@"    return half4(desat, c.a);\n"
@"}\n"
@"// Light wrap: bleed background color into the subject edge so the composite picks\n"
@"// up ambient color from the new background. Sells the cut on solid-color keys.\n"
@"[[ stitchable ]] half4 lightWrap(coreimage::sampler_h image, coreimage::sampler_h mask, coreimage::sampler_h background, float amount) {\n"
@"    half4 c = image.sample(image.coord());\n"
@"    half4 b = background.sample(background.coord());\n"
@"    half a = mask.sample(mask.coord()).r;\n"
@"    half wrapBand = smoothstep(0.55h, 0.95h, a) * (1.0h - smoothstep(0.95h, 1.0h, a));\n"
@"    half3 wrapped = c.rgb + b.rgb * wrapBand * half(amount);\n"
@"    return half4(min(wrapped, half3(1.0h)), c.a);\n"
@"}\n"
@"// Temporal EMA: blend previous and current mask. Kills per-frame Vision flicker.\n"
@"[[ stitchable ]] half4 maskTemporalBlend(coreimage::sampler_h current, coreimage::sampler_h previous, float factor) {\n"
@"    half a = mix(current.sample(current.coord()).r, previous.sample(previous.coord()).r, half(factor));\n"
@"    return half4(a, a, a, 1.0h);\n"
@"}\n"
@"} }\n";

CIColor *SpliceKitLiveCamBackgroundCIColor(NSString *key) {
    NSString *backgroundKey = key.length > 0 ? key : @"green";
    if ([backgroundKey isEqualToString:@"blue"]) {
        return [CIColor colorWithRed:0.04 green:0.22 blue:0.82 alpha:1.0];
    }
    return [CIColor colorWithRed:0.03 green:0.78 blue:0.20 alpha:1.0];
}

@implementation SpliceKitLiveCamMaskParams



@end

@implementation SpliceKitLiveCamOverlayCacheEntry



@end

@implementation SpliceKitLiveCamRenderer

- (instancetype)init {
    self = [super init];
    if (!self) return nil;

    _colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    _metalDevice = MTLCreateSystemDefaultDevice();
    if (_metalDevice) {
        _commandQueue = [_metalDevice newCommandQueue];
    }
    if (_commandQueue) {
        _ciContext = [CIContext contextWithMTLCommandQueue:_commandQueue options:@{
            kCIContextWorkingColorSpace: (__bridge id)_colorSpace,
            kCIContextOutputColorSpace: (__bridge id)_colorSpace,
            // Every camera frame has different inputs. Retaining Core Image's
            // transient intermediates only grows memory and cannot produce a
            // useful cache hit for this streaming workload.
            kCIContextCacheIntermediates: @NO,
        }];
        SpliceKit_log(@"[LiveCamEffects] Metal-backed CIContext ready on %@", _metalDevice.name ?: @"<unnamed>");
    } else {
        _ciContext = [CIContext contextWithOptions:@{
            kCIContextWorkingColorSpace: (__bridge id)_colorSpace,
            kCIContextOutputColorSpace: (__bridge id)_colorSpace,
            kCIContextCacheIntermediates: @NO,
        }];
        SpliceKit_log(@"[LiveCamEffects] Falling back to CPU/GL Core Image context");
    }

    _kernels = [NSMutableDictionary dictionary];
    _overlayCache = [NSMutableDictionary dictionary];
    _trailFrames = [NSMutableArray array];
    [self compileMetalKernelsIfPossible];
    return self;
}

- (void)dealloc {
    if (_maskHistoryPool) {
        CVPixelBufferPoolRelease(_maskHistoryPool);
        _maskHistoryPool = NULL;
    }
    if (_colorSpace) {
        CGColorSpaceRelease(_colorSpace);
        _colorSpace = nil;
    }
}

- (void)compileMetalKernelsIfPossible {
    if (@available(macOS 12.0, *)) {
        NSError *error = nil;
        NSArray<CIKernel *> *kernels = [CIKernel kernelsWithMetalString:kSpliceKitLiveCamMetalSource error:&error];
        if (kernels.count == 0 || error) {
            SpliceKit_log(@"[LiveCamEffects] Metal kernels unavailable: %@", error.localizedDescription ?: @"unknown error");
            return;
        }
        for (CIKernel *kernel in kernels) {
            if (kernel.name.length > 0) {
                self.kernels[kernel.name] = kernel;
            }
        }
        SpliceKit_log(@"[LiveCamEffects] Loaded Metal kernels: %@", [self.kernels.allKeys componentsJoinedByString:@", "]);
    }
}

- (CIImage *)applyWarpKernelNamed:(NSString *)name
                          toImage:(CIImage *)image
                        arguments:(NSArray<id> *)arguments {
    CIWarpKernel *kernel = (CIWarpKernel *)self.kernels[name];
    if (![kernel isKindOfClass:[CIWarpKernel class]]) return image;

    CGRect extent = image.extent;
    return [kernel applyWithExtent:extent
                       roiCallback:^CGRect(int index, CGRect destRect) {
                           return CGRectInset(destRect, -80.0, -80.0);
                       }
                        inputImage:image
                         arguments:arguments] ?: image;
}

- (CIImage *)applyColorKernelNamed:(NSString *)name
                           toImage:(CIImage *)image
                         arguments:(NSArray<id> *)arguments {
    // Despite the "Color" name, the method also handles general CIKernels so
    // stitchable Metal shaders that sample neighbor pixels (rgbSplit, glitch,
    // scanline, maskRefine, maskChoke) are not silently skipped.
    CIKernel *kernel = self.kernels[name];
    if (!kernel) return image;
    CIImage *result = nil;
    if ([kernel isKindOfClass:[CIColorKernel class]]) {
        result = [(CIColorKernel *)kernel applyWithExtent:image.extent arguments:arguments];
    } else {
        result = [kernel applyWithExtent:image.extent
                             roiCallback:^CGRect(int index, CGRect destRect) {
                                 return CGRectInset(destRect, -12.0, -12.0);
                             }
                               arguments:arguments];
    }
    return result ?: image;
}

- (CIImage *)noiseImageForExtent:(CGRect)extent alpha:(CGFloat)alpha monochrome:(BOOL)monochrome {
    CIImage *noise = [CIFilter filterWithName:@"CIRandomGenerator"].outputImage;
    if (!noise) return nil;
    noise = [noise imageByCroppingToRect:extent];
    if (monochrome) {
        noise = SpliceKitLiveCamApplyFilter(noise, @"CIColorControls", @{
            kCIInputSaturationKey: @0.0,
            kCIInputContrastKey: @1.35,
        });
    }
    noise = SpliceKitLiveCamApplyFilter(noise, @"CIColorMatrix", @{
        @"inputRVector": [CIVector vectorWithX:1 Y:0 Z:0 W:0],
        @"inputGVector": [CIVector vectorWithX:0 Y:1 Z:0 W:0],
        @"inputBVector": [CIVector vectorWithX:0 Y:0 Z:1 W:0],
        @"inputAVector": [CIVector vectorWithX:0 Y:0 Z:0 W:alpha],
    });
    return noise;
}

- (CIImage *)overlayImageForKind:(NSString *)kind
                            key:(NSString *)cacheKey
                           size:(CGSize)size
                      drawBlock:(void (^)(void))drawBlock {
    if (cacheKey.length == 0 || size.width <= 0 || size.height <= 0) return nil;
    SpliceKitLiveCamOverlayCacheEntry *entry = self.overlayCache[kind];
    if ([entry.key isEqualToString:cacheKey]) return entry.image;

    NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(size.width, size.height)];
    [image lockFocus];
    [[NSColor clearColor] setFill];
    NSRectFill(NSMakeRect(0, 0, size.width, size.height));
    if (drawBlock) drawBlock();
    [image unlockFocus];

    CGImageRef cgImage = [image CGImageForProposedRect:NULL context:nil hints:nil];
    if (!cgImage) return nil;

    CIImage *ciImage = [[CIImage alloc] initWithCGImage:cgImage];
    if (ciImage) {
        if (!entry) {
            entry = [[SpliceKitLiveCamOverlayCacheEntry alloc] init];
            self.overlayCache[kind] = entry;
        }
        entry.key = cacheKey;
        entry.image = ciImage;
    }
    return ciImage;
}

- (CIImage *)timestampOverlayForExtent:(CGRect)extent
                             timestamp:(NSString *)timestamp
                                  tint:(NSColor *)tint
                                prefix:(NSString *)prefix {
    NSString *text = prefix.length > 0
        ? [NSString stringWithFormat:@"%@ %@", prefix, timestamp ?: @""]
        : (timestamp ?: @"");
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%.0fx%.0f|%@",
                          text,
                          extent.size.width,
                          extent.size.height,
                          tint.description ?: @""];
    CIImage *overlay = [self overlayImageForKind:@"stamp" key:cacheKey size:extent.size drawBlock:^{
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: tint ?: [NSColor colorWithWhite:1 alpha:0.95],
            NSStrokeColorAttributeName: [NSColor colorWithWhite:0 alpha:0.4],
            NSStrokeWidthAttributeName: @-1.5,
        };
        [text drawAtPoint:NSMakePoint(18, 18) withAttributes:attrs];
    }];
    if (!overlay) return nil;
    return [overlay imageByCroppingToRect:extent];
}

- (CIImage *)recordingOverlayForExtent:(CGRect)extent timestamp:(NSString *)timestamp {
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%.0fx%.0f",
                          timestamp ?: @"", extent.size.width, extent.size.height];
    CIImage *overlay = [self overlayImageForKind:@"rec" key:cacheKey size:extent.size drawBlock:^{
        NSColor *red = [NSColor colorWithRed:0.98 green:0.21 blue:0.23 alpha:0.95];
        [red setFill];
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(18, extent.size.height - 30, 12, 12)];
        [dot fill];

        NSDictionary *recAttrs = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightBold],
            NSForegroundColorAttributeName: red,
        };
        [@"REC" drawAtPoint:NSMakePoint(36, extent.size.height - 33) withAttributes:recAttrs];

        if (timestamp.length > 0) {
            NSDictionary *timeAttrs = @{
                NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium],
                NSForegroundColorAttributeName: [NSColor colorWithWhite:1 alpha:0.92],
                NSStrokeColorAttributeName: [NSColor colorWithWhite:0 alpha:0.35],
                NSStrokeWidthAttributeName: @-1.2,
            };
            [timestamp drawAtPoint:NSMakePoint(extent.size.width - 140, extent.size.height - 33)
                     withAttributes:timeAttrs];
        }
    }];
    if (!overlay) return nil;
    return [overlay imageByCroppingToRect:extent];
}

// Checkerboard composited under transparent preview only — never written to disk.
// The recording path receives the original alpha-bearing image untouched.
- (CIImage *)previewCheckerboardForExtent:(CGRect)extent {
    CIFilter *checker = [CIFilter filterWithName:@"CICheckerboardGenerator"];
    [checker setValue:[CIVector vectorWithX:0 Y:0] forKey:kCIInputCenterKey];
    [checker setValue:[CIColor colorWithRed:0.18 green:0.18 blue:0.20 alpha:1.0] forKey:@"inputColor0"];
    [checker setValue:[CIColor colorWithRed:0.10 green:0.10 blue:0.12 alpha:1.0] forKey:@"inputColor1"];
    [checker setValue:@(MAX(8.0, MIN(extent.size.width, extent.size.height) / 36.0)) forKey:kCIInputWidthKey];
    [checker setValue:@(0.0) forKey:@"inputSharpness"];
    CIImage *board = checker.outputImage;
    if (!board) return nil;
    return [board imageByCroppingToRect:extent];
}

- (CIImage *)imageByCompositingOverPreviewCheckerboard:(CIImage *)alphaImage {
    if (!alphaImage) return nil;
    CGRect extent = alphaImage.extent;
    CIImage *board = [self previewCheckerboardForExtent:extent];
    if (!board) return alphaImage;
    return [[alphaImage imageByCompositingOverImage:board] imageByCroppingToRect:extent];
}

- (CIImage *)applyColorKernelNamed:(NSString *)name
                          toExtent:(CGRect)extent
                         arguments:(NSArray<id> *)arguments {
    CIKernel *kernel = self.kernels[name];
    if (!kernel) return nil;
    if ([kernel isKindOfClass:[CIColorKernel class]]) {
        return [(CIColorKernel *)kernel applyWithExtent:extent arguments:arguments];
    }
    return [kernel applyWithExtent:extent
                       roiCallback:^CGRect(int index, CGRect destRect) {
                           return CGRectInset(destRect, -16.0, -16.0);
                       }
                         arguments:arguments];
}

@end
