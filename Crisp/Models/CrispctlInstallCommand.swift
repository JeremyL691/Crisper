import Darwin
import Foundation

/// Pure path validation and privileged shell script builder for installing/removing `crisperctl`.
enum CrispctlInstallCommand {
    static let defaultBinDirectory = "/usr/local/bin"
    static let linkName = "crisperctl"
    static let defaultLinkPath = "\(defaultBinDirectory)/\(linkName)"

    enum ExistingLinkStatus: Equatable {
        case missing
        case replaceableDanglingCrisperSymlink
        case blocked
    }

    static func linkPath(in binDirectory: String = defaultBinDirectory) -> String {
        let normalized = normalizedDirectory(binDirectory)
        return "\(normalized)/\(linkName)"
    }

    static func isSafePath(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\0") && !path.contains("\n") && !path.contains("\r")
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// True only for an absolute path targeting a bundled `Crisper.app` or `Crisp.app` CLI binary.
    static func isManagedAppTarget(_ target: String) -> Bool {
        guard isSafePath(target), target.hasPrefix("/") else { return false }
        return target.hasSuffix("/Crisper.app/Contents/MacOS/crisperctl")
            || target.hasSuffix("/Crisp.app/Contents/MacOS/crisperctl")
    }

    /// Validates both the raw `bundledPath` and its symlink-resolved path:
    /// - rejects control characters (`\0`, `\n`, `\r`) and AppTranslocation paths;
    /// - verifies the resolved binary is a regular executable file inside `*.app/Contents/MacOS/crisperctl`;
    /// - verifies ownership (`uid == 0 || uid == currentUID`) and no world-write (`0o002`) across
    ///   the binary, `Contents/MacOS`, `Contents`, and the `.app` bundle root.
    static func validatedBundledPath(
        _ bundledPath: String,
        fileManager: FileManager = .default,
        currentUID: uid_t = geteuid()
    ) -> String? {
        guard isSafePath(bundledPath),
              !bundledPath.contains("/AppTranslocation/"),
              fileManager.isExecutableFile(atPath: bundledPath) else { return nil }

        let resolvedPath: String
        if let real = Darwin.realpath(bundledPath, nil) {
            resolvedPath = String(cString: real)
            free(real)
        } else {
            resolvedPath = URL(fileURLWithPath: bundledPath).resolvingSymlinksInPath().path
        }
        let resolvedURL = URL(fileURLWithPath: resolvedPath)
        guard isSafePath(resolvedPath),
              !resolvedPath.contains("/AppTranslocation/"),
              resolvedPath.hasSuffix("/Contents/MacOS/crisperctl"),
              fileManager.isExecutableFile(atPath: resolvedPath) else { return nil }

        let macOSDir = resolvedURL.deletingLastPathComponent()
        let contentsDir = macOSDir.deletingLastPathComponent()
        let bundleDir = contentsDir.deletingLastPathComponent()
        guard bundleDir.pathExtension == "app" else { return nil }

        guard hasSafeNode(resolvedPath, expectedType: S_IFREG, currentUID: currentUID),
              hasSafeNode(macOSDir.path, expectedType: S_IFDIR, currentUID: currentUID),
              hasSafeNode(contentsDir.path, expectedType: S_IFDIR, currentUID: currentUID),
              hasSafeNode(bundleDir.path, expectedType: S_IFDIR, currentUID: currentUID) else {
            return nil
        }

        return resolvedPath
    }

    /// Ensures neither `binDir` nor any ancestor up to `/` is a symlink.
    static func hasSafeParents(forLinkPath linkPath: String) -> Bool {
        let binDir = normalizedDirectory(URL(fileURLWithPath: linkPath).deletingLastPathComponent().path)
        guard isSafePath(binDir), binDir.hasPrefix("/") else { return false }
        for ancestor in ancestorPaths(of: binDir) where isSymlink(ancestor) {
            return false
        }
        return true
    }

    /// Strict pre-flight verification before entering the administrator-privileged install/uninstall
    /// path (P2-3): every existing ancestor from `/` through `binDirectory` MUST be a real directory
    /// (not a symlink), owned by an allowed UID (default: `root` / `0` only), and neither group- nor
    /// world-writable (`(mode & 0o022) == 0`).
    static func hasSafePrivilegedParents(
        forBinDirectory binDirectory: String = defaultBinDirectory,
        allowedOwnerUIDs: Set<uid_t> = [0]
    ) -> Bool {
        guard let paths = safeDirectoryPaths(binDirectory), !allowedOwnerUIDs.isEmpty else { return false }
        for ancestor in ancestorPaths(of: paths.binDir) {
            var info = stat()
            if lstat(ancestor, &info) != 0 {
                return errno == ENOENT
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR,
                  allowedOwnerUIDs.contains(info.st_uid),
                  (info.st_mode & 0o022) == 0 else {
                return false
            }
        }
        return true
    }

    /// Inspects `linkPath` without following it to decide whether unprivileged install can proceed.
    static func inspectLink(at linkPath: String, fileManager: FileManager = .default) -> ExistingLinkStatus {
        guard isSafePath(linkPath), hasSafeParents(forLinkPath: linkPath) else { return .blocked }
        var info = stat()
        if lstat(linkPath, &info) != 0 {
            return (errno == ENOENT || errno == ENOTDIR) ? .missing : .blocked
        }
        guard (info.st_mode & S_IFMT) == S_IFLNK else { return .blocked }
        var targetInfo = stat()
        if stat(linkPath, &targetInfo) == 0 { return .blocked }
        guard errno == ENOENT else { return .blocked }
        guard let target = try? fileManager.destinationOfSymbolicLink(atPath: linkPath),
              isManagedAppTarget(target) else { return .blocked }
        return .replaceableDanglingCrisperSymlink
    }

    /// Builds the privileged install script for `binDirectory/crisperctl` -> `targetPath`.
    /// Eliminates parent-directory TOCTOU (P2-3): walks every ancestor from `/` through `binDir`,
    /// asserting via BSD `stat(1)` (`lstat`) that each component is a real directory owned by an
    /// allowed UID (default: `root` only) with no group/other write bits (`0o022`), creates missing
    /// suffix directories one component at a time with `0755`, re-verifies `cd -P` / `pwd -P`, and
    /// performs all link operations strictly on `./crisperctl`.
    static func installScript(
        targetPath: String,
        binDirectory: String = defaultBinDirectory,
        allowedOwnerUIDs: [uid_t] = [0]
    ) -> String? {
        guard isSafePath(targetPath),
              targetPath.hasPrefix("/"),
              targetPath.hasSuffix("/Contents/MacOS/crisperctl"),
              !allowedOwnerUIDs.isEmpty,
              let paths = safeDirectoryPaths(binDirectory) else { return nil }

        let ancestors = ancestorPaths(of: paths.binDir)
        let qBin = shellQuote(paths.binDir)
        let qTarget = shellQuote(targetPath)
        let qError = shellQuote("Something already exists at \(paths.linkPath).")

        var lines: [String] = [
            "set -eu",
            ownerCheckShellFunction(allowedOwnerUIDs: allowedOwnerUIDs),
            verifyDirectoryShellFunction,
            "verify_dir '/'"
        ]
        for ancestor in ancestors where ancestor != "/" {
            let qAncestor = shellQuote(ancestor)
            lines.append("if [ -L \(qAncestor) ]; then exit 1; fi")
            lines.append("if [ ! -e \(qAncestor) ]; then /bin/mkdir -m 0755 \(qAncestor); fi")
            lines.append("verify_dir \(qAncestor)")
        }
        lines.append("""
        [ ! -L \(qTarget) ]
        [ -f \(qTarget) ]
        [ -x \(qTarget) ]
        target_mode=$(/usr/bin/stat -f '%Lp' \(qTarget))
        [ $(( (0$target_mode & 002) )) -eq 0 ] || exit 1
        cd -P \(qBin)
        [ "$(/bin/pwd -P)" = \(qBin) ] || exit 1
        verify_dir '.'
        if [ -L './\(linkName)' ]; then
            if [ -e './\(linkName)' ]; then
                echo \(qError) >&2
                exit 1
            fi
            destination=$(/usr/bin/readlink './\(linkName)')
            case "$destination" in
                /*/Crisper.app/Contents/MacOS/crisperctl|/Crisper.app/Contents/MacOS/crisperctl)
                    /bin/unlink './\(linkName)'
                    ;;
                /*/Crisp.app/Contents/MacOS/crisperctl|/Crisp.app/Contents/MacOS/crisperctl)
                    /bin/unlink './\(linkName)'
                    ;;
                *)
                    echo \(qError) >&2
                    exit 1
                    ;;
            esac
        elif [ -e './\(linkName)' ]; then
            echo \(qError) >&2
            exit 1
        fi
        /bin/ln -sh \(qTarget) './\(linkName)'
        """)
        return lines.joined(separator: "\n")
    }

    /// Builds the privileged uninstall script, walking and verifying every ancestor from `/`
    /// through `binDir` (real directory, allowed owner UID default `root`, no group/other write),
    /// confirming `cd -P` / `pwd -P`, and unlinking `./crisperctl` only if it matches this bundle.
    static func uninstallScript(
        resolvedTargetPath: String,
        bundledPath: String,
        binDirectory: String = defaultBinDirectory,
        allowedOwnerUIDs: [uid_t] = [0]
    ) -> String? {
        guard isSafePath(resolvedTargetPath),
              isSafePath(bundledPath),
              resolvedTargetPath.hasPrefix("/"),
              bundledPath.hasPrefix("/"),
              !allowedOwnerUIDs.isEmpty,
              let paths = safeDirectoryPaths(binDirectory) else { return nil }

        let ancestors = ancestorPaths(of: paths.binDir)
        let qBin = shellQuote(paths.binDir)
        let qResolved = shellQuote(resolvedTargetPath)
        let qBundled = shellQuote(bundledPath)

        var lines: [String] = [
            "set -eu",
            ownerCheckShellFunction(allowedOwnerUIDs: allowedOwnerUIDs),
            verifyDirectoryShellFunction
        ]
        for ancestor in ancestors {
            lines.append("verify_dir \(shellQuote(ancestor))")
        }
        lines.append("""
        cd -P \(qBin)
        [ "$(/bin/pwd -P)" = \(qBin) ] || exit 1
        verify_dir '.'
        [ -L './\(linkName)' ]
        destination=$(/usr/bin/readlink './\(linkName)')
        if [ "$destination" != \(qResolved) ] && [ "$destination" != \(qBundled) ]; then
            exit 1
        fi
        /bin/unlink './\(linkName)'
        """)
        return lines.joined(separator: "\n")
    }

    private static let verifyDirectoryShellFunction = """
        verify_dir() {
            meta=$(/usr/bin/stat -f '%HT:%u:%Lp' "$1")
            type="${meta%%:*}"
            rest="${meta#*:}"
            uid="${rest%%:*}"
            mode="${rest#*:}"
            [ "$type" = "Directory" ] || exit 1
            check_owner "$uid" || exit 1
            [ $(( (0$mode & 022) )) -eq 0 ] || exit 1
        }
        """

    private static func ownerCheckShellFunction(allowedOwnerUIDs: [uid_t]) -> String {
        let pattern = Array(Set(allowedOwnerUIDs)).sorted().map(String.init).joined(separator: "|")
        return """
        check_owner() {
            case "$1" in
                \(pattern)) return 0 ;;
                *) return 1 ;;
            esac
        }
        """
    }

    static func ancestorPaths(of normalizedPath: String) -> [String] {
        let clean = normalizedDirectory(normalizedPath)
        guard clean.hasPrefix("/") else { return [] }
        if clean == "/" { return ["/"] }
        let components = clean.split(separator: "/").map(String.init)
        var result: [String] = ["/"]
        var current = ""
        for part in components {
            current += "/\(part)"
            result.append(current)
        }
        return result
    }

    private static func normalizedDirectory(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func safeDirectoryPaths(
        _ binDirectory: String
    ) -> (parentParent: String, binDir: String, linkPath: String)? {
        guard isSafePath(binDirectory), binDirectory.hasPrefix("/") else { return nil }
        let binDir = normalizedDirectory(binDirectory)
        guard binDir != "/" else { return nil }
        let parentParent = normalizedDirectory(
            URL(fileURLWithPath: binDir).deletingLastPathComponent().path
        )
        guard isSafePath(parentParent) else { return nil }
        return (parentParent: parentParent, binDir: binDir, linkPath: "\(binDir)/\(linkName)")
    }

    private static func hasSafeNode(_ path: String, expectedType: mode_t, currentUID: uid_t) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        guard (info.st_mode & S_IFMT) == expectedType else { return false }
        guard info.st_uid == 0 || info.st_uid == currentUID else { return false }
        return (info.st_mode & 0o002) == 0
    }

    private static func isSymlink(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFLNK
    }
}
