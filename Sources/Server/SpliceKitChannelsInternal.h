//
//  SpliceKitChannelsInternal.h
//  Reads and writes any Final Cut Pro parameter channel.
//

#ifndef SpliceKitChannelsInternal_h
#define SpliceKitChannelsInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)

typedef id (*SpliceKitGetObject)(id, SEL);

// Calls an object getter, or returns nil when the object does not implement it.
id SpliceKit_channelObject(id object, SEL selector);
BOOL SpliceKit_channelBool(id object, SEL selector);

NSArray *SpliceKit_channelChildren(id channel);
// Always an array, also when the getter returns a set or is missing.
NSArray *SpliceKit_channelArray(id object, SEL selector);

unsigned int SpliceKit_channelID(id channel);
NSString *SpliceKit_channelPath(id channel, id root);
BOOL SpliceKit_channelIsHidden(id channel);
BOOL SpliceKit_channelIsLocked(id channel);

// group, compound, color, bool, integer, number, enum, text, data, media, button, curve, font or other.
NSString *SpliceKit_channelKind(id channel);
id SpliceKit_parameterValue(id channel, NSString *kind, CMTime time);
NSNumber *SpliceKit_optionValue(id channel, id label, NSUInteger index);

// Convert between stored numbers and the units shown in Final Cut Pro.
double SpliceKit_channelDisplayValue(id channel, double raw);
double SpliceKit_channelRawValue(id channel, double shown);

NSMutableDictionary *SpliceKit_describeChannel(id channel, NSString *path, NSString *label, CMTime time);

// A flat row for each parameter below `root`. `path` holds channel IDs; `label` holds names.
void SpliceKit_describeChannels(id root, NSString *path, NSString *label, BOOL includeHidden,
                                CMTime time, NSMutableArray *rows);

// Visits each channel below `root`. `chain` leads from the first folder to the channel itself.
void SpliceKit_walkChannels(id root, void (^visit)(id channel, NSArray *chain));
NSString *SpliceKit_chainPath(NSArray *chain);
NSString *SpliceKit_chainLabel(NSArray *chain);

// Finds a channel by ID path or by label. A label may omit leading groups when it stays unique.
id SpliceKit_findChannel(id root, NSString *address, NSString **path, NSString **error);

// Returns an error, or nil when the value was written.
NSString *SpliceKit_writeChannel(id channel, id value, CMTime time);

// The leaf curves of a channel, which own its keyframes.
NSArray *SpliceKit_channelCurves(id channel);
NSArray *SpliceKit_channelKeyframes(id channel, id item, id container);

CMTime SpliceKit_channelTime(id item, id container, double seconds);

// SpliceKitChannelMedia.m
NSString *SpliceKit_writeMedia(id channel, id value);

// SpliceKitEffectControls.m
// The effect stacks of a clip and of the media inside it.
NSArray *SpliceKit_itemStacks(id item);

// SpliceKitChannelData.m
id SpliceKit_dataValue(id channel, CMTime time);
NSString *SpliceKit_writeData(id channel, id value, CMTime time);

// SpliceKitChannelFont.m
NSString *SpliceKit_fontName(id channel);
NSString *SpliceKit_writeFont(id channel, id value);

#pragma GCC visibility pop

#endif
