//
//  BRAWMERAWProcessorParameters.mm
//  Builds MediaExtension processing parameters from the probed adjustment values.
//

#import "BRAWMERAWProcessorInternal.h"

namespace {

static MERAWProcessingIntegerParameter *BRAWMERAWMakeIntegerParameter(NSString *name,
                                                                      NSString *key,
                                                                      NSString *description,
                                                                      NSInteger fallbackCurrent,
                                                                      NSInteger fallbackMinimum,
                                                                      NSInteger fallbackMaximum,
                                                                      NSInteger neutralValue,
                                                                      const BRAWMERAWNumericSeed &seed)
{
    NSInteger currentValue = seed.hasCurrent ? (NSInteger)llround(seed.current) : fallbackCurrent;
    NSInteger minimumValue = seed.hasRange ? (NSInteger)floor(seed.minimum) : fallbackMinimum;
    NSInteger maximumValue = seed.hasRange ? (NSInteger)ceil(seed.maximum) : fallbackMaximum;
    if (maximumValue < minimumValue) {
        NSInteger tmp = minimumValue;
        minimumValue = maximumValue;
        maximumValue = tmp;
    }
    currentValue = MIN(MAX(currentValue, minimumValue), maximumValue);
    NSInteger cameraValue = currentValue;

    MERAWProcessingIntegerParameter *parameter =
        [[MERAWProcessingIntegerParameter alloc] initWithName:name
                                                          key:key
                                                  description:description
                                                 initialValue:currentValue
                                                      maximum:maximumValue
                                                      minimum:minimumValue
                                                 neutralValue:neutralValue
                                                  cameraValue:cameraValue];
    parameter.enabled = !seed.readOnly;
    return parameter;
}

static MERAWProcessingFloatParameter *BRAWMERAWMakeFloatParameter(NSString *name,
                                                                  NSString *key,
                                                                  NSString *description,
                                                                  float fallbackCurrent,
                                                                  float fallbackMinimum,
                                                                  float fallbackMaximum,
                                                                  float neutralValue,
                                                                  const BRAWMERAWNumericSeed &seed)
{
    float currentValue = seed.hasCurrent ? (float)seed.current : fallbackCurrent;
    float minimumValue = seed.hasRange ? (float)seed.minimum : fallbackMinimum;
    float maximumValue = seed.hasRange ? (float)seed.maximum : fallbackMaximum;
    if (maximumValue < minimumValue) {
        float tmp = minimumValue;
        minimumValue = maximumValue;
        maximumValue = tmp;
    }
    currentValue = fminf(fmaxf(currentValue, minimumValue), maximumValue);
    float cameraValue = currentValue;

    MERAWProcessingFloatParameter *parameter =
        [[MERAWProcessingFloatParameter alloc] initWithName:name
                                                        key:key
                                                description:description
                                               initialValue:currentValue
                                                    maximum:maximumValue
                                                    minimum:minimumValue
                                               neutralValue:neutralValue
                                                cameraValue:cameraValue];
    parameter.enabled = !seed.readOnly;
    return parameter;
}

} // namespace

NSArray<MERAWProcessingParameter *> *BRAWMERAWBuildParameters(NSString *clipPath)
{
    BRAWMERAWProbeResult probeResult;
    if (clipPath.length) {
        BRAWMERAWProbeSDK(clipPath, &probeResult);
        SpliceKitBRAW::Log(@"rawproc",
                           @"Parameter probe path=%@ clipOpened=%d frameRead=%d error=%s",
                           clipPath,
                           probeResult.clipOpened,
                           probeResult.frameRead,
                           probeResult.error.c_str());
    }

    NSMutableArray<MERAWProcessingParameter *> *parameters = [NSMutableArray arrayWithCapacity:8];
    [parameters addObject:BRAWMERAWMakeIntegerParameter(@"ISO",
                                                        @"iso",
                                                        @"Sensor ISO",
                                                        800,
                                                        100,
                                                        25600,
                                                        800,
                                                        probeResult.iso)];
    [parameters addObject:BRAWMERAWMakeIntegerParameter(@"Color Temperature",
                                                        @"kelvin",
                                                        @"White balance in Kelvin",
                                                        5600,
                                                        2000,
                                                        10000,
                                                        5600,
                                                        probeResult.kelvin)];
    [parameters addObject:BRAWMERAWMakeFloatParameter(@"Tint",
                                                      @"tint",
                                                      @"Green / magenta white-balance tint",
                                                      0.0f,
                                                      -50.0f,
                                                      50.0f,
                                                      0.0f,
                                                      probeResult.tint)];
    [parameters addObject:BRAWMERAWMakeFloatParameter(@"Exposure",
                                                      @"exposure",
                                                      @"Exposure compensation in stops",
                                                      0.0f,
                                                      -5.0f,
                                                      5.0f,
                                                      0.0f,
                                                      probeResult.exposure)];
    [parameters addObject:BRAWMERAWMakeFloatParameter(@"Saturation",
                                                      @"saturation",
                                                      @"Color saturation",
                                                      1.0f,
                                                      0.0f,
                                                      2.0f,
                                                      1.0f,
                                                      probeResult.saturation)];
    [parameters addObject:BRAWMERAWMakeFloatParameter(@"Contrast",
                                                      @"contrast",
                                                      @"Tone-curve contrast",
                                                      1.0f,
                                                      0.0f,
                                                      2.0f,
                                                      1.0f,
                                                      probeResult.contrast)];
    [parameters addObject:BRAWMERAWMakeFloatParameter(@"Highlights",
                                                      @"highlights",
                                                      @"Highlight recovery / roll-off",
                                                      0.0f,
                                                      -1.0f,
                                                      1.0f,
                                                      0.0f,
                                                      probeResult.highlights)];
    [parameters addObject:BRAWMERAWMakeFloatParameter(@"Shadows",
                                                      @"shadows",
                                                      @"Shadow lift",
                                                      0.0f,
                                                      -1.0f,
                                                      1.0f,
                                                      0.0f,
                                                      probeResult.shadows)];
    return parameters;
}
