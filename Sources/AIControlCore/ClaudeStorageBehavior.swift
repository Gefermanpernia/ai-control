#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

private func sha256(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
}

enum ClaudeStorageCase {
    case standard, configured(String), invalidUser

    var user: String {
        if case .invalidUser = self { return "invalid user" }
        return "probe-user"
    }

    /// Accept only the observed lookup forms, never a write, interactive command or extra flag.
    func accepts(_ records: [[String]]) -> Bool {
        let account: String
        let suffix: String
        switch self {
        case .standard: account = user; suffix = ""
        case .configured(let directory): account = user; suffix = "-" + sha256(directory).prefix(8)
        case .invalidUser: account = "claude-code-user"; suffix = ""
        }
        let lookup = ["find-generic-password", "-a", account, "-w", "-s"]
        let credentials = lookup + ["Claude Code-credentials" + suffix]
        let companion = lookup + ["Claude Code" + suffix]
        return records.contains(credentials) && records.allSatisfy { $0 == credentials || $0 == companion }
    }
}

#if os(macOS)
import Darwin

struct ClaudeStorageBehavior {
    let home: String
    var timeout: TimeInterval = 25
    // Pass paths as sandbox parameters, never as profile source.
    var profile = #"""
    (version 1)
    (allow default)
    (deny network*)
    (deny file-write* (subpath (param "HOME")))
    (deny file-read* file-write*
        (subpath (param "KEYCHAINS")) (subpath (param "CANARY"))
        (subpath "/Library/Keychains") (subpath "/System/Library/Keychains")
        (subpath (param "CLAUDE")) (literal (param "CONFIG")) (subpath (param "MANAGER")))
    (deny mach-lookup (global-name "com.apple.SecurityServer")
        (global-name "com.apple.securityd.xpc") (global-name "com.apple.securityd"))
    (deny process-exec (literal "/usr/bin/security"))
    """#

    func matches(_ executable: String) -> Bool {
        guard let key = identity(executable) else { return false }
        let cache = cacheFile(executable)
        if let entry = try? cache?.read() {
            if entry == Data((key + ":yes").utf8) { return true }
            if entry == Data((key + ":no").utf8) { return false }
        }
        guard let accepted = try? observe(executable), identity(executable) == key else { return false }
        if let cache {
            let entry = Data((key + (accepted ? ":yes" : ":no")).utf8)
            do { try cache.create(data: entry) }
            catch IsolatedKeychainError.duplicate { try? cache.update(data: entry) }
            catch { /* A cache write isn't required for the observed result. */ }
        }
        return accepted
    }

    private func identity(_ path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(path, X_OK) == 0 else { return nil }
        let time = info.st_mtimespec
        // Bump the version when the observation or acceptance rules change.
        return "v1:\(info.st_ino):\(info.st_size):\(time.tv_sec):\(time.tv_nsec):\(path)"
    }

    private func cacheFile(_ path: String) -> ProtectedFileStore? {
        // Routing can already hold ManagerFileLock. Use a separate, atomically replaced file per path.
        let directory = ClaudeLiveSystem.dataDirectory(home: home, environment: [:])
        try? FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { return nil }
        return ProtectedFileStore(path: directory + "/claude-storage-" + sha256(path))
    }

    /// nil is inconclusive: never remember a failure to start, isolate or finish a probe.
    private func observe(_ executable: String) throws -> Bool? {
        let temporary = try PrivateTemporaryDirectory.create(prefix: "ai-control-storage")
        defer { try? FileManager.default.removeItem(atPath: temporary) }
        guard let work = resolved(temporary), !work.contains(":"), let realHome = resolved(home) else { return nil }
        let canary = work + "/Library/Keychains"
        try FileManager.default.createDirectory(atPath: canary, withIntermediateDirectories: true)
        let args = [
            "-D", "HOME=" + realHome, "-D", "KEYCHAINS=" + realHome + "/Library/Keychains",
            "-D", "CANARY=" + canary, "-D", "CLAUDE=" + realHome + "/.claude",
            "-D", "CONFIG=" + realHome + "/.claude.json",
            "-D", "MANAGER=" + ClaudeLiveSystem.dataDirectory(home: realHome, environment: [:]), "-p", profile
        ]
        // Check a readable stand-in covered by the same deny rule, never the user's Keychain.
        let check = ["/bin/sh", "-c", #"[ -r "$1/Library" ] && ! [ -r "$1/Library/Keychains" ]"#, "check", work]
        guard access(canary, R_OK) == 0,
              try run(args + check, environment: ["HOME": work, "PATH": "/usr/bin:/bin"], directory: work) == 0
        else { return nil }

        let cases: [ClaudeStorageCase] = [.standard, .configured(work + "/config"), .invalidUser]
        for test in cases {
            let directory = try PrivateTemporaryDirectory.create(prefix: "case", in: work)
            let emptyHome = directory + "/home"
            let calls = directory + "/calls"
            try FileManager.default.createDirectory(atPath: emptyHome, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(atPath: calls, withIntermediateDirectories: false)
            // Each invocation has its own file, so concurrent lookups can't interleave arguments.
            let stub = #"""
            #!/bin/sh
            umask 077
            printf '%s\000' "$@" > "${0%/*}/calls/$$"
            exit 44
            """#
            let security = directory + "/security"
            try stub.write(toFile: security, atomically: false, encoding: .utf8)
            guard chmod(security, 0o700) == 0 else { return nil }
            var environment = [
                "HOME": emptyHome, "USER": test.user, "TMPDIR": directory,
                "PATH": directory + ":/usr/bin:/bin", "DISABLE_AUTOUPDATER": "1"
            ]
            if case .configured(let config) = test { environment["CLAUDE_CONFIG_DIR"] = config }
            let status = try run(args + [executable, "auth", "status"], environment: environment, directory: directory)
            // auth status normally exits 1 in an empty home (logged out).
            guard status == 1 || status == 0 else { return nil }
            guard resolved(calls) == calls else { return nil }
            let files = try FileManager.default.contentsOfDirectory(atPath: calls)
            guard !files.isEmpty else { return nil }
            var records: [[String]] = []
            for file in files {
                guard let record = try readRecord(calls + "/" + file) else { return nil }
                records.append(record)
            }
            if !test.accepts(records) { return false }
        }
        return true
    }

    // These files came from the sandbox. Never follow links or repair permissions on them.
    private func readRecord(_ path: String) throws -> [String]? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= ARG_MAX,
              let bytes = try file.read(upToCount: Int(info.st_size)), bytes.count == info.st_size, bytes.last == 0
        else { return nil }
        return bytes.dropLast().split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private func resolved(_ path: String) -> String? {
        guard let result = realpath(path, nil) else { return nil }
        defer { free(result) }
        return String(validatingUTF8: result)
    }

    private func run(_ arguments: [String], environment: [String: String], directory: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            // Unlike runProcess, never wait indefinitely for a program that ignores SIGTERM.
            let pid = process.processIdentifier
            if process.isRunning { kill(getpgid(pid) == pid ? -pid : pid, SIGKILL) }
            _ = finished.wait(timeout: .now() + 1)
            return -1
        }
        return process.terminationReason == .exit ? process.terminationStatus : -1
    }
}
#endif
