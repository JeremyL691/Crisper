import Foundation
import os.log

enum PrivilegedHelperError: LocalizedError, Equatable, Sendable {
    case disallowedCommand
    case authorizationCancelled
    case authorizationFailed(String)
    case notAuthorized
    case executionFailed(exitCode: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .disallowedCommand:
            return String(localized: "Blocked unauthorized privileged command.")
        case .authorizationCancelled:
            return String(localized: "Administrator authorization was canceled.")
        case let .authorizationFailed(message):
            return String(localized: "Administrator authorization failed: \(message)")
        case .notAuthorized:
            return String(localized: "One-time administrator authorization is required.")
        case let .executionFailed(exitCode, message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return String(localized: "Privileged command failed with exit status \(exitCode).")
            }
            return trimmed
        }
    }
}

/// Manages one-time administrator authorization via a strictly allowlisted per-UID sudoers drop-in
/// (`/etc/sudoers.d/crisper-power-<uid>`) and runs both `/usr/bin/osascript` and `/usr/bin/sudo -n`
/// off `@MainActor` so modal auth prompts never stall `BrightnessKeyService`'s key tap.
@MainActor
final class PrivilegedHelperService: ObservableObject {
    static let shared = PrivilegedHelperService()

    @Published private(set) var isAuthorized: Bool = false
    @Published private(set) var isBusy: Bool = false
    @Published var lastError: String? = nil

    private var busyCount = 0
    private nonisolated static let log = Logger(subsystem: "com.crisp.app", category: "privileged")
    nonisolated static let inFlightPmsetRegistry = InFlightProcessRegistry()
    nonisolated static let sleepDisableLockPath = SleepDisableMarkerStore.default.lockURL.path

    private init() {
        refreshStatus()
    }

    /// Reversible drain used by `applicationShouldTerminate` (R4-1 / R4-6): signals pending ON
    /// slots with stdin EOF + `SIGTERM` (never `SIGKILL`) without sealing the registry.
    @discardableResult
    nonisolated static func drainPendingOnWithoutSealingSync(timeout: TimeInterval = 0.6) -> Bool {
        inFlightPmsetRegistry.drainPendingOnWithoutSealingSync(timeout: timeout)
    }

    /// Atomically seals the registry against new `pmset` launches, signals any in-flight
    /// `pmset -a disablesleep 1` write (never `SIGKILL`ing lock-holding executors), and waits
    /// (bounded) for all reserved/running slots to finish before final OFF (R2-1 / R4-1).
    @discardableResult
    nonisolated static func drainOrAbortInFlightPmsetSync(timeout: TimeInterval = 0.6) -> Bool {
        inFlightPmsetRegistry.sealAndDrainOrAbortSync(timeout: timeout)
    }

    /// Prompts for one-time administrator authorization without executing a `pmset` command,
    /// allowing `ClamshellSleepController` to re-verify sleep/shutdown barriers before launching ON (R2-2).
    func ensureAuthorizationForClosedDisplay() async -> Result<Void, PrivilegedHelperError> {
        refreshStatus()
        if isAuthorized {
            return .success(())
        }
        beginBusy()
        lastError = nil
        defer { endBusy() }
        let result = await performInstall()
        if case let .failure(error) = result {
            recordFailure(error, shouldRecord: true, ignoreCancellation: true)
        }
        return result
    }

    private func beginBusy() {
        busyCount += 1
        if !isBusy { isBusy = true }
    }

    private func endBusy() {
        busyCount = max(0, busyCount - 1)
        if busyCount == 0, isBusy { isBusy = false }
    }

    /// Re-checks whether the managed per-UID sudoers drop-in is present on disk.
    func refreshStatus() {
        let authorized = FileManager.default.fileExists(atPath: PrivilegedHelperCommand.sudoersFilePath)
        if isAuthorized != authorized {
            isAuthorized = authorized
        }
    }

    /// Starts one-time authorization off `@MainActor`. Returns `false` if another operation is busy.
    @discardableResult
    func installAuthorization() -> Bool {
        guard !isBusy else { return false }
        beginBusy()
        lastError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.finishInstallAuthorization()
        }
        return true
    }

    /// Installs `/etc/sudoers.d/crisper-power-<uid>` via `/usr/bin/osascript` off `@MainActor`.
    @discardableResult
    func installAuthorizationAsync() async -> Bool {
        guard !isBusy else { return false }
        beginBusy()
        lastError = nil
        return await finishInstallAuthorization()
    }

    /// Starts authorization removal off `@MainActor`. Returns `false` if another operation is busy.
    @discardableResult
    func uninstallAuthorization() -> Bool {
        guard !isBusy else { return false }
        beginBusy()
        lastError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.finishUninstallAuthorization()
        }
        return true
    }

    /// Removes `/etc/sudoers.d/crisper-power-<uid>` via `/usr/bin/osascript` off `@MainActor`.
    @discardableResult
    func uninstallAuthorizationAsync() async -> Bool {
        guard !isBusy else { return false }
        beginBusy()
        lastError = nil
        return await finishUninstallAuthorization()
    }

    /// Executes an allowlisted privileged action via `/usr/bin/sudo -n` off the main thread.
    /// If not yet authorized and `promptIfNeeded` is true, installs authorization once and executes.
    /// Pass `recordError: false` for silent background reconciliation so `lastError` is untouched.
    func execute(
        _ action: PrivilegedAction,
        promptIfNeeded: Bool = true,
        recordError: Bool = true,
        shouldProceed: (@MainActor () -> Bool)? = nil,
        expectedOnEpoch: UInt64? = nil
    ) async -> Result<Void, PrivilegedHelperError> {
        guard PrivilegedHelperCommand.isAllowedAction(action.executablePath, arguments: action.arguments) else {
            recordFailure(.disallowedCommand, shouldRecord: recordError)
            return .failure(.disallowedCommand)
        }

        let trackBusy = promptIfNeeded || recordError
        if trackBusy { beginBusy() }
        if recordError { lastError = nil }
        defer { if trackBusy { endBusy() } }

        refreshStatus()
        var installedThisCall = false

        if !isAuthorized {
            guard promptIfNeeded else {
                recordFailure(.notAuthorized, shouldRecord: recordError)
                return .failure(.notAuthorized)
            }
            if case let .failure(authError) = await performInstall() {
                recordFailure(authError, shouldRecord: recordError, ignoreCancellation: true)
                return .failure(authError)
            }
            installedThisCall = true
        }

        if let shouldProceed, !shouldProceed() {
            return .failure(.authorizationCancelled)
        }

        let firstResult = await Self.runPrivilegedActionNonInteractive(
            action: action,
            expectedOnEpoch: expectedOnEpoch
        )
        if case .success = firstResult {
            return .success(())
        }

        // If the sudoers file existed on disk but was stale/unmatched, re-install once when allowed.
        if case let .failure(error) = firstResult,
           promptIfNeeded,
           !installedThisCall,
           Self.indicatesMissingPasswordlessGrant(error) {
            return await reinstallAndRetry(
                action: action,
                recordError: recordError,
                shouldProceed: shouldProceed,
                expectedOnEpoch: expectedOnEpoch
            )
        }

        if case let .failure(error) = firstResult {
            recordFailure(error, shouldRecord: recordError)
        }
        return firstResult
    }

    private func reinstallAndRetry(
        action: PrivilegedAction,
        recordError: Bool,
        shouldProceed: (@MainActor () -> Bool)?,
        expectedOnEpoch: UInt64?
    ) async -> Result<Void, PrivilegedHelperError> {
        if case let .failure(authError) = await performInstall() {
            recordFailure(authError, shouldRecord: recordError, ignoreCancellation: true)
            return .failure(authError)
        }
        if let shouldProceed, !shouldProceed() {
            return .failure(.authorizationCancelled)
        }
        let retryResult = await Self.runPrivilegedActionNonInteractive(
            action: action,
            expectedOnEpoch: expectedOnEpoch
        )
        if case let .failure(retryError) = retryResult {
            recordFailure(retryError, shouldRecord: recordError)
        }
        return retryResult
    }

    private func recordFailure(
        _ error: PrivilegedHelperError,
        shouldRecord: Bool,
        ignoreCancellation: Bool = false
    ) {
        guard shouldRecord else { return }
        if ignoreCancellation && error == .authorizationCancelled {
            lastError = nil
        } else {
            lastError = error.localizedDescription
        }
    }

    /// Executes an administrator shell script off `@MainActor` with parallel pipe draining,
    /// panel auto-dismiss suppression, and a bounded wall-clock timeout. Shared by
    /// `PrivilegedHelperService`, `HiDPIService`, and `CrispctlInstaller`.
    func runAdministratorShellScript(
        _ shellScript: String,
        timeout: TimeInterval = 120.0
    ) async -> Result<Void, PrivilegedHelperError> {
        await runAppleScript(shellScript, timeout: timeout)
    }

    /// Synchronous, bounded-timeout execution reserved for app termination teardown so
    /// `applicationWillTerminate` can reliably restore `pmset -a disablesleep 0` without hanging.
    /// Routes `setSleepDisabled` through bundled `crisperctl --pmset-exec` so the helper child
    /// owns `flock(LOCK_EX)` through write + readback (R3-1).
    nonisolated static func executeSyncWithTimeout(
        _ action: PrivilegedAction,
        timeout: TimeInterval = 1.5
    ) -> Bool {
        guard PrivilegedHelperCommand.isAllowedAction(action.executablePath, arguments: action.arguments) else {
            return false
        }
        let boundedTimeout = max(0.1, timeout)
        let request: SubprocessRequest
        var verifyInLockOffReadback = false
        if case let .setSleepDisabled(disableSleep) = action {
            if let helperPath = SleepDisableCrashGuard.resolveBundledCrisperctlPath() {
                request = makePmsetExecRequest(
                    helperPath: helperPath,
                    arguments: action.arguments,
                    disableSleep: disableSleep,
                    timeout: boundedTimeout,
                    captureOutput: !disableSleep
                )
                verifyInLockOffReadback = !disableSleep
            } else if disableSleep {
                return false
            } else {
                request = SubprocessRequest(
                    executablePath: "/usr/bin/sudo",
                    arguments: action.sudoArguments,
                    timeout: boundedTimeout,
                    captureOutput: false,
                    exclusiveLockPath: Self.sleepDisableLockPath,
                    exclusiveLockTimeout: min(max(0.2, boundedTimeout), 1.5)
                )
            }
        } else {
            request = SubprocessRequest(
                executablePath: "/usr/bin/sudo",
                arguments: action.sudoArguments,
                timeout: boundedTimeout,
                captureOutput: false
            )
        }

        let output = SubprocessRunner.runSync(request)
        if output.timedOut {
            Self.log.error("sync privileged command timed out after \(timeout, privacy: .public)s")
            return false
        }
        if let launchError = output.launchError {
            Self.log.error("sync privileged command launch failed: \(launchError, privacy: .public)")
            return false
        }
        guard output.succeeded else { return false }
        if verifyInLockOffReadback {
            return PrivilegedHelperCommand.parseSleepDisabledFromPmsetOutput(output.stdoutText) == false
        }
        return true
    }

    /// Reads the live macOS `SleepDisabled` value from `/usr/bin/pmset -g` off `@MainActor`
    /// with a bounded wall-clock timeout and parallel pipe draining.
    nonisolated static func readSystemSleepDisabled(timeout: TimeInterval = 2.0) async -> Bool? {
        let output = await SubprocessRunner.run(
            SubprocessRequest(
                executablePath: "/usr/bin/pmset",
                arguments: ["-g"],
                timeout: max(0.1, timeout),
                captureOutput: true
            )
        )
        guard output.succeeded else { return nil }
        return PrivilegedHelperCommand.parseSleepDisabledFromPmsetOutput(output.stdoutText)
    }

    /// Synchronous bounded-timeout readback of `/usr/bin/pmset -g` for termination verification.
    nonisolated static func readSystemSleepDisabledSync(timeout: TimeInterval = 1.0) -> Bool? {
        let output = SubprocessRunner.runSync(
            SubprocessRequest(
                executablePath: "/usr/bin/pmset",
                arguments: ["-g"],
                timeout: max(0.1, timeout),
                captureOutput: true
            )
        )
        guard output.succeeded else { return nil }
        return PrivilegedHelperCommand.parseSleepDisabledFromPmsetOutput(output.stdoutText)
    }

    nonisolated static func isMissingAuthorizationError(_ error: PrivilegedHelperError) -> Bool {
        if error == .notAuthorized { return true }
        return indicatesMissingPasswordlessGrant(error)
    }

    // MARK: - Private Helpers

    private func finishInstallAuthorization() async -> Bool {
        defer { endBusy() }
        let result = await performInstall()
        switch result {
        case .success:
            ClamshellGuardService.shared.handleAuthorizationUpdated()
            return true
        case let .failure(error):
            lastError = error == .authorizationCancelled ? nil : error.localizedDescription
            return false
        }
    }

    private func finishUninstallAuthorization() async -> Bool {
        defer { endBusy() }
        // P1-1: Must confirm SleepDisabled == 0 via pmset -g BEFORE removing sudoers;
        // if restoration cannot be confirmed, refuse to revoke authorization so Crisper
        // retains passwordless recovery access and keeps CrashGuard armed.
        let prepResult = await ClamshellGuardService.shared.prepareForAuthorizationRemoval()
        if case let .failure(prepError) = prepResult {
            ClamshellGuardService.shared.finishAuthorizationRemoval(succeeded: false)
            let detail = prepError.localizedDescription
            lastError = String(
                localized: "Could not restore normal sleep (SleepDisabled=0), so authorization was kept: \(detail)"
            )
            Self.log.error("Refused to uninstall sudoers because SleepDisabled=0 was not confirmed: \(detail, privacy: .public)")
            return false
        }
        let result = await runAppleScript(PrivilegedHelperCommand.uninstallShellScript())
        refreshStatus()
        switch result {
        case .success:
            ClamshellGuardService.shared.finishAuthorizationRemoval(succeeded: !isAuthorized)
            return !isAuthorized
        case let .failure(error):
            ClamshellGuardService.shared.finishAuthorizationRemoval(succeeded: false)
            lastError = error == .authorizationCancelled ? nil : error.localizedDescription
            return false
        }
    }

    private func performInstall() async -> Result<Void, PrivilegedHelperError> {
        let result = await runAppleScript(PrivilegedHelperCommand.installShellScript())
        refreshStatus()
        switch result {
        case .success:
            return isAuthorized
                ? .success(())
                : .failure(.authorizationFailed(String(localized: "Helper authorization file was not installed.")))
        case let .failure(error):
            return .failure(error)
        }
    }

    private func runAppleScript(
        _ shellScript: String,
        timeout: TimeInterval = 120.0
    ) async -> Result<Void, PrivilegedHelperError> {
        let escaped = PrivilegedHelperCommand.appleScriptLiteral(shellScript)
        let source = "do shell script \"\(escaped)\" with administrator privileges\n"

        // Suppress panel auto-dismiss while the system authentication sheet holds key focus,
        // mirroring HiDPIService's generation-guarded suppression window.
        PanelOpenGuard.suppressAutoDismiss = true
        let generation = PanelOpenGuard.suppressGeneration
        defer {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                if PanelOpenGuard.suppressGeneration == generation {
                    PanelOpenGuard.suppressAutoDismiss = false
                }
            }
        }

        return await Self.runOsascriptOffMain(source: source, timeout: timeout)
    }

    private nonisolated static func runOsascriptOffMain(
        source: String,
        timeout: TimeInterval = 120.0
    ) async -> Result<Void, PrivilegedHelperError> {
        let output = await SubprocessRunner.run(
            SubprocessRequest(
                executablePath: "/usr/bin/osascript",
                arguments: ["-"],
                stdinData: Data(source.utf8),
                timeout: timeout,
                captureOutput: true
            )
        )
        if let launchError = output.launchError {
            return .failure(.authorizationFailed(launchError))
        }
        if output.timedOut {
            Self.log.error("Administrator script timed out after \(timeout, privacy: .public)s")
            return .failure(.authorizationFailed(String(localized: "Administrator prompt timed out.")))
        }
        if output.cancelled {
            return .failure(.authorizationCancelled)
        }
        if output.succeeded {
            return .success(())
        }
        let message = output.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        if message.contains("(-128)") || message.localizedCaseInsensitiveContains("cancel") {
            return .failure(.authorizationCancelled)
        }
        let display = message.isEmpty
            ? String(localized: "Exit status \(output.exitCode)")
            : message
        Self.log.error("Administrator script failed: \(display, privacy: .public)")
        return .failure(.authorizationFailed(display))
    }

    nonisolated static func indicatesMissingPasswordlessGrant(_ error: PrivilegedHelperError) -> Bool {
        guard case let .executionFailed(_, message) = error else { return false }
        return message.localizedCaseInsensitiveContains("password is required")
            || message.localizedCaseInsensitiveContains("not allowed to execute")
    }

    private nonisolated static func makePmsetExecRequest(
        helperPath: String,
        arguments: [String],
        disableSleep: Bool,
        timeout: TimeInterval,
        captureOutput: Bool
    ) -> SubprocessRequest {
        let lockTimeout = min(3.0, max(0.2, timeout))
        var helperArgs = [
            "--pmset-exec",
            "--lock", Self.sleepDisableLockPath,
            "--lock-timeout", String(format: "%.2f", lockTimeout),
            "--timeout", String(format: "%.2f", timeout)
        ]
        if disableSleep {
            helperArgs.append("--abort-on-stdin-eof")
        }
        helperArgs.append("--")
        helperArgs.append(contentsOf: arguments)
        return SubprocessRequest(
            executablePath: helperPath,
            arguments: helperArgs,
            timeout: timeout + lockTimeout,
            captureOutput: captureOutput,
            exclusiveLockPath: nil,
            preLaunchLockWaitPath: disableSleep ? Self.sleepDisableLockPath : nil,
            exclusiveLockTimeout: lockTimeout,
            keepStdinOpenUntilExit: disableSleep,
            allowForceKill: false
        )
    }

    private nonisolated static func runPrivilegedActionNonInteractive(
        action: PrivilegedAction,
        timeout: TimeInterval = 8.0,
        expectedOnEpoch: UInt64? = nil
    ) async -> Result<Void, PrivilegedHelperError> {
        let isSleepDisableOn = (action == .setSleepDisabled(true))
        let request: SubprocessRequest
        if case let .setSleepDisabled(disableSleep) = action {
            if let helperPath = SleepDisableCrashGuard.resolveBundledCrisperctlPath() {
                request = makePmsetExecRequest(
                    helperPath: helperPath,
                    arguments: action.arguments,
                    disableSleep: disableSleep,
                    timeout: timeout,
                    captureOutput: true
                )
            } else if disableSleep {
                return .failure(.executionFailed(
                    exitCode: -1,
                    message: "Bundled crisperctl helper is unavailable for Closed-Display Mode."
                ))
            } else {
                request = SubprocessRequest(
                    executablePath: "/usr/bin/sudo",
                    arguments: action.sudoArguments,
                    timeout: timeout,
                    captureOutput: true,
                    exclusiveLockPath: Self.sleepDisableLockPath,
                    exclusiveLockTimeout: 3.0
                )
            }
        } else {
            request = SubprocessRequest(
                executablePath: "/usr/bin/sudo",
                arguments: action.sudoArguments,
                timeout: timeout,
                captureOutput: true
            )
        }

        let output = await SubprocessRunner.run(
            request,
            registry: action.executablePath == "/usr/bin/pmset" ? inFlightPmsetRegistry : nil,
            abortOnShutdown: isSleepDisableOn,
            expectedOnEpoch: isSleepDisableOn ? expectedOnEpoch : nil
        )
        if let launchError = output.launchError {
            return .failure(.executionFailed(exitCode: -1, message: launchError))
        }
        if output.timedOut {
            Self.log.error("privileged command timed out after \(timeout, privacy: .public)s")
            return .failure(.executionFailed(exitCode: -2, message: "Timed out waiting for sudo -n."))
        }
        if output.cancelled {
            return .failure(.executionFailed(exitCode: -3, message: "Privileged command was cancelled."))
        }
        if output.succeeded {
            return .success(())
        }
        let message = output.stderrText
        Self.log.error("privileged command failed (\(output.exitCode)): \(message, privacy: .public)")
        return .failure(.executionFailed(exitCode: output.exitCode, message: message))
    }
}
