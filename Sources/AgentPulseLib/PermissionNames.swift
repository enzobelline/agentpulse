import Foundation

/// What System Settings → Privacy & Security calls the permission to move
/// other apps' windows. macOS renamed it twice; from 27.3 "Accessibility" is
/// a separate setting for assistive apps. install.sh and configure.sh have
/// the same list.
public func windowControlPermissionName(on version: OperatingSystemVersion) -> String {
    switch (version.majorVersion, version.minorVersion) {
    case (..<27, _): "Accessibility"
    case (27, ..<3): "Device Control and Data Access"
    default: "System & App Protection Override"
    }
}
