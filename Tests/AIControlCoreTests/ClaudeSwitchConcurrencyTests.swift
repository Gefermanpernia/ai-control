import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import AIControlCore

struct ClaudeSwitchConcurrencyTests {
    @Test("A refresh before the Keychain write needs only journal cleanup")
    func refreshBeforeWrite() throws {
        let fixture = try SelectionFixture(verifyLockContention: true)
        defer { fixture.cleanup() }
        fixture.resources.mismatchAtRead = 2
        #expect(fixture.run(alias: "beta") == 3)
        #expect(fixture.messages == ["Not switched. Claude's login was unchanged or restored. Cause: ClaudeLoginSelectionError.changedRoots."])
        #expect(fixture.resources.events.isEmpty)
        #expect(fixture.resources.secureRoot == fixture.alpha2Secure.replacingOccurrences(of: #""A2""#, with: #""X""#))
        #expect(fixture.resources.configurationRoot == fixture.alpha2Configuration)
        #expect(try fixture.custody.load().journal == nil)
    }

    @Test("A switch rebases only its own keys after unrelated writes", arguments: [1, 5])
    func concurrentSettings(writes: Int) throws {
        let fixture = try SelectionFixture(verifyLockContention: true)
        defer { fixture.cleanup() }
        let roots = fixture.resources
        var attempts = 0
        roots.beforeConfigurationWrite = { [unowned roots] in
            attempts += 1
            if attempts <= writes {
                roots.configurationRoot = try ScopedJSON(roots.configurationRoot).replacing(["counter": .value("\(attempts)")])
            }
        }
        #expect(fixture.run(alias: "beta") == 0)
        #expect(attempts == writes + 1)
        #expect(roots.secureRoot == fixture.betaSecure)
        #expect(roots.configurationRoot == (try ScopedJSON(fixture.betaConfiguration).replacing(["counter": .value("\(writes)")])))
        #expect(try fixture.custody.load().activeAlias == "beta")
    }

    @Test("Continuous changes time out, restore the login, and leave the aliases readable")
    func continuousSettings() async throws {
        let fixture = try SelectionFixture(verifyLockContention: true)
        defer { fixture.cleanup() }
        let roots = fixture.resources
        var attempts = 0
        roots.beforeConfigurationWrite = { [unowned roots] in
            attempts += 1
            roots.configurationRoot += " "
        }
        let result = await fixture.runApp { await $0.use(alias: "beta") }
        #expect(result == .notApplied("ProtectedConfigurationError.changedBeforeCommit"))
        #expect(attempts > 1 && attempts <= 100)
        #expect(roots.elapsed >= 2.9 && roots.elapsed <= 3.01)
        #expect(roots.secureRoot == fixture.alpha2Secure)
        #expect(roots.configurationRoot == fixture.alpha2Configuration + String(repeating: " ", count: attempts))
        #expect(try fixture.custody.load().journal == nil)
        // Only the switch owns the manager lock; the subsequent list is a read-only command.
        let listing = await ClaudeLoginAppAdapter(makeBackend: { fixture.backend }).list()
        guard case .listed(let state) = listing else { Issue.record("Aliases unavailable"); return }
        #expect(state.aliases.map(\.name) == ["alpha", "beta"])
        #expect(state.lastSelectedHint == "alpha")
    }

    @Test("A slow retry read cannot start a late switch or undo write", arguments: [false, true])
    func slowRetryRead(undo: Bool) throws {
        let fixture = try SelectionFixture(failure: undo ? .commitWrite : nil)
        defer { fixture.cleanup() }
        let roots = fixture.resources
        let conflict = undo ? 2 : 1
        var attempts = 0
        roots.beforeConfigurationWrite = { [unowned roots] in
            attempts += 1
            if attempts == conflict {
                roots.configurationRoot += " "
                roots.beforeRead = { [unowned roots] in roots.elapsed += 3 }
            }
        }
        #expect(fixture.run(alias: "beta") == (undo ? 4 : 3))
        #expect(attempts == conflict)
        #expect(roots.secureRoot == fixture.alpha2Secure)
        #expect(roots.configurationRoot == (undo ? fixture.betaConfiguration : fixture.alpha2Configuration) + " ")
        #expect(try fixture.custody.loadRecoveryRecord().journal?.phase == (undo ? .pending : nil))
    }

    @Test("An unrelated write after rename does not invalidate a verified switch")
    func afterRename() throws {
        let fixture = try SelectionFixture()
        defer { fixture.cleanup() }
        let roots = fixture.resources
        roots.afterConfigurationWrite = { [unowned roots] in
            roots.configurationRoot += "\n"
            throw ProtectedConfigurationError.indeterminateAfterCommit
        }
        #expect(fixture.run(alias: "beta") == 0)
        #expect(roots.configurationRoot == fixture.betaConfiguration + "\n")
        #expect(try fixture.custody.load().activeAlias == "beta")
    }

    @Test("A reverted or unreadable post-rename result keeps the original cause after undo", arguments: [false, true])
    func revertedAfterRename(readFails: Bool) async throws {
        let fixture = try SelectionFixture()
        defer { fixture.cleanup() }
        let roots = fixture.resources
        let reverted = fixture.alpha2Configuration + "\n"
        roots.afterConfigurationWrite = { [unowned roots] in
            roots.configurationRoot = reverted
            if readFails {
                roots.beforeRead = { [unowned roots] in
                    roots.beforeRead = {}
                    throw IsolatedKeychainError.missing
                }
            }
            throw ProtectedConfigurationError.indeterminateAfterCommit
        }
        let result = await fixture.runApp { await $0.use(alias: "beta") }
        #expect(result == .notApplied("ProtectedConfigurationError.indeterminateAfterCommit"))
        #expect(roots.secureRoot == fixture.alpha2Secure)
        #expect(roots.configurationRoot == reverted)
        #expect(try fixture.custody.load().journal == nil)
    }

    @Test("A login or refresh during a conflict stops both retry and rollback", arguments: [true, false])
    func foreignLogin(secure: Bool) throws {
        let fixture = try SelectionFixture()
        defer { fixture.cleanup() }
        let roots = fixture.resources
        let foreignSecure = fixture.betaSecure.replacingOccurrences(of: "RB", with: "rotated")
        let foreignConfiguration = fixture.alpha2Configuration.replacingOccurrences(of: "account-a", with: "account-c")
        roots.beforeConfigurationWrite = { [unowned roots] in
            if secure { roots.secureRoot = foreignSecure; roots.configurationRoot += " " }
            else { roots.configurationRoot = foreignConfiguration }
        }
        #expect(fixture.run(alias: "beta") == 4)
        #expect(roots.events == ["secure-write", "secure-readback"])
        #expect(roots.secureRoot == (secure ? foreignSecure : fixture.betaSecure))
        #expect(roots.configurationRoot == (secure ? fixture.alpha2Configuration + " " : foreignConfiguration))
        #expect(try fixture.custody.loadRecoveryRecord().journal?.phase == .pending)
    }

    @Test("A different account appearing during an undo retry is never overwritten")
    func foreignLoginDuringUndo() throws {
        let fixture = try SelectionFixture(failure: .commitWrite)
        defer { fixture.cleanup() }
        let roots = fixture.resources
        let other = fixture.betaConfiguration.replacingOccurrences(of: "account-b", with: "account-c")
        var attempts = 0
        roots.beforeConfigurationWrite = { [unowned roots] in
            attempts += 1
            if attempts == 2 { roots.configurationRoot = other }
        }
        #expect(fixture.run(alias: "beta") == 4)
        #expect(attempts == 2)
        #expect(roots.configurationRoot == other)
        #expect(try fixture.custody.loadRecoveryRecord().journal?.phase == .pending)
    }

    @Test("Undo after a failed commit also rebases concurrent settings under the original lock")
    func concurrentUndo() throws {
        let fixture = try SelectionFixture(failure: .commitWrite, verifyLockContention: true)
        defer { fixture.cleanup() }
        let roots = fixture.resources
        var attempts = 0
        roots.beforeConfigurationWrite = { [unowned roots] in
            attempts += 1
            // Spend most of the switch budget, then most of the undo's separate budget.
            if !attempts.isMultiple(of: 29) { roots.configurationRoot += "\n" }
        }
        #expect(fixture.run(alias: "beta") == 3)
        #expect(attempts == 58)
        #expect(roots.elapsed >= 5.5 && roots.elapsed <= 6)
        #expect(fixture.messages == ["Not switched. Claude's login was unchanged or restored. Cause: FixtureError."])
        #expect(roots.secureRoot == fixture.alpha2Secure)
        #expect(roots.configurationRoot.hasSuffix("\n"))
        let restored = try ClaudeLoginOwnedFields.capture(roots.io.readRoots())
        let original = try ClaudeLoginOwnedFields.capture(.init(secure: fixture.alpha2Secure, configuration: fixture.alpha2Configuration))
        #expect(restored == original)
        #expect(try fixture.custody.load().activeAlias == "alpha")
    }

    @Test("A failed journal clear after undo still needs recovery")
    func failedClear() throws {
        let fixture = try SelectionFixture(failure: .configurationWrite)
        defer { fixture.cleanup() }
        fixture.store.failedUpdateOverride = 3
        #expect(fixture.run(alias: "beta") == 4)
        #expect(fixture.resources.secureRoot == fixture.alpha2Secure)
        #expect(fixture.resources.configurationRoot == fixture.alpha2Configuration)
        #expect(try fixture.custody.loadRecoveryRecord().journal?.phase == .pending)
        #expect(fixture.runRecovery() == 0)
        #expect(try fixture.custody.load().journal == nil)
    }

    @Test("Keep-current accepts matching stores and leaves mixed accounts for plain recovery",
          arguments: [false, true], [false, true])
    func keepRecordedLogin(secureTarget: Bool, configuredTarget: Bool) throws {
        let fixture = try SelectionFixture()
        defer { fixture.cleanup() }
        let pending = try fixture.preparePendingRecovery()
        let roots = fixture.resources
        if !secureTarget { roots.secureRoot = fixture.alpha2Secure }
        if !configuredTarget { roots.configurationRoot = fixture.alpha2ConfigurationWithoutCaches }
        let original = try roots.io.readRoots()
        let mixed = secureTarget != configuredTarget
        #expect(fixture.runRecovery(keepCurrent: true) == (mixed ? 4 : 0))
        #expect(roots.events.isEmpty)
        #expect(try roots.io.readRoots() == original)
        if mixed {
            #expect(fixture.messages == ["Recovery required. Claude's login stores belong to different accounts. Run aic recover."])
            #expect(try fixture.custody.loadRecoveryRecord() == pending)
            #expect(fixture.runRecovery() == 0)
            #expect(try ClaudeLoginOwnedFields.capture(roots.io.readRoots()) == pending.journal?.before)
        }
        let state = try fixture.custody.load()
        #expect(state.journal == nil)
        #expect(state.activeAlias == (secureTarget && configuredTarget ? "beta" : "alpha"))
    }

    @Test("Keep-current accepts a pending switch to the same account")
    func keepSameAccount() throws {
        let fixture = try SelectionFixture()
        defer { fixture.cleanup() }
        _ = try fixture.preparePendingRecovery(targetAlias: "alpha")
        #expect(fixture.runRecovery(keepCurrent: true) == 0)
        #expect(fixture.resources.events.isEmpty)
        #expect(try fixture.custody.load().activeAlias == "alpha")
    }

    @Test("Explicit keep-current clears only the journal and corrects the active hint", arguments: [true, false])
    func keepCurrent(saved: Bool) throws {
        let fixture = try SelectionFixture(verifyLockContention: true)
        defer { fixture.cleanup() }
        var expected = try fixture.preparePendingRecovery()
        let roots = fixture.resources
        roots.secureRoot = fixture.betaSecure.replacingOccurrences(of: "RB", with: "rotated")
        if !saved { roots.configurationRoot = fixture.betaConfiguration.replacingOccurrences(of: "account-b", with: "account-c") }
        let original = try roots.io.readRoots()
        #expect(fixture.runRecovery() == 4)
        #expect(try fixture.custody.loadRecoveryRecord() == expected)
        #expect(fixture.runRecovery(keepCurrent: true) == 0)
        #expect(fixture.messages.last == "Kept Claude's current login and cleared the pending switch.")
        expected.journal = nil
        expected.activeAlias = saved ? "beta" : nil
        #expect(try fixture.custody.load() == expected)
        #expect(roots.events.isEmpty)
        #expect(try roots.io.readRoots() == original)
    }

    @Test("Keep-current refuses an unusable or unreadable login without clearing the journal", arguments: [true, false])
    func keepCurrentRefusesInvalidLogin(unreadable: Bool) throws {
        let fixture = try SelectionFixture()
        defer { fixture.cleanup() }
        let pending = try fixture.preparePendingRecovery()
        if unreadable { fixture.resources.initialReadError = .missing }
        else { fixture.resources.secureRoot = DeadOutgoingCredentials.empty.secureRoot }
        #expect(fixture.runRecovery(keepCurrent: true) == 4)
        #expect(try fixture.custody.loadRecoveryRecord() == pending)
        #expect(fixture.resources.events.isEmpty)
    }

    @Test("Keep-current uses the same recovery preflight before reading the login")
    func keepCurrentPreflight() throws {
        let fixture = try SelectionFixture(failedProcessCheck: 1)
        defer { fixture.cleanup() }
        let pending = try fixture.preparePendingRecovery()
        #expect(fixture.runRecovery(keepCurrent: true) == 3)
        #expect(fixture.resources.readCount == 0)
        #expect(try fixture.custody.loadRecoveryRecord() == pending)
    }

    @Test("Use and automatic checks recover interrupted switches first, but never guess at a refresh",
          arguments: [false, true], [false, true])
    func interrupted(automatic: Bool, foreign: Bool) async throws {
        let fixture = try SelectionFixture()
        defer { fixture.cleanup() }
        let pending = try fixture.preparePendingRecovery()
        let roots = fixture.resources
        roots.configurationRoot = fixture.alpha2Configuration
        if foreign { roots.secureRoot = fixture.betaSecure.replacingOccurrences(of: "RB", with: "rotated") }
        let secure = roots.secureRoot
        if automatic {
            let adapter = ClaudeLoginAppAdapter(makeBackend: { fixture.backend }, services: .init(
                liveSnapshot: { fixture.alpha2 }, renew: { $0 }, fetch: { request in
                    let spent = request.value(forHTTPHeaderField: "Authorization") == "Bearer A2"
                    return Data(#"{"five_hour":{"utilization":\#(spent ? 100 : 1)}}"#.utf8)
                }, signIn: { _ in }))
            var settings = AIControlSettings()
            settings.autoSwitch.claude = true
            let report = await checkAutoSwitch(.claude(adapter), settings: settings)
            #expect(report.outcome == (foreign ? .unreadable : .switched(to: "beta")))
            if foreign { #expect(report.line.contains("Recovery required")) }
        } else {
            #expect(fixture.run(alias: "beta") == (foreign ? 4 : 0))
        }
        if foreign {
            #expect(try fixture.custody.loadRecoveryRecord() == pending)
            #expect(roots.events.isEmpty)
            #expect(roots.secureRoot == secure)
            #expect(roots.configurationRoot == fixture.alpha2Configuration)
        } else {
            #expect(try fixture.custody.load().activeAlias == "beta")
            #expect(roots.events.filter { $0 == "secure-write" }.count == 2)
            #expect(roots.secureRoot == fixture.betaSecure)
            #expect(roots.configurationRoot == fixture.betaConfiguration)
        }
    }

    @Test("Listing, status, priority commands and a disabled check leave an interrupted switch alone")
    func readOnly() async throws {
        let fixture = try SelectionFixture()
        defer { fixture.cleanup() }
        let adapter = ClaudeLoginAppAdapter(makeBackend: { fixture.backend })
        let codex = CodexLoginAppAdapter()
        let monitors = UsageMonitors(environment: [:], readFile: { _ in throw CancellationError() },
                                     fetch: { _ in throw CancellationError() }, now: Date.init)
        func status() async throws -> [String: Any] {
            let result = await loginStatus(claude: adapter, codex: codex, includeUsage: false, monitors: monitors)
            return try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(result.claude)) as? [String: Any])
        }
        #expect(try await status()["recoveryRequired"] == nil)
        let pending = try fixture.preparePendingRecovery()
        let writes = fixture.store.updateCount
        #expect(runClaudeLogins(arguments: ["claude-login", "list"], makeBackend: { fixture.backend },
                                output: { _ in }, runGUI: {}) == 4)
        let json = try await status()
        #expect(json["available"] as? Bool == false)
        #expect(json["recoveryRequired"] as? Bool == true)
        #expect((json["logins"] as? [Any])?.isEmpty == true)
        #expect(await checkAutoSwitch(.claude(adapter), settings: .init()).outcome == .off)
        for args in [["order", "claude"], ["move", "claude", "beta", "up"]] {
            #expect(runAutoSwitch(arguments: ["auto-switch"] + args, claude: adapter, codex: codex,
                                  store: .init(directory: fixture.directory.path), output: { _ in }) == 3)
        }
        #expect(fixture.store.updateCount == writes)
        #expect(fixture.resources.events.isEmpty)
        #expect(try fixture.custody.loadRecoveryRecord() == pending)
    }
}
