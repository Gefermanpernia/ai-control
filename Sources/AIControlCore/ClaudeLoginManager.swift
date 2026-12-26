import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct ClaudeLoginIdentity: Hashable, Sendable {
    let accountUUID: String
    let organizationUUID: String?
}

enum ClaudeLoginUsability: Equatable, Sendable {
    case usable
    case reLoginNeeded
}

struct ClaudeLoginSnapshot: Equatable, Sendable {
    enum Error: Swift.Error { case missingAccount, ambiguousIdentity, identityDisagreement }

    let claudeAiOauth: JSONPresence
    let oauthAccount: JSONPresence
    let organizationUUID: JSONPresence
    let trustedDeviceToken: JSONPresence
    let identity: ClaudeLoginIdentity
    let usability: ClaudeLoginUsability

    static func capture(secureRoot: String, configurationRoot: String) throws -> Self {
        let secure = try ScopedJSON(secureRoot)
        let configuration = try ScopedJSON(configurationRoot)
        let credentials = secure.presence(of: "claudeAiOauth")
        let account = configuration.presence(of: "oauthAccount")
        let identity = try configuredIdentity(account)
        let secureOrganization = secure.presence(of: "organizationUuid")
        if let secureValue = string(secureOrganization), secureValue != identity.organizationUUID {
            throw Error.identityDisagreement
        }
        return Self(
            claudeAiOauth: credentials,
            oauthAccount: account,
            organizationUUID: secureOrganization,
            trustedDeviceToken: secure.presence(of: "trustedDeviceToken"),
            identity: identity,
            usability: isDead(credentials) ? .reLoginNeeded : .usable
        )
    }

    fileprivate static func configuredIdentity(_ account: JSONPresence) throws -> ClaudeLoginIdentity {
        guard case .value(let accountRaw) = account else { throw Error.missingAccount }
        let accountObject = try ScopedJSON(accountRaw)
        guard let accountUUID = string(accountObject.presence(of: "accountUuid")), !accountUUID.isEmpty else {
            throw Error.ambiguousIdentity
        }
        return .init(accountUUID: accountUUID, organizationUUID: string(accountObject.presence(of: "organizationUuid")))
    }

    private static func string(_ presence: JSONPresence) -> String? {
        guard case .value(let raw) = presence,
              let data = raw.data(using: .utf8),
              let value = try? JSONDecoder().decode(String.self, from: data) else { return nil }
        return value
    }

    private static func isDead(_ presence: JSONPresence) -> Bool {
        guard case .value(let raw) = presence, let object = try? ScopedJSON(raw) else { return true }
        guard let accessToken = string(object.presence(of: "accessToken")), !accessToken.isEmpty,
              let refreshToken = string(object.presence(of: "refreshToken")), !refreshToken.isEmpty else {
            return true
        }
        guard case .value(let expiry) = object.presence(of: "expiresAt") else { return false }
        return expiry.range(
            of: #"^-?0(?:\.0+)?(?:[eE][+-]?[0-9]+)?$"#,
            options: .regularExpression
        ) != nil
    }
}

struct ClaudeLoginState: Equatable, Sendable {
    var snapshots: [String: ClaudeLoginSnapshot] = [:]
    var activeAlias: String?
    var journal: ClaudeLoginJournal? = nil
}

enum ClaudeLoginJournalPhase: String, Equatable, Sendable { case pending, committed }

struct ClaudeLoginOwnedFields: Equatable, Sendable {
    let secure: [String: JSONPresence]
    let configuration: [String: JSONPresence]

    static func capture(_ roots: ClaudeLoginRoots) throws -> Self {
        let secure = try ScopedJSON(roots.secure)
        let configuration = try ScopedJSON(roots.configuration)
        return .init(
            secure: Dictionary(uniqueKeysWithValues: ["claudeAiOauth", "organizationUuid", "trustedDeviceToken"].map {
                ($0, secure.presence(of: $0))
            }),
            configuration: Dictionary(uniqueKeysWithValues: (["oauthAccount"] + ClaudeConfigurationPatch.accountCacheKeys).map {
                ($0, configuration.presence(of: $0))
            })
        )
    }

    static func target(_ snapshot: ClaudeLoginSnapshot) -> Self {
        .init(
            secure: [
                "claudeAiOauth": snapshot.claudeAiOauth, "organizationUuid": snapshot.organizationUUID,
                "trustedDeviceToken": snapshot.trustedDeviceToken
            ],
            configuration: Dictionary(uniqueKeysWithValues: [
                ("oauthAccount", snapshot.oauthAccount)
            ] + ClaudeConfigurationPatch.accountCacheKeys.map { ($0, JSONPresence.missing) })
        )
    }
}

struct ClaudeLoginJournal: Equatable, Sendable {
    let operationID: String
    let source: String
    let target: String
    let before: ClaudeLoginOwnedFields
    let after: ClaudeLoginOwnedFields
    var phase: ClaudeLoginJournalPhase
}

struct ClaudeLoginRoots: Equatable, Sendable { let secure: String; let configuration: String }

struct ClaudeLoginResourceIO {
    let readRoots: () throws -> ClaudeLoginRoots
    let replaceSecure: (String, String, () throws -> Void) throws -> Void
    let replaceConfiguration: (String, String, () throws -> Void) throws -> Void
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var pause: (TimeInterval) -> Void = { delay in
        // The synchronous CLI enters on the main thread; keep its run loop responsive too.
        if Thread.isMainThread { RunLoop.current.run(until: Date(timeIntervalSinceNow: delay)) }
        else { Thread.sleep(forTimeInterval: delay) }
    }
}

enum ClaudeLoginSelectionError: Error, Equatable {
    case unavailable, unknownAlias, reLoginNeeded, ambiguousOutgoing, changedRoots, cleanupUncertain
    case mixedLogin
    case restored(String)
}

protocol ClaudeLoginBackend {
    func loadState() throws -> ClaudeLoginState
    func currentSnapshot() throws -> ClaudeLoginSnapshot
    func saveState(_ state: ClaudeLoginState) throws
    func selectAlias(_ alias: String) throws
    /// Returns false if there was no journal to resolve.
    func recoverPendingLogin(keepCurrent: Bool) throws -> Bool
    /// For `.use`, any error other than `ClaudeLoginEnvelopeError.recoveryRequired` or
    /// `ClaudeLoginSelectionError.cleanupUncertain` means the live login was not written, or verified as restored.
    func perform(command: ClaudeLoginBackendCommand, operation: (any ClaudeLoginBackend) throws -> Int32) throws -> Int32
}

enum ClaudeLoginBackendCommand { case save, list, use, recover }

extension ClaudeLoginBackend {
    func selectAlias(_: String) throws { throw ClaudeLoginSelectionError.unavailable }
    func recoverPendingLogin(keepCurrent: Bool) throws -> Bool { throw ClaudeLoginSelectionError.unavailable }
    func perform(
        command: ClaudeLoginBackendCommand,
        operation: (any ClaudeLoginBackend) throws -> Int32
    ) throws -> Int32 {
        try operation(self)
    }
}

final class GuardedClaudeLoginBackend: ClaudeLoginBackend {
    private let custody: ClaudeLoginCustody
    private let processPreflight: ClaudeProcessPreflight
    private let capture: () throws -> ClaudeLoginSnapshot
    private let commandInitialState: ClaudeLoginState?
    private let commandInitiallyExisting: Bool?
    private let selectionResources: ClaudeLoginResourceIO?

    init(
        custody: ClaudeLoginCustody,
        processPreflight: ClaudeProcessPreflight,
        currentSnapshot: @escaping () throws -> ClaudeLoginSnapshot,
        commandInitialState: ClaudeLoginState? = nil,
        commandInitiallyExisting: Bool? = nil,
        selectionResources: ClaudeLoginResourceIO? = nil
    ) {
        self.custody = custody
        self.processPreflight = processPreflight
        self.capture = currentSnapshot
        self.commandInitialState = commandInitialState
        self.commandInitiallyExisting = commandInitiallyExisting
        self.selectionResources = selectionResources
    }

    func loadState() throws -> ClaudeLoginState { try commandInitialState ?? custody.load() }
    func currentSnapshot() throws -> ClaudeLoginSnapshot {
        try processPreflight.requireQuiescent()
        return try capture()
    }

    func saveState(_ state: ClaudeLoginState) throws {
        try persist(state, permitsJournal: false)
    }

    func selectAlias(_ alias: String) throws {
        guard let resources = selectionResources else { throw ClaudeLoginSelectionError.unavailable }
        var state = try loadState()
        if state.journal != nil {
            try recover(&state, resources: resources)
        }
        guard let initialTarget = state.snapshots[alias] else { throw ClaudeLoginSelectionError.unknownAlias }
        guard initialTarget.usability == .usable else { throw ClaudeLoginSelectionError.reLoginNeeded }
        try processPreflight.requireQuiescent()
        let roots = try resources.readRoots()
        try validateSelectionRoots(roots)
        let before = try ClaudeLoginOwnedFields.capture(roots)
        // A native /login rewrites both the Keychain and the configuration, so the configured account names
        // the live login; the last-applied mark does not, because logins can change outside AI Control.
        let current = try ClaudeLoginSnapshot.capture(
            secureRoot: roots.secure, configurationRoot: roots.configuration
        )
        let sources = state.snapshots.filter { $0.value.identity == current.identity }.map(\.key)
        guard sources.count == 1, let source = sources.first else {
            throw ClaudeLoginSelectionError.ambiguousOutgoing
        }
        state.snapshots[source] = current
        try saveState(state)
        guard let target = state.snapshots[alias], target.usability == .usable else {
            throw ClaudeLoginSelectionError.reLoginNeeded
        }
        let journal = ClaudeLoginJournal(
            operationID: UUID().uuidString, source: source, target: alias, before: before,
            after: .target(target), phase: .pending
        )
        state.journal = journal
        let pending = state
        var prepared = false
        var secureWriteAttempted = false
        var committed = false
        do {
            try persist(state, permitsJournal: true) { prepared = true }
            let latest = try resources.readRoots()
            try validateSelectionRoots(latest)
            guard latest.secure == roots.secure,
                  try ClaudeLoginOwnedFields.capture(latest).configuration == before.configuration else {
                throw ClaudeLoginSelectionError.changedRoots
            }
            let secure = try ScopedJSON(roots.secure).replacing(journal.after.secure)
            secureWriteAttempted = true
            try resources.replaceSecure(roots.secure, secure, processPreflight.requireQuiescent)
            try writeConfiguration(resources, roots: resources.readRoots(), journal: journal, restoring: false)
            try processPreflight.requireQuiescent()
            state.activeAlias = alias
            state.journal?.phase = .committed
            try persist(state, permitsJournal: true) { committed = true }
            state.journal = nil
            try persist(state, permitsJournal: true)
        } catch {
            if committed { throw ClaudeLoginSelectionError.cleanupUncertain }
            // A failed safety check forbids further mutations. A failed custody readback can also
            // mean the commit landed: only undo our own, still-pending operation under this lock.
            if error is ClaudeProcessPreflightError {
                if prepared { throw ClaudeLoginEnvelopeError.recoveryRequired }
                throw error
            }
            guard var durable = try? custody.loadRecoveryRecord() else { throw ClaudeLoginEnvelopeError.recoveryRequired }
            if !prepared && durable.journal == nil { throw error }
            guard durable == pending else { throw ClaudeLoginEnvelopeError.recoveryRequired }
            if secureWriteAttempted {
                try recover(&durable, resources: resources)
            } else {
                // No login write was attempted. A concurrent refresh belongs to Claude, not our undo.
                durable.journal = nil
                do { try persist(durable, permitsJournal: true) }
                catch { throw ClaudeLoginEnvelopeError.recoveryRequired }
            }
            throw ClaudeLoginSelectionError.restored(ClaudeLoginAppAdapter.causeName(error))
        }
    }

    func recoverPendingLogin(keepCurrent: Bool) throws -> Bool {
        var state = try loadState()
        guard state.journal != nil else { return false }
        guard let resources = selectionResources else { throw ClaudeLoginEnvelopeError.recoveryRequired }
        try recover(&state, resources: resources, keepCurrent: keepCurrent)
        return true
    }

    private func recover(
        _ state: inout ClaudeLoginState, resources: ClaudeLoginResourceIO, keepCurrent: Bool = false
    ) throws {
        guard let journal = state.journal else { return }
        do {
            try processPreflight.requireQuiescent()
            var roots = try resources.readRoots()
            try validateSelectionRoots(roots)
            // Check each store separately before snapshot validation can reject conflicting organizations.
            if keepCurrent, journal.phase == .pending, journal.source != journal.target {
                let fields = try ClaudeLoginOwnedFields.capture(roots)
                let identity = try ClaudeLoginSnapshot.configuredIdentity(fields.configuration["oauthAccount"] ?? .missing)
                if (fields.secure == journal.after.secure && identity == state.snapshots[journal.source]?.identity)
                    || (fields.secure == journal.before.secure && identity == state.snapshots[journal.target]?.identity) {
                    throw ClaudeLoginSelectionError.mixedLogin
                }
            }
            if keepCurrent || journal.phase == .committed {
                let current = try ClaudeLoginSnapshot.capture(
                    secureRoot: roots.secure, configurationRoot: roots.configuration
                )
                guard current.usability == .usable else { throw ClaudeLoginEnvelopeError.recoveryRequired }
                if keepCurrent {
                    state.activeAlias = state.snapshots.first { $0.value.identity == current.identity }?.key
                } else if current.identity != state.snapshots[journal.target]?.identity {
                    throw ClaudeLoginEnvelopeError.recoveryRequired
                }
                state.journal = nil
                try persist(state, permitsJournal: true)
                return
            }
            let latest = try ClaudeLoginOwnedFields.capture(roots)
            let secureChanges = try recoveryChanges(
                latest.secure, before: journal.before.secure, after: journal.after.secure
            )
            let configurationChanges = try recoveryChanges(
                latest.configuration, before: journal.before.configuration, after: journal.after.configuration
            )

            if !secureChanges.isEmpty {
                let replacement = try ScopedJSON(roots.secure).replacing(secureChanges)
                try resources.replaceSecure(roots.secure, replacement, processPreflight.requireQuiescent)
                roots = try resources.readRoots()
                guard try ClaudeLoginOwnedFields.capture(roots).secure == journal.before.secure else {
                    throw ClaudeLoginEnvelopeError.readbackMismatch
                }
            }
            if !configurationChanges.isEmpty {
                try writeConfiguration(resources, roots: roots, journal: journal, restoring: true)
            }
            guard try ClaudeLoginOwnedFields.capture(resources.readRoots()) == journal.before else {
                throw ClaudeLoginEnvelopeError.readbackMismatch
            }
            state.journal = nil
            try persist(state, permitsJournal: true)
        } catch ClaudeLoginSelectionError.mixedLogin {
            throw ClaudeLoginSelectionError.mixedLogin
        } catch {
            throw ClaudeLoginEnvelopeError.recoveryRequired
        }
    }

    /// A conflict invalidates the entire rendered file. Recheck both stores, then patch the latest
    /// source through the same protected compare-and-replace, including when undoing a switch.
    private func writeConfiguration(
        _ resources: ClaudeLoginResourceIO, roots: ClaudeLoginRoots, journal: ClaudeLoginJournal, restoring: Bool
    ) throws {
        var current = roots
        let target = restoring ? journal.before : journal.after
        let deadline = resources.now() + 3
        func verify() throws {
            let verified = try resources.readRoots()
            try validateSelectionRoots(verified)
            guard try ClaudeLoginOwnedFields.capture(verified) == target else {
                throw ClaudeLoginEnvelopeError.readbackMismatch
            }
        }
        while true {
            try validateSelectionRoots(current)
            let fields = try ClaudeLoginOwnedFields.capture(current)
            guard fields.secure == target.secure else { throw ClaudeLoginEnvelopeError.readbackMismatch }
            let changes: [String: JSONPresence]
            if restoring {
                changes = try recoveryChanges(fields.configuration, before: journal.before.configuration,
                                              after: journal.after.configuration)
                if changes.isEmpty { return }
            } else {
                guard fields.configuration == journal.before.configuration else { throw ClaudeLoginSelectionError.changedRoots }
                changes = target.configuration
            }
            let replacement = try ScopedJSON(current.configuration).replacing(changes)
            do {
                try resources.replaceConfiguration(current.configuration, replacement, processPreflight.requireQuiescent)
            } catch ProtectedConfigurationError.changedBeforeCommit {
                let remaining = deadline - resources.now()
                guard remaining > 0 else { throw ProtectedConfigurationError.changedBeforeCommit }
                resources.pause(min(0.1, remaining))
                guard resources.now() < deadline else { throw ProtectedConfigurationError.changedBeforeCommit }
                current = try resources.readRoots()
                guard resources.now() < deadline else { throw ProtectedConfigurationError.changedBeforeCommit }
                continue
            } catch ProtectedConfigurationError.indeterminateAfterCommit {
                // Never replay a rename. Keep its original cause unless we can verify the result.
                do { try verify() }
                catch { throw ProtectedConfigurationError.indeterminateAfterCommit }
                return
            }
            return try verify()
        }
    }

    private func validateSelectionRoots(_ roots: ClaudeLoginRoots) throws {
        for root in [try ScopedJSON(roots.secure), try ScopedJSON(roots.configuration)] {
            guard root.presence(of: "enterpriseGateway") == .missing,
                  root.presence(of: "designOauth") == .missing else {
                throw ClaudeLoginSelectionError.changedRoots
            }
        }
    }

    private func recoveryChanges(
        _ latest: [String: JSONPresence], before: [String: JSONPresence], after: [String: JSONPresence]
    ) throws -> [String: JSONPresence] {
        var changes: [String: JSONPresence] = [:]
        for key in before.keys {
            guard let current = latest[key], let expectedAfter = after[key] else {
                throw ClaudeLoginEnvelopeError.recoveryRequired
            }
            if current == before[key] { continue }
            guard current == expectedAfter else { throw ClaudeLoginEnvelopeError.recoveryRequired }
            changes[key] = before[key]
        }
        return changes
    }

    private func persist(
        _ state: ClaudeLoginState, permitsJournal: Bool, afterVerifiedSave: () -> Void = {}
    ) throws {
        if let commandInitiallyExisting {
            try custody.save(
                state, expectedExisting: commandInitiallyExisting,
                guardedBy: processPreflight.requireQuiescent, permitsJournal: permitsJournal
            )
            afterVerifiedSave()
            let loaded = permitsJournal ? try custody.loadRecoveryRecord() : try custody.load()
            guard loaded == state else { throw ClaudeLoginEnvelopeError.readbackMismatch }
            try processPreflight.requireQuiescent()
            return
        }
        try processPreflight.performGuarded(
            write: {
                try custody.save(state, permitsJournal: permitsJournal)
                afterVerifiedSave()
            },
            verify: {
                let loaded = permitsJournal ? try custody.loadRecoveryRecord() : try custody.load()
                guard loaded == state else { throw ClaudeLoginEnvelopeError.readbackMismatch }
            }
        )
    }
}

final class CommandScopedClaudeLoginBackend: ClaudeLoginBackend {
    struct InvalidScope: Error {}

    private let acquireLock: () throws -> ManagerFileLock
    private let routingEvidence: () throws -> ClaudeRoutingEvidence
    private let readCustody: () throws -> ClaudeLoginCustody
    private let writeCustody: (ClaudeStorageRoute, @escaping () throws -> Void) throws -> ClaudeLoginCustody
    private let processPreflight: ClaudeProcessPreflight
    private let capture: (ClaudeStorageRoute) throws -> ClaudeLoginSnapshot
    private let selectionResources: (ClaudeStorageRoute) throws -> ClaudeLoginResourceIO

    init(
        acquireLock: @escaping () throws -> ManagerFileLock,
        routingEvidence: @escaping () throws -> ClaudeRoutingEvidence,
        readCustody: @escaping () throws -> ClaudeLoginCustody,
        writeCustody: @escaping (ClaudeStorageRoute, @escaping () throws -> Void) throws -> ClaudeLoginCustody,
        processPreflight: ClaudeProcessPreflight,
        currentSnapshot: @escaping (ClaudeStorageRoute) throws -> ClaudeLoginSnapshot,
        selectionResources: @escaping (ClaudeStorageRoute) throws -> ClaudeLoginResourceIO = { _ in
            throw ClaudeLoginSelectionError.unavailable
        }
    ) {
        self.acquireLock = acquireLock
        self.routingEvidence = routingEvidence
        self.readCustody = readCustody
        self.writeCustody = writeCustody
        self.processPreflight = processPreflight
        self.capture = currentSnapshot
        self.selectionResources = selectionResources
    }

    func perform(
        command: ClaudeLoginBackendCommand,
        operation: (any ClaudeLoginBackend) throws -> Int32
    ) throws -> Int32 {
        switch command {
        case .list:
            let custody = try readCustody()
            return try operation(GuardedClaudeLoginBackend(
                custody: custody, processPreflight: processPreflight,
                currentSnapshot: { throw InvalidScope() }
            ))
        case .save:
            let lock = try acquireLock()
            defer { lock.release() }
            let route = try ClaudeRoutingValidator.route(routingEvidence())
            let custody = try writeCustody(route, {})
            let initial = try custody.loadWithPresence()
            return try operation(GuardedClaudeLoginBackend(
                custody: custody, processPreflight: processPreflight,
                currentSnapshot: { try self.capture(route) }, commandInitialState: initial.state,
                commandInitiallyExisting: initial.exists
            ))
        case .use, .recover:
            let lock = try acquireLock()
            defer { lock.release() }
            let route = try ClaudeRoutingValidator.route(routingEvidence())
            if case .recover = command { try processPreflight.requireQuiescent() }
            let custody = try writeCustody(route, {})
            let initial: (state: ClaudeLoginState, exists: Bool)
            do {
                initial = (try custody.loadRecoveryRecord(), true)
            } catch IsolatedKeychainError.missing {
                initial = (ClaudeLoginState(), false)
            }
            return try operation(GuardedClaudeLoginBackend(
                custody: custody, processPreflight: processPreflight,
                currentSnapshot: { throw InvalidScope() }, commandInitialState: initial.state,
                commandInitiallyExisting: initial.exists,
                selectionResources: command == .recover && initial.state.journal == nil ? nil : try selectionResources(route)
            ))
        }
    }

    func loadState() throws -> ClaudeLoginState { throw InvalidScope() }
    func currentSnapshot() throws -> ClaudeLoginSnapshot { throw InvalidScope() }
    func saveState(_ state: ClaudeLoginState) throws { throw InvalidScope() }
}

private struct UnavailableClaudeLoginBackend: ClaudeLoginBackend {
    struct Unavailable: Swift.Error {}

    func loadState() throws -> ClaudeLoginState { throw Unavailable() }
    func currentSnapshot() throws -> ClaudeLoginSnapshot { throw Unavailable() }
    func saveState(_ state: ClaudeLoginState) throws { throw Unavailable() }
}

struct ClaudeLoginAppState: Equatable, Sendable {
    struct Alias: Equatable, Sendable {
        let name: String
        let requiresReLogin: Bool
    }

    let aliases: [Alias]
    let lastSelectedHint: String?
}

enum ClaudeLoginAppResult: Equatable, Sendable {
    case listed(ClaudeLoginAppState)
    case verifiedApplied(String)
    case recoveryChecked
    case refused
    case claudeRunning
    case unsupportedClaudeBuild
    case unknownAlias
    case reLoginNeeded(String)
    case recoveryRequired
    case backendUnavailable
    case postCommitCleanupUncertain
    /// The login was not written, or verified as restored. Only the cause's type and case are exposed.
    case notApplied(String)
    case unverifiedFailure
}

enum LoginUsageResult: Equatable, Sendable {
    case usage(LoginUsage)
    case unavailable(String)
}

enum LoginEditResult: Equatable, Sendable {
    case done(String)
    case blocked(String)
}

/// What the app needs beyond saved-login storage: the live login, renewal, usage requests and sign-in.
struct ClaudeAppServices {
    let liveSnapshot: () throws -> ClaudeLoginSnapshot
    let renew: (ClaudeLoginSnapshot) throws -> ClaudeLoginSnapshot
    let fetch: (URLRequest) async throws -> Data
    /// Runs Claude's own sign-in, optionally pre-filling the email; throws when it does not finish.
    let signIn: (_ email: String?) throws -> Void
    var now: () -> Date = Date.init
}

actor ClaudeLoginAppAdapter {
    private let makeBackend: (() -> any ClaudeLoginBackend)?
    private let services: ClaudeAppServices?
    private var retainedBackend: (any ClaudeLoginBackend)?

    init() { makeBackend = nil; services = nil }
    init(makeBackend: @escaping () -> any ClaudeLoginBackend, services: ClaudeAppServices? = nil) {
        self.makeBackend = makeBackend
        self.services = services
    }

    /// Real switching only when `AI_CONTROL_CLAUDE_LIVE=1`; otherwise the app reports it as unavailable.
    static func configured(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ClaudeLoginAppAdapter {
        guard let makeBackend = ClaudeLiveSystem.configuredBackend(environment: environment) else { return .init() }
        return .init(makeBackend: makeBackend, services: .live(.current))
    }

    func list() -> ClaudeLoginAppResult {
        guard let backend = backend() else { return .backendUnavailable }
        do {
            var result = ClaudeLoginAppResult.unverifiedFailure
            _ = try backend.perform(command: .list) {
                let state = try $0.loadState()
                let aliases = state.snapshots.map {
                    ClaudeLoginAppState.Alias(name: $0.key, requiresReLogin: $0.value.usability != .usable)
                }.sorted { $0.name < $1.name }
                result = .listed(.init(aliases: aliases, lastSelectedHint: state.activeAlias))
                return 0
            }
            return result
        } catch { return failure(error) }
    }

    func use(alias: String) -> ClaudeLoginAppResult {
        guard let backend = backend() else { return .backendUnavailable }
        do {
            _ = try backend.perform(command: .use) { try $0.selectAlias(alias); return 0 }
            return .verifiedApplied(alias)
        } catch {
            let result = failure(error, alias: alias)
            guard result == .unverifiedFailure else { return result }
            // Never report a clean refusal if an uncertain preparation left a pending switch.
            if list() == .recoveryRequired { return .recoveryRequired }
            return .notApplied(Self.causeName(error))
        }
    }

    /// Names an error by type and case only; associated values are left out so no content can reach a notice.
    static func causeName(_ error: Error) -> String {
        let type = String(describing: Swift.type(of: error))
        let mirror = Mirror(reflecting: error)
        guard mirror.displayStyle == .enum else { return type }
        return "\(type).\(mirror.children.first?.label ?? String(describing: error))"
    }

    /// Usage per saved alias. The live account uses the live login; others use their saved login, and an
    /// expired saved login is first renewed by Claude itself and saved again.
    func usage() async -> [String: LoginUsageResult] {
        guard let backend = backend(), let services else { return [:] }
        var state = ClaudeLoginState()
        guard (try? backend.perform(command: .list, operation: { state = try $0.loadState(); return 0 })) == 0 else { return [:] }
        let live = try? services.liveSnapshot()
        var results: [String: LoginUsageResult] = [:]
        for (alias, saved) in state.snapshots.sorted(by: { $0.key < $1.key }) {
            let isLive = live?.identity == saved.identity
            guard case .value(let raw) = (isLive ? live! : saved).claudeAiOauth, var access = ClaudeAccess(rawLogin: raw) else {
                results[alias] = .unavailable("This login needs a new sign-in.")
                continue
            }
            if !isLive && !access.isFresh(at: services.now()) {
                guard let renewed = try? services.renew(saved), replaceSaved(renewed, as: alias, in: backend),
                      case .value(let renewedRaw) = renewed.claudeAiOauth, let renewedAccess = ClaudeAccess(rawLogin: renewedRaw) else {
                    results[alias] = .unavailable("Use this account once to refresh its usage.")
                    continue
                }
                access = renewedAccess
            }
            do {
                let data = try await services.fetch(UsageRequests.claude(accessToken: access.token))
                results[alias] = .usage(try LoginUsage.claude(data, fetchedAt: services.now()))
            } catch {
                results[alias] = .unavailable("Usage could not be loaded.")
            }
        }
        return results
    }

    /// Has Claude refresh a saved login that is not the live one, and saves the refreshed login.
    func renew(alias: String) -> LoginEditResult {
        guard let backend = backend(), let services else { return .blocked("Login switching is off. Start AI Control with aic.") }
        var state = ClaudeLoginState()
        guard (try? backend.perform(command: .list, operation: { state = try $0.loadState(); return 0 })) == 0,
              let saved = state.snapshots[alias] else { return .blocked("Blocked: alias is not saved.") }
        if let live = try? services.liveSnapshot(), live.identity == saved.identity {
            return .blocked("\(alias) is the live login; Claude keeps it renewed.")
        }
        guard let renewed = try? services.renew(saved), replaceSaved(renewed, as: alias, in: backend) else {
            return .blocked("Claude could not renew \(alias); its saved login is unchanged unless Claude already rotated it.")
        }
        return .done("Renewed \(alias).")
    }

    /// Re-saves the live login, runs Claude's sign-in, then saves the account it signed in to.
    func add(alias: String, email: String?) -> LoginEditResult {
        guard let backend = backend(), let services else { return .blocked("Login switching is off. Start AI Control with aic.") }
        _ = command(["checkpoint"], backend: backend)
        do { try services.signIn(email) } catch { return .blocked("Sign-in did not finish; nothing was saved.") }
        return command(["save", alias], backend: backend)
    }

    func rename(alias: String, to newAlias: String) -> LoginEditResult {
        guard let backend = backend() else { return .blocked("Login switching is off. Start AI Control with aic.") }
        return command(["rename", alias, newAlias], backend: backend)
    }

    private func command(_ arguments: [String], backend: any ClaudeLoginBackend) -> LoginEditResult {
        var messages: [String] = []
        let status = runClaudeLogins(
            arguments: ["claude-login"] + arguments, makeBackend: { backend }, output: { messages.append($0) }, runGUI: {}
        )
        if status == 2 { return .blocked("Names use lowercase letters, digits, - and _, starting with a letter.") }
        return status == 0 ? .done(messages.last ?? "") : .blocked(messages.last ?? "The change could not be saved.")
    }

    private func replaceSaved(_ snapshot: ClaudeLoginSnapshot, as alias: String, in backend: any ClaudeLoginBackend) -> Bool {
        let status = try? backend.perform(command: .save) {
            var state = try $0.loadState()
            guard state.snapshots[alias]?.identity == snapshot.identity else { return 3 }
            state.snapshots[alias] = snapshot
            try $0.saveState(state)
            return 0
        }
        return status == 0
    }

    static let recoveryGuidance = "Recovery required. Sign in again with Claude for the account you want, then run aic recover --keep-current."

    func recoverIfPending() -> ClaudeLoginAppResult {
        let result = list()
        guard result == .recoveryRequired else { return result }
        return recover() == .recoveryChecked ? .recoveryChecked : .recoveryRequired
    }

    func recover() -> ClaudeLoginAppResult {
        guard let backend = backend() else { return .backendUnavailable }
        do {
            _ = try backend.perform(command: .recover) { _ = try $0.recoverPendingLogin(keepCurrent: false); return 0 }
            return .recoveryChecked
        } catch { return failure(error) }
    }

    private func backend() -> (any ClaudeLoginBackend)? {
        if let retainedBackend { return retainedBackend }
        guard let makeBackend else { return nil }
        let backend = makeBackend()
        retainedBackend = backend
        return backend
    }

    private func failure(_ error: Error, alias: String? = nil) -> ClaudeLoginAppResult {
        switch error {
        case ClaudeLoginEnvelopeError.recoveryRequired: return .recoveryRequired
        case ClaudeLoginSelectionError.unknownAlias: return .unknownAlias
        case ClaudeLoginSelectionError.reLoginNeeded: return .reLoginNeeded(alias ?? "")
        case ClaudeLoginSelectionError.cleanupUncertain: return .postCommitCleanupUncertain
        case ClaudeLoginSelectionError.restored(let cause): return .notApplied(cause)
        case ClaudeLoginSelectionError.unavailable: return .backendUnavailable
        case ClaudeProcessPreflightError.active: return .claudeRunning
        case ClaudeRoutingError.unsupportedBuild: return .unsupportedClaudeBuild
        case ClaudeLoginSelectionError.ambiguousOutgoing, ClaudeLoginSelectionError.changedRoots: return .refused
        default: return .unverifiedFailure
        }
    }
}

private enum ClaudeLoginCommand {
    case save(String)
    case list
    case use(String)
    case rename(String, String)
    case checkpoint
    case recover(keepCurrent: Bool)

    init?(arguments: [String]) {
        switch arguments {
        case ["claude-login", "list"]: self = .list
        case ["claude-login", "recover"]: self = .recover(keepCurrent: false)
        case ["claude-login", "recover", "--keep-current"]: self = .recover(keepCurrent: true)
        case ["claude-login", "checkpoint"]: self = .checkpoint
        case let arguments where arguments.count == 4 && arguments[0] == "claude-login" && arguments[1] == "rename":
            guard Self.valid(arguments[2]), Self.valid(arguments[3]) else { return nil }
            self = .rename(arguments[2], arguments[3])
        default:
            guard arguments.count == 3, arguments[0] == "claude-login",
                  Self.valid(arguments[2]) else { return nil }
            switch arguments[1] {
            case "save": self = .save(arguments[2])
            case "use": self = .use(arguments[2])
            default: return nil
            }
        }
    }

    private static func valid(_ alias: String) -> Bool {
        alias.range(of: #"\A[a-z][a-z0-9_-]{0,31}\z"#, options: .regularExpression) != nil
    }
}

@MainActor
public func runClaudeLogins(arguments: [String]) -> Int32 {
    if arguments.first == "status" || arguments == ["usage"] ||
        (arguments.count >= 2 && ["claude-login", "codex-login"].contains(arguments[0]) &&
         ["renew", "add"].contains(arguments[1])) {
        return runAsyncReport(arguments: arguments)
    }
    if arguments.first == "settings" { return runSettings(arguments: arguments, output: { print($0) }) }
    if arguments.first == "auto-switch" { return runAutoSwitch(arguments: arguments, output: { print($0) }) }
    let status: Int32
    if arguments.first == "codex-login" {
        status = runCodexLogins(arguments: arguments, output: { print($0) })
    } else {
        let liveBackend = ClaudeLiveSystem.configuredBackend(environment: ProcessInfo.processInfo.environment)
        status = runClaudeLogins(
            arguments: arguments,
            makeBackend: liveBackend ?? { UnavailableClaudeLoginBackend() },
            output: { print($0) },
            runGUI: runAIControl
        )
    }
    // A renamed account keeps its place in the automatic-switch order.
    if status == 0, arguments.count == 4, arguments[1] == "rename" {
        try? SettingsStore.live.renameInOrder(arguments[0] == "codex-login" ? .codex : .claude,
                                              from: arguments[2], to: arguments[3])
    }
    return status
}

func runClaudeLogins(
    arguments: [String],
    makeBackend: () -> any ClaudeLoginBackend,
    output: (String) -> Void,
    runGUI: () -> Void
) -> Int32 {
    guard !arguments.isEmpty else {
        runGUI()
        return 0
    }
    guard let command = ClaudeLoginCommand(arguments: arguments) else {
        output("Usage: AIControl claude-login save <alias> | list | use <alias> | rename <alias> <new-alias> | recover [--keep-current]")
        return 2
    }
    let backend = makeBackend()
    do {
        switch command {
        case .save(let alias):
            return try backend.perform(command: .save) { try save(alias: alias, backend: $0, output: output) }
        case .list:
            return try backend.perform(command: .list) { try list(backend: $0, output: output) }
        case .use(let alias):
            return try backend.perform(command: .use) { try use(alias: alias, backend: $0, output: output) }
        case .checkpoint:
            // Before a native login replaces it, keep the latest refresh of the live login under its alias.
            return try backend.perform(command: .save) {
                let current = try $0.currentSnapshot()
                var state = try $0.loadState()
                guard let alias = state.snapshots.first(where: { $0.value.identity == current.identity })?.key else {
                    output("The current Claude login is not saved; nothing to re-save.")
                    return 0
                }
                if current.usability == .usable && state.snapshots[alias] != current {
                    state.snapshots[alias] = current
                    try $0.saveState(state)
                }
                output("Re-saved \(alias).")
                return 0
            }
        case .rename(let alias, let newAlias):
            return try backend.perform(command: .save) {
                var state = try $0.loadState()
                guard let snapshot = state.snapshots.removeValue(forKey: alias) else {
                    throw ClaudeLoginSelectionError.unknownAlias
                }
                guard state.snapshots[newAlias] == nil else {
                    output("Blocked: alias \(newAlias) is already saved.")
                    return 3
                }
                state.snapshots[newAlias] = snapshot
                if state.activeAlias == alias { state.activeAlias = newAlias }
                try $0.saveState(state)
                output("Renamed alias \(alias) to \(newAlias).")
                return 0
            }
        case .recover(let keepCurrent):
            return try backend.perform(command: .recover) {
                let recovered = try $0.recoverPendingLogin(keepCurrent: keepCurrent)
                if keepCurrent && !recovered {
                    output("No pending Claude login switch.")
                } else if keepCurrent {
                    output("Kept Claude's current login and cleared the pending switch.")
                } else {
                    output("Recovered pending login switch.")
                }
                return 0
            }
        }
    } catch ClaudeLoginSelectionError.mixedLogin {
        output("Recovery required. Claude's login stores belong to different accounts. Run aic recover.")
        return 4
    } catch ClaudeLoginEnvelopeError.recoveryRequired {
        switch command {
        case .use, .list: output("Recovery required. Run aic recover to check the pending switch.")
        case .recover: output(ClaudeLoginAppAdapter.recoveryGuidance)
        default: output("Recovery required before saving an alias.")
        }
        return 4
    } catch ClaudeLoginSelectionError.unknownAlias {
        output("Blocked: alias is not saved.")
        return 3
    } catch ClaudeLoginSelectionError.reLoginNeeded {
        if case .use(let alias) = command { output("Re-login needed before selecting alias \(alias).") }
        return 5
    } catch ClaudeLoginSelectionError.restored(let cause) {
        output("Not switched. Claude's login was unchanged or restored. Cause: \(cause).")
        return 3
    } catch ClaudeLoginSelectionError.cleanupUncertain {
        output("Blocked: selection applied but cleanup is uncertain.")
        return 3
    } catch ClaudeProcessPreflightError.active {
        output("Blocked: Claude Code is running; quit every session and try again.")
        return 3
    } catch ClaudeRoutingError.unsupportedBuild {
        output("Blocked: this Claude Code build stores logins differently from reviewed builds.")
        return 3
    } catch {
        output("Blocked: credential backend unavailable.")
        // Error types carry only status codes and cases, never credential content.
        if ProcessInfo.processInfo.environment["AI_CONTROL_DEBUG"] == "1" { output("Debug: \(String(reflecting: error))") }
        return 3
    }
}

private func use(alias: String, backend: any ClaudeLoginBackend, output: (String) -> Void) throws -> Int32 {
    try backend.selectAlias(alias)
    output("Applied alias \(alias).")
    return 0
}

private func save(
    alias: String,
    backend: any ClaudeLoginBackend,
    output: (String) -> Void
) throws -> Int32 {
    let snapshot = try backend.currentSnapshot()
    guard snapshot.usability == .usable else {
        output("Re-login needed before saving this alias.")
        return 5
    }
    var state = try backend.loadState()
    if let existing = state.snapshots[alias], existing.identity != snapshot.identity {
        output("Blocked: alias belongs to another login.")
        return 3
    }
    if state.snapshots[alias] == nil {
        guard state.snapshots.count < ClaudeLoginEnvelopeCodec.maxAliases else {
            output("Blocked: \(ClaudeLoginEnvelopeCodec.maxAliases) aliases are already saved.")
            return 3
        }
        guard !state.snapshots.values.contains(where: { $0.identity == snapshot.identity }) else {
            output("Blocked: login is already saved.")
            return 3
        }
    }
    state.snapshots[alias] = snapshot
    // The saved login is the live one, so it is also the one Claude now uses.
    state.activeAlias = alias
    try backend.saveState(state)
    output("Saved alias \(alias).")
    return 0
}

private func list(backend: any ClaudeLoginBackend, output: (String) -> Void) throws -> Int32 {
    let state = try backend.loadState()
    guard !state.snapshots.isEmpty else {
        output("No saved Claude logins.")
        return 0
    }
    for alias in state.snapshots.keys.sorted() {
        let usability = state.snapshots[alias]?.usability == .usable ? "usable" : "re-login needed"
        let activeHint = state.activeAlias == alias ? " (active hint)" : ""
        output("\(alias): \(usability)\(activeHint)")
    }
    return 0
}

#if !os(macOS)
/// The menu-bar app is macOS only; on Linux this binary is the engine behind `aic` and `aic-tui`.
public func runAIControl() {
    print("AIControl is the engine that aic and aic-tui run; it has no interface of its own. Run aic to open the terminal interface.")
}
#endif
