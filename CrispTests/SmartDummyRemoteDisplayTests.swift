import XCTest

/// A remote-desktop app brings its own virtual screen and then disables every other display,
/// Smart Dummy included. Smart Dummy must not treat that desk as headless and remount.
final class SmartDummyRemoteDisplayTests: XCTestCase {
    private let config = SmartVirtualDisplayConfig(isEnabled: true)

    private let remoteScreen: [String: Any] = [
        "kCGDisplayIsVirtualDevice": true,
        "DisplayProductName": ["en_US": "Remote Display"]
    ]
    private let monitor: [String: Any] = [
        "kCGDisplayIsVirtualDevice": false,
        "DisplayProductName": ["en_US": "XG27ACG"]
    ]
    private let phantom: [String: Any] = [
        "kCGDisplayIsVirtualDevice": true,
        "DisplayProductName": [String: Any]()
    ]

    /// An Apple Silicon laptop on AC with the lid open or closed and no built-in panel online.
    private func phase(
        online: [[String: Any]],
        hardwarePipesConnected: Int,
        asleep: Bool = false
    ) -> SmartVirtualDisplayPhase {
        let count = SmartVirtualDisplayPolicy.resolveExternalPhysicalCount(
            cgOnlineExternalCount: online.count,
            kernelExternalCount: hardwarePipesConnected,
            softDisconnectedExternalCount: 0,
            areScreensAsleep: asleep,
            cgSoftwareExternalCount: online.filter {
                SmartVirtualDisplayPolicy.isSoftwareDisplay(coreDisplayInfo: $0)
            }.count
        )
        return SmartVirtualDisplayPolicy.evaluate(
            config: config,
            input: SmartVirtualDisplayInput(powerSource: .ac, activePhysicalExternalCount: count)
        ).phase
    }

    func testRemoteSessionDoesNotStartAMountDisableLoop() {
        var mounts = 0
        var dummyOnline = false
        for _ in 0..<10 {
            // The dummy is never in the sampled list: it is excluded as Crisper's own.
            if phase(online: [remoteScreen], hardwarePipesConnected: 0) == .activeMounted, !dummyOnline {
                mounts += 1
                dummyOnline = true
            }
            // The remote app disables whatever else came online.
            dummyOnline = false
        }
        XCTAssertEqual(mounts, 0)
    }

    func testNoDisplayMountsFallback() {
        XCTAssertEqual(phase(online: [], hardwarePipesConnected: 0), .activeMounted)
    }

    func testRemoteScreenAppearingYieldsAndLeavingRestoresFallback() {
        XCTAssertEqual(phase(online: [], hardwarePipesConnected: 0), .activeMounted)
        XCTAssertEqual(phase(online: [remoteScreen], hardwarePipesConnected: 0), .armedStandby)
        XCTAssertEqual(phase(online: [], hardwarePipesConnected: 0), .activeMounted)
    }

    func testRealMonitorPlugAndUnplug() {
        XCTAssertEqual(phase(online: [monitor], hardwarePipesConnected: 1), .armedStandby)
        // Unplugged: the kernel drops the pipe before CoreGraphics drops the entry.
        XCTAssertEqual(phase(online: [monitor], hardwarePipesConnected: 0), .activeMounted)
        XCTAssertEqual(phase(online: [], hardwarePipesConnected: 0), .activeMounted)
    }

    func testNamelessPhantomDoesNotSuppressFallback() {
        XCTAssertEqual(phase(online: [phantom], hardwarePipesConnected: 0), .activeMounted)
    }

    func testUnplugDuringRemoteSessionStaysInStandby() {
        XCTAssertEqual(phase(online: [monitor, remoteScreen], hardwarePipesConnected: 0), .armedStandby)
    }

    func testRemoteScreenCountsTheSameWhileScreensSleep() {
        XCTAssertEqual(phase(online: [remoteScreen], hardwarePipesConnected: 0, asleep: true), .armedStandby)
    }

    func testMissingDisplayInfoIsNotASoftwareDisplay() {
        XCTAssertFalse(SmartVirtualDisplayPolicy.isSoftwareDisplay(coreDisplayInfo: nil))
        XCTAssertFalse(SmartVirtualDisplayPolicy.isSoftwareDisplay(coreDisplayInfo: ["kCGDisplayIsVirtualDevice": true]))
        // CoreDisplay hands the flag over as a number.
        XCTAssertTrue(SmartVirtualDisplayPolicy.isSoftwareDisplay(
            coreDisplayInfo: ["kCGDisplayIsVirtualDevice": NSNumber(value: 1), "DisplayProductName": "Remote"]
        ))
    }
}
