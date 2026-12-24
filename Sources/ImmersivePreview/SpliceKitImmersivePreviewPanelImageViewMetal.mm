//
//  SpliceKitImmersivePreviewPanelImageViewMetal.mm
//  Defines the immersive preview shaders and initializes shared Metal resources.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

static NSString *sSKIPImmersivePreviewMetalPipelineError = nil;

NSString *SKIPImmersivePreviewMetalPipelineError(void) {
    return sSKIPImmersivePreviewMetalPipelineError;
}

static inline NSString *SKIPDescribeMetalError(NSError *error) {
    if (!error) return @"unknown error";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (error.localizedDescription.length > 0) {
        [parts addObject:error.localizedDescription];
    }
    if (error.localizedFailureReason.length > 0) {
        [parts addObject:error.localizedFailureReason];
    }
    id compileErrors = error.userInfo[@"MTLCompileErrorKey"];
    if ([compileErrors isKindOfClass:[NSArray class]] && [compileErrors count] > 0) {
        NSMutableArray<NSString *> *descriptions = [NSMutableArray array];
        for (id entry in (NSArray *)compileErrors) {
            NSString *description = [entry description];
            if (description.length > 0) [descriptions addObject:description];
        }
        if (descriptions.count > 0) {
            [parts addObject:[NSString stringWithFormat:@"compileErrors=%@", [descriptions componentsJoinedByString:@" | "]]];
        }
    }
    if (parts.count == 0) {
        [parts addObject:error.description ?: @"unknown error"];
    }
    return [parts componentsJoinedByString:@" | "];
}

static NSString * const kSKIPImmersivePreviewMetalSource =
@"#include <metal_stdlib>\n"
@"using namespace metal;\n"
@"struct VertexOut {\n"
@"    float4 position [[position]];\n"
@"    float2 uv;\n"
@"};\n"
@"struct PreviewUniforms {\n"
@"    uint drawableWidth;\n"
@"    uint drawableHeight;\n"
@"    uint sourceWidth;\n"
@"    uint sourceHeight;\n"
@"    uint eyeMode;\n"
@"    uint viewMode;\n"
@"    uint heroEyeIndex;\n"
@"    uint reserved;\n"
@"    float yawRadians;\n"
@"    float pitchRadians;\n"
@"    float fovRadians;\n"
@"    float gapFraction;\n"
@"};\n"
@"vertex VertexOut immersivePreviewVertex(uint vid [[vertex_id]]) {\n"
@"    const float2 positions[6] = {\n"
@"        float2(-1.0, -1.0), float2(-1.0,  1.0), float2( 1.0, -1.0),\n"
@"        float2( 1.0, -1.0), float2(-1.0,  1.0), float2( 1.0,  1.0)\n"
@"    };\n"
@"    const float2 uvs[6] = {\n"
@"        float2(0.0, 1.0), float2(0.0, 0.0), float2(1.0, 1.0),\n"
@"        float2(1.0, 1.0), float2(0.0, 0.0), float2(1.0, 0.0)\n"
@"    };\n"
@"    VertexOut out;\n"
@"    out.position = float4(positions[vid], 0.0, 1.0);\n"
@"    out.uv = uvs[vid];\n"
@"    return out;\n"
@"}\n"
@"static float2 fitContentUV(float2 uv, float drawableAspect, float targetAspect, thread bool &outside) {\n"
@"    outside = false;\n"
@"    float2 local = uv;\n"
@"    if (drawableAspect > targetAspect) {\n"
@"        float contentWidth = targetAspect / drawableAspect;\n"
@"        float x0 = (1.0 - contentWidth) * 0.5;\n"
@"        float x1 = x0 + contentWidth;\n"
@"        if (uv.x < x0 || uv.x > x1) {\n"
@"            outside = true;\n"
@"            return float2(0.0);\n"
@"        }\n"
@"        local.x = (uv.x - x0) / contentWidth;\n"
@"        local.y = uv.y;\n"
@"        return local;\n"
@"    }\n"
@"    float contentHeight = drawableAspect / targetAspect;\n"
@"    float y0 = (1.0 - contentHeight) * 0.5;\n"
@"    float y1 = y0 + contentHeight;\n"
@"    if (uv.y < y0 || uv.y > y1) {\n"
@"        outside = true;\n"
@"        return float2(0.0);\n"
@"    }\n"
@"    local.x = uv.x;\n"
@"    local.y = (uv.y - y0) / contentHeight;\n"
@"    return local;\n"
@"}\n"
@"static float2 extractEyeUV(float2 uv, constant PreviewUniforms &u, thread uint &eyeIndex, thread bool &outside) {\n"
@"    eyeIndex = u.heroEyeIndex == 0 ? 0 : 1;\n"
@"    outside = false;\n"
@"    if (u.eyeMode == 1) {\n"
@"        eyeIndex = 0;\n"
@"        return uv;\n"
@"    }\n"
@"    if (u.eyeMode == 2) {\n"
@"        eyeIndex = 1;\n"
@"        return uv;\n"
@"    }\n"
@"    if (u.eyeMode != 3) {\n"
@"        return uv;\n"
@"    }\n"
@"    float gap = clamp(u.gapFraction, 0.0, 0.35);\n"
@"    float eyeWidth = (1.0 - gap) * 0.5;\n"
@"    if (uv.x < eyeWidth) {\n"
@"        eyeIndex = 0;\n"
@"        return float2(uv.x / eyeWidth, uv.y);\n"
@"    }\n"
@"    if (uv.x > eyeWidth + gap) {\n"
@"        eyeIndex = 1;\n"
@"        return float2((uv.x - eyeWidth - gap) / eyeWidth, uv.y);\n"
@"    }\n"
@"    outside = true;\n"
@"    return float2(0.0);\n"
@"}\n"
@"static float2 fisheyeSampleUV(float2 viewUV, constant PreviewUniforms &u, bool latLongMode, thread bool &valid) {\n"
@"    const float kPi = 3.14159265359;\n"
@"    const float kHalfPi = 1.57079632679;\n"
@"    valid = false;\n"
@"    float yaw = u.yawRadians;\n"
@"    float pitch = u.pitchRadians;\n"
@"    float3 dir = float3(0.0, 0.0, 1.0);\n"
@"    if (latLongMode) {\n"
@"        float lon = (viewUV.x - 0.5) * kPi;\n"
@"        float lat = (0.5 - viewUV.y) * kPi;\n"
@"        dir = float3(cos(lat) * sin(lon), sin(lat), cos(lat) * cos(lon));\n"
@"    } else {\n"
@"        const float kMinViewportFov = 0.5235987756f;\n"
@"        const float kMaxViewportFov = 2.7925268032f;\n"
@"        float tanHalfFov = tan(clamp(u.fovRadians, kMinViewportFov, kMaxViewportFov) * 0.5f);\n"
@"        float ndcX = (viewUV.x * 2.0 - 1.0) * tanHalfFov;\n"
@"        float ndcY = (1.0 - viewUV.y * 2.0) * tanHalfFov;\n"
@"        dir = normalize(float3(ndcX, ndcY, 1.0));\n"
@"    }\n"
@"    float cosYaw = cos(yaw);\n"
@"    float sinYaw = sin(yaw);\n"
@"    float rotatedX = cosYaw * dir.x + sinYaw * dir.z;\n"
@"    float rotatedZ = -sinYaw * dir.x + cosYaw * dir.z;\n"
@"    float cosPitch = cos(pitch);\n"
@"    float sinPitch = sin(pitch);\n"
@"    float rotatedY = cosPitch * dir.y - sinPitch * rotatedZ;\n"
@"    rotatedZ = sinPitch * dir.y + cosPitch * rotatedZ;\n"
@"    rotatedZ = clamp(rotatedZ, -1.0, 1.0);\n"
@"    float theta = acos(rotatedZ);\n"
@"    if (theta > kHalfPi) {\n"
@"        return float2(0.0);\n"
@"    }\n"
@"    float phi = atan2(rotatedY, rotatedX);\n"
@"    float radial = theta / kHalfPi;\n"
@"    float radiusX = min((float)u.sourceWidth, (float)u.sourceHeight) / ((float)u.sourceWidth * 2.0);\n"
@"    float radiusY = min((float)u.sourceWidth, (float)u.sourceHeight) / ((float)u.sourceHeight * 2.0);\n"
@"    float2 sampleUV = float2(0.5 + cos(phi) * radial * radiusX,\n"
@"                            0.5 - sin(phi) * radial * radiusY);\n"
@"    if (any(sampleUV < 0.0) || any(sampleUV > 1.0)) {\n"
@"        return float2(0.0);\n"
@"    }\n"
@"    valid = true;\n"
@"    return sampleUV;\n"
@"}\n"
@"fragment float4 immersivePreviewFragment(VertexOut in [[stage_in]],\n"
@"                                         constant PreviewUniforms &u [[buffer(0)]],\n"
@"                                         texture2d<float> leftTexture [[texture(0)]],\n"
@"                                         texture2d<float> rightTexture [[texture(1)]]) {\n"
@"    constexpr sampler linearSampler(coord::normalized, address::clamp_to_zero, filter::linear);\n"
@"    float drawableAspect = max(1.0f, float(u.drawableWidth)) / max(1.0f, float(u.drawableHeight));\n"
@"    float singleAspect = (u.viewMode == 2) ? 2.0f : 1.0f;\n"
@"    float targetAspect = singleAspect;\n"
@"    if (u.eyeMode == 3) {\n"
@"        targetAspect = singleAspect * 2.0f + clamp(u.gapFraction, 0.0f, 0.35f);\n"
@"    }\n"
@"    bool outside = false;\n"
@"    float2 fittedUV = fitContentUV(in.uv, drawableAspect, targetAspect, outside);\n"
@"    if (outside) {\n"
@"        return float4(0.0, 0.0, 0.0, 1.0);\n"
@"    }\n"
@"    uint eyeIndex = 0;\n"
@"    float2 eyeUV = extractEyeUV(fittedUV, u, eyeIndex, outside);\n"
@"    if (outside) {\n"
@"        return float4(0.0, 0.0, 0.0, 1.0);\n"
@"    }\n"
@"    if (u.viewMode == 0) {\n"
@"        if (eyeIndex == 0) {\n"
@"            return leftTexture.sample(linearSampler, eyeUV);\n"
@"        }\n"
@"        return rightTexture.sample(linearSampler, eyeUV);\n"
@"    }\n"
@"    bool valid = false;\n"
@"    float2 sampleUV = fisheyeSampleUV(eyeUV, u, u.viewMode == 2, valid);\n"
@"    if (!valid) {\n"
@"        return float4(0.0, 0.0, 0.0, 1.0);\n"
@"    }\n"
@"    if (eyeIndex == 0) {\n"
@"        return leftTexture.sample(linearSampler, sampleUV);\n"
@"    }\n"
@"    return rightTexture.sample(linearSampler, sampleUV);\n"
@"}\n";

id<MTLDevice> SKIPImmersivePreviewMetalDevice(void) {
    static id<MTLDevice> device = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        device = MTLCreateSystemDefaultDevice();
        if (!device) {
            SpliceKit_log(@"[ImmersivePreview] Metal device unavailable");
        }
    });
    return device;
}

id<MTLRenderPipelineState> SKIPImmersivePreviewPipelineState(id<MTLDevice> device) {
    static id<MTLRenderPipelineState> pipelineState = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!device) return;
        sSKIPImmersivePreviewMetalPipelineError = nil;
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:kSKIPImmersivePreviewMetalSource
                                                      options:nil
                                                        error:&error];
        if (!library) {
            sSKIPImmersivePreviewMetalPipelineError = [NSString stringWithFormat:@"shader compilation failed: %@",
                                                      SKIPDescribeMetalError(error)];
            SpliceKit_log(@"[ImmersivePreview] Metal shader compilation failed: %@", sSKIPImmersivePreviewMetalPipelineError);
            return;
        }

        id<MTLFunction> vertexFunction = [library newFunctionWithName:@"immersivePreviewVertex"];
        id<MTLFunction> fragmentFunction = [library newFunctionWithName:@"immersivePreviewFragment"];
        if (!vertexFunction || !fragmentFunction) {
            sSKIPImmersivePreviewMetalPipelineError = [NSString stringWithFormat:@"shader functions unavailable vertex=%@ fragment=%@",
                                                      vertexFunction ? @"yes" : @"no",
                                                      fragmentFunction ? @"yes" : @"no"];
            SpliceKit_log(@"[ImmersivePreview] %@", sSKIPImmersivePreviewMetalPipelineError);
            return;
        }

        MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
        descriptor.vertexFunction = vertexFunction;
        descriptor.fragmentFunction = fragmentFunction;
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        pipelineState = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
        if (!pipelineState) {
            sSKIPImmersivePreviewMetalPipelineError = [NSString stringWithFormat:@"pipeline creation failed: %@",
                                                      SKIPDescribeMetalError(error)];
            SpliceKit_log(@"[ImmersivePreview] Metal pipeline creation failed: %@", sSKIPImmersivePreviewMetalPipelineError);
        }
    });
    return pipelineState;
}

id<MTLSamplerState> SKIPImmersivePreviewSamplerState(id<MTLDevice> device) {
    static id<MTLSamplerState> samplerState = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!device) return;
        MTLSamplerDescriptor *descriptor = [[MTLSamplerDescriptor alloc] init];
        descriptor.minFilter = MTLSamplerMinMagFilterLinear;
        descriptor.magFilter = MTLSamplerMinMagFilterLinear;
        descriptor.sAddressMode = MTLSamplerAddressModeClampToZero;
        descriptor.tAddressMode = MTLSamplerAddressModeClampToZero;
        samplerState = [device newSamplerStateWithDescriptor:descriptor];
    });
    return samplerState;
}
