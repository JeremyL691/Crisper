import Foundation

/// Pure routing helper for `IOPMrootDomain` general-interest notifications and power-source
/// sampling policy, keeping SDK constant verification and event dispatch directly unit-testable.
enum RootDomainInterestPolicy {
    /// Exported directly from `<IOKit/pwr_mgt/IOPM.h>` (`kIOPMMessageClamshellStateChange == 0xE0034100`).
    static var clamshellStateChangeMessageType: UInt32 {
        CrispIOPMMessageClamshellStateChange()
    }

    /// Evaluates whether a root-domain interest notification should trigger clamshell handling.
    @discardableResult
    static func dispatch(
        messageType: UInt32,
        readClamshellClosed: () -> Bool,
        lastKnownClamshellClosed: inout Bool?,
        onClamshellChanged: () -> Void,
        onFastHardwareEvent: () -> Void,
        onEvent: (_ reason: String, _ immediate: Bool, _ followupDelayMs: UInt64?) -> Void
    ) -> Bool {
        guard messageType == clamshellStateChangeMessageType else { return false }
        let currentClosed = readClamshellClosed()
        if lastKnownClamshellClosed != currentClosed {
            lastKnownClamshellClosed = currentClosed
            onClamshellChanged()
        }
        onFastHardwareEvent()
        onEvent("ClamshellStateChange", true, 150)
        return true
    }

    /// Maps an IOKit providing-power-source string to a conservative `PowerSourceState`.
    /// When IOKit returns `nil` (unavailable/transient failure):
    /// - Desktop Macs (`hasInternalBattery == false`) stay `.ac`.
    /// - Battery-equipped laptops (`hasInternalBattery == true`) return `.unknown` rather than `.ac`.
    static func resolvePowerSourceState(
        providingSourceType: String?,
        hasInternalBattery: Bool,
        acPowerKey: String = "AC Power",
        batteryPowerKey: String = "Battery Power",
        upsPowerKey: String = "UPS Power"
    ) -> PowerSourceState {
        guard let sourceType = providingSourceType else {
            return hasInternalBattery ? .unknown : .ac
        }
        if sourceType == acPowerKey {
            return .ac
        }
        if sourceType == batteryPowerKey || sourceType == upsPowerKey {
            return .battery
        }
        return hasInternalBattery ? .unknown : .ac
    }
}
