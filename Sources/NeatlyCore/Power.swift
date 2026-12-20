import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// Battery-friendly scheduling: is the Mac on wall power, and "stay awake while this runs".
public enum Power {
    /// Tests set this; nil asks macOS.
    nonisolated(unsafe) static var override: Bool?

    /// Plugged in (a desktop Mac always is). Unknown counts as plugged in, so looks are never lost.
    public static var onCharger: Bool {
        if let override { return override }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return true }
        return type == kIOPMACPowerKey
    }

    /// Keep the Mac from idle-sleeping only while `work` runs, like `caffeinate` for a few seconds,
    /// so a full look is never cut off halfway. Released as soon as it's done.
    public static func stayAwake<T>(_ reason: String, _ work: () async -> T) async -> T {
        var id: IOPMAssertionID = 0
        let ok = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                             IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id) == kIOReturnSuccess
        defer { if ok { IOPMAssertionRelease(id) } }
        return await work()
    }
}
