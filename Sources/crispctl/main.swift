import Darwin
import Foundation
import IOKit

private let kPMSetClamshellSleepStateSelector: UInt32 = 12
private nonisolated(unsafe) var gPmsetExecTerminated: sig_atomic_t = 0

private func openRootDomainConnection() -> io_connect_t {
    let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard rootDomain != IO_OBJECT_NULL else { return IO_OBJECT_NULL }
    defer { IOObjectRelease(rootDomain) }
    var conn: io_connect_t = IO_OBJECT_NULL
    guard IOServiceOpen(rootDomain, mach_task_self_, 0, &conn) == KERN_SUCCESS,
          conn != IO_OBJECT_NULL else {
        return IO_OBJECT_NULL
    }
    return conn
}

/// R3-3: Clears IOPMrootDomain Selector 12, verifying `IOConnectCallScalarMethod`'s return code.
/// On failure, closes the stale connection, reopens `IOPMrootDomain`, and retries up to 3 times
/// with bounded 50ms / 100ms / 200ms backoff.
private func resetKernelClamshellSleepDisabled(conn: inout io_connect_t) -> Bool {
    let backoffsUs: [useconds_t] = [50_000, 100_000, 200_000]
    for attempt in 0..<4 {
        if conn == IO_OBJECT_NULL {
            conn = openRootDomainConnection()
        }
        if conn != IO_OBJECT_NULL {
            var disableSleep: UInt64 = 0
            var outCount: UInt32 = 0
            let kr = IOConnectCallScalarMethod(
                conn,
                kPMSetClamshellSleepStateSelector,
                &disableSleep,
                1,
                nil,
                &outCount
            )
            if kr == KERN_SUCCESS {
                return true
            }
            IOServiceClose(conn)
            conn = IO_OBJECT_NULL
        }
        if attempt < backoffsUs.count {
            usleep(backoffsUs[attempt])
        }
    }
    return false
}

private func defaultCrashGuardLockPath() -> String {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Crisper/pmset-sleep.lock")
        .path
}

private func writeAllBytes(_ bytes: [UInt8], to fd: Int32) {
    bytes.withUnsafeBytes { raw in
        guard var base = raw.baseAddress else { return }
        var remaining = raw.count
        while remaining > 0 {
            let written = Darwin.write(fd, base, remaining)
            if written > 0 {
                base = base.advanced(by: written)
                remaining -= written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
}

private func parseLockFlag(in flags: [String]) -> String {
    for flag in ["--lock", "--lock-file"] {
        if let idx = flags.firstIndex(of: flag), idx + 1 < flags.count {
            return flags[idx + 1]
        }
    }
    return defaultCrashGuardLockPath()
}

private func parseDoubleFlag(_ flag: String, in flags: [String], defaultValue: TimeInterval) -> TimeInterval {
    guard let idx = flags.firstIndex(of: flag), idx + 1 < flags.count,
          let parsed = TimeInterval(flags[idx + 1]), parsed > 0 else {
        return defaultValue
    }
    return parsed
}

/// R3-1: Internal lock-holding executor `--pmset-exec --lock <lockPath> -- <pmset args...>`.
/// Holds `flock(LOCK_EX)` inside this independent child process across `posix_spawn` + `waitpid`
/// of `/usr/bin/sudo -n /usr/bin/pmset <args>` AND a post-write `/usr/bin/pmset -g` readback so
/// even parent `SIGKILL` cannot release the lock before the write completes.
private func runPmsetExecIfRequested(arguments: [String]) {
    guard arguments.first == "--pmset-exec" else { return }
    let rest = Array(arguments.dropFirst())
    guard let separatorIndex = rest.firstIndex(of: "--") else {
        Darwin._exit(64)
    }
    let flags = Array(rest[..<separatorIndex])
    let pmsetArgs = Array(rest[(separatorIndex + 1)...])

    gPmsetExecTerminated = 0
    signal(SIGTERM) { _ in gPmsetExecTerminated = 1 }
    signal(SIGINT) { _ in gPmsetExecTerminated = 1 }

    let config = PmsetExecEngine.Config(
        lockPath: parseLockFlag(in: flags),
        arguments: pmsetArgs,
        lockTimeout: parseDoubleFlag("--lock-timeout", in: flags, defaultValue: 3.0),
        commandTimeout: parseDoubleFlag("--timeout", in: flags, defaultValue: 8.0),
        abortOnStdinEOF: flags.contains("--abort-on-stdin-eof")
    )
    let outcome = PmsetExecEngine.run(
        config: config,
        isCancelled: { gPmsetExecTerminated != 0 },
        isStdinEOF: { PowerGuardLock.isPipeClosed(STDIN_FILENO) },
        runCommand: { args, timeout in
            // R6-1 / R7-1: Never signal/kill `sudo` while supervising ANY `pmset` write (ON,
            // normal OFF, or compensating OFF); wait patiently until `sudo` exits naturally so
            // root `pmset` finishes before `pmset -g` readback and `flock` release.
            let res = PowerGuardProcess.spawnAndWait(
                executablePath: "/usr/bin/sudo",
                arguments: ["-n", "/usr/bin/pmset"] + args,
                timeout: timeout,
                captureStdout: false,
                inheritStderr: true,
                waitWithoutSignalingOnTimeout: true
            )
            return res.timedOut ? 124 : res.exitCode
        },
        readPmsetOutput: { timeout in
            let res = PowerGuardProcess.spawnAndWait(
                executablePath: "/usr/bin/pmset",
                arguments: ["-g"],
                timeout: timeout,
                captureStdout: true,
                inheritStderr: false
            )
            return (res.exitCode == 0 && !res.timedOut) ? res.stdout : nil
        }
    )
    if !outcome.readbackStdout.isEmpty {
        writeAllBytes(Array(outcome.readbackStdout), to: STDOUT_FILENO)
    }
    Darwin._exit(outcome.exitCode)
}

/// Internal zero-CPU Pipe-EOF crash watchdog invoked by Crisper before asserting global sleep
/// disable state. Pre-opens `IOPMrootDomain` before emitting `READY\n` (R3-3), blocks in kernel
/// `read(0, ...)` until parent exit/SIGKILL closes the pipe, then acquires the shared `flock`
/// (retrying across bounded windows and NEVER racing unlocked) and runs Selector 12 clear +
/// `sudo -n pmset -a disablesleep 0` + `pmset -g` verification via `posix_spawn` + `waitpid`
/// while holding the lock until completion (R3-1).
private func runCrashGuardIfRequested(arguments: [String]) {
    guard arguments.first == "--crash-guard" else { return }
    let flags = Array(arguments.dropFirst())
    let resetPmset = flags.contains("--reset-pmset")
    let lockPath = parseLockFlag(in: flags)

    signal(SIGTERM) { _ in Darwin._exit(0) }
    signal(SIGINT) { _ in Darwin._exit(0) }

    // R3-3: Verify IOPMrootDomain is openable BEFORE advertising READY\n.
    var rootDomainConn = openRootDomainConnection()
    guard rootDomainConn != IO_OBJECT_NULL else {
        Darwin._exit(1)
    }
    writeAllBytes(Array("READY\n".utf8), to: STDOUT_FILENO)

    var buffer = [UInt8](repeating: 0, count: 64)
    while true {
        let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
        if count > 0 { continue }
        if count < 0 && errno == EINTR { continue }
        break
    }

    let recovery = CrashGuardRecoveryEngine.runEOFRecovery(
        config: .init(lockPath: lockPath, resetPmset: resetPmset),
        clearSelector12: { resetKernelClamshellSleepDisabled(conn: &rootDomainConn) },
        runPmsetOff: {
            // R7-1: Wait patiently for `sudo -n pmset -a disablesleep 0` to exit naturally
            // inside flock before verifying with `pmset -g`.
            PowerGuardProcess.spawnAndWait(
                executablePath: "/usr/bin/sudo",
                arguments: ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"],
                timeout: 5.0,
                captureStdout: false,
                inheritStderr: false,
                waitWithoutSignalingOnTimeout: true
            ).exitCode
        },
        readSleepDisabled: {
            let res = PowerGuardProcess.spawnAndWait(
                executablePath: "/usr/bin/pmset",
                arguments: ["-g"],
                timeout: 2.0,
                captureStdout: true,
                inheritStderr: false
            )
            guard res.exitCode == 0, !res.timedOut,
                  let text = String(data: res.stdout, encoding: .utf8) else {
                return nil
            }
            return PowerGuardCommands.parseSleepDisabled(text)
        }
    )

    if rootDomainConn != IO_OBJECT_NULL {
        IOServiceClose(rootDomainConn)
        rootDomainConn = IO_OBJECT_NULL
    }
    Darwin._exit((recovery.selector12Cleared && recovery.pmsetResetConfirmed) ? 0 : 1)
}

runPmsetExecIfRequested(arguments: Array(CommandLine.arguments.dropFirst()))
runCrashGuardIfRequested(arguments: Array(CommandLine.arguments.dropFirst()))

private struct ClientFailure: Error { let message: String }
/// --json prints the server's reply as it came, for scripts and agents; without it,
/// text for people (#227). After --, arguments are literal operands.
private let invocation = CrispControlCLIModel.parseInvocation(arguments: Array(CommandLine.arguments.dropFirst()))
private let jsonOutput = invocation.json
private let controlSocketPath = FileManager.default.temporaryDirectory
    .appendingPathComponent("crisperctl.sock").path
private func brandForCrisper(_ text: String) -> String {
    text
        .replacingOccurrences(of: "crispctl", with: "crisperctl")
        .replacingOccurrences(of: "Crisper", with: "Crisp")
        .replacingOccurrences(of: "Crisp", with: "Crisper")
}
private func systemFailure(_ operation: String) -> ClientFailure {
    ClientFailure(message: "control socket \(operation) failed: \(String(cString: strerror(errno)))")
}
private func connectToCrisper(receiveTimeoutSeconds: Int) throws -> Int32 {
    let path = controlSocketPath
    guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
        throw ClientFailure(message: "control socket path is too long")
    }
    var info = stat()
    guard lstat(path, &info) == 0,
          info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK else {
        throw ClientFailure(message: "Crisper control socket is unavailable or untrusted")
    }
    let client = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard client >= 0 else { throw systemFailure("creation") }
    do {
        var receiveTimeout = timeval(tv_sec: receiveTimeoutSeconds, tv_usec: 0)
        var sendTimeout = timeval(tv_sec: 2, tv_usec: 0)
        let timeoutSize = socklen_t(MemoryLayout<timeval>.size)
        var enabled: Int32 = 1
        guard setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, timeoutSize) == 0,
              setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, timeoutSize) == 0,
              setsockopt(
                  client,
                  SOL_SOCKET,
                  SO_NOSIGPIPE,
                  &enabled,
                  socklen_t(MemoryLayout<Int32>.size)
              ) == 0 else { throw systemFailure("configuration") }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            path.withCString {
                bytes.baseAddress?.copyMemory(from: $0, byteCount: path.utf8.count + 1)
            }
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw systemFailure("connect") }
        var peerUser: uid_t = 0
        var peerGroup: gid_t = 0
        guard getpeereid(client, &peerUser, &peerGroup) == 0, peerUser == geteuid() else {
            throw ClientFailure(message: "control socket peer is untrusted")
        }
        return client
    } catch {
        Darwin.close(client)
        throw error
    }
}
private func send(_ data: Data, to client: Int32) throws {
    try data.withUnsafeBytes { bytes in
        guard var pointer = bytes.baseAddress else { return }
        var remaining = bytes.count
        while remaining > 0 {
            let count = Darwin.send(client, pointer, remaining, 0)
            if count > 0 {
                pointer = pointer.advanced(by: count)
                remaining -= count
            } else if count < 0, errno == EINTR {
                continue
            } else { throw systemFailure("write") }
        }
    }
}
private func receive(from client: Int32) throws -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
        let count = Darwin.recv(client, &buffer, buffer.count, 0)
        if count > 0 { data.append(contentsOf: buffer.prefix(Int(count))) }
        let result = CrispControlFrame.parse(
            data,
            maximumBytes: 64 * 1_024,
            endOfStream: count == 0
        )
        switch result {
        case let .frame(frame): return frame
        case let .failure(message): throw ClientFailure(message: message)
        case .incomplete:
            if count < 0, errno != EINTR { throw systemFailure("read") }
        }
    }
}
private func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(jsonOutput ? CrispControlModel.encode(.failure(message)) : Data("error: \(message)\n".utf8))
    Darwin.exit(code)
}
/// The version of the Crisper this tool ships inside: crisperctl lives at
/// Crisper.app/Contents/MacOS/crisperctl, so the app's Info.plist is two levels up from
/// the executable once the /usr/local/bin link is resolved.
private func bundledVersion() -> String {
    guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return "unknown" }
    let plist = executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
    guard let info = NSDictionary(contentsOf: plist), let version = info["CFBundleShortVersionString"] as? String else {
        return "unknown (not inside Crisper.app)"
    }
    return version
}
/// Writes the skill where the agent reads it and prints the path. Overwrites an
/// older copy, so running it again after an update refreshes it.
private func installSkill(for agent: String) -> Never {
    let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(CrispControlCLIModel.skillFolders[agent] ?? "")
        .appendingPathComponent("crisperctl/SKILL.md")
    do {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(CrispControlSkill.text.utf8).write(to: file, options: .atomic)
    } catch {
        fail("could not write \(file.path): \(error.localizedDescription)", code: 1)
    }
    print("Installed \(file.path)")
    Darwin.exit(EXIT_SUCCESS)
}
let request: CrispControlRequest
switch invocation.result {
case let .request(value): request = value
case let .help(topic):
    switch topic {
    case .all: print(brandForCrisper(CrispControlCLIModel.help))
    case let .group(group): print(brandForCrisper(CrispControlCLIModel.help(for: group)))
    case let .command(entry): print(brandForCrisper(CrispControlCLIModel.help(for: entry)))
    }
    Darwin.exit(EXIT_SUCCESS)
case .version:
    print("crisperctl \(bundledVersion())")
    Darwin.exit(EXIT_SUCCESS)
case .showSkill:
    print(CrispControlSkill.text, terminator: "")
    Darwin.exit(EXIT_SUCCESS)
case let .installSkill(agent):
    installSkill(for: agent)
case let .failure(message): fail(brandForCrisper(message), code: 2)
}
do {
    let client = try connectToCrisper(
        receiveTimeoutSeconds: CrispControlCLIModel.receiveTimeoutSeconds(for: request.command)
    )
    defer { Darwin.close(client) }
    try send(CrispControlModel.encode(request, sorted: true), to: client)
    let response: Data
    do {
        response = try receive(from: client)
    } catch {
        if let recovery = CrispControlCLIModel.timeoutRecoveryMessage(for: request.command) {
            fail(brandForCrisper(recovery), code: 1)
        }
        throw error
    }
    switch CrispControlCLIModel.classify(response, for: request.command) {
    case .success:
        if jsonOutput {
            FileHandle.standardOutput.write(response)
        } else if let decoded = try? JSONDecoder().decode(CrispControlResponse.self, from: response) {
            let text = CrispControlText.render(decoded, for: request.command)
            if !text.isEmpty { print(text) }
        }
        Darwin.exit(EXIT_SUCCESS)
    case .serverFailure:
        if jsonOutput {
            FileHandle.standardOutput.write(response)
            Darwin.exit(3)
        }
        let message = (try? JSONDecoder().decode(CrispControlResponse.self, from: response))?.error ?? ""
        fail(brandForCrisper(message), code: 3)
    case .invalid:
        throw ClientFailure(message: "server returned invalid response")
    }
} catch let failure as ClientFailure {
    fail(failure.message, code: 1)
} catch {
    fail(error.localizedDescription, code: 1)
}
