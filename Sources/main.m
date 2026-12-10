#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreServices/CoreServices.h>
#import <IOKit/hid/IOHIDLib.h>
#import <ServiceManagement/ServiceManagement.h>
#import <os/log.h>
#include <dlfcn.h>
#include <time.h>
#include "Gesture.h"

static const uint8_t shortReport = 0x10, longReport = 0x11;
static const uint8_t host = 0xFF, softwareID = 0x0B;
static const uint16_t gestureCID = 0x00C3;
static NSString *const reverseScrollKey = @"ReverseVerticalScroll";
enum { wheelDiverted = 0x01, wheelInverted = 0x04, wheelCanInvert = 0x08 };
static dispatch_queue_t actionQueue;
static bool profileGestures;

typedef struct {
    uint16_t pid;
    uint8_t controls, controlsVersion, wirelessStatus, wheel;
    bool online, linkReported, divertRequested, active, wirelessStatusKnown;
    bool wheelCapabilitiesKnown, canReverseWheel, wheelDirectionKnown, wheelReversed;
    uint64_t wheelSync, buttonSync;
    Gesture gesture;
} Mouse;

@interface GestureApp : NSObject <NSApplicationDelegate, NSWindowDelegate>
- (void)updateStatus;
@end

@interface Link : NSObject {
@public
    IOHIDDeviceRef device;
    bool receiver, bolt, notificationsEnabled, announced;
    NSInteger pairingCount;
    uint64_t nextSync, receiverSync;
    Mouse mice[7]; // 0 is a direct Bluetooth connection, 1–6 are receiver slots.
    uint8_t input[64];
}
@property (weak) GestureApp *owner;
- (void)refresh;
- (void)refreshWheelDirections;
- (void)readReport:(const uint8_t *)bytes length:(CFIndex)length reportID:(uint32_t)reportID;
- (void)closeRestoringButton:(BOOL)restore closeDevice:(BOOL)closeDevice;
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

static NSString *modelName(uint16_t pid) {
    return pid == 0xB034 || pid == 0xB035 || pid == 0xB043 || pid == 0xB044
        ? @"MX Master 3S" : @"MX Master 3";
}

static long numberProperty(IOHIDDeviceRef device, CFStringRef key) {
    id value = (__bridge id)IOHIDDeviceGetProperty(device, key);
    return [value isKindOfClass:NSNumber.class] ? [value longValue] : 0;
}

static uint64_t uptimeNs(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static bool notifyDock(Action action) {
    typedef int (*DockNotification)(CFStringRef, int);
    static DockNotification send;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *framework = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY);
        if (framework) send = (DockNotification)dlsym(framework, "CoreDockSendNotification");
    });
    CFStringRef name = action == AppExpose ? CFSTR("com.apple.expose.front.awake") : CFSTR("com.apple.expose.awake");
    return send && send(name, 0) == 0;
}

static void performAction(Action action) {
    if (action == MissionControl || action == AppExpose) {
        if (notifyDock(action)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
            configuration.arguments = action == AppExpose ? @[@"2"] : @[];
            configuration.addsToRecentItems = NO;
            NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.exposelauncher"];
            [NSWorkspace.sharedWorkspace openApplicationAtURL:url ?: [NSURL fileURLWithPath:@"/System/Applications/Mission Control.app"]
                                              configuration:configuration
                                          completionHandler:^(__unused NSRunningApplication *app, NSError *error) {
                if (error) os_log_error(OS_LOG_DEFAULT, "Mission Control launch: %{public}@", error.localizedDescription);
            }];
        });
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

static void enqueueAction(Action action, uint64_t reportTime) {
    if (action == NoAction) return;
    dispatch_async(actionQueue, ^{
        uint64_t began = profileGestures ? uptimeNs() : 0;
        performAction(action);
        if (profileGestures) {
            os_log(OS_LOG_DEFAULT, "Gesture profile action=%{public}d report_to_dispatch_us=%{public}llu dispatch_us=%{public}llu",
                   action, (began - reportTime) / 1000, (uptimeNs() - began) / 1000);
        }
    });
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
    [self startButtonSyncForSlot:slot];
    [self startWheelSyncForSlot:slot];
}

- (void)requestButtonStateForSlot:(unsigned)slot {
    Mouse *mouse = &mice[slot];
    // Root/GetFeature lookups use different software IDs to match their replies.
    uint8_t address = receiver ? (uint8_t)slot : host;
    if (!mouse->controls) {
        [self send:longReport to:address feature:0 function:softwareID p0:0x1B p1:0x04 p2:0];
    } else if (!mouse->active) {
        [self setDiversion:YES slot:slot];
    } else if (!mouse->wirelessStatusKnown) {
        [self send:longReport to:address feature:0 function:softwareID + 1 p0:0x1D p1:0x4B p2:0];
    }
}

- (void)syncButtonForSlot:(unsigned)slot attempt:(unsigned)attempt {
    uint64_t sync = mice[slot].buttonSync;
    [self requestButtonStateForSlot:slot];

    // Receivers can drop requests while the mouse is waking up. Keep resending
    // the first unfinished step until diversion and reconnect status are set up.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        Mouse *mouse = &mice[slot];
        if (!device || mouse->buttonSync != sync || !mouse->online ||
            (mouse->active && mouse->wirelessStatusKnown)) return;
        if (attempt < 10) {
            [self syncButtonForSlot:slot attempt:attempt + 1];
        } else {
            mouse->buttonSync = 0;
            if (!mouse->active) {
                os_log_error(OS_LOG_DEFAULT, "Timed out connecting the gesture button at HID++ address %{public}u",
                             receiver ? slot : host);
            }
        }
    });
}

- (void)startButtonSyncForSlot:(unsigned)slot {
    Mouse *mouse = &mice[slot];
    if (!mouse->online) return;
    mouse->active = false;
    mouse->buttonSync = ++nextSync;
    [self syncButtonForSlot:slot attempt:1];
}

- (void)requestWheelStateForSlot:(unsigned)slot {
    Mouse *mouse = &mice[slot];
    uint8_t address = receiver ? (uint8_t)slot : host;
    if (!mouse->wheel) {
        [self send:longReport to:address feature:0 function:softwareID + 2 p0:0x21 p1:0x21 p2:0];
    } else {
        uint8_t function = mouse->wheelCapabilitiesKnown ? 0x10 : 0;
        [self send:longReport to:address feature:mouse->wheel function:function | softwareID p0:0 p1:0 p2:0];
    }
}

- (void)syncWheelForSlot:(unsigned)slot attempt:(unsigned)attempt {
    Mouse *mouse = &mice[slot];
    uint64_t sync = mouse->wheelSync;
    [self requestWheelStateForSlot:slot];

    // Bolt can drop requests while the mouse is waking up. Resume at the first
    // unfinished step, even if the gesture button has already connected.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (!device || mice[slot].wheelSync != sync) return;
        if (attempt < 5) {
            [self syncWheelForSlot:slot attempt:attempt + 1];
        } else {
            mice[slot].wheelSync = 0;
            os_log_error(OS_LOG_DEFAULT, "Timed out configuring the wheel at HID++ address %{public}u",
                         receiver ? slot : host);
        }
    });
}

- (void)startWheelSyncForSlot:(unsigned)slot {
    Mouse *mouse = &mice[slot];
    if (!mouse->online || (mouse->wheelCapabilitiesKnown && !mouse->canReverseWheel)) return;
    mouse->wheelSync = ++nextSync;
    [self syncWheelForSlot:slot attempt:1];
}

- (void)refreshWheelDirections {
    for (unsigned slot = 0; slot <= 6; slot++) [self startWheelSyncForSlot:slot];
}

- (void)requestReceiverState {
    if (!notificationsEnabled) {
        [self send:shortReport to:host feature:0x81 function:0 p0:0 p1:0 p2:0];
    } else if (pairingCount < 0) {
        [self send:shortReport to:host feature:0x81 function:0x02 p0:0 p1:0 p2:0];
    }
}

- (void)syncReceiverAttempt:(unsigned)attempt {
    uint64_t sync = receiverSync;
    [self requestReceiverState];

    // Receivers can drop HID++ register commands right after USB enumeration or wake.
    // Retry until wireless notifications are confirmed on and pairing count is known.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (!device || receiverSync != sync || announced) return;
        if (attempt < 10) {
            [self syncReceiverAttempt:attempt + 1];
        } else {
            receiverSync = 0;
            os_log_error(OS_LOG_DEFAULT, "Timed out initializing %{public}s receiver (notifications=%{public}d, pairingCount=%{public}ld)",
                         bolt ? "Bolt" : "Unifying", notificationsEnabled, (long)pairingCount);
            if (!notificationsEnabled) {
                [self send:shortReport to:host feature:0x80 function:0 p0:0 p1:1 p2:0];
            }
            [self announceSlots];
        }
    });
}

- (void)refresh {
    if (!receiver) {
        [self probe:0];
        return;
    }

    notificationsEnabled = false;
    announced = false;
    pairingCount = -1;
    receiverSync = ++nextSync;
    [self syncReceiverAttempt:1];
}

- (void)announceSlots {
    if (!device || announced) return;
    announced = true;
    receiverSync = 0;
    [self send:shortReport to:host feature:0x80 function:0x02 p0:0x02 p1:0 p2:0];
    if (pairingCount == 0) return;

    for (uint8_t slot = 1; slot <= 6; slot++) {
        uint8_t subregister = bolt ? 0x50 + slot : 0x20 + slot - 1;
        // Stagger reads to avoid crowding the receiver while slot arrivals are in flight.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, slot * 45 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [self send:shortReport to:host feature:0x83 function:0xB5 p0:subregister p1:0 p2:0];
        });
    }
}

- (void)recordSlot:(unsigned)slot pid:(uint16_t)pid online:(BOOL)online fromLink:(BOOL)fromLink {
    Mouse *mouse = &mice[slot];
    bool changed = mouse->pid != pid;
    if (changed || !online) *mouse = (Mouse){.pid = pid};
    if (fromLink) mouse->linkReported = true;
    mouse->online = online && isMaster(pid);
    if (mouse->online && (fromLink || changed || !mouse->active)) [self probe:slot];
    [self.owner updateStatus];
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
        if (feature == 0x81 && function == 0) {
            if (params[1] & 1) {
                if (!notificationsEnabled) {
                    notificationsEnabled = true;
                    os_log_info(OS_LOG_DEFAULT, "%{public}s receiver wireless notifications already enabled",
                                bolt ? "Bolt" : "Unifying");
                    if (pairingCount < 0) [self requestReceiverState];
                    else [self announceSlots];
                }
            } else {
                [self send:shortReport to:host feature:0x80 function:0
                       p0:params[0] p1:params[1] | 1 p2:params[2]];
            }
        } else if (feature == 0x80 && function == 0) {
            if (!notificationsEnabled) {
                notificationsEnabled = true;
                os_log(OS_LOG_DEFAULT, "Enabled wireless notifications on %{public}s receiver",
                       bolt ? "Bolt" : "Unifying");
                if (pairingCount < 0) [self requestReceiverState];
                else [self announceSlots];
            }
        } else if (feature == 0x81 && function == 0x02) {
            bool hadCount = pairingCount >= 0;
            pairingCount = params[1];
            if (!hadCount) {
                os_log(OS_LOG_DEFAULT, "%{public}s receiver reports %{public}ld paired device(s)",
                       bolt ? "Bolt" : "Unifying", (long)pairingCount);
                [self.owner updateStatus];
            }
            if (notificationsEnabled) [self announceSlots];
        } else if (feature == 0x83 && function == 0xB5 && length == 20) {
            int slot = bolt ? params[0] - 0x50 : params[0] - 0x20 + 1;
            uint16_t pid = bolt ? ((uint16_t)params[3] << 8) | params[2] : be16(params + 3);
            os_log_info(OS_LOG_DEFAULT, "Receiver slot %{public}d: product %{public}04x, flags %{public}02x",
                        slot, pid, params[1]);
            if (slot >= 1 && slot <= 6 && isMaster(pid)) {
                Mouse *mouse = &mice[slot];
                if (!bolt && mouse->linkReported && mouse->pid == pid) return;
                BOOL online = !bolt || (params[1] & 0x40) == 0;
                [self recordSlot:(unsigned)slot pid:pid online:online fromLink:NO];
            }
        } else if (feature == 0x8F) {
            os_log_info(OS_LOG_DEFAULT, "Receiver HID++ error for %{public}02x/%{public}02x: %{public}02x",
                        function, params[0], params[1]);
        }
        return;
    }

    if (receiver ? (address < 1 || address > 6) : address != host) return;
    unsigned slot = receiver ? address : 0;
    Mouse *mouse = &mice[slot];
    if (receiver && feature == 0x40 && (function & 2) && reportID == shortReport) {
        [self recordSlot:slot pid:0 online:NO fromLink:NO];
        return;
    }
    if (receiver && feature == 0x41 && (reportID == shortReport || function == (bolt ? 0x10 : 0x04))) {
        uint16_t pid = ((uint16_t)params[2] << 8) | params[1];
        os_log_info(OS_LOG_DEFAULT, "Receiver link on slot %{public}u: product %{public}04x, flags %{public}02x",
                    slot, pid, params[0]);
        if (!pid) pid = mouse->pid;
        [self recordSlot:slot pid:pid online:(params[0] & 0x40) == 0 fromLink:YES];
        return;
    }

    if (feature == 0) {
        if (function == softwareID) {
            if (params[0]) {
                mouse->controls = params[0];
                mouse->controlsVersion = params[2];
                if (!mouse->active) [self setDiversion:YES slot:slot];
            } else {
                mouse->buttonSync = 0;
            }
        } else if (function == softwareID + 1) {
            mouse->wirelessStatusKnown = true;
            mouse->wirelessStatus = params[0];
            if (mouse->active) mouse->buttonSync = 0;
        } else if (function == softwareID + 2 && mouse->wheelSync && !mouse->wheel) {
            mouse->wheel = params[0];
            if (mouse->wheel) [self requestWheelStateForSlot:slot];
            else mouse->wheelSync = 0;
        }
        return;
    }

    if (mouse->wirelessStatus && feature == mouse->wirelessStatus && function == 0 && params[0] == 1) {
        mouse->online = isMaster(mouse->pid);
        mouse->gesture = (Gesture){0};
        [self startButtonSyncForSlot:slot];
        [self startWheelSyncForSlot:slot];
        return;
    }
    if (feature == mouse->controls && mouse->divertRequested &&
        function == (0x30 | softwareID) && be16(params) == gestureCID) {
        if (!mouse->active) {
            mouse->active = true;
            os_log(OS_LOG_DEFAULT, "Gesture button connected via %{public}s on HID++ address %{public}u (controls v%{public}u)",
                   receiver ? (bolt ? "Bolt" : "Unifying") : "Bluetooth", address, mouse->controlsVersion);
            [self.owner updateStatus];
        }
        if (mouse->wirelessStatusKnown) mouse->buttonSync = 0;
        else if (mouse->buttonSync) [self requestButtonStateForSlot:slot];
        return;
    }
    if (feature < 0x40 && isMaster(mouse->pid) && !mouse->active && !mouse->buttonSync) {
        mouse->online = true;
        [self probe:slot];
    }
    if (feature == mouse->wheel) {
        if (function == softwareID && mouse->wheelSync && !mouse->wheelCapabilitiesKnown) {
            mouse->wheelCapabilitiesKnown = true;
            mouse->canReverseWheel = (params[1] & wheelCanInvert) != 0;
            if (mouse->canReverseWheel) [self requestWheelStateForSlot:slot];
            else mouse->wheelSync = 0;
        } else if (mouse->canReverseWheel &&
                   (function == (0x10 | softwareID) || function == (0x20 | softwareID))) {
            mouse->wheelDirectionKnown = (params[0] & wheelDiverted) == 0;
            mouse->wheelReversed = (params[0] & wheelInverted) != 0;
            [self.owner updateStatus];

            NSNumber *selection = [NSUserDefaults.standardUserDefaults objectForKey:reverseScrollKey];
            if (!selection || !mouse->wheelDirectionKnown || selection.boolValue == mouse->wheelReversed) {
                mouse->wheelSync = 0;
            } else if (function == (0x10 | softwareID) && mouse->wheelSync) {
                // Change only inversion and preserve the rest of the wheel mode.
                uint8_t mode = params[0] ^ wheelInverted;
                [self send:longReport to:address feature:mouse->wheel function:0x20 | softwareID
                       p0:mode p1:params[1] p2:params[2]];
            }
            if (function == (0x20 | softwareID)) {
                os_log(OS_LOG_DEFAULT, "Vertical wheel inversion %{public}s at HID++ address %{public}u",
                       mouse->wheelReversed ? "on" : "off", address);
                // A write from a previous toggle can arrive after a newer read.
                if (!mouse->wheelSync && selection && mouse->wheelDirectionKnown &&
                    selection.boolValue != mouse->wheelReversed) [self startWheelSyncForSlot:slot];
            }
        }
        return;
    }
    if (feature != mouse->controls || !mouse->divertRequested) return;

    if (length != 20) return;
    if (function == 0) {
        bool pressed = false;
        for (unsigned offset = 0; offset < 8; offset += 2) {
            if (be16(params + offset) == gestureCID) pressed = true;
        }
        if (pressed == mouse->gesture.pressed) return;
        uint64_t now = profileGestures ? uptimeNs() : 0;
        if (profileGestures) {
            os_log(OS_LOG_DEFAULT, "Gesture profile button=%{public}s", pressed ? "down" : "up");
        }
        enqueueAction(gestureButton(&mouse->gesture, pressed, mouse->controlsVersion >= 5), now);
    } else if (function == 0x10) {
        if (!mouse->gesture.pressed) return;
        uint64_t now = uptimeNs();
        enqueueAction(gestureMotion(&mouse->gesture, (int16_t)be16(params),
                                    (int16_t)be16(params + 2), now / NSEC_PER_MSEC), now);
    }
}

- (void)closeRestoringButton:(BOOL)restore closeDevice:(BOOL)closeDevice {
    if (!device) return;
    if (restore) {
        for (unsigned slot = 0; slot <= 6; slot++) {
            if (mice[slot].divertRequested) [self setDiversion:NO slot:slot];
        }
    }
    IOHIDDeviceRegisterInputReportCallback(device, input, sizeof(input), NULL, NULL);
    if (closeDevice) IOHIDDeviceClose(device, kIOHIDOptionsTypeNone);
    CFRelease(device);
    device = NULL;
}

@end

@interface GestureApp ()
@property NSWindow *settings;
@property NSTextField *connectionLabel;
@property NSButton *permissionsButton;
@property NSButton *loginButton;
@property NSButton *scrollButton;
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
    NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
    profileGestures = [arguments containsObject:@"--profile-gestures"];
    actionQueue = dispatch_queue_create("com.inndevs.mx-gesture.actions", DISPATCH_QUEUE_SERIAL);
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(didWake:)
                                                            name:NSWorkspaceDidWakeNotification object:nil];
    [self startMonitoring];

    SMAppServiceStatus loginStatus = SMAppService.mainAppService.status;
    if ([arguments containsObject:@"--open-at-login"] &&
        (loginStatus == SMAppServiceStatusNotRegistered || loginStatus == SMAppServiceStatusNotFound)) [self toggleLogin];

    NSAppleEventDescriptor *event = NSAppleEventManager.sharedAppleEventManager.currentAppleEvent;
    BOOL loginLaunch = [event paramDescriptorForKeyword:keyAELaunchedAsLogInItem] ||
        [event paramDescriptorForKeyword:keyAELaunchedAsServiceItem];
    OSType launchReason = [event paramDescriptorForKeyword:keyAEPropData].enumCodeValue;
    loginLaunch = loginLaunch || launchReason == keyAELaunchedAsLogInItem || launchReason == keyAELaunchedAsServiceItem;
    if (!loginLaunch && ![arguments containsObject:@"--background"]) [self showSettings];
}

- (BOOL)applicationShouldHandleReopen:(__unused NSApplication *)app hasVisibleWindows:(__unused BOOL)visible {
    [self showSettings];
    return NO;
}

- (void)showSettings {
    if (!self.settings) {
        self.settings = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 304)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
            backing:NSBackingStoreBuffered defer:NO];
        self.settings.title = @"MX Gesture";
        self.settings.releasedWhenClosed = NO;
        self.settings.delegate = self;
        [self.settings center];

        self.connectionLabel = [NSTextField wrappingLabelWithString:@""];
        self.connectionLabel.textColor = NSColor.secondaryLabelColor;
        NSTextField *bindings = [NSTextField wrappingLabelWithString:
            @"Tap or ↓   Mission Control    ·    ↑   App Exposé\n←   ⌃⌥⌘C    ·    →   ⌃⌥⌘M"];
        self.scrollButton = [NSButton checkboxWithTitle:@"Reverse Vertical Scrolling" target:self action:@selector(toggleScrollDirection)];
        self.scrollButton.allowsMixedState = YES;
        self.loginButton = [NSButton checkboxWithTitle:@"Open at Login" target:self action:@selector(toggleLogin)];
        self.permissionsButton = [NSButton buttonWithTitle:@"Grant Permissions…" target:self action:@selector(requestPermissions)];
        NSButton *rescan = [NSButton buttonWithTitle:@"Rescan Devices" target:self action:@selector(rescanDevices)];
        rescan.toolTip = @"Rediscover receivers and reapply settings to their paired mice.";
        NSButton *quit = [NSButton buttonWithTitle:@"Quit MX Gesture" target:NSApp action:@selector(terminate:)];
        NSStackView *buttons = [NSStackView stackViewWithViews:@[rescan, quit]];
        buttons.spacing = 10;

        NSStackView *content = [NSStackView stackViewWithViews:@[
            self.connectionLabel, bindings, self.scrollButton, self.loginButton, self.permissionsButton, buttons
        ]];
        content.orientation = NSUserInterfaceLayoutOrientationVertical;
        content.alignment = NSLayoutAttributeLeading;
        content.spacing = 12;
        content.translatesAutoresizingMaskIntoConstraints = NO;
        NSView *view = self.settings.contentView;
        [view addSubview:content];
        [NSLayoutConstraint activateConstraints:@[
            [content.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:22],
            [content.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-22],
            [content.topAnchor constraintEqualToAnchor:view.topAnchor constant:22],
            [content.bottomAnchor constraintLessThanOrEqualToAnchor:view.bottomAnchor constant:-18],
            [self.connectionLabel.widthAnchor constraintLessThanOrEqualToAnchor:content.widthAnchor],
            [bindings.widthAnchor constraintLessThanOrEqualToAnchor:content.widthAnchor]
        ]];
    }

    [self updateStatus];
    [self refreshSettingsControls];
    [NSApp activate];
    [self.settings makeKeyAndOrderFront:nil];
}

- (void)windowWillClose:(__unused NSNotification *)notification {
    self.connectionLabel = nil;
    self.permissionsButton = nil;
    self.loginButton = nil;
    self.scrollButton = nil;
    self.settings = nil;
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
    [self refreshSettingsControls];
}

- (void)requestPermissions {
    if (!CGPreflightPostEventAccess()) CGRequestPostEventAccess();
    if (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted) {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
    }
    [self refreshSettingsControls];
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
    [self refreshSettingsControls];
}

- (void)updateStatus {
    if (!self.settings) return;

    NSMutableArray<NSString *> *routes = [NSMutableArray array];
    for (Link *link in self.links) {
        NSString *transport = link->receiver ? (link->bolt ? @"Logi Bolt" : @"Logitech Unifying") : @"Bluetooth";
        NSMutableOrderedSet<NSString *> *models = [NSMutableOrderedSet orderedSet];
        NSMutableSet<NSString *> *connected = [NSMutableSet set];
        for (unsigned slot = 0; slot <= 6; slot++) {
            Mouse *mouse = &link->mice[slot];
            if (!isMaster(mouse->pid)) continue;
            NSString *name = modelName(mouse->pid);
            [models addObject:name];
            if (mouse->active) [connected addObject:name];
        }
        NSMutableArray<NSString *> *details = [NSMutableArray array];
        for (NSString *name in models) {
            [details addObject:[NSString stringWithFormat:@"%@ (%@)", name,
                [connected containsObject:name] ? @"connected" : @"offline"]];
        }
        NSString *detail = nil;
        if (details.count) detail = [details componentsJoinedByString:@", "];
        else if (link->pairingCount == 0) detail = @"no paired devices";
        else detail = @"waiting for an MX Master 3 or 3S";
        [routes addObject:[NSString stringWithFormat:@"%@ — %@", transport, detail]];
    }
    NSString *status = routes.count ? [routes componentsJoinedByString:@"\n"] :
        @"Waiting for an MX Master 3, MX Master 3S, or Logitech receiver.";
    if (![self.connectionLabel.stringValue isEqualToString:status]) self.connectionLabel.stringValue = status;
    self.scrollButton.state = [self scrollDirectionState];
}

- (void)refreshSettingsControls {
    if (!self.settings) return;
    self.scrollButton.state = [self scrollDirectionState];
    SMAppServiceStatus loginStatus = SMAppService.mainAppService.status;
    self.loginButton.state = loginStatus == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.permissionsButton.hidden = CGPreflightPostEventAccess() &&
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted;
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
    link->pairingCount = -1;
    if (!receiver) link->mice[0] = (Mouse){.pid = pid, .online = true};
    os_log(OS_LOG_DEFAULT, "Opened HID interface %{public}04x", pid);
    [self.links addObject:link];
    IOHIDDeviceRegisterInputReportCallback(device, link->input, sizeof(link->input), inputReport, (__bridge void *)link);
    [link refresh];
    [self updateStatus];
}

- (void)removeDevice:(IOHIDDeviceRef)device {
    NSUInteger index = [self.links indexOfObjectPassingTest:^BOOL(Link *link, __unused NSUInteger index, __unused BOOL *stop) {
        return link->device == device;
    }];
    if (index == NSNotFound) return;
    [self.links[index] closeRestoringButton:NO closeDevice:NO];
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

- (void)stopMonitoringRestoringButtons:(BOOL)restore {
    for (Link *link in self.links) [link closeRestoringButton:restore closeDevice:YES];
    [self.links removeAllObjects];
    if (!self.manager) return;
    IOHIDManagerUnscheduleFromRunLoop(self.manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    CFRelease(self.manager);
    self.manager = NULL;
}

- (void)rescanDevices {
    [self stopMonitoringRestoringButtons:NO];
    [self startMonitoring];
    [self updateStatus];
}

- (void)didWake:(__unused NSNotification *)notification {
    os_log_info(OS_LOG_DEFAULT, "System woke from sleep; rescanning HID devices");
    [self rescanDevices];
}

- (void)applicationWillTerminate:(__unused NSNotification *)notification {
    [self stopMonitoringRestoringButtons:YES];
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
