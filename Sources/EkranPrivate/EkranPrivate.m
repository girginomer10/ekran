//
//  EkranPrivate.m
//  See EkranPrivate.h. All private symbols are resolved lazily; nothing is hard-linked.
//

#import "EkranPrivate.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <IOKit/graphics/IOGraphicsLib.h>
#import <IOKit/graphics/IOGraphicsTypes.h>

#ifndef kIOFBSetTransform
#define kIOFBSetTransform 0x00000400 /* from IOGraphicsTypesPrivate.h */
#endif

#pragma mark - Symbol resolution

static void *EKOpen(const char *path) {
    return dlopen(path, RTLD_LAZY | RTLD_GLOBAL);
}

static void *EKHandleCoreDisplay(void) {
    static void *h; static dispatch_once_t once;
    dispatch_once(&once, ^{ h = EKOpen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay"); });
    return h;
}
static void *EKHandleDisplayServices(void) {
    static void *h; static dispatch_once_t once;
    dispatch_once(&once, ^{ h = EKOpen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"); });
    return h;
}
static void *EKHandleSkyLight(void) {
    static void *h; static dispatch_once_t once;
    dispatch_once(&once, ^{ h = EKOpen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"); });
    return h;
}
static void EKLoadMonitorPanel(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ EKOpen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel"); });
}
static void EKLoadOSD(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ EKOpen("/System/Library/PrivateFrameworks/OSD.framework/OSD"); });
}
static void EKLoadSidecar(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ EKOpen("/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore"); });
}

/// Looks a symbol up in a specific image first, then globally.
static void *EKSym(void *handle, const char *name) {
    void *p = NULL;
    if (handle) p = dlsym(handle, name);
    if (!p) p = dlsym(RTLD_DEFAULT, name);
    return p;
}

#pragma mark - CoreGraphics private (CGS)

typedef CGError (*EKCGSConfigureDisplayEnabledFn)(CGDisplayConfigRef, CGDirectDisplayID, bool);
typedef CGError (*EKCGSGetNumberOfDisplayModesFn)(CGDirectDisplayID, int *);
typedef CGError (*EKCGSGetDisplayModeDescriptionOfLengthFn)(CGDirectDisplayID, int, void *, int);
typedef CGError (*EKCGSGetCurrentDisplayModeFn)(CGDirectDisplayID, int *);
typedef CGError (*EKCGSConfigureDisplayModeFn)(CGDisplayConfigRef, CGDirectDisplayID, int);

static EKCGSConfigureDisplayEnabledFn EKResolveConfigureDisplayEnabled(void) {
    static EKCGSConfigureDisplayEnabledFn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (EKCGSConfigureDisplayEnabledFn)EKSym(NULL, "CGSConfigureDisplayEnabled");
        if (!fn) fn = (EKCGSConfigureDisplayEnabledFn)EKSym(EKHandleSkyLight(), "SLSConfigureDisplayEnabled");
    });
    return fn;
}

bool EKHasConfigureDisplayEnabled(void) { return EKResolveConfigureDisplayEnabled() != NULL; }

CGError EKConfigureDisplayEnabled(CGDisplayConfigRef config, CGDirectDisplayID display, bool enabled) {
    EKCGSConfigureDisplayEnabledFn fn = EKResolveConfigureDisplayEnabled();
    if (!fn || !config) return kCGErrorFailure;
    return fn(config, display, enabled);
}

int EKCGSGetNumberOfDisplayModes(CGDirectDisplayID display) {
    EKCGSGetNumberOfDisplayModesFn fn = (EKCGSGetNumberOfDisplayModesFn)EKSym(NULL, "CGSGetNumberOfDisplayModes");
    if (!fn) return -1;
    int n = 0;
    if (fn(display, &n) != kCGErrorSuccess) return -1;
    return n;
}

int EKCGSGetCurrentDisplayModeNumber(CGDirectDisplayID display) {
    EKCGSGetCurrentDisplayModeFn fn = (EKCGSGetCurrentDisplayModeFn)EKSym(NULL, "CGSGetCurrentDisplayMode");
    if (!fn) return -1;
    int m = -1;
    if (fn(display, &m) != kCGErrorSuccess) return -1;
    return m;
}

// _CGSDisplayModeDescription is 212 (0xD4) bytes. Offsets verified on macOS 27.2:
//   0 modeNumber, 4 flags, 8 width(pt), 12 height(pt), 16 depth, 188 refresh (16.16 fixed),
//   200 pixelWidth, 204 pixelHeight, 208 density (float).
#define EK_CGS_MODE_DESC_SIZE 212

NSArray<NSDictionary<NSString *, NSNumber *> *> *EKCGSCopyAllDisplayModes(CGDirectDisplayID display) {
    EKCGSGetDisplayModeDescriptionOfLengthFn fn = (EKCGSGetDisplayModeDescriptionOfLengthFn)EKSym(NULL, "CGSGetDisplayModeDescriptionOfLength");
    int count = EKCGSGetNumberOfDisplayModes(display);
    if (!fn || count <= 0) return nil;
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    uint8_t buffer[256];
    for (int i = 0; i < count; i++) {
        memset(buffer, 0, sizeof(buffer));
        if (fn(display, i, buffer, EK_CGS_MODE_DESC_SIZE) != kCGErrorSuccess) continue;
        int32_t modeNumber, flags, width, height, depth, refreshFixed, pixelWidth, pixelHeight;
        float density;
        memcpy(&modeNumber, buffer + 0, 4);
        memcpy(&flags, buffer + 4, 4);
        memcpy(&width, buffer + 8, 4);
        memcpy(&height, buffer + 12, 4);
        memcpy(&depth, buffer + 16, 4);
        memcpy(&refreshFixed, buffer + 188, 4);
        memcpy(&pixelWidth, buffer + 200, 4);
        memcpy(&pixelHeight, buffer + 204, 4);
        memcpy(&density, buffer + 208, 4);
        if (pixelWidth <= 0 || pixelHeight <= 0) {
            pixelWidth = (int32_t)lround(width * (density > 0 ? density : 1));
            pixelHeight = (int32_t)lround(height * (density > 0 ? density : 1));
        }
        [result addObject:@{
            @"modeNumber": @(modeNumber),
            @"flags": @(flags),
            @"width": @(width),
            @"height": @(height),
            @"pixelWidth": @(pixelWidth),
            @"pixelHeight": @(pixelHeight),
            @"depth": @(depth),
            @"refreshRate": @((double)refreshFixed / 65536.0),
            @"density": @((double)density),
        }];
    }
    return result;
}

CGError EKCGSConfigureDisplayMode(CGDisplayConfigRef config, CGDirectDisplayID display, int modeNumber) {
    EKCGSConfigureDisplayModeFn fn = (EKCGSConfigureDisplayModeFn)EKSym(NULL, "CGSConfigureDisplayMode");
    if (!fn || !config) return kCGErrorFailure;
    return fn(config, display, modeNumber);
}

#pragma mark - SkyLight (HDR)

typedef bool (*EKSLSBoolDisplayFn)(CGDirectDisplayID);
typedef int (*EKSLSSetHDRFn)(CGDirectDisplayID, bool, int, int);

bool EKSLSDisplaySupportsHDR(CGDirectDisplayID display) {
    EKSLSBoolDisplayFn fn = (EKSLSBoolDisplayFn)EKSym(EKHandleSkyLight(), "SLSDisplaySupportsHDRMode");
    return fn ? fn(display) : false;
}

bool EKSLSDisplayIsHDREnabled(CGDirectDisplayID display) {
    EKSLSBoolDisplayFn fn = (EKSLSBoolDisplayFn)EKSym(EKHandleSkyLight(), "SLSDisplayIsHDRModeEnabled");
    return fn ? fn(display) : false;
}

int EKSLSDisplaySetHDREnabled(CGDirectDisplayID display, bool enabled) {
    EKSLSSetHDRFn fn = (EKSLSSetHDRFn)EKSym(EKHandleSkyLight(), "SLSDisplaySetHDRModeEnabled");
    if (!fn) return -1;
    return fn(display, enabled, 0, 0);
}

#pragma mark - CoreDisplay

typedef CFDictionaryRef (*EKCoreDisplayInfoFn)(CGDirectDisplayID);

CFDictionaryRef EKCoreDisplayCopyInfoDictionary(CGDirectDisplayID display) {
    EKCoreDisplayInfoFn fn = (EKCoreDisplayInfoFn)EKSym(EKHandleCoreDisplay(), "CoreDisplay_DisplayCreateInfoDictionary");
    if (!fn) return NULL;
    return fn(display);
}

#pragma mark - DisplayServices

typedef bool (*EKDSCanChangeFn)(CGDirectDisplayID);
typedef int (*EKDSGetBrightnessFn)(CGDirectDisplayID, float *);
typedef int (*EKDSSetBrightnessFn)(CGDirectDisplayID, float);
typedef void (*EKDSBrightnessChangedFn)(CGDirectDisplayID, double);

// Resolved once: a missing symbol would otherwise cost a full RTLD_DEFAULT walk on every call (brightness polling
// and key handling call these often).
static EKDSCanChangeFn EKDSCanChangePtr(void) {
    static EKDSCanChangeFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (EKDSCanChangeFn)EKSym(EKHandleDisplayServices(), "DisplayServicesCanChangeBrightness"); });
    return fn;
}

static EKDSGetBrightnessFn EKDSGetBrightnessPtr(void) {
    static EKDSGetBrightnessFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (EKDSGetBrightnessFn)EKSym(EKHandleDisplayServices(), "DisplayServicesGetBrightness"); });
    return fn;
}

static EKDSSetBrightnessFn EKDSSetBrightnessPtr(void) {
    static EKDSSetBrightnessFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (EKDSSetBrightnessFn)EKSym(EKHandleDisplayServices(), "DisplayServicesSetBrightness"); });
    return fn;
}

static EKDSBrightnessChangedFn EKDSBrightnessChangedPtr(void) {
    static EKDSBrightnessChangedFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (EKDSBrightnessChangedFn)EKSym(EKHandleDisplayServices(), "DisplayServicesBrightnessChanged"); });
    return fn;
}

bool EKDisplayServicesAvailable(void) {
    return EKDSGetBrightnessPtr() != NULL;
}

bool EKDisplayServicesCanChangeBrightness(CGDirectDisplayID display) {
    EKDSCanChangeFn fn = EKDSCanChangePtr();
    return fn ? fn(display) : false;
}

bool EKDisplayServicesGetBrightness(CGDirectDisplayID display, float *outBrightness) {
    EKDSGetBrightnessFn fn = EKDSGetBrightnessPtr();
    if (!fn || !outBrightness) return false;
    float value = -1;
    int err = fn(display, &value);
    if (err != 0 || value < 0) return false;
    *outBrightness = value;
    return true;
}

bool EKDisplayServicesSetBrightness(CGDirectDisplayID display, float brightness) {
    EKDSSetBrightnessFn fn = EKDSSetBrightnessPtr();
    if (!fn) return false;
    if (brightness < 0) brightness = 0;
    if (brightness > 1) brightness = 1;
    return fn(display, brightness) == 0;
}

bool EKDisplayServicesBrightnessChangedAvailable(void) {
    return EKDSBrightnessChangedPtr() != NULL;
}

void EKDisplayServicesBrightnessChanged(CGDirectDisplayID display, double brightness) {
    EKDSBrightnessChangedFn fn = EKDSBrightnessChangedPtr();
    if (fn) fn(display, brightness);
}

#pragma mark - IOAVService

typedef CFTypeRef (*EKIOAVCreateWithServiceFn)(CFAllocatorRef, io_service_t);
typedef IOReturn (*EKIOAVReadI2CFn)(CFTypeRef, uint32_t, uint32_t, void *, uint32_t);
typedef IOReturn (*EKIOAVWriteI2CFn)(CFTypeRef, uint32_t, uint32_t, void *, uint32_t);
typedef IOReturn (*EKIOAVCopyEDIDFn)(CFTypeRef, CFDataRef *);

CFTypeRef EKIOAVServiceCreateWithService(io_service_t service) {
    static EKIOAVCreateWithServiceFn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (EKIOAVCreateWithServiceFn)EKSym(NULL, "IOAVServiceCreateWithService"); });
    if (!fn || service == IO_OBJECT_NULL) return NULL;
    return fn(kCFAllocatorDefault, service);
}

IOReturn EKIOAVServiceReadI2C(CFTypeRef service, uint32_t chipAddress, uint32_t offset, void *outputBuffer, uint32_t outputBufferSize) {
    static EKIOAVReadI2CFn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (EKIOAVReadI2CFn)EKSym(NULL, "IOAVServiceReadI2C"); });
    if (!fn || !service) return kIOReturnUnsupported;
    return fn(service, chipAddress, offset, outputBuffer, outputBufferSize);
}

IOReturn EKIOAVServiceWriteI2C(CFTypeRef service, uint32_t chipAddress, uint32_t dataAddress, void *inputBuffer, uint32_t inputBufferSize) {
    static EKIOAVWriteI2CFn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (EKIOAVWriteI2CFn)EKSym(NULL, "IOAVServiceWriteI2C"); });
    if (!fn || !service) return kIOReturnUnsupported;
    return fn(service, chipAddress, dataAddress, inputBuffer, inputBufferSize);
}

CFDataRef EKIOAVServiceCopyEDID(CFTypeRef service) {
    static EKIOAVCopyEDIDFn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (EKIOAVCopyEDIDFn)EKSym(NULL, "IOAVServiceCopyEDID"); });
    if (!fn || !service) return NULL;
    CFDataRef data = NULL;
    if (fn(service, &data) != kIOReturnSuccess) {
        if (data) CFRelease(data);
        return NULL;
    }
    return data;
}

#pragma mark - Intel framebuffer helpers

typedef io_service_t (*EKCGDisplayIOServicePortFn)(CGDirectDisplayID);

io_service_t EKCGDisplayIOServicePort(CGDirectDisplayID display) {
    EKCGDisplayIOServicePortFn fn = (EKCGDisplayIOServicePortFn)EKSym(NULL, "CGDisplayIOServicePort");
    if (!fn) return IO_OBJECT_NULL;
    return fn(display);
}

bool EKIOKitRotateDisplay(CGDirectDisplayID display, int degrees) {
    io_service_t service = EKCGDisplayIOServicePort(display);
    if (service == IO_OBJECT_NULL) return false;
    IOOptionBits rotation;
    switch (((degrees % 360) + 360) % 360) {
        case 90: rotation = kIOScaleRotate90; break;
        case 180: rotation = kIOScaleRotate180; break;
        case 270: rotation = kIOScaleRotate270; break;
        default: rotation = kIOScaleRotate0; break;
    }
    IOOptionBits options = kIOFBSetTransform | (rotation << 16);
    return IOServiceRequestProbe(service, options) == kIOReturnSuccess;
}

#pragma mark - MonitorPanel

static id EKMPManagerInstance = nil;

bool EKMonitorPanelAvailable(void) {
    EKLoadMonitorPanel();
    return NSClassFromString(@"MPDisplayMgr") != nil;
}

void EKMPReset(void) {
    EKMPManagerInstance = nil;
}

static id EKMPManager(void) {
    if (EKMPManagerInstance) return EKMPManagerInstance;
    EKLoadMonitorPanel();
    Class cls = NSClassFromString(@"MPDisplayMgr");
    if (!cls) return nil;
    EKMPManagerInstance = [[cls alloc] init];
    return EKMPManagerInstance;
}

static int EKMPEnumerationDepth = 0;

void EKMPBeginEnumeration(void) {
    EKMPEnumerationDepth++;
}

void EKMPEndEnumeration(void) {
    if (EKMPEnumerationDepth > 0) EKMPEnumerationDepth--;
}

static id EKMPFindDisplay(id mgr, CGDirectDisplayID display) {
    SEL sel = NSSelectorFromString(@"displayWithID:");
    if ([mgr respondsToSelector:sel]) {
        id d = ((id (*)(id, SEL, int))objc_msgSend)(mgr, sel, (int)display);
        if (d) return d;
    }
    NSArray *displays = nil;
    @try { displays = [mgr valueForKey:@"displays"]; } @catch (__unused NSException *e) { displays = nil; }
    for (id d in displays) {
        int did = -1;
        @try { did = [[d valueForKey:@"displayID"] intValue]; } @catch (__unused NSException *e) { did = -1; }
        if ((CGDirectDisplayID)did == display) return d;
    }
    return nil;
}

static id EKMPDisplay(CGDirectDisplayID display) {
    id mgr = EKMPManager();
    if (!mgr) return nil;
    id d = EKMPFindDisplay(mgr, display);
    // Inside an enumeration the manager was just rebuilt (EKMPReset at the start of a refresh): a miss is final.
    if (d || EKMPEnumerationDepth > 0) return d;
    // Outside: the cached manager may predate this display (e.g. a virtual screen created a moment ago). Rebuild once
    // (an MPDisplayMgr rebuild costs ~30-90 ms of main-thread time, so never more than once per lookup).
    EKMPReset();
    mgr = EKMPManager();
    return mgr ? EKMPFindDisplay(mgr, display) : nil;
}

static BOOL EKMPBool(id obj, NSString *selectorName, BOOL fallback) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!obj || ![obj respondsToSelector:sel]) return fallback;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static int EKMPInt(id obj, NSString *selectorName, int fallback) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!obj || ![obj respondsToSelector:sel]) return fallback;
    return ((int (*)(id, SEL))objc_msgSend)(obj, sel);
}

static float EKMPFloat(id obj, NSString *selectorName, float fallback) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!obj || ![obj respondsToSelector:sel]) return fallback;
    return ((float (*)(id, SEL))objc_msgSend)(obj, sel);
}

static id EKMPObject(id obj, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!obj || ![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

NSDictionary<NSString *, id> *EKMPCopyDisplayProperties(CGDirectDisplayID display) {
    id d = EKMPDisplay(display);
    if (!d) return nil;
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    NSString *name = EKMPObject(d, @"displayName");
    if ([name isKindOfClass:[NSString class]]) dict[@"displayName"] = name;
    NSArray<NSString *> *boolKeys = @[@"isBuiltIn", @"isSidecarDisplay", @"isAirPlayDisplay", @"isAppleProDisplay",
                                      @"isSmartDisplay", @"isTV", @"isProjector", @"isHiDPI", @"isMirrored",
                                      @"isMirrorMaster", @"isForcedToMirror", @"hasRotationSensor",
                                      @"canChangeOrientation", @"hasHDRModes", @"preferHDRModes", @"hasPresets",
                                      @"supportsUnderscan", @"hasMultipleRates", @"hasZeroRate"];
    for (NSString *key in boolKeys) {
        SEL sel = NSSelectorFromString(key);
        if ([d respondsToSelector:sel]) dict[key] = @(EKMPBool(d, key, NO));
    }
    NSArray<NSString *> *intKeys = @[@"orientation", @"underscan", @"minUnderscan", @"maxUnderscan", @"aliasID", @"mirrorMasterDisplayID"];
    for (NSString *key in intKeys) {
        SEL sel = NSSelectorFromString(key);
        if ([d respondsToSelector:sel]) dict[key] = @(EKMPInt(d, key, 0));
    }
    id uuid = EKMPObject(d, @"uuid");
    if ([uuid isKindOfClass:[NSUUID class]]) dict[@"uuid"] = [(NSUUID *)uuid UUIDString];
    return dict;
}

static NSDictionary *EKMPModeDictionary(id m) {
    if (!m) return nil;
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"modeNumber"] = @(EKMPInt(m, @"modeNumber", -1));
    dict[@"width"] = @(EKMPInt(m, @"width", 0));
    dict[@"height"] = @(EKMPInt(m, @"height", 0));
    dict[@"pixelWidth"] = @(EKMPInt(m, @"pixelsWide", 0));
    dict[@"pixelHeight"] = @(EKMPInt(m, @"pixelsHigh", 0));
    double refresh = 0;
    id scan = EKMPObject(m, @"scanRate");
    if ([scan isKindOfClass:[NSNumber class]]) refresh = [(NSNumber *)scan doubleValue];
    if (refresh <= 0) refresh = (double)EKMPInt(m, @"refreshRate", 0);
    dict[@"refreshRate"] = @(refresh);
    dict[@"isHiDPI"] = @(EKMPBool(m, @"isHiDPI", NO));
    dict[@"isNative"] = @(EKMPBool(m, @"isNativeMode", NO));
    dict[@"isDefault"] = @(EKMPBool(m, @"isDefaultMode", NO));
    dict[@"isUserVisible"] = @(EKMPBool(m, @"isUserVisible", YES));
    dict[@"isSafeMode"] = @(EKMPBool(m, @"isSafeMode", NO));
    dict[@"isTVMode"] = @(EKMPBool(m, @"isTVMode", NO));
    dict[@"isInterlaced"] = @(EKMPBool(m, @"isInterlaced", NO));
    dict[@"isStretched"] = @(EKMPBool(m, @"isStretched", NO));
    dict[@"isProMotion"] = @(EKMPBool(m, @"isProMotion", NO));
    dict[@"isVRR"] = @(EKMPBool(m, @"isVRR", NO));
    dict[@"minRefreshRate"] = @((double)EKMPFloat(m, @"minRefreshRate", 0));
    NSString *res = EKMPObject(m, @"resolutionString");
    if ([res isKindOfClass:[NSString class]]) dict[@"resolutionString"] = res;
    return dict;
}

NSArray<NSDictionary<NSString *, id> *> *EKMPCopyAllModes(CGDirectDisplayID display) {
    id d = EKMPDisplay(display);
    NSArray *modes = EKMPObject(d, @"allModes");
    if (![modes isKindOfClass:[NSArray class]]) return nil;
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:modes.count];
    for (id m in modes) {
        NSDictionary *dict = EKMPModeDictionary(m);
        if (dict) [result addObject:dict];
    }
    return result;
}

int EKMPGetCurrentModeNumber(CGDirectDisplayID display) {
    id d = EKMPDisplay(display);
    id m = EKMPObject(d, @"currentMode");
    return m ? EKMPInt(m, @"modeNumber", -1) : -1;
}

int EKMPSetModeNumber(CGDirectDisplayID display, int modeNumber) {
    id d = EKMPDisplay(display);
    SEL sel = NSSelectorFromString(@"setModeNumber:");
    if (!d || ![d respondsToSelector:sel]) return -1;
    return ((int (*)(id, SEL, int))objc_msgSend)(d, sel, modeNumber);
}

bool EKMPCanChangeOrientation(CGDirectDisplayID display) {
    return EKMPBool(EKMPDisplay(display), @"canChangeOrientation", NO);
}

int EKMPGetOrientation(CGDirectDisplayID display) {
    id d = EKMPDisplay(display);
    return d ? EKMPInt(d, @"orientation", -1) : -1;
}

bool EKMPSetOrientation(CGDirectDisplayID display, int degrees) {
    id d = EKMPDisplay(display);
    SEL sel = NSSelectorFromString(@"setOrientation:");
    if (!d || ![d respondsToSelector:sel]) return false;
    int normalized = ((degrees % 360) + 360) % 360;
    ((void (*)(id, SEL, int))objc_msgSend)(d, sel, normalized);
    return true;
}

bool EKMPHasHDRModes(CGDirectDisplayID display) {
    return EKMPBool(EKMPDisplay(display), @"hasHDRModes", NO);
}

bool EKMPPrefersHDRModes(CGDirectDisplayID display) {
    return EKMPBool(EKMPDisplay(display), @"preferHDRModes", NO);
}

bool EKMPSetPrefersHDRModes(CGDirectDisplayID display, bool enabled) {
    id d = EKMPDisplay(display);
    SEL sel = NSSelectorFromString(@"setPreferHDRModes:");
    if (!d || ![d respondsToSelector:sel]) return false;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(d, sel, enabled ? YES : NO);
    return true;
}

NSArray<NSDictionary<NSString *, id> *> *EKMPCopyPresets(CGDirectDisplayID display) {
    id d = EKMPDisplay(display);
    if (!d || !EKMPBool(d, @"hasPresets", NO)) return @[];
    NSArray *presets = EKMPObject(d, @"presets");
    if (![presets isKindOfClass:[NSArray class]]) return @[];
    id active = EKMPObject(d, @"activePreset");
    NSUInteger activeIndex = NSNotFound;
    if (active) {
        SEL idxSel = NSSelectorFromString(@"presetIndex");
        if ([active respondsToSelector:idxSel]) activeIndex = ((NSUInteger (*)(id, SEL))objc_msgSend)(active, idxSel);
    }
    NSMutableArray *result = [NSMutableArray array];
    for (id p in presets) {
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        SEL idxSel = NSSelectorFromString(@"presetIndex");
        NSUInteger index = [p respondsToSelector:idxSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(p, idxSel) : 0;
        dict[@"index"] = @(index);
        NSString *name = EKMPObject(p, @"presetName");
        dict[@"name"] = [name isKindOfClass:[NSString class]] ? name : [NSString stringWithFormat:@"Preset %lu", (unsigned long)index];
        NSString *desc = EKMPObject(p, @"presetDescription");
        if ([desc isKindOfClass:[NSString class]]) dict[@"description"] = desc;
        SEL groupSel = NSSelectorFromString(@"presetGroup");
        if ([p respondsToSelector:groupSel]) dict[@"group"] = @(((long long (*)(id, SEL))objc_msgSend)(p, groupSel));
        dict[@"isValid"] = @(EKMPBool(p, @"isValid", YES));
        dict[@"isActive"] = @(activeIndex != NSNotFound && index == activeIndex);
        [result addObject:dict];
    }
    return result;
}

bool EKMPSetActivePreset(CGDirectDisplayID display, NSUInteger presetIndex) {
    id d = EKMPDisplay(display);
    NSArray *presets = EKMPObject(d, @"presets");
    SEL setSel = NSSelectorFromString(@"setActivePreset:");
    if (![presets isKindOfClass:[NSArray class]] || ![d respondsToSelector:setSel]) return false;
    SEL idxSel = NSSelectorFromString(@"presetIndex");
    for (id p in presets) {
        if (![p respondsToSelector:idxSel]) continue;
        if (((NSUInteger (*)(id, SEL))objc_msgSend)(p, idxSel) == presetIndex) {
            return ((BOOL (*)(id, SEL, id))objc_msgSend)(d, setSel, p);
        }
    }
    return false;
}

bool EKMPSetUnderscan(CGDirectDisplayID display, int underscan) {
    id d = EKMPDisplay(display);
    SEL sel = NSSelectorFromString(@"setUnderscan:");
    if (!d || ![d respondsToSelector:sel] || !EKMPBool(d, @"supportsUnderscan", NO)) return false;
    ((void (*)(id, SEL, int))objc_msgSend)(d, sel, underscan);
    return true;
}

#pragma mark - OSD

bool EKOSDAvailable(void) {
    EKLoadOSD();
    Class cls = NSClassFromString(@"OSDManager");
    return cls != nil && [cls respondsToSelector:NSSelectorFromString(@"sharedManager")];
}

void EKOSDShowImage(CGDirectDisplayID display, long long image, unsigned int filledChiclets, unsigned int totalChiclets, bool locked, unsigned int msecUntilFade) {
    if (!EKOSDAvailable()) return;
    Class cls = NSClassFromString(@"OSDManager");
    id mgr = ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(@"sharedManager"));
    SEL sel = NSSelectorFromString(@"showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:");
    if (!mgr || ![mgr respondsToSelector:sel]) return;
    ((void (*)(id, SEL, long long, unsigned int, unsigned int, unsigned int, unsigned int, unsigned int, BOOL))objc_msgSend)(
        mgr, sel, image, (unsigned int)display, 0x1F4u, msecUntilFade, filledChiclets, totalChiclets, locked ? YES : NO);
}

#pragma mark - Sidecar

static id EKSidecarManager(void) {
    EKLoadSidecar();
    Class cls = NSClassFromString(@"SidecarDisplayManager");
    SEL sharedSel = NSSelectorFromString(@"sharedManager");
    if (!cls || ![cls respondsToSelector:sharedSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(cls, sharedSel);
}

bool EKSidecarAvailable(void) {
    return EKSidecarManager() != nil;
}

static NSString *EKSidecarIdentifier(id device) {
    id ident = EKMPObject(device, @"identifier");
    if ([ident isKindOfClass:[NSUUID class]]) return [(NSUUID *)ident UUIDString];
    if ([ident isKindOfClass:[NSString class]]) return ident;
    return nil;
}

NSArray<NSDictionary<NSString *, id> *> *EKSidecarCopyDevices(void) {
    id mgr = EKSidecarManager();
    if (!mgr) return nil;
    NSArray *devices = EKMPObject(mgr, @"devices");
    NSArray *connected = EKMPObject(mgr, @"connectedDevices");
    NSMutableSet *connectedIDs = [NSMutableSet set];
    if ([connected isKindOfClass:[NSArray class]]) {
        for (id dev in connected) { NSString *i = EKSidecarIdentifier(dev); if (i) [connectedIDs addObject:i]; }
    }
    NSMutableArray *result = [NSMutableArray array];
    if (![devices isKindOfClass:[NSArray class]]) return result;
    for (id dev in devices) {
        NSString *ident = EKSidecarIdentifier(dev);
        if (!ident) continue;
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        dict[@"identifier"] = ident;
        NSString *name = EKMPObject(dev, @"name");
        dict[@"name"] = [name isKindOfClass:[NSString class]] ? name : @"iPad";
        NSString *model = EKMPObject(dev, @"model");
        if ([model isKindOfClass:[NSString class]]) dict[@"model"] = model;
        dict[@"isConnected"] = @([connectedIDs containsObject:ident]);
        [result addObject:dict];
    }
    return result;
}

static id EKSidecarDeviceWithIdentifier(id mgr, NSString *identifier) {
    NSArray *devices = EKMPObject(mgr, @"devices");
    if (![devices isKindOfClass:[NSArray class]]) return nil;
    for (id dev in devices) {
        if ([EKSidecarIdentifier(dev) isEqualToString:identifier]) return dev;
    }
    return nil;
}

static NSError *EKSidecarError(NSString *message) {
    return [NSError errorWithDomain:@"EkranSidecar" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

void EKSidecarConnect(NSString *identifier, void (^completion)(NSError * _Nullable error)) {
    id mgr = EKSidecarManager();
    id device = mgr ? EKSidecarDeviceWithIdentifier(mgr, identifier) : nil;
    SEL sel = NSSelectorFromString(@"connectToDevice:completion:");
    if (!device || ![mgr respondsToSelector:sel]) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(EKSidecarError(@"Sidecar device not available")); });
        return;
    }
    void (^block)(NSError *) = ^(NSError *error) { dispatch_async(dispatch_get_main_queue(), ^{ completion(error); }); };
    ((void (*)(id, SEL, id, id))objc_msgSend)(mgr, sel, device, block);
}

void EKSidecarDisconnect(NSString *identifier, void (^completion)(NSError * _Nullable error)) {
    id mgr = EKSidecarManager();
    id device = mgr ? EKSidecarDeviceWithIdentifier(mgr, identifier) : nil;
    SEL sel = NSSelectorFromString(@"disconnectFromDevice:completion:");
    if (!device || ![mgr respondsToSelector:sel]) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(EKSidecarError(@"Sidecar device not available")); });
        return;
    }
    void (^block)(NSError *) = ^(NSError *error) { dispatch_async(dispatch_get_main_queue(), ^{ completion(error); }); };
    ((void (*)(id, SEL, id, id))objc_msgSend)(mgr, sel, device, block);
}

#pragma mark - CGVirtualDisplay

// Interfaces verified by runtime introspection (macOS 27.2). Declared here only for message sends;
// classes are looked up with NSClassFromString so there is no link-time dependency.
@interface CGVirtualDisplayMode : NSObject
@property (readonly, nonatomic) uint32_t width;
@property (readonly, nonatomic) uint32_t height;
@property (readonly, nonatomic) double refreshRate;
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (strong, nonatomic) NSArray *modes;
@property (nonatomic) uint32_t hiDPI;
- (instancetype)init;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (strong, nonatomic) dispatch_queue_t queue;
@property (strong, nonatomic) NSString *name;
@property (nonatomic) uint32_t maxPixelsWide;
@property (nonatomic) uint32_t maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) uint32_t serialNum;
@property (nonatomic) uint32_t productID;
@property (nonatomic) uint32_t vendorID;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (copy, nonatomic) void (^terminationHandler)(id, id);
- (instancetype)init;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

bool EKVirtualDisplaySupported(void) {
    return NSClassFromString(@"CGVirtualDisplay") != nil
        && NSClassFromString(@"CGVirtualDisplayDescriptor") != nil
        && NSClassFromString(@"CGVirtualDisplaySettings") != nil
        && NSClassFromString(@"CGVirtualDisplayMode") != nil;
}

NSObject *EKVirtualDisplayCreate(NSString *name,
                                 uint32_t vendorID,
                                 uint32_t productID,
                                 uint32_t serialNumber,
                                 uint32_t maxPixelsWide,
                                 uint32_t maxPixelsHigh,
                                 CGSize sizeInMillimeters,
                                 void (^terminationHandler)(void)) {
    if (!EKVirtualDisplaySupported()) return nil;
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
    if (!descriptor) return nil;
    descriptor.queue = dispatch_get_main_queue();
    descriptor.name = name;
    descriptor.vendorID = vendorID;
    descriptor.productID = productID;
    descriptor.serialNum = serialNumber;
    descriptor.maxPixelsWide = maxPixelsWide;
    descriptor.maxPixelsHigh = maxPixelsHigh;
    descriptor.sizeInMillimeters = sizeInMillimeters;
    // sRGB / D65 primaries.
    descriptor.redPrimary = CGPointMake(0.6400, 0.3300);
    descriptor.greenPrimary = CGPointMake(0.3000, 0.6000);
    descriptor.bluePrimary = CGPointMake(0.1500, 0.0600);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    if (terminationHandler) {
        void (^handler)(void) = [terminationHandler copy];
        descriptor.terminationHandler = ^(id __unused a, id __unused b) {
            dispatch_async(dispatch_get_main_queue(), ^{ handler(); });
        };
    }
    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display || display.displayID == kCGNullDirectDisplay) return nil;
    return display;
}

bool EKVirtualDisplayApplyModes(NSObject *virtualDisplay, const EKVirtualDisplayModeSpec *modes, int count, bool hiDPI) {
    if (!virtualDisplay || !modes || count <= 0) return false;
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    if (!modeClass || !settingsClass) return false;
    NSMutableArray *modeObjects = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    for (int i = 0; i < count; i++) {
        if (modes[i].width == 0 || modes[i].height == 0) continue;
        CGVirtualDisplayMode *mode = [[modeClass alloc] initWithWidth:modes[i].width
                                                               height:modes[i].height
                                                          refreshRate:modes[i].refreshRate > 0 ? modes[i].refreshRate : 60.0];
        if (mode) [modeObjects addObject:mode];
    }
    if (modeObjects.count == 0) return false;
    CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.modes = modeObjects;
    return [(CGVirtualDisplay *)virtualDisplay applySettings:settings];
}

CGDirectDisplayID EKVirtualDisplayGetID(NSObject *virtualDisplay) {
    if (!virtualDisplay || ![virtualDisplay respondsToSelector:@selector(displayID)]) return kCGNullDirectDisplay;
    return [(CGVirtualDisplay *)virtualDisplay displayID];
}
