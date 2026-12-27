import Foundation
import Testing
@testable import AgentPulseLib

struct PermissionNamesTests {
    @Test("The permission is named as System Settings names it", arguments: [
        (15, 0, "Accessibility"), (26, 9, "Accessibility"),
        (27, 0, "Device Control and Data Access"), (27, 2, "Device Control and Data Access"),
        (27, 3, "System & App Protection Override"), (28, 0, "System & App Protection Override"),
    ])
    func names(major: Int, minor: Int, expected: String) {
        let version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 1)
        #expect(windowControlPermissionName(on: version) == expected)
    }
}
