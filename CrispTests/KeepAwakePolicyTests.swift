import XCTest

final class KeepAwakePolicyTests: XCTestCase {
    func testDefaultsAndCodableRoundTrip() throws {
        let defaultConfig = KeepAwakeConfig()
        XCTAssertFalse(defaultConfig.isEnabled)
        XCTAssertEqual(defaultConfig.mode, .onACPower)
        XCTAssertEqual(KeepAwakeMode.allCases, [.alwaysAwake, .onACPower])
        XCTAssertEqual(KeepAwakeMode.alwaysAwake.id, "alwaysAwake")
        XCTAssertEqual(KeepAwakeMode.onACPower.id, "onACPower")

        let custom = KeepAwakeConfig(isEnabled: true, mode: .alwaysAwake)
        let decoded = try JSONDecoder().decode(KeepAwakeConfig.self, from: JSONEncoder().encode(custom))
        XCTAssertEqual(decoded, custom)

        for phase in [KeepAwakePhase.disabled, .suspendedOnBattery, .active] {
            let roundTripped = try JSONDecoder().decode(KeepAwakePhase.self, from: JSONEncoder().encode(phase))
            XCTAssertEqual(roundTripped, phase)
        }
    }

    func testDisabledStaysOffAcrossModesAndPowerStates() {
        let expected = KeepAwakeDecision(phase: .disabled, shouldHoldAssertion: false)
        for mode in KeepAwakeMode.allCases {
            let config = KeepAwakeConfig(isEnabled: false, mode: mode)
            XCTAssertEqual(KeepAwakePolicy.evaluate(config: config, isOnACPower: true), expected)
            XCTAssertEqual(KeepAwakePolicy.evaluate(config: config, isOnACPower: false), expected)
        }
    }

    func testManualOffNeverAutoRestoresOnBatteryToACTransition() {
        for mode in KeepAwakeMode.allCases {
            let config = KeepAwakeConfig(isEnabled: false, mode: mode)
            let onBattery = KeepAwakePolicy.evaluate(config: config, isOnACPower: false)
            let onAC = KeepAwakePolicy.evaluate(config: config, isOnACPower: true)
            XCTAssertEqual(onBattery, KeepAwakeDecision(phase: .disabled, shouldHoldAssertion: false))
            XCTAssertEqual(onAC, KeepAwakeDecision(phase: .disabled, shouldHoldAssertion: false))
        }
    }

    func testAlwaysAwakeHoldsAssertionOnACAndBattery() {
        let config = KeepAwakeConfig(isEnabled: true, mode: .alwaysAwake)
        let expected = KeepAwakeDecision(
            phase: .active,
            shouldHoldAssertion: true,
            shouldDisableSystemSleep: true,
            isClosedDisplayBatteryCutoffActive: false
        )
        XCTAssertEqual(KeepAwakePolicy.evaluate(config: config, isOnACPower: true), expected)
        XCTAssertEqual(KeepAwakePolicy.evaluate(config: config, isOnACPower: false), expected)
        XCTAssertEqual(KeepAwakePolicy.evaluate(config: config, isOnACPower: false, batteryPercent: 21), expected)
        XCTAssertEqual(KeepAwakePolicy.evaluate(config: config, isOnACPower: false, batteryPercent: 85), expected)
    }

    func testAlwaysAwakeBatteryCutoffRestoresSleepAtOrBelowTwentyPercent() {
        let config = KeepAwakeConfig(isEnabled: true, mode: .alwaysAwake)
        let cutoffExpected = KeepAwakeDecision(
            phase: .active,
            shouldHoldAssertion: true,
            shouldDisableSystemSleep: false,
            isClosedDisplayBatteryCutoffActive: true
        )
        for level in [20, 19, 10, 1, 0] {
            XCTAssertEqual(
                KeepAwakePolicy.evaluate(config: config, isOnACPower: false, batteryPercent: level),
                cutoffExpected,
                "Expected closed-display battery cutoff at \(level)%"
            )
        }

        // On AC power, even a low battery allows closed-display operation because the Mac is charging.
        let chargingExpected = KeepAwakeDecision(
            phase: .active,
            shouldHoldAssertion: true,
            shouldDisableSystemSleep: true,
            isClosedDisplayBatteryCutoffActive: false
        )
        XCTAssertEqual(
            KeepAwakePolicy.evaluate(config: config, isOnACPower: true, batteryPercent: 10),
            chargingExpected
        )
    }

    func testOnACPowerSuspendsOnBatteryAndRestoresImmediatelyOnAC() {
        let config = KeepAwakeConfig(isEnabled: true, mode: .onACPower)
        let activeExpected = KeepAwakeDecision(
            phase: .active,
            shouldHoldAssertion: true,
            shouldDisableSystemSleep: true,
            isClosedDisplayBatteryCutoffActive: false
        )
        let suspendedExpected = KeepAwakeDecision(
            phase: .suspendedOnBattery,
            shouldHoldAssertion: false,
            shouldDisableSystemSleep: false,
            isClosedDisplayBatteryCutoffActive: false
        )

        let onAC = KeepAwakePolicy.evaluate(config: config, isOnACPower: true, batteryPercent: 80)
        XCTAssertEqual(onAC, activeExpected)

        let onBattery = KeepAwakePolicy.evaluate(config: config, isOnACPower: false, batteryPercent: 80)
        XCTAssertEqual(onBattery, suspendedExpected)

        let restored = KeepAwakePolicy.evaluate(config: config, isOnACPower: true, batteryPercent: 79)
        XCTAssertEqual(restored, activeExpected)
    }

    func testModeSwitchOnBatteryTogglesSuspendedAndActive() {
        let onACPower = KeepAwakeConfig(isEnabled: true, mode: .onACPower)
        let alwaysAwake = KeepAwakeConfig(isEnabled: true, mode: .alwaysAwake)
        XCTAssertEqual(
            KeepAwakePolicy.evaluate(config: onACPower, isOnACPower: false, batteryPercent: 60),
            KeepAwakeDecision(
                phase: .suspendedOnBattery,
                shouldHoldAssertion: false,
                shouldDisableSystemSleep: false,
                isClosedDisplayBatteryCutoffActive: false
            )
        )
        XCTAssertEqual(
            KeepAwakePolicy.evaluate(config: alwaysAwake, isOnACPower: false, batteryPercent: 60),
            KeepAwakeDecision(
                phase: .active,
                shouldHoldAssertion: true,
                shouldDisableSystemSleep: true,
                isClosedDisplayBatteryCutoffActive: false
            )
        )
    }

    func testManagedPolicyOverrideDisablesBothModesOnACAndBattery() {
        let expected = KeepAwakeDecision(phase: .disabled, shouldHoldAssertion: false)
        for mode in KeepAwakeMode.allCases {
            let config = KeepAwakeConfig(isEnabled: true, mode: mode)
            XCTAssertEqual(
                KeepAwakePolicy.evaluate(config: config, isOnACPower: true, isDisabledByPolicy: true),
                expected
            )
            XCTAssertEqual(
                KeepAwakePolicy.evaluate(config: config, isOnACPower: false, isDisabledByPolicy: true),
                expected
            )
        }
    }
}
