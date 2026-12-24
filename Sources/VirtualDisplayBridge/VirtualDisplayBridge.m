#import "VirtualDisplayBridge.h"
#import <CoreGraphics/CoreGraphics.h>

// CoreGraphics has no public desktop-creation API. These minimal declarations
// describe an undocumented runtime interface; no private symbols are linked.
// Every used selector is checked before creation. Apple may remove this backend.
// Interface reference: Chromium ui/display/mac/test/virtual_display_util_mac.mm.
@interface NSObject (VDDesktopRuntime)
- (void)setName:(NSString *)name;
- (void)setQueue:(dispatch_queue_t)queue;
- (void)setVendorID:(unsigned int)value;
- (void)setProductID:(unsigned int)value;
- (void)setSerialNum:(unsigned int)value;
- (void)setSerialNumber:(unsigned int)value;
- (void)setMaxPixelsWide:(unsigned int)value;
- (void)setMaxPixelsHigh:(unsigned int)value;
- (void)setSizeInMillimeters:(CGSize)value;
- (void)setRedPrimary:(CGPoint)value;
- (void)setGreenPrimary:(CGPoint)value;
- (void)setBluePrimary:(CGPoint)value;
- (void)setWhitePoint:(CGPoint)value;
- (id)initWithDescriptor:(id)descriptor;
- (id)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
- (void)setModes:(NSArray *)modes;
- (void)setHiDPI:(unsigned int)value;
- (BOOL)applySettings:(id)settings;
- (unsigned int)displayID;
@end

static BOOL VDHasSelectors(NSString *name, NSArray<NSString *> *selectors) {
    Class cls = NSClassFromString(name);
    if (!cls) return NO;
    for (NSString *selector in selectors) {
        if (![cls instancesRespondToSelector:NSSelectorFromString(selector)]) return NO;
    }
    return YES;
}

@implementation VDVirtualDisplay {
    id _nativeDisplay;
    uint32_t _displayID;
}
+ (BOOL)isSupported {
    BOOL hasSerial = VDHasSelectors(@"CGVirtualDisplayDescriptor", @[@"setSerialNumber:"])
        || VDHasSelectors(@"CGVirtualDisplayDescriptor", @[@"setSerialNum:"]);
    return hasSerial
        && VDHasSelectors(@"CGVirtualDisplay", @[@"initWithDescriptor:", @"applySettings:", @"displayID"])
        && VDHasSelectors(@"CGVirtualDisplayDescriptor", @[@"init", @"setName:", @"setQueue:",
            @"setVendorID:", @"setProductID:", @"setMaxPixelsWide:",
            @"setMaxPixelsHigh:", @"setSizeInMillimeters:", @"setRedPrimary:",
            @"setGreenPrimary:", @"setBluePrimary:", @"setWhitePoint:"])
        && VDHasSelectors(@"CGVirtualDisplayMode", @[@"initWithWidth:height:refreshRate:"])
        && VDHasSelectors(@"CGVirtualDisplaySettings", @[@"init", @"setModes:", @"setHiDPI:"]);
}
- (instancetype)initWithName:(NSString *)name error:(NSError **)error {
    return [self initWithName:name width:1920 height:1080 refreshRate:60 hiDPI:NO error:error];
}
- (instancetype)initWithName:(NSString *)name
                       width:(unsigned int)width
                      height:(unsigned int)height
                 refreshRate:(double)refreshRate
                       hiDPI:(BOOL)hiDPI
                       error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    NSString *failure = nil;
    if (![NSThread isMainThread]) {
        failure = @"Create extra desktops on the main thread.";
    } else if (width < 640 || width > 4096 || height < 640 || height > 4096) {
        failure = @"Extra desktop dimensions must be between 640 and 4096 pixels.";
    } else if (!(refreshRate >= 30.0 && refreshRate <= 120.0)) {
        failure = @"Extra desktop refresh rate must be between 30 and 120 Hz.";
    } else if (![VDVirtualDisplay isSupported]) {
        failure = @"Extra desktops are unavailable on this version of macOS.";
    }
    if (!failure) {
        @try {
            id descriptor = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
            [descriptor setName:name];
            [descriptor setQueue:dispatch_get_main_queue()];
            [descriptor setVendorID:0x5644];
            [descriptor setProductID:1];
            unsigned int serial = arc4random_uniform(UINT32_MAX - 1) + 1;
            if ([descriptor respondsToSelector:@selector(setSerialNumber:)]) {
                [descriptor setSerialNumber:serial];
            } else if ([descriptor respondsToSelector:@selector(setSerialNum:)]) {
                [descriptor setSerialNum:serial];
            }
            unsigned int maxPixelsWide = hiDPI ? width * 2 : width;
            unsigned int maxPixelsHigh = hiDPI ? height * 2 : height;
            [descriptor setMaxPixelsWide:maxPixelsWide];
            [descriptor setMaxPixelsHigh:maxPixelsHigh];
            [descriptor setSizeInMillimeters:CGSizeMake((CGFloat)width * 25.4 / 96.0,
                                                        (CGFloat)height * 25.4 / 96.0)];
            [descriptor setRedPrimary:CGPointMake(0.64, 0.33)];
            [descriptor setGreenPrimary:CGPointMake(0.30, 0.60)];
            [descriptor setBluePrimary:CGPointMake(0.15, 0.06)];
            [descriptor setWhitePoint:CGPointMake(0.3127, 0.3290)];
            id display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
            id mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:width
                                                                                 height:height
                                                                            refreshRate:refreshRate];
            id settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
            if (display && mode && settings) {
                [settings setHiDPI:(hiDPI ? 1 : 0)];
                [settings setModes:@[mode]];
                if ([display applySettings:settings] && [display displayID] != kCGNullDirectDisplay) {
                    _nativeDisplay = display;
                    _displayID = [display displayID];
                    return self;
                }
            }
            failure = @"macOS could not create the extra desktop.";
        } @catch (NSException *exception) {
            // Never expose exception details or crash on an incompatible private API.
            failure = @"This macOS version does not support extra desktops reliably.";
        }
    }
    if (error) *error = [NSError errorWithDomain:@"org.visiondesk.VirtualDisplay" code:1
                                      userInfo:@{NSLocalizedDescriptionKey: failure}];
    return nil;
}
- (uint32_t)displayID {
    @synchronized (self) { return _displayID; }
}
- (void)invalidate {
    id native = nil;
    @synchronized (self) {
        native = _nativeDisplay;
        _nativeDisplay = nil;
        _displayID = kCGNullDirectDisplay;
    }
    if (native && ![NSThread isMainThread]) {
        CFTypeRef retained = CFBridgingRetain(native);
        native = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            CFRelease(retained);
        });
    }
}
- (void)dealloc {
    id native = _nativeDisplay;
    _nativeDisplay = nil;
    if (native && ![NSThread isMainThread]) {
        CFTypeRef retained = CFBridgingRetain(native);
        native = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            CFRelease(retained);
        });
    }
}
@end
