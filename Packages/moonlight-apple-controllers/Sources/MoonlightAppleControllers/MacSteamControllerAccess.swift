#if os(macOS)
import Foundation
import IOKit.hid
import IOKit.hidsystem

/// macOS access to Valve's Steam Controller HID interfaces. Reading these never prompts;
/// `requestAccess()` shows the system Input Monitoring request and is for the client's own action.
public enum MacSteamControllerAccess {
    public static let vendorID = 0x28de
    public static let productIDs = [0x1302, 0x1303, 0x1304]

    // Discover the Valve hardware without opening its keyboard/mouse collections.
    // A connected Puck can be empty. Only a native input report confirms a controller.
    public static var hardwarePresent: Bool {
        productIDs.contains { product in
            guard let matching = IOServiceMatching("IOHIDDevice") as NSMutableDictionary? else { return false }
            matching[kIOPropertyMatchKey] = [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: product]
            let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            guard service != IO_OBJECT_NULL else { return false }
            IOObjectRelease(service)
            return true
        }
    }

    public static var authorized: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    public static func requestAccess() -> Bool {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }
}
#endif
