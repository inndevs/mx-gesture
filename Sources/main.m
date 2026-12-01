#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hid/IOHIDLib.h>
#import <ServiceManagement/ServiceManagement.h>
#import <os/log.h>
#include "Gesture.h"

static const uint8_t shortReport = 0x10, longReport = 0x11;
static const uint8_t host = 0xFF, softwareID = 0x0B;
static const uint16_t gestureCID = 0x00C3;
static NSString *const reverseScrollKey = @"ReverseVerticalScroll";

typedef struct {
    uint8_t controls, wirelessStatus, wheel;
    bool divertRequested, active, canReverseWheel, wheelDirectionKnown, wheelReversed;
    Gesture gesture;
} Mouse;

@interface GestureApp : NSObject <NSApplicationDelegate, NSMenuDelegate>
- (void)updateStatus;
@end

@interface Link : NSObject {
@public
    IOHIDDeviceRef device;
    bool receiver, bolt;
    Mouse mice[7]; // 0 is a direct Bluetooth connection, 1–6 are receiver slots.
    uint8_t input[64];
}
@property (weak) GestureApp *owner;
- (void)refresh;
- (void)refreshWheelDirections;
- (void)readReport:(const uint8_t *)bytes length:(CFIndex)length reportID:(uint32_t)reportID;
- (void)closeRestoringButton:(BOOL)restore;
@end

static uint16_t be16(const uint8_t *bytes) {
    return ((uint16_t)bytes[0] << 8) | bytes[1];
}

static bool isMaster(uint16_t pid) {
    switch (pid) {
        case 0xB023: case 0xB028: case 0x4082:
        case 0xB034: case 0xB035: case 0xB043: case 0xB044:
            return true;
        default:
            return false;
    }
}

static long numberProperty(IOHIDDeviceRef device, CFStringRef key) {
    id value = (__bridge id)IOHIDDeviceGetProperty(device, key);
    return [value isKindOfClass:NSNumber.class] ? [value longValue] : 0;
}

static void performAction(Action action) {
    if (action == NoAction) return;
    os_log(OS_LOG_DEFAULT, "Gesture action %{public}d", action);
    if (action == MissionControl || action == AppExpose) {
        NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
        configuration.arguments = action == AppExpose ? @[@"2"] : @[];
        configuration.addsToRecentItems = NO;
        NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.exposelauncher"];
        [NSWorkspace.sharedWorkspace openApplicationAtURL:url ?: [NSURL fileURLWithPath:@"/System/Applications/Mission Control.app"]
                                          configuration:configuration
                                      completionHandler:^(__unused NSRunningApplication *app, NSError *error) {
            if (error) os_log_error(OS_LOG_DEFAULT, "Mission Control launch: %{public}@", error.localizedDescription);
        }];
        return;
    }

    CGKeyCode key = action == ShortcutC ? 8 : 46; // ANSI C and M.
    CGEventFlags modifiers = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand;
    for (int down = 1; down >= 0; down--) {
        CGEventRef event = CGEventCreateKeyboardEvent(NULL, key, down);
        if (!event) continue;
        CGEventSetFlags(event, modifiers);
        CGEventPost(kCGHIDEventTap, event);
        CFRelease(event);
    }
}

static void inputReport(void *context, IOReturn result, __unused void *sender, __unused IOHIDReportType type,
                        uint32_t reportID, uint8_t *bytes, CFIndex length) {
    if (result == kIOReturnSuccess) {
        [(__bridge Link *)context readReport:bytes length:length reportID:reportID];
    }
}

@implementation Link

- (BOOL)send:(uint8_t)report to:(uint8_t)address feature:(uint8_t)feature function:(uint8_t)function
          p0:(uint8_t)p0 p1:(uint8_t)p1 p2:(uint8_t)p2 {
    if (!device) return NO;
    const uint8_t bytes[20] = {report, address, feature, function, p0, p1, p2};
    IOReturn result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, report, bytes,
                                          report == shortReport ? 7 : 20);
    if (result != kIOReturnSuccess) {
        os_log_error(OS_LOG_DEFAULT, "HID++ send to %{public}u failed: %{public}x", address, result);
    }
    return result == kIOReturnSuccess;
}

- (void)probe:(unsigned)slot {
    Mouse *mouse = &mice[slot];
    mouse->gesture = (Gesture){0};
    // Root/GetFeature lookups use different software IDs to match their replies.
    uint8_t address = receiver ? (uint8_t)slot : host;
    [self send:longReport to:address feature:0 function:softwareID p0:0x1B p1:0x04 p2:0];
    [self send:longReport to:address feature:0 function:softwareID + 1 p0:0x1D p1:0x4B p2:0];
    [self send:longReport to:address feature:0 function:softwareID + 2 p0:0x21 p1:0x21 p2:0];
}

- (void)readWheelDirectionForSlot:(unsigned)slot {
    Mouse *mouse = &mice[slot];
    if (!mouse->canReverseWheel) return;
    [self send:longReport to:receiver ? (uint8_t)slot : host feature:mouse->wheel
       function:0x10 | softwareID p0:0 p1:0 p2:0];
}

- (void)refreshWheelDirections {
    for (unsigned slot = 0; slot <= 6; slot++) [self readWheelDirectionForSlot:slot];
}

- (void)refresh {
    if (!receiver) {
        [self probe:0];
        return;
    }

    // Ask for link-state notifications and an announcement of occupied slots.
    [self send:shortReport to:host feature:0x81 function:0 p0:0 p1:0 p2:0];
    [self send:shortReport to:host feature:0x80 function:0x02 p0:0x02 p1:0 p2:0];
    for (uint8_t slot = 1; slot <= 6; slot++) {
        uint8_t subregister = bolt ? 0x50 + slot : 0x20 + slot - 1;
        [self send:shortReport to:host feature:0x83 function:0xB5 p0:subregister p1:0 p2:0];
    }
}

- (void)setDiversion:(BOOL)enabled slot:(unsigned)slot {
    Mouse *mouse = &mice[slot];
    if (!mouse->controls) return;
    // Change only temporary button diversion and raw XY. The validity bits leave other flags alone.
    uint8_t flags = enabled ? 0x33 : 0x22;
    mouse->divertRequested = [self send:longReport to:receiver ? (uint8_t)slot : host
                              feature:mouse->controls function:0x30 | softwareID
                                   p0:gestureCID >> 8 p1:(uint8_t)gestureCID p2:flags] && enabled;
}

- (void)readReport:(const uint8_t *)bytes length:(CFIndex)length reportID:(uint32_t)reportID {
    if (reportID == 0 && length > 0) reportID = bytes[0];
    if (reportID != shortReport && reportID != longReport) return;
    uint8_t normalized[20];
    CFIndex expected = reportID == shortReport ? 7 : 20;
    if (length == expected - 1) {
        normalized[0] = (uint8_t)reportID;
        memcpy(normalized + 1, bytes, (size_t)length);
        bytes = normalized;
        length++;
    }
    if (length != expected || bytes[0] != reportID) return;

    uint8_t address = bytes[1], feature = bytes[2], function = bytes[3];
    const uint8_t *params = bytes + 4;
    if (receiver && address == host) {
        if (feature == 0x81 && function == 0 && (params[1] & 1) == 0) {
            [self send:shortReport to:host feature:0x80 function:0 p0:params[0] p1:params[1] | 1 p2:params[2]];
        } else if (feature == 0x83 && function == 0xB5 && length == 20) {
            int slot = bolt ? params[0] - 0x50 : params[0] - 0x20 + 1;
            uint16_t pid = bolt ? ((uint16_t)params[3] << 8) | params[2] : be16(params + 3);
            if (slot >= 1 && slot <= 6 && isMaster(pid)) [self probe:(unsigned)slot];
        }
        return;
    }

    if (receiver ? (address < 1 || address > 6) : address != host) return;
    unsigned slot = receiver ? address : 0;
    Mouse *mouse = &mice[slot];
    if (receiver && feature == 0x41 && reportID == shortReport) {
        uint16_t pid = ((uint16_t)params[2] << 8) | params[1];
        if ((params[0] & 0x40) || !isMaster(pid)) {
            *mouse = (Mouse){0};
            [self.owner updateStatus];
        } else {
            [self probe:slot];
        }
        return;
    }

    if (feature == 0) {
        if (function == softwareID && params[0]) {
            mouse->controls = params[0];
            [self setDiversion:YES slot:slot];
        } else if (function == softwareID + 1) {
            mouse->wirelessStatus = params[0];
        } else if (function == softwareID + 2 && params[0]) {
            mouse->wheel = params[0];
            [self send:longReport to:address feature:mouse->wheel function:softwareID p0:0 p1:0 p2:0];
        }
        return;
    }

    if (feature == mouse->wirelessStatus && function == 0 && params[0] == 1) {
        mouse->gesture = (Gesture){0};
        [self setDiversion:YES slot:slot];
        [self readWheelDirectionForSlot:slot];
        return;
    }
    if (feature == mouse->wheel) {
        if (function == softwareID) {
            mouse->canReverseWheel = (params[1] & 0x08) != 0;
            [self readWheelDirectionForSlot:slot];
        } else if (function == (0x10 | softwareID) && mouse->canReverseWheel) {
            // Preserve the wheel's resolution, reporting target and firmware-specific mode bytes.
            mouse->wheelDirectionKnown = (params[0] & 1) == 0;
            mouse->wheelReversed = (params[0] & 0x04) != 0;
            NSNumber *selection = [NSUserDefaults.standardUserDefaults objectForKey:reverseScrollKey];
            if (!selection || !mouse->wheelDirectionKnown) return;
            uint8_t inverted = selection.boolValue ? 0x04 : 0;
            uint8_t mode = (params[0] & ~0x04) | inverted;
            if (mode != params[0]) {
                [self send:longReport to:address feature:mouse->wheel function:0x20 | softwareID
                       p0:mode p1:params[1] p2:params[2]];
            }
        } else if (function == (0x20 | softwareID)) {
            mouse->wheelReversed = (params[0] & 0x04) != 0;
            os_log(OS_LOG_DEFAULT, "Vertical wheel inversion %{public}s at HID++ address %{public}u",
                   mouse->wheelReversed ? "on" : "off", address);
        }
        return;
    }
    if (feature != mouse->controls || !mouse->divertRequested) return;
    if (function == (0x30 | softwareID) && be16(params) == gestureCID) {
        if (!mouse->active) {
            mouse->active = true;
            os_log(OS_LOG_DEFAULT, "Gesture button connected on HID++ address %{public}u", address);
            [self.owner updateStatus];
        }
        return;
    }

    if (length != 20) return;
    if (function == 0) {
        bool pressed = false;
        for (unsigned offset = 0; offset < 8; offset += 2) {
            if (be16(params + offset) == gestureCID) pressed = true;
        }
        performAction(gestureButton(&mouse->gesture, pressed));
    } else if (function == 0x10) {
        performAction(gestureMotion(&mouse->gesture, (int16_t)be16(params), (int16_t)be16(params + 2)));
    }
}

- (void)closeRestoringButton:(BOOL)restore {
    if (!device) return;
    if (restore) {
        for (unsigned slot = 0; slot <= 6; slot++) {
            if (mice[slot].divertRequested) [self setDiversion:NO slot:slot];
        }
    }
    IOHIDDeviceRegisterInputReportCallback(device, input, sizeof(input), NULL, NULL);
    if (restore) IOHIDDeviceClose(device, kIOHIDOptionsTypeNone);
    CFRelease(device);
    device = NULL;
}

@end

@interface GestureApp ()
@property NSStatusItem *status;
@property NSMenuItem *connectionItem;
@property NSMenuItem *permissionItem;
@property NSMenuItem *loginItem;
@property NSMenuItem *scrollItem;
@property NSMutableArray<Link *> *links;
@property IOHIDManagerRef manager;
- (void)addDevice:(IOHIDDeviceRef)device;
- (void)removeDevice:(IOHIDDeviceRef)device;
@end

static void deviceAdded(void *context, IOReturn result, __unused void *sender, IOHIDDeviceRef device) {
    if (result == kIOReturnSuccess) [(__bridge GestureApp *)context addDevice:device];
}

static void deviceRemoved(void *context, __unused IOReturn result, __unused void *sender, IOHIDDeviceRef device) {
    [(__bridge GestureApp *)context removeDevice:device];
}

@implementation GestureApp

- (void)applicationDidFinishLaunching:(__unused NSNotification *)notification {
    self.links = [NSMutableArray array];
    self.status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    self.status.button.image = [NSImage imageWithSystemSymbolName:@"computermouse" accessibilityDescription:@"MX Gesture"];
    self.status.button.toolTip = @"MX Gesture";
    NSMenu *menu = [[NSMenu alloc] init];
    menu.delegate = self;
    self.connectionItem = [menu addItemWithTitle:@"Looking for an MX Master 3 or 3S" action:nil keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    for (NSString *title in @[@"Tap or ↓   Mission Control", @"↑   App Exposé", @"←   ⌃⌥⌘C", @"→   ⌃⌥⌘M"]) {
        [menu addItemWithTitle:title action:nil keyEquivalent:@""];
    }
    [menu addItem:NSMenuItem.separatorItem];
    self.scrollItem = [menu addItemWithTitle:@"Reverse Vertical Scrolling" action:@selector(toggleScrollDirection) keyEquivalent:@""];
    self.scrollItem.target = self;
    self.permissionItem = [menu addItemWithTitle:@"Grant Permissions…" action:@selector(requestPermissions) keyEquivalent:@""];
    self.loginItem = [menu addItemWithTitle:@"Open at Login" action:@selector(toggleLogin) keyEquivalent:@""];
    [menu addItemWithTitle:@"Reconnect Mice" action:@selector(reconnect) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Quit MX Gesture" action:@selector(terminate:) keyEquivalent:@"q"];
    self.permissionItem.target = self;
    self.loginItem.target = self;
    self.status.menu = menu;

    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(didWake:)
                                                            name:NSWorkspaceDidWakeNotification object:nil];
    [self startMonitoring];
    SMAppServiceStatus loginStatus = SMAppService.mainAppService.status;
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--open-at-login"] &&
        (loginStatus == SMAppServiceStatusNotRegistered || loginStatus == SMAppServiceStatusNotFound)) [self toggleLogin];
    os_log(OS_LOG_DEFAULT, "Open at Login service status: %{public}ld", (long)SMAppService.mainAppService.status);
    if (!CGPreflightPostEventAccess() || IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted) {
        [self requestPermissions];
    }
}

- (void)menuWillOpen:(__unused NSMenu *)menu {
    self.scrollItem.state = [self scrollDirectionState];
    self.loginItem.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.permissionItem.hidden = CGPreflightPostEventAccess() &&
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted;
}

- (NSControlStateValue)scrollDirectionState {
    NSNumber *selection = [NSUserDefaults.standardUserDefaults objectForKey:reverseScrollKey];
    if (selection) return selection.boolValue ? NSControlStateValueOn : NSControlStateValueOff;

    bool normal = false, reversed = false;
    for (Link *link in self.links) {
        for (unsigned slot = 0; slot <= 6; slot++) {
            Mouse *mouse = &link->mice[slot];
            if (!mouse->wheelDirectionKnown) continue;
            if (mouse->wheelReversed) reversed = true;
            else normal = true;
        }
    }
    if (normal && reversed) return NSControlStateValueMixed;
    return reversed ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)toggleScrollDirection {
    [NSUserDefaults.standardUserDefaults setBool:[self scrollDirectionState] != NSControlStateValueOn
                                          forKey:reverseScrollKey];
    for (Link *link in self.links) [link refreshWheelDirections];
}

- (void)requestPermissions {
    if (!CGPreflightPostEventAccess()) CGRequestPostEventAccess();
    if (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted) {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
    }
}

- (void)toggleLogin {
    SMAppService *service = SMAppService.mainAppService;
    NSError *error = nil;
    if (service.status == SMAppServiceStatusEnabled || service.status == SMAppServiceStatusRequiresApproval) {
        [service unregisterAndReturnError:&error];
    } else {
        [service registerAndReturnError:&error];
    }
    if (error) {
        NSAlert *alert = [NSAlert alertWithError:error];
        [alert runModal];
    }
}

- (void)updateStatus {
    NSUInteger count = 0;
    for (Link *link in self.links) {
        for (unsigned slot = 0; slot <= 6; slot++) {
            if (link->mice[slot].active) count++;
        }
    }
    self.connectionItem.title = count ?
        [NSString stringWithFormat:@"%lu gesture button%@ connected", (unsigned long)count, count == 1 ? @"" : @"s"] :
        @"Looking for an MX Master 3 or 3S";
}

- (void)addDevice:(IOHIDDeviceRef)device {
    uint16_t pid = (uint16_t)numberProperty(device, CFSTR(kIOHIDProductIDKey));
    long usagePage = numberProperty(device, CFSTR(kIOHIDPrimaryUsagePageKey));
    bool vendorInterface = usagePage == 0xFF00 || usagePage == 0xFF43;
    bool receiver = pid == 0xC52B || pid == 0xC532 || pid == 0xC548;
    if (receiver && !vendorInterface) return;
    if (!receiver && !isMaster(pid)) return;
    if (numberProperty(device, CFSTR(kIOHIDMaxOutputReportSizeKey)) < 20 ||
        numberProperty(device, CFSTR(kIOHIDMaxInputReportSizeKey)) > 64) return;
    for (Link *link in self.links) {
        if (link->device == device) return;
    }

    IOReturn result = IOHIDDeviceOpen(device, kIOHIDOptionsTypeNone);
    if (result != kIOReturnSuccess) {
        os_log_error(OS_LOG_DEFAULT, "Cannot open HID device %{public}x: %{public}x", pid, result);
        return;
    }
    Link *link = [[Link alloc] init];
    link.owner = self;
    link->device = (IOHIDDeviceRef)CFRetain(device);
    link->receiver = receiver;
    link->bolt = pid == 0xC548;
    [self.links addObject:link];
    IOHIDDeviceRegisterInputReportCallback(device, link->input, sizeof(link->input), inputReport, (__bridge void *)link);
    [link refresh];
}

- (void)removeDevice:(IOHIDDeviceRef)device {
    NSUInteger index = [self.links indexOfObjectPassingTest:^BOOL(Link *link, __unused NSUInteger index, __unused BOOL *stop) {
        return link->device == device;
    }];
    if (index == NSNotFound) return;
    [self.links[index] closeRestoringButton:NO];
    [self.links removeObjectAtIndex:index];
    [self updateStatus];
}

- (void)startMonitoring {
    self.manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    NSDictionary *match = @{@kIOHIDVendorIDKey: @0x046D};
    IOHIDManagerSetDeviceMatching(self.manager, (__bridge CFDictionaryRef)match);
    IOHIDManagerRegisterDeviceMatchingCallback(self.manager, deviceAdded, (__bridge void *)self);
    IOHIDManagerRegisterDeviceRemovalCallback(self.manager, deviceRemoved, (__bridge void *)self);
    IOHIDManagerScheduleWithRunLoop(self.manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
}

- (void)stopMonitoring {
    for (Link *link in self.links) [link closeRestoringButton:YES];
    [self.links removeAllObjects];
    IOHIDManagerUnscheduleFromRunLoop(self.manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    CFRelease(self.manager);
    self.manager = NULL;
}

- (void)reconnect {
    [self stopMonitoring];
    [self startMonitoring];
    [self updateStatus];
}

- (void)didWake:(__unused NSNotification *)notification {
    [self reconnect];
}

- (void)applicationWillTerminate:(__unused NSNotification *)notification {
    [self stopMonitoring];
}

@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        GestureApp *delegate = [[GestureApp alloc] init];
        app.delegate = delegate;
        [app run];
    }
}
