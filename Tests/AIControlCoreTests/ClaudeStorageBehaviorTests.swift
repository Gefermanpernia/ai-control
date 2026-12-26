import Foundation
#if os(macOS)
import os
#endif
import Testing
@testable import AIControlCore

struct ClaudeStorageBehaviorTests {
    private func lookup(_ service: String, account: String = "probe-user") -> [String] {
        ["find-generic-password", "-a", account, "-w", "-s", service]
    }

    @Test("Only the expected credential service and account prove each storage case")
    func records() {
        let credentials = lookup("Claude Code-credentials")
        let configured = lookup("Claude Code-credentials-6288435c")
        let fallback = lookup("Claude Code-credentials", account: "claude-code-user")
        let custom = ClaudeStorageCase.configured("/tmp/probe-config")
        #expect(ClaudeStorageCase.standard.accepts([lookup("Claude Code"), credentials, credentials]) == true)
        #expect(custom.accepts([configured, lookup("Claude Code-6288435c")]) == true)
        #expect(ClaudeStorageCase.invalidUser.accepts([fallback]) == true)
        #expect(custom.accepts([credentials]) == false)
        #expect(custom.accepts([lookup("Claude Code-credentials-6288435d")]) == false)
        #expect(ClaudeStorageCase.invalidUser.accepts([credentials]) == false)
        #expect(ClaudeStorageCase.standard.accepts([]) == nil)
        #expect(ClaudeStorageCase.standard.accepts([lookup("Claude Code")]) == nil)
        for extra in [
            lookup("Claude Code", account: "another-user"), fallback, configured, lookup("Other-credentials"),
            ["add-generic-password"], ["delete-generic-password"], ["-i"], [],
            credentials + ["-a", "other"], [credentials.joined(separator: " ")]
        ] {
            #expect(ClaudeStorageCase.standard.accepts([credentials, extra]) == false)
        }
    }

    @Test("A reviewed digest never runs the executable, and Linux has no fallback")
    func digestFirst() throws {
        let source = SyntheticDerivation.source(names: ["q", "k", "a", "w", "z", "b", "m"])
        let digest = try #require(ClaudeStorageContract.digest(of: source))
        let fixture = try ProbeFixture(beforeLookup: "# " + source)
        defer { fixture.cleanup() }
        #expect(ClaudeStorageContract.matches(
            executableAt: fixture.binary, digests: [digest], home: fixture.home, accountHome: fixture.home
        ))
        #if !os(macOS)
        #expect(!ClaudeStorageContract.matches(executableAt: fixture.binary, home: fixture.home))
        #endif
        #expect(fixture.runs.isEmpty)
    }

    #if os(macOS)
    @Test("A digest miss requires all three isolated cases, each with a fresh empty home")
    func accepted() throws {
        let fixture = try ProbeFixture()
        defer { fixture.cleanup() }
        let start = ContinuousClock.now
        try #require(ClaudeStorageContract.matches(executableAt: fixture.binary, home: fixture.home, accountHome: fixture.home))
        print("Accepted fake Claude storage check: \(start.duration(to: .now))")
        #expect(Set(fixture.runs).count == 3)
        fixture.expectCleanedUp()
    }

    @Test("Each individual mismatch rejects the build", arguments: ["standard", "configured", "invalid"])
    func mismatch(which: String) throws {
        let fixture = try ProbeFixture(beforeLookup: "if [ \"$which\" = \(which) ]; then account=other; fi")
        defer { fixture.cleanup() }
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(!fixture.runs.isEmpty)
        fixture.expectCleanedUp()
        let count = fixture.runs.count
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(fixture.runs.count == count)
        #expect(try fixture.cacheEntry()?.hasSuffix(":no") == true)
    }

    @Test("Unexpected arguments cannot be mistaken for successful lookups", arguments: [
        "security 'find-generic-password -a probe-user -w -s Claude Code-credentials'",
        "security 'add-generic-password' 'x\nfind-generic-password' ''", "security -i"
    ])
    func badCalls(script: String) throws {
        let fixture = try ProbeFixture(beforeLookup: script)
        defer { fixture.cleanup() }
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(!fixture.runs.isEmpty)
        fixture.expectCleanedUp()
    }

    @Test("A linked record cannot change permissions outside the probe")
    func linkedRecord() throws {
        let fixture = try ProbeFixture(beforeLookup: #"/bin/ln "$root/unrelated" "$TMPDIR/calls/linked" || exit 2"#)
        defer { fixture.cleanup() }
        let file = fixture.root + "/unrelated"
        try "unrelated".write(toFile: file, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file)
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o644)
    }

    @Test("The real sandbox denies Keychain reads, home writes and network connections")
    func sandbox() throws {
        let fixture = try ProbeFixture(beforeLookup: #"""
        real="$root/stand in home"
        if /bin/cat "$real/Library/Keychains/item" >/dev/null; then exit 2; fi
        if /usr/bin/touch "$real/changed"; then exit 2; fi
        /usr/bin/perl -MSocket -e 'socket(S, PF_INET, SOCK_STREAM, 0) and connect(S, sockaddr_in(1, inet_aton("127.0.0.1"))); exit($!{EPERM} || $!{EACCES} ? 0 : 1)' || exit 2
        """#)
        defer { fixture.cleanup() }
        #expect(fixture.probe.matches(fixture.binary))
        #expect(!FileManager.default.fileExists(atPath: fixture.home + "/changed"))
        #expect(try String(contentsOfFile: fixture.home + "/Library/Keychains/item") == "stand-in")
    }

    @Test("A direct Keychain access ends the probe even if it would make correct lookups", arguments: [
        "stand in home/Library/Keychains", "account home/Library/Keychains", "resolved folder"
    ])
    func folderKill(path: String) throws {
        // The shell itself must touch the file; a separate cat would kill only that child.
        let fixture = try ProbeFixture(beforeLookup: "[ -r \"$root/\(path)/item\" ] || :\n: > \"$root/survived\"")
        defer { fixture.cleanup() }
        let target = fixture.root + "/resolved folder"
        try FileManager.default.createDirectory(atPath: fixture.accountHome + "/Library", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
        try "stand-in".write(toFile: target + "/item", atomically: false, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: fixture.accountHome + "/Library/Keychains", withDestinationPath: target)
        var probe = fixture.probe
        probe.accountHome = fixture.accountHome
        #expect(!probe.matches(fixture.binary))
        #expect(fixture.runs.count == 1)
        #expect(!FileManager.default.fileExists(atPath: fixture.root + "/survived"))
        #expect(try fixture.cacheEntry() == nil)
    }

    @Test("The real security tool cannot start, even for help")
    func securityExec() throws {
        let fixture = try ProbeFixture(beforeLookup: #"""
        /usr/bin/security help
        printf '%s\n' "$?" >> "$root/exec-status"
        """#)
        defer { fixture.cleanup() }
        #expect(fixture.probe.matches(fixture.binary))
        let status = fixture.root + "/exec-status"
        #expect(try String(contentsOfFile: status) == "126\n126\n126\n")
        // Control: with only this rule removed, the harmless help command can start.
        var control = fixture.probe
        control.profile = control.profile.replacingOccurrences(of: #"(deny process-exec (literal "/usr/bin/security"))"#, with: "")
        try fixture.mode(0o750)
        #expect(control.matches(fixture.binary))
        #expect(try !String(contentsOfFile: status).hasSuffix("126\n"))
    }

    @Test("Security services are denied without killing normal auth status")
    func serviceRules() throws {
        let fixture = try ProbeFixture()
        defer { fixture.cleanup() }
        let profile = fixture.probe.profile
        let kill = try #require(profile.range(of: "(with send-signal SIGKILL)"))
        let start = try #require(profile.range(of: "(deny mach-lookup"))
        let folders = profile[kill.upperBound..<start.lowerBound]
        #expect(folders.contains(#"(subpath "/Library/Keychains")"#))
        #expect(folders.contains(#"(subpath "/System/Library/Keychains")"#))
        let end = try #require(profile.range(of: "(deny process-exec"))
        let services = profile[start.upperBound..<end.lowerBound]
        #expect(!services.contains("send-signal"))
        #expect(services.contains(#"(global-name "com.apple.SecurityServer")"#))
        for prefix in ["com.apple.securityd", "com.apple.security.", "com.apple.ctkd."] {
            #expect(services.contains("(global-name-prefix \"\(prefix)\")"))
        }
    }

    @Test("A sandbox that starts but allows the canary never starts Claude or caches the failure")
    func canary() throws {
        let fixture = try ProbeFixture()
        defer { fixture.cleanup() }
        var probe = fixture.probe
        probe.profile = "(version 1) (allow default)"
        #expect(!probe.matches(fixture.binary))
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(fixture.runs.isEmpty)
        #expect(try fixture.cacheEntry() == nil)
    }

    @Test("A launch error is not cached")
    func launchFailure() throws {
        let fixture = try ProbeFixture()
        defer { fixture.cleanup() }
        try fixture.mode(0o600)
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(fixture.runs.isEmpty)
        try fixture.mode(0o700)
        #expect(fixture.probe.matches(fixture.binary))
    }

    @Test("A single deadline covers all three status checks")
    func sharedDeadline() throws {
        let fixture = try ProbeFixture(beforeLookup: "/bin/sleep 0.55")
        defer { fixture.cleanup() }
        var probe = fixture.probe
        #expect(probe.timeout == 20)
        probe.timeout = 1.5
        #expect(!probe.matches(fixture.binary))
        #expect(!fixture.runs.isEmpty)
        #expect(try fixture.cacheEntry() == nil)
    }

    @Test("The program inherits a live alarm even without the parent watchdog")
    func independentAlarm() throws {
        let fixture = try ProbeFixture(afterLookup: "exec /usr/bin/perl -e 'exit(alarm(0) > 0 ? 1 : 2)'")
        defer { fixture.cleanup() }
        #expect(fixture.probe.matches(fixture.binary))
    }

    @Test("An inconclusive check can succeed five minutes later without a restart")
    func retryAfterCooldown() throws {
        let fixture = try ProbeFixture(beforeLookup: #"if [ ! -e "$root/failed" ]; then : > "$root/failed"; exit 1; fi"#)
        defer { fixture.cleanup() }
        let start = ContinuousClock.now
        var probe = fixture.probe
        probe.now = { start }
        #expect(!probe.matches(fixture.binary))
        probe.now = { start + .seconds(299) }
        #expect(!probe.matches(fixture.binary))
        #expect(fixture.runs.count == 1)
        #expect(try fixture.cacheEntry() == nil)
        probe.now = { start + .seconds(300) }
        #expect(probe.matches(fixture.binary))
        #expect(fixture.runs.count == 4)
        #expect(try fixture.cacheEntry()?.hasSuffix(":yes") == true)
    }

    @Test("A running check stays reserved even if five minutes elapse")
    func inProgress() throws {
        let fixture = try ProbeFixture(beforeLookup: #"""
        if [ "$which" = standard ]; then
            remaining=300
            while [ ! -e "$root/release" ]; do
                [ "$remaining" -gt 0 ] || exit 2
                /bin/sleep 0.05
                remaining=$((remaining - 1))
            done
        fi
        """#)
        defer { fixture.cleanup() }
        // A blocking probe must not occupy the cooperative thread needed to release it.
        let result = OSAllocatedUnfairLock(initialState: false)
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let accepted = fixture.probe.matches(fixture.binary)
            result.withLock { $0 = accepted }
            finished.signal()
        }
        do {
            defer { #expect(FileManager.default.createFile(atPath: fixture.root + "/release", contents: nil)) }
            let deadline = ContinuousClock.now + .seconds(10)
            while fixture.runs.isEmpty && ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            #expect(fixture.runs.count == 1)
            var concurrent = fixture.probe
            concurrent.now = { .now + .seconds(301) }
            #expect(!concurrent.matches(fixture.binary))
        }
        try #require(finished.wait(timeout: .now() + 25) == .success)
        let accepted = result.withLock { $0 }
        #expect(accepted)
        #expect(fixture.runs.count == 3)
    }

    @Test("Missing evidence suppresses immediate retries and is never stored", arguments: [
        "exit 1", #"security find-generic-password -a "$USER" -w -s 'Claude Code'; exit 1"#
    ])
    func missingEvidence(script: String) throws {
        let fixture = try ProbeFixture(beforeLookup: script)
        defer { fixture.cleanup() }
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(fixture.runs.count == 1)
        #expect(try fixture.cacheEntry() == nil)
        fixture.expectCleanedUp()
    }

    @Test("Correct lookups followed by an error or signal are inconclusive", arguments: ["exit 2", "kill -KILL $$"])
    func abnormalExit(script: String) throws {
        let fixture = try ProbeFixture(afterLookup: script)
        defer { fixture.cleanup() }
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(fixture.runs.count == 1)
        #expect(try fixture.cacheEntry() == nil)
    }

    @Test("Timeout kills a process that ignores TERM and suppresses immediate retries for this identity")
    func timeout() throws {
        let fixture = try ProbeFixture(beforeLookup: #"""
        if [ ! -e "$root/started" ]; then
            trap '' TERM
            : > "$root/started"
            exec /bin/sleep 10
        fi
        """#)
        defer { fixture.cleanup() }
        var probe = fixture.probe
        probe.timeout = 1
        let start = ContinuousClock.now
        #expect(!probe.matches(fixture.binary))
        #expect(start.duration(to: .now) < .seconds(5))
        #expect(fixture.runs.count == 1)
        fixture.expectCleanedUp()
        #expect(!fixture.probe.matches(fixture.binary))
        #expect(fixture.runs.count == 1)
        #expect(try fixture.cacheEntry() == nil)
        try fixture.mode(0o750) // ctime changes: the new identity gets another chance.
        #expect(fixture.probe.matches(fixture.binary))
    }

    @Test("Cache is private, ignores damaged or unknown entries and tracks executable identity")
    func cache() throws {
        let fixture = try ProbeFixture()
        defer { fixture.cleanup() }
        let probe = fixture.probe
        let fm = FileManager.default
        let file = URL(fileURLWithPath: fixture.binary)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        func setTime(_ date: Date) throws {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: fixture.binary)
        }
        try setTime(stamp)
        try #require(probe.matches(fixture.binary))
        let directory = ClaudeLiveSystem.dataDirectory(home: fixture.home, environment: [:])
        let names = try fm.contentsOfDirectory(atPath: directory)
        let cache = directory + "/" + (try #require(names.first))
        #expect(try fm.attributesOfItem(atPath: cache)[.posixPermissions] as? Int == 0o600)
        #expect(try fm.attributesOfItem(atPath: directory)[.posixPermissions] as? Int == 0o700)
        var cached = probe
        cached.profile = "(version 1) (allow default)" // Would fail the canary if started.
        #expect(cached.matches(fixture.binary))
        #expect(fixture.runs.count == 3)
        for (index, bad) in ["damaged", #"{"version":999,"accepted":true}"#].enumerated() {
            try Data(bad.utf8).write(to: URL(fileURLWithPath: cache))
            #expect(probe.matches(fixture.binary))
            #expect(fixture.runs.count == 6 + index * 3)
        }
        try setTime(stamp.addingTimeInterval(1))
        #expect(probe.matches(fixture.binary))
        #expect(fixture.runs.count == 12)
        var contents = try Data(contentsOf: file)
        contents.append(10)
        try contents.write(to: file)
        try setTime(stamp.addingTimeInterval(1))
        #expect(probe.matches(fixture.binary))
        #expect(fixture.runs.count == 15)
        try contents.write(to: file, options: .atomic)
        try fixture.mode(0o700)
        try setTime(stamp.addingTimeInterval(1))
        #expect(probe.matches(fixture.binary))
        #expect(fixture.runs.count == 18)
        var info = stat()
        try #require(lstat(fixture.binary, &info) == 0)
        #expect(try fixture.cacheEntry()?.hasPrefix("v2:\(info.st_dev):") == true)
        try fixture.mode(0o750)
        #expect(probe.matches(fixture.binary))
        #expect(fixture.runs.count == 21)
    }
    #endif
}

private struct ProbeFixture {
    let root: String
    var home: String { root + "/stand in home" }
    var binary: String { root + "/claude" }
    #if os(macOS)
    var accountHome: String { root + "/account home" }
    var probe: ClaudeStorageBehavior { .init(home: home, accountHome: home) }

    func cacheEntry() throws -> String? {
        let directory = ClaudeLiveSystem.dataDirectory(home: home, environment: [:])
        guard FileManager.default.fileExists(atPath: directory),
              let name = try FileManager.default.contentsOfDirectory(atPath: directory).first else { return nil }
        return try String(contentsOfFile: directory + "/" + name)
    }
    #endif
    var runs: [String] {
        let log = try? String(contentsOfFile: root + "/runs")
        return log?.split(separator: "\n").map(String.init) ?? []
    }

    init(beforeLookup: String = "", afterLookup: String = "exit 1") throws {
        root = try PrivateTemporaryDirectory.create(prefix: "storage-tests")
        try FileManager.default.createDirectory(atPath: home + "/Library/Keychains", withIntermediateDirectories: true)
        try "stand-in".write(toFile: home + "/Library/Keychains/item", atomically: false, encoding: .utf8)
        let script = #"""
        #!/bin/sh
        root=${0%/*}
        printf '%s\n' "$TMPDIR" >> "$root/runs"
        [ "$*" = 'auth status' ] && [ "$DISABLE_AUTOUPDATER" = 1 ] || exit 2
        [ -d "$HOME" ] && [ -z "$(/bin/ls -A "$HOME")" ] || exit 2
        [ "$(command -v security)" = "$TMPDIR/security" ] || exit 2
        account=$USER
        suffix=
        if [ -n "$CLAUDE_CONFIG_DIR" ]; then
            which=configured
            suffix=-$(printf %s "$CLAUDE_CONFIG_DIR" | /usr/bin/shasum -a 256 | /usr/bin/cut -c1-8)
        elif [ "$USER" = probe-user ]; then
            which=standard
        else
            which=invalid
            account=claude-code-user
        fi
        \#(beforeLookup)
        security find-generic-password -a "$account" -w -s "Claude Code$suffix"
        [ $? = 44 ] || exit 2
        security find-generic-password -a "$account" -w -s "Claude Code-credentials$suffix"
        [ $? = 44 ] || exit 2
        \#(afterLookup)
        """#
        try script.write(toFile: binary, atomically: false, encoding: .utf8)
        try mode(0o700)
    }

    func mode(_ value: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: value], ofItemAtPath: binary)
    }

    func expectCleanedUp() {
        for directory in runs {
            #expect(!FileManager.default.fileExists(atPath: (directory as NSString).deletingLastPathComponent))
        }
    }

    func cleanup() { try? FileManager.default.removeItem(atPath: root) }
}
