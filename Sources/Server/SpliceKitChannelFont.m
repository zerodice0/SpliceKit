//
//  SpliceKitChannelFont.m
//  Reads and writes title fonts by name. Final Cut Pro stores them as positions in its font menu.
//

#import "SpliceKitChannelsInternal.h"

// Room for a PCString. The size makes the compiler return it through memory, as C++ does.
typedef struct { void *fields[4]; } SpliceKitCxxString;

static struct {
    void (*create)(SpliceKitCxxString *, CFStringRef);
    void (*destroy)(SpliceKitCxxString *);
    CFStringRef (*text)(const SpliceKitCxxString *);
    SpliceKitCxxString (*read)(void *);
    void (*write)(void *, const SpliceKitCxxString *);
} sFont;

static void *SpliceKit_fontChannel(id channel) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sFont.create = dlsym(RTLD_DEFAULT, "_ZN8PCStringC1EPK10__CFString");
        sFont.destroy = dlsym(RTLD_DEFAULT, "_ZN8PCStringD1Ev");
        sFont.text = dlsym(RTLD_DEFAULT, "_ZNK8PCString6cf_strEv");
        sFont.read = dlsym(RTLD_DEFAULT, "_ZN17OZChannelFontBase20getValidatedFontNameEv");
        sFont.write = dlsym(RTLD_DEFAULT, "_ZN17OZChannelFontBase22setFontChannelWithNameERK8PCString");
    });
    if (!sFont.create || !sFont.destroy || !sFont.text || !sFont.read || !sFont.write) return NULL;
    return ((void *(*)(id, SEL))objc_msgSend)(channel, @selector(ozChannel));
}

NSString *SpliceKit_fontName(id channel) {
    void *font = SpliceKit_fontChannel(channel);
    if (!font) return nil;
    SpliceKitCxxString name = sFont.read(font);
    NSString *text = [(__bridge NSString *)sFont.text(&name) copy];
    sFont.destroy(&name);
    return text;
}

NSString *SpliceKit_writeFont(id channel, id value) {
    NSString *name = SpliceKit_jsonString(value);
    // Accept a PostScript name or a family name. Final Cut Pro replaces unknown names silently.
    NSFont *match = name.length ? [NSFont fontWithName:name size:12] : nil;
    if (!match) return [NSString stringWithFormat:@"No installed font is named '%@'", value];
    void *font = SpliceKit_fontChannel(channel);
    if (!font) return @"This version of Final Cut Pro cannot change title fonts";
    SpliceKitCxxString text = {0};
    sFont.create(&text, (__bridge CFStringRef)match.fontName);
    sFont.write(font, &text);
    sFont.destroy(&text);
    return nil;
}
