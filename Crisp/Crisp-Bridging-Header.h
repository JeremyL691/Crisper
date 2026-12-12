//
//  Crisp-Bridging-Header.h
//  Crisp
//
//  Private API declarations for CGVirtualDisplay and IOAVService.
//  Property names verified against Chromium's virtual_display_mac_util.mm.
//

#ifndef Crisp_Bridging_Header_h
#define Crisp_Bridging_Header_h

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/pwr_mgt/IOPM.h>

// Exported directly from macOS SDK <IOKit/pwr_mgt/IOPM.h> (0xE0034100) so Swift never hand-codes it.
static inline uint32_t CrispIOPMMessageClamshellStateChange(void) {
    return (uint32_t)kIOPMMessageClamshellStateChange;
}

// MARK: - CGVirtualDisplay Private API (macOS 14+)

@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic) CGSize   sizeInMillimeters;
@property (nonatomic) uint32_t maxPixelsWide;
@property (nonatomic) uint32_t maxPixelsHigh;
@property (nonatomic) NSPoint  whitePoint;
@property (nonatomic) NSPoint  redPrimary;
@property (nonatomic) NSPoint  greenPrimary;
@property (nonatomic) NSPoint  bluePrimary;
@property (nonatomic) dispatch_queue_t queue;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint32_t vendorID;
@property (nonatomic) uint32_t productID;
@property (nonatomic) uint32_t serialNum;
@property (nonatomic, copy, nullable) void (^terminationHandler)(id _Nullable, id _Nullable);
- (void)setDispatchQueue:(dispatch_queue_t _Nullable)queue;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width
                       height:(NSUInteger)height
                  refreshRate:(double)refreshRate;
@property (nonatomic, readonly) NSUInteger width;
@property (nonatomic, readonly) NSUInteger height;
@property (nonatomic, readonly) double     refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) BOOL hiDPI;
@property (nonatomic, copy) NSArray *modes;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end

// MARK: - CGSDisplayMode (advanced resolution switching)

typedef struct {
    uint32_t modeID;
    uint32_t width;
    uint32_t height;
    uint32_t depth;
    double   refreshRate;
    uint32_t flags;        // bit 0x20000 = HiDPI
} CGSDisplayMode;

typedef int CGSConnectionID_t;
// arg1 is a CONFIG TOKEN from CGBeginDisplayConfiguration, NOT the connection id:
// passing the connection id segfaults in checkCapacity() on macOS 26. Sequence:
// CGBeginDisplayConfiguration -> this -> CGCompleteDisplayConfiguration.
extern CGError CGSConfigureDisplayMode(CGDisplayConfigRef config, CGDirectDisplayID display, int32_t modeNumber);
extern CGSConnectionID_t CGSMainConnectionID(void);

// CGDisplayCopyAllDisplayModes hides GPU-scaled HiDPI variants that collide
// with a real EDID timing; this private list still carries them. Layout
// reverse-engineered, offsets verified at runtime. modeNumber == ioDisplayModeID
// (pass to CGSConfigureDisplayMode).
typedef struct {
    uint32_t modeNumber;   // 0
    uint32_t flags;        // 4, bit 0x40000000 = unusable (isUsableForDesktopGUI == false)
    uint32_t width;        // 8   logical
    uint32_t height;       // 12  logical
    uint32_t depth;        // 16
    uint32_t dc2[42];      // 20
    uint16_t dc3;          // 188
    uint16_t freq;         // 190 refresh in Hz
    uint32_t dc4[4];       // 192
    float    density;      // 208 backing scale, 2.0 = HiDPI
} CGSDisplayModeDescription;   // 212 bytes

extern CGError CGSGetNumberOfDisplayModes(CGDirectDisplayID display, int *nModes);
extern CGError CGSGetDisplayModeDescriptionOfLength(CGDirectDisplayID display, int idx,
                                                    CGSDisplayModeDescription *mode, int length);

// MARK: - SkyLight Private API (physical display disconnect/reconnect, Apple Silicon)

// Enable/disable an individual display inside a CGBeginDisplayConfiguration transaction.
// On Apple Silicon (macOS 13+) disabling performs a true hardware disconnect (identical to
// clamshell): the display is removed from CGGetOnlineDisplayList / CGGetActiveDisplayList.
extern CGError SLSConfigureDisplayEnabled(CGDisplayConfigRef config,
                                          CGDirectDisplayID display,
                                          bool enabled);

// Enumerates ALL displays including ones disabled via SLSConfigureDisplayEnabled. Required to
// recover a disabled display's ID for reconnect, since CGGetOnlineDisplayList omits it.
extern CGError SLSGetDisplayList(uint32_t maxDisplays,
                                 CGDirectDisplayID *displays,
                                 uint32_t *displayCount);

// Sets a display's rotation (public CGDisplayRotation only reads it); the old
// IOServiceRequestProbe route does nothing on a DCP-driven display. Takes
// degrees (0, 90, 180, 270), outside any CGBeginDisplayConfiguration transaction.
extern CGError SLSSetDisplayRotation(CGDirectDisplayID display, int rotation);

// MARK: - IOAVService Private API (Apple Silicon DDC)

// A CF object: Create returns it +1, so Swift takes it with takeRetainedValue() and ARC releases it.
typedef CFTypeRef IOAVServiceRef;
extern IOAVServiceRef IOAVServiceCreate(CFAllocatorRef allocator);
extern IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef allocator, io_service_t service);
extern IOReturn IOAVServiceReadI2C(IOAVServiceRef service,
                                   uint32_t chipAddress,
                                   uint32_t offset,
                                   void *outputBuffer,
                                   uint32_t outputBufferSize);
extern IOReturn IOAVServiceWriteI2C(IOAVServiceRef service,
                                    uint32_t chipAddress,
                                    uint32_t dataAddress,
                                    void *inputBuffer,
                                    uint32_t inputBufferSize);

// MARK: - AppleSMC Kernel Interface Struct (80-byte ABI, arm64 + x86_64)

#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint8_t  major;
    uint8_t  minor;
    uint8_t  build;
    uint8_t  reserved[1];
    uint16_t release;
} CrispSMCKeyDataVers_t;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} CrispSMCKeyDataPLimitData_t;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t  dataAttributes;
} CrispSMCKeyDataKeyInfo_t;

typedef struct {
    uint32_t                    key;
    CrispSMCKeyDataVers_t       vers;
    CrispSMCKeyDataPLimitData_t pLimitData;
    CrispSMCKeyDataKeyInfo_t    keyInfo;
    uint8_t                     result;
    uint8_t                     status;
    uint8_t                     data8;
    uint8_t                     padding;
    uint32_t                    data32;
    uint8_t                     bytes[32];
} CrispSMCKeyData_t;

_Static_assert(sizeof(CrispSMCKeyData_t) == 80, "CrispSMCKeyData_t must be 80 bytes");
_Static_assert(offsetof(CrispSMCKeyData_t, keyInfo) == 28, "CrispSMCKeyData_t.keyInfo offset must be 28");
_Static_assert(offsetof(CrispSMCKeyData_t, result) == 40, "CrispSMCKeyData_t.result offset must be 40");
_Static_assert(offsetof(CrispSMCKeyData_t, data8) == 42, "CrispSMCKeyData_t.data8 offset must be 42");
_Static_assert(offsetof(CrispSMCKeyData_t, data32) == 44, "CrispSMCKeyData_t.data32 offset must be 44");
_Static_assert(offsetof(CrispSMCKeyData_t, bytes) == 48, "CrispSMCKeyData_t.bytes offset must be 48");

#pragma clang diagnostic pop

#endif /* Crisp_Bridging_Header_h */
