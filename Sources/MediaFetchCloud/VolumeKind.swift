import Foundation
#if canImport(IOKit)
import IOKit
#endif

#if !MEDIAFETCH_STORE_PROFILE
/// Whether a folder sits on a spinning hard disk. Many parallel connections
/// writing to scattered offsets make a hard disk seek constantly, so downloads
/// to one use fewer connections and run one at a time.
public enum VolumeKind {
    private static let cache = NSCache<NSString, NSNumber>()

    public static func isRotational(_ url: URL) -> Bool {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return false }
        let device = withUnsafePointer(to: &info.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard device.hasPrefix("/dev/") else { return false } // network or virtual volume
        if let known = cache.object(forKey: device as NSString) { return known.boolValue }
        let rotational = mediumIsRotational(bsdName: String(device.dropFirst(5)))
        cache.setObject(NSNumber(value: rotational), forKey: device as NSString)
        return rotational
    }

    /// Walks up from the volume's BSD device to the drive that reports its
    /// "Medium Type". APFS volumes sit on a synthesized container, so the
    /// physical store is found through the parents.
    private static func mediumIsRotational(bsdName: String) -> Bool {
        #if canImport(IOKit)
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return false }
        var service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return false }
        var depth = 0
        while service != 0 && depth < 32 {
            if let characteristics = IORegistryEntryCreateCFProperty(service, "Device Characteristics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any], let medium = characteristics["Medium Type"] as? String {
                IOObjectRelease(service)
                return medium == "Rotational"
            }
            if let store = IORegistryEntryCreateCFProperty(service, "Physical Store" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String, store != bsdName {
                // An APFS volume names the partition it lives on.
                IOObjectRelease(service)
                return mediumIsRotational(bsdName: store)
            }
            var parent: io_registry_entry_t = 0
            let result = IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent)
            IOObjectRelease(service)
            service = result == KERN_SUCCESS ? parent : 0
            depth += 1
        }
        if service != 0 { IOObjectRelease(service) }
        #endif
        return false
    }
}
#endif
