#if os(macOS)
import Foundation
import IOKit.hid
import IOKit.hidsystem

enum MacSteamControllerAccess {
    static let vendorID = 0x28de
    static let productIDs = [0x1302, 0x1303, 0x1304]

    // Discover the Valve hardware without opening its keyboard/mouse collections.
    // A connected Puck can be empty. Only a native input report confirms a controller.
    static var hardwarePresent: Bool {
        productIDs.contains { product in
            guard let matching = IOServiceMatching("IOHIDDevice") as NSMutableDictionary? else { return false }
            matching[kIOPropertyMatchKey] = [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: product]
            let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            guard service != IO_OBJECT_NULL else { return false }
            IOObjectRelease(service)
            return true
        }
    }

    static var authorized: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    static func requestAccess() -> Bool {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }
}
#endif
