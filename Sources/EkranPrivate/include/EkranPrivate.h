//
//  EkranPrivate.h
//  Thin, crash-safe C/ObjC wrappers around PRIVATE macOS display APIs.
//
//  Every function resolves its symbol lazily (dlopen/dlsym or NSClassFromString) and degrades
//  gracefully when the API is missing: bool functions return false, pointer functions return NULL,
//  error-returning functions return a failure code. Nothing here is hard-linked, so the app still
//  launches if Apple removes a symbol.
//
//  Verified on macOS 27.2 (arm64) by runtime introspection:
//    - CGVirtualDisplay* classes (CoreGraphics)        - MPDisplayMgr/MPDisplay/MPDisplayMode/MPDisplayPreset (MonitorPanel)
//    - CGSConfigureDisplayEnabled, CGS mode functions  - SLSDisplay{Supports,Is,Set}HDRMode* (SkyLight)
//    - DisplayServices{Get,Set,CanChange}Brightness    - CoreDisplay_DisplayCreateInfoDictionary
//    - IOAVService{CreateWithService,ReadI2C,WriteI2C,CopyEDID} (IOKit)
//    - OSDManager (OSD), SidecarDisplayManager/SidecarDevice (SidecarCore)
//
//  THREADING: call the MonitorPanel (EKMP*), OSD and Sidecar functions on the MAIN thread.
//  IOAVService I2C calls block (tens of ms) — call them on a background queue.
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - CoreGraphics private (CGS)

/// True if CGSConfigureDisplayEnabled can be resolved.
bool EKHasConfigureDisplayEnabled(void);
/// Soft-disconnect (enabled=false) or reconnect (enabled=true) a display inside a
/// CGBeginDisplayConfiguration / CGCompleteDisplayConfiguration transaction.
/// Returns kCGErrorFailure (1000) when unavailable.
CGError EKConfigureDisplayEnabled(CGDisplayConfigRef config, CGDirectDisplayID display, bool enabled);

/// Number of CGS display modes (includes modes hidden from the public API). -1 if unavailable.
int EKCGSGetNumberOfDisplayModes(CGDirectDisplayID display);
/// Current CGS mode number (== CGDisplayModeGetIODisplayModeID of the current public mode). -1 if unavailable.
int EKCGSGetCurrentDisplayModeNumber(CGDirectDisplayID display);
/// All CGS modes as dictionaries. Keys (NSNumber): "modeNumber", "flags", "width", "height" (points),
/// "pixelWidth", "pixelHeight", "depth", "refreshRate" (double Hz), "density" (double, 2.0 = HiDPI).
NSArray<NSDictionary<NSString *, NSNumber *> *> * _Nullable EKCGSCopyAllDisplayModes(CGDirectDisplayID display);
/// Selects a CGS mode by number inside a configuration transaction.
CGError EKCGSConfigureDisplayMode(CGDisplayConfigRef config, CGDirectDisplayID display, int modeNumber);

#pragma mark - SkyLight (HDR)

bool EKSLSDisplaySupportsHDR(CGDirectDisplayID display);
bool EKSLSDisplayIsHDREnabled(CGDirectDisplayID display);
/// Fallback HDR toggle (signature not public; prefer EKMPSetPrefersHDRModes). Returns 0 on success, -1 if unavailable.
int EKSLSDisplaySetHDREnabled(CGDirectDisplayID display, bool enabled);

#pragma mark - CoreDisplay

/// CoreDisplay_DisplayCreateInfoDictionary. Keys include DisplayProductName ({locale: name}), DisplayVendorID,
/// DisplayProductID, DisplaySerialNumber, DisplayYearManufacture, DisplayWeekManufacture,
/// DisplayHorizontalImageSize/DisplayVerticalImageSize (mm), IODisplayLocation (IORegistry path of the framebuffer),
/// IODisplayEDID (Data, Intel), kCGDisplayIsVirtualDevice, kCGDisplayIsAirPlay, kDisplayTransportType,
/// kCGDisplaySupportsRotation, kCGDisplayPixelWidth/Height, kCGDisplayUUID.
CFDictionaryRef _Nullable EKCoreDisplayCopyInfoDictionary(CGDirectDisplayID display) CF_RETURNS_RETAINED;

#pragma mark - DisplayServices (built-in & Apple displays brightness)

bool EKDisplayServicesAvailable(void);
bool EKDisplayServicesCanChangeBrightness(CGDirectDisplayID display);
/// Returns true on success; brightness is 0...1.
bool EKDisplayServicesGetBrightness(CGDirectDisplayID display, float *outBrightness);
bool EKDisplayServicesSetBrightness(CGDirectDisplayID display, float brightness);
/// Asks the system to show/propagate a brightness change (used after SetBrightness so other UIs update). No-op if unavailable.
/// False on systems that no longer export DisplayServicesBrightnessChanged (e.g. macOS 27): skip the call there.
bool EKDisplayServicesBrightnessChangedAvailable(void);
void EKDisplayServicesBrightnessChanged(CGDirectDisplayID display, double brightness);

#pragma mark - IOAVService (Apple Silicon DDC/CI over the display's AV service)

/// Wraps IOAVServiceCreateWithService for a "DCPAVServiceProxy" registry entry. NULL if unavailable.
CFTypeRef _Nullable EKIOAVServiceCreateWithService(io_service_t service) CF_RETURNS_RETAINED;
/// IOAVServiceReadI2C — returns kIOReturnUnsupported if unavailable.
IOReturn EKIOAVServiceReadI2C(CFTypeRef service, uint32_t chipAddress, uint32_t offset, void *outputBuffer, uint32_t outputBufferSize);
/// IOAVServiceWriteI2C — returns kIOReturnUnsupported if unavailable.
IOReturn EKIOAVServiceWriteI2C(CFTypeRef service, uint32_t chipAddress, uint32_t dataAddress, void *inputBuffer, uint32_t inputBufferSize);
/// IOAVServiceCopyEDID — NULL if unavailable or failed.
CFDataRef _Nullable EKIOAVServiceCopyEDID(CFTypeRef service) CF_RETURNS_RETAINED;

#pragma mark - Intel framebuffer helpers (deprecated public APIs, resolved at runtime)

/// CGDisplayIOServicePort (deprecated; returns 0 on Apple Silicon or if unavailable). Do not release the result.
io_service_t EKCGDisplayIOServicePort(CGDirectDisplayID display);
/// Rotates via IOServiceRequestProbe(kIOFBSetTransform) on the framebuffer port (Intel only). degrees: 0/90/180/270.
bool EKIOKitRotateDisplay(CGDirectDisplayID display, int degrees);

#pragma mark - MonitorPanel (what System Settings > Displays uses). MAIN THREAD ONLY.

bool EKMonitorPanelAvailable(void);
/// Drops the cached MPDisplayMgr so the next call re-enumerates (call after display reconfiguration).
void EKMPReset(void);
/// Bracket a batch of EKMP* lookups made right after EKMPReset() (e.g. one display refresh): misses inside the
/// bracket do not rebuild the MonitorPanel manager again. Main thread only; calls may nest.
void EKMPBeginEnumeration(void);
void EKMPEndEnumeration(void);
/// Properties of the MPDisplay for `display` (NSNumber/NSString values), nil if not found. Keys:
/// displayName, isBuiltIn, isSidecarDisplay, isAirPlayDisplay, isAppleProDisplay, isSmartDisplay, isTV, isProjector,
/// isHiDPI, isMirrored, isMirrorMaster, isForcedToMirror, hasRotationSensor, canChangeOrientation, orientation,
/// hasHDRModes, preferHDRModes, hasPresets, supportsUnderscan, underscan, minUnderscan, maxUnderscan,
/// hasMultipleRates, hasZeroRate, aliasID, mirrorMasterDisplayID, uuid (NSString).
NSDictionary<NSString *, id> * _Nullable EKMPCopyDisplayProperties(CGDirectDisplayID display);
/// Every mode MonitorPanel knows (superset of the public list). Keys (NSNumber unless noted):
/// modeNumber, width, height, pixelWidth, pixelHeight, refreshRate (double), isHiDPI, isNative, isDefault,
/// isUserVisible, isSafeMode, isTVMode, isInterlaced, isStretched, isProMotion, isVRR, minRefreshRate (double),
/// resolutionString (NSString).
NSArray<NSDictionary<NSString *, id> *> * _Nullable EKMPCopyAllModes(CGDirectDisplayID display);
/// modeNumber of MPDisplay.currentMode, -1 if unknown.
int EKMPGetCurrentModeNumber(CGDirectDisplayID display);
/// MPDisplay setModeNumber: — returns the CGError-style result (0 == success), -1 if unavailable.
int EKMPSetModeNumber(CGDirectDisplayID display, int modeNumber);
bool EKMPCanChangeOrientation(CGDirectDisplayID display);
/// Degrees (0/90/180/270), -1 if unknown.
int EKMPGetOrientation(CGDirectDisplayID display);
bool EKMPSetOrientation(CGDirectDisplayID display, int degrees);
bool EKMPHasHDRModes(CGDirectDisplayID display);
bool EKMPPrefersHDRModes(CGDirectDisplayID display);
/// The System Settings "High Dynamic Range" switch.
bool EKMPSetPrefersHDRModes(CGDirectDisplayID display, bool enabled);
/// Reference presets (XDR displays / MacBook Pro Liquid Retina XDR / Studio Display). Keys: index (NSNumber),
/// name (NSString), description (NSString), group (NSNumber), isActive (NSNumber BOOL), isValid (NSNumber BOOL).
NSArray<NSDictionary<NSString *, id> *> * _Nullable EKMPCopyPresets(CGDirectDisplayID display);
bool EKMPSetActivePreset(CGDirectDisplayID display, NSUInteger presetIndex);
bool EKMPSetUnderscan(CGDirectDisplayID display, int underscan);

#pragma mark - OSD (native brightness/volume HUD). MAIN THREAD ONLY.

bool EKOSDAvailable(void);
/// image: 1 = brightness, 3 = volume, 4 = muted, 0 = none. Chiclets: e.g. filled 0...16 of total 16.
void EKOSDShowImage(CGDirectDisplayID display, long long image, unsigned int filledChiclets, unsigned int totalChiclets, bool locked, unsigned int msecUntilFade);

#pragma mark - Sidecar (iPad as display). MAIN THREAD ONLY.

bool EKSidecarAvailable(void);
/// Keys: identifier (NSString UUID), name (NSString), model (NSString), isConnected (NSNumber BOOL).
NSArray<NSDictionary<NSString *, id> *> * _Nullable EKSidecarCopyDevices(void);
/// Completion is called on the main queue. error is nil on success.
void EKSidecarConnect(NSString *identifier, void (^completion)(NSError * _Nullable error));
void EKSidecarDisconnect(NSString *identifier, void (^completion)(NSError * _Nullable error));

#pragma mark - CGVirtualDisplay (virtual screens)

typedef struct {
    uint32_t width;      // PIXELS
    uint32_t height;     // PIXELS
    double refreshRate;  // Hz
} EKVirtualDisplayModeSpec;

bool EKVirtualDisplaySupported(void);
/// Creates a virtual display. KEEP A STRONG REFERENCE to the returned object: releasing it destroys the display.
/// maxPixelsWide/High must be >= the largest mode (in pixels). sizeInMillimeters drives the reported DPI.
/// terminationHandler (optional) is called on the main queue if the system terminates the display.
NSObject * _Nullable EKVirtualDisplayCreate(NSString *name,
                                            uint32_t vendorID,
                                            uint32_t productID,
                                            uint32_t serialNumber,
                                            uint32_t maxPixelsWide,
                                            uint32_t maxPixelsHigh,
                                            CGSize sizeInMillimeters,
                                            void (^ _Nullable terminationHandler)(void));
/// Applies the mode list. Modes are in PIXELS. With hiDPI=true macOS additionally offers each mode as a
/// 2x HiDPI mode of half the size in points (e.g. 3840x2160 -> "looks like 1920x1080").
bool EKVirtualDisplayApplyModes(NSObject *virtualDisplay, const EKVirtualDisplayModeSpec *modes, int count, bool hiDPI);
/// Display ID assigned to the virtual display (kCGNullDirectDisplay if invalid).
CGDirectDisplayID EKVirtualDisplayGetID(NSObject *virtualDisplay);

NS_ASSUME_NONNULL_END
