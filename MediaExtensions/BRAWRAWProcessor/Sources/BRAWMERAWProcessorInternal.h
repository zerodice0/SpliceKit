//
//  BRAWMERAWProcessorInternal.h
//  Declares the metadata probe and parameter builder shared by the RAW processor.
//

#ifndef BRAWMERAWProcessorInternal_h
#define BRAWMERAWProcessorInternal_h

#import <CoreMedia/CMFormatDescription.h>
#import <CoreVideo/CVBuffer.h>
#import <CoreVideo/CVPixelBuffer.h>
#import <Foundation/Foundation.h>
#import <MediaExtension/MEError.h>
#import <MediaExtension/MERAWProcessor.h>
#include <dispatch/dispatch.h>
#include <algorithm>
#include <cmath>
#include <string>
#include <vector>
#include "BRAWCommon.h"

struct BRAWMERAWNumericSeed {
    bool hasCurrent { false };
    double current { 0.0 };
    bool hasRange { false };
    double minimum { 0.0 };
    double maximum { 0.0 };
    bool readOnly { false };
};

struct BRAWMERAWProbeResult {
    bool clipOpened { false };
    bool frameRead { false };
    std::vector<uint32_t> isoList;
    BRAWMERAWNumericSeed iso;
    BRAWMERAWNumericSeed kelvin;
    BRAWMERAWNumericSeed tint;
    BRAWMERAWNumericSeed exposure;
    BRAWMERAWNumericSeed saturation;
    BRAWMERAWNumericSeed contrast;
    BRAWMERAWNumericSeed highlights;
    BRAWMERAWNumericSeed shadows;
    std::string error;
};

#pragma GCC visibility push(hidden)

// BRAWMERAWProcessorProbe.mm
BOOL BRAWMERAWProbeSDK(NSString *clipPath, BRAWMERAWProbeResult *probeResult);

// BRAWMERAWProcessorParameters.mm
NSArray<MERAWProcessingParameter *> *BRAWMERAWBuildParameters(NSString *clipPath);

#pragma GCC visibility pop

#endif
