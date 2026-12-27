import Foundation
import CoreFoundation

// Auth core has no production defaults, singleton, filesystem, network or Keychain I/O.
// All operations (including recovery) are serialized by the injected process lock.
struct GitHubAuthRef: Codable, Equatable, Hashable {
    var generation: String
    var backend: String = "keychain"
}
struct GitHubCredentialV2: Codable, Equatable {
    var schema: Int = 2
    var kind: String = "credential"
    var epoch: String
    var generation: String
    var accessToken: String?
    var refreshToken: String?
    var obtainedAt: Double
    var accessExpiresAt: Double?
    var refreshExpiresAt: Double?
    var tokenType: String = "bearer"
    var userID: String?
    var login: String?
}
struct GitHubAuthTransition: Codable, Equatable {
    var from: GitHubAuthRef?
    var to: GitHubAuthRef
    var phase: String
    var recoveryAttempts: Int = 0
    var kind: String = "refresh"
    var probe: GitHubAuthRef?
    // securityMigration only: wall-clock time before which no further optional attempt runs.
    var notBefore: Double? = nil
}
struct GitHubAuthManifest: Codable, Equatable {
    var formatVersion: Int = 2
    var epoch: String
    var active: GitHubAuthRef?
    var transition: GitHubAuthTransition?
    var cleanupRefs: [GitHubAuthRef] = []
    var retryAt: Double?
    var serverRetryAt: Double? = nil
    var failureReason: String?
    var signedOut: Bool = false
    var failureCount: Int = 0
    var uncertainRefs: [GitHubAuthRef] = []
    var permitWriterRefs: [GitHubAuthRef]? = nil
    // Writer provenance is metadata, never part of ref identity.
    var securityWriterRefs: [GitHubAuthRef]? = nil
    // Active generation whose optional security-writer migration was abandoned.
    var securityMigrationDeclinedRefs: [GitHubAuthRef]? = nil
    var keychainPermissionRequired: Bool? = nil
    // Nonsecret, authoritative identity bound atomically to the active epoch/ref.
    var userID: String?
    var login: String?
}
enum GitHubAuthRead {
    case ready(GitHubCredentialV2), missing, locked, unreachable, timeout, corrupt, changed, signedOut, revoked
}
enum GitHubAuthStoreStatus: Equatable { case success, locked, unreachable, timeout, failed, inputTooLarge }
struct GitHubAuthAccess {
    let token: String
    let epoch: String
    let generation: String
    let refreshable: Bool
    var userID: String? = nil
}
enum GitHubAuthResult {
    case ready(GitHubAuthAccess), temporary(String), actionRequired(String), signedOut
}
struct GitHubAuthHTTP {
    var status: Int
    var json: [String: Any]?
    var headers: [String: String] = [:]
    var knownNotSent: Bool = false
}
enum GitHubAuthIdentity { case ready(userID: String, login: String), temporary, limited(until: Double?), unauthorized }

func githubAuthRetryDeadline(_ headers: [String: String], now: Double) -> Double? {
    let header: String? = headers.first { (field: Dictionary<String, String>.Element) -> Bool in
        field.key.lowercased() == "retry-after"
    }?.value
    if let raw = header, let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
        let at: Double = now + seconds
        return at.isFinite ? at : nil
    }
    return quotaRetryAfter(header, now: now)
}

struct GitHubAuthLogoutResult {
    var accessDisabled: Bool
    var cleanupPending: Bool
}
struct GitHubAuthSnapshot: Equatable {
    var state: String = "signedOut"
    var login: String?
    var reason: String?
    var retryAt: Double?
    var hasCredential: Bool = false
    var cleanupPending: Bool = false
    var epoch: String?
    var userID: String?
}
struct GitHubAuthDependencies {
    var clock: () -> Double
    var loadManifest: () throws -> GitHubAuthManifest?
    var saveManifest: (GitHubAuthManifest) throws -> Void
    var readStore: (GitHubAuthRef) -> GitHubAuthRead
    var stageStore: (GitHubAuthRef, GitHubCredentialV2) -> GitHubAuthStoreStatus
    var deleteStore: (GitHubAuthRef) -> GitHubAuthStoreStatus
    var transport: ([String: String]) -> GitHubAuthHTTP
    var identity: (String) -> GitHubAuthIdentity
    var withLock: (() throws -> Void) throws -> Void
    var checkpoint: (String, String, String) throws -> Void
    var jitter: () -> Double
    var legacy: () -> GitHubAuthRead
    // True only after all writes to this generation have definitely completed.
    var settled: (GitHubAuthRef) -> Bool = { _ in false }
    // ContinuousClock includes sleep. Wall-clock OAuth/backoff semantics stay separate.
    var monotonicClock: () -> Double = {
        let origin = ContinuousClock.now
        return {
            let c = origin.duration(to: .now).components
            return Double(c.seconds) + Double(c.attoseconds) / 1e18
        }
    }()
    // Quiet adapters are mandatory. Manual Keychain retry reads directly through
    // the interactive adapter; login writes/deletes keep quiet-first admission.
    var interactiveReadStore: ((GitHubAuthRef, GitHubAuthUserAction) -> GitHubAuthRead)? = nil
    var interactiveStageStore: ((GitHubAuthRef, GitHubCredentialV2, GitHubAuthUserAction) -> GitHubAuthStoreStatus)? = nil
    var interactiveDeleteStore: ((GitHubAuthRef, GitHubAuthUserAction) -> GitHubAuthStoreStatus)? = nil
    var interactiveLegacy: ((GitHubAuthUserAction) -> GitHubAuthRead)? = nil
    // Pure liveness check; never launch a reader while its predecessor is terminating.
    var storeIdle: () -> Bool = { true }
    // Attribute-only, quiet lookup. Cleanup never reads credential data.
    var cleanupPreflight: (GitHubAuthRef) -> GitHubAuthStoreStatus = { _ in .unreachable }
    var usesSecurityWriter: Bool = false
}

// No defaults, filesystem, Security or global constants: safe before app startup.
struct GitHubKeychainHelperRequest: Equatable {
    let operation: String
    let generation: String
    let interactive: Bool
    static func parse(_ arguments: [String]) -> GitHubKeychainHelperRequest? {
        guard arguments.count == 5, arguments[1] == "--github-auth-keychain-helper",
              ["read", "attributes", "preflight", "delete", "legacy-write"].contains(arguments[2]),
              ["quiet", "interactive"].contains(arguments[4]) else { return nil }
        let generation = arguments[3]
        guard generation == "legacy" || UUID(uuidString: generation)?.uuidString.lowercased() == generation else { return nil }
        guard arguments[2] != "legacy-write" || (generation == "legacy" && arguments[4] == "quiet") else { return nil }
        guard !["attributes", "preflight", "delete"].contains(arguments[2]) || arguments[4] == "quiet" else { return nil }
        return Self(operation: arguments[2], generation: generation, interactive: arguments[4] == "interactive")
    }
    var service: String { generation == "legacy" ? "Claude Codex Limits GitHub" : "Claude Codex Limits GitHub Credential V2" }
}

// Shared fail-closed bootstrap seam. The policy is process-local in production;
// tests inject both closures, so even failure branches cannot reach Security.
func githubAuthHelperInteraction(interactive: Bool, setAllowed: (Bool) -> Bool,
                                 operation: () -> Int32) -> Int32 {
    guard setAllowed(false) else { return 70 }
    if interactive { guard setAllowed(true) else { return 70 } }
    return operation()
}

func githubAuthKeychainArguments(operation: String, ref: GitHubAuthRef, interactive: Bool = false) -> [String]? {
    let legacy = ref == GitHubAuthRef(generation: "legacy", backend: "legacy-keychain")
    guard legacy || (ref.backend == "keychain" && UUID(uuidString: ref.generation)?.uuidString.lowercased() == ref.generation) else { return nil }
    let args = ["--github-auth-keychain-helper", operation, ref.generation, interactive ? "interactive" : "quiet"]
    return GitHubKeychainHelperRequest.parse(["helper"] + args) == nil ? nil : args
}

// Cancellation and process launch have one linearization point. The lock is held
// only through launch, NEVER while waiting on Keychain, network or process exit.
final class GitHubAuthUserAction {
    private let lock = NSLock()
    private var cancelled = false
    private var admitted = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func admit(_ launch: () throws -> Void) rethrows -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled, !admitted else { return false }
        admitted = true
        try launch()
        return true
    }
}

// Capture this immutable pair when scheduling login; a delayed closure must
// never borrow the permission belonging to a newer current login.
struct GitHubAuthLoginAttempt {
    let id = UUID()
    let action = GitHubAuthUserAction()
}

// The process adapter retains this lease until termination, not merely timeout.
// Also used by fake runners; contains no process or Keychain operations.
final class GitHubAuthProcessFence {
    private let lock = NSLock()
    private var running = false
    var isIdle: Bool { lock.lock(); defer { lock.unlock() }; return !running }
    func begin() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return false }; running = true; return true
    }
    func ended() { lock.lock(); running = false; lock.unlock() }
}

private enum GitHubStoreUnavailable: Error { case access(String), busy }

final class GitHubAuthOwner {
    let dependencies: GitHubAuthDependencies
    let clientID: String
    private var pending: [GitHubAuthRef: GitHubCredentialV2] = [:]
    private var cleanupRetryAt: Double = 0
    private var issuerPostsInOperation = 0
    private let responseLock = NSLock()
    private var pendingLoginResponses: [String: [String: Any]] = [:]
    private var legacyCacheSession: (token: String, epoch: String)?
    private let snapshotLock = NSLock()
    private var presentation = GitHubAuthSnapshot()
    private let operationLock = NSLock()
    private let retryLock = NSLock()
    private var storeRetryDeadline: Double?
    private var storeFailure: String?
    private var permissionRequired = false
    // Only accessed under operationLock. A manual permit belongs to this stack frame.
    private var manualStorePass = false
    private var interactionAvailable = false
    private var userAction: GitHubAuthUserAction?
    private var interactionTarget: GitHubAuthRef?
    private var storeFailedInPass = false
    private var touchedStoreInPass = false
    private var directManualRead = false
    private var manualReadCache: [GitHubAuthRef: GitHubAuthRead] = [:]
    // Optional migration writes never arm the shared store gate.
    private var optionalStoreWrite = false
    private static let refreshRecoveryAttemptLimit = 5
    private static let securityMigrationAttemptLimit = 3
    private static let securityMigrationRetryInterval: Double = 3600

    /// Scheduler integration: relative monotonic delay, never manifest.retryAt.
    func keychainRetryDelay() -> Double? {
        retryLock.lock(); defer { retryLock.unlock() }
        if permissionRequired { return .infinity }
        return storeRetryDeadline.map { max(0, $0 - dependencies.monotonicClock()) }
    }
    private func withAuthLock(manual: Bool = false, action: GitHubAuthUserAction? = nil, _ body: () throws -> Void) throws {
        // Contending events are discarded, never queued into a burst of probe passes.
        guard operationLock.try() else { throw GitHubStoreUnavailable.busy }
        defer { operationLock.unlock() }
        manualStorePass = manual; storeFailedInPass = false; touchedStoreInPass = false
        directManualRead = false; manualReadCache.removeAll()
        userAction = action
        interactionAvailable = manual && action != nil; interactionTarget = nil
        defer {
            if touchedStoreInPass && !storeFailedInPass {
                retryLock.lock(); storeRetryDeadline = nil; storeFailure = permissionRequired ? "permission_required" : nil; retryLock.unlock()
            }
            userAction?.cancel(); userAction = nil
            manualStorePass = false; interactionAvailable = false; interactionTarget = nil
            directManualRead = false; manualReadCache.removeAll()
        }
        try dependencies.withLock {
            if try dependencies.loadManifest()?.keychainPermissionRequired == true {
                retryLock.lock(); permissionRequired = true; storeFailure = "permission_required"; retryLock.unlock()
            }
            do { try body() }
            catch {
                if case GitHubStoreUnavailable.access(let reason) = error {
                    let m = try? dependencies.loadManifest()
                    if let m = m, m.signedOut { presentSignedOut(m) }
                    else { present("unavailable", reason, manifest: m) }
                }
                throw error
            }
        }
    }
    private func checkStoreAccess() throws {
        retryLock.lock(); defer { retryLock.unlock() }
        if storeFailedInPass || (!manualStorePass && (permissionRequired || storeRetryDeadline.map({ dependencies.monotonicClock() < $0 }) == true)) {
            throw GitHubStoreUnavailable.access(storeFailure ?? "unreachable")
        }
        guard dependencies.storeIdle() else { throw GitHubStoreUnavailable.access(storeFailure ?? "timeout") }
    }
    private func storeFailed(_ reason: String) {
        storeFailedInPass = true
        retryLock.lock()
        if reason == "permission_required" { permissionRequired = true }
        storeFailure = permissionRequired ? "permission_required" : reason; storeRetryDeadline = dependencies.monotonicClock() + 600
        retryLock.unlock()
        if reason == "permission_required", var manifest = try? dependencies.loadManifest() {
            manifest.keychainPermissionRequired = true
            try? dependencies.saveManifest(manifest)
        }
    }
    private func checkedRead(_ call: (inout Bool) -> GitHubAuthRead) throws -> GitHubAuthRead {
        try checkStoreAccess(); touchedStoreInPass = true
        // A manual pass can consume its one permission before a later quiet call.
        // Classify this call's timeout by the adapter actually invoked.
        var didInteract = false
        let result = call(&didInteract)
        switch result {
        case .locked: storeFailed("locked"); throw GitHubStoreUnavailable.access("locked")
        case .timeout:
            let reason = didInteract ? "timeout" : "permission_required"
            storeFailed(reason); throw GitHubStoreUnavailable.access(reason)
        case .unreachable: storeFailed("unreachable"); throw GitHubStoreUnavailable.access("unreachable")
        default:
            if manualStorePass, case .ready = result {
                retryLock.lock(); permissionRequired = false; retryLock.unlock()
                if var manifest = try dependencies.loadManifest() {
                    manifest.keychainPermissionRequired = nil
                    do { try dependencies.saveManifest(manifest) }
                    catch {
                        retryLock.lock(); permissionRequired = true; retryLock.unlock()
                        throw error
                    }
                }
            }
            return result
        }
    }
    private func consumeInteraction(for ref: GitHubAuthRef) -> Bool {
        // Cleanup has no interactive path and never consumes this permit.
        guard interactionAvailable, userAction?.isCancelled == false,
              interactionTarget == nil || interactionTarget == ref,
              dependencies.storeIdle() else { return false }
        interactionAvailable = false
        return true
    }
    private func readStore(_ ref: GitHubAuthRef) throws -> GitHubAuthRead {
        if let cached = manualReadCache[ref] { try checkStoreAccess(); return cached }
        return try checkedRead { didInteract in
            if directManualRead, interactionAvailable {
                guard let interactive = dependencies.interactiveReadStore,
                      consumeInteraction(for: ref), let action = userAction else { return .locked }
                didInteract = true
                return interactive(ref, action)
            }
            let value = dependencies.readStore(ref)
            if case .locked = value, let interactive = dependencies.interactiveReadStore,
               consumeInteraction(for: ref), let action = userAction {
                didInteract = true
                return interactive(ref, action)
            }
            return value
        }
    }
    private func readLegacy() throws -> GitHubAuthRead {
        try checkedRead { didInteract in
            if directManualRead, interactionAvailable {
                guard let interactive = dependencies.interactiveLegacy,
                      consumeInteraction(for: GitHubAuthRef(generation: "legacy", backend: "legacy-keychain")),
                      let action = userAction else { return .locked }
                didInteract = true
                return interactive(action)
            }
            let value = dependencies.legacy()
            if case .locked = value, let interactive = dependencies.interactiveLegacy,
               consumeInteraction(for: GitHubAuthRef(generation: "legacy", backend: "legacy-keychain")), let action = userAction {
                didInteract = true
                return interactive(action)
            }
            return value
        }
    }
    private func stageStore(_ ref: GitHubAuthRef, _ credential: GitHubCredentialV2,
                            didInteract: inout Bool) -> GitHubAuthStoreStatus {
        let status = dependencies.stageStore(ref, credential)
        // .locked is a completed native RPC; timeouts/unknown results never retry.
        if status == .locked, let interactive = dependencies.interactiveStageStore,
           dependencies.settled(ref), consumeInteraction(for: ref), let action = userAction {
            didInteract = true
            return interactive(ref, credential, action)
        }
        return status
    }
    private func checkedStatus(_ call: (inout Bool) -> GitHubAuthStoreStatus) throws -> GitHubAuthStoreStatus {
        try checkStoreAccess(); touchedStoreInPass = true
        var didInteract = false
        let status = call(&didInteract)
        if optionalStoreWrite { return status }
        switch status {
        case .success: break
        case .locked: storeFailed("locked")
        // A write timeout is never a permission prompt: a quiet add cannot raise UI and
        // locked is exit 36. Keep the bounded self-healing timeout class (600 s).
        case .timeout: storeFailed("timeout")
        case .unreachable, .failed: storeFailed("unreachable")
        case .inputTooLarge: storeFailed("credential_too_large")
        }
        return status
    }
    private func storeErrorResult(_ error: Error) -> GitHubAuthResult {
        let reason: String
        if case GitHubStoreUnavailable.access(let value) = error { return .temporary(value) }
        else if case GitHubStoreUnavailable.busy = error { return .temporary("storage_busy") }
        else { reason = "storage_unavailable" }
        present("unavailable", reason)
        return .temporary(reason)
    }

    init(dependencies: GitHubAuthDependencies, clientID: String) {
        self.dependencies = dependencies; self.clientID = clientID
    }
    func snapshot() -> GitHubAuthSnapshot {
        snapshotLock.lock(); defer { snapshotLock.unlock() }; return presentation
    }
    private func present(_ state: String, _ reason: String? = nil, credential: GitHubCredentialV2? = nil,
                         manifest: GitHubAuthManifest? = nil) {
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        presentation = GitHubAuthSnapshot(state: state, login: manifest?.login ?? credential?.login ?? presentation.login,
            reason: reason, retryAt: manifest?.retryAt,
            hasCredential: credential != nil || manifest?.active != nil || manifest?.transition != nil,
            cleanupPending: !(manifest?.cleanupRefs.isEmpty ?? true),
            epoch: manifest?.epoch ?? (credential?.epoch == "legacy" ? legacyCacheSession?.epoch : credential?.epoch),
            userID: manifest?.userID ?? credential?.userID)
        if state == "signedOut" { presentation.login = nil }
    }
    private func saveManifest(_ manifest: inout GitHubAuthManifest) throws {
        retryLock.lock(); let required = permissionRequired; retryLock.unlock()
        manifest.keychainPermissionRequired = required ? true : nil
        try dependencies.saveManifest(manifest)
    }
    private func checkpoint(_ name: String, _ m: GitHubAuthManifest, _ ref: GitHubAuthRef? = nil) throws {
        try dependencies.checkpoint(name, m.epoch, ref?.generation ?? m.transition?.to.generation ?? "")
    }
    private func isCurrent(_ m: GitHubAuthManifest) throws -> Bool {
        guard let current = try dependencies.loadManifest() else { return false }
        return !current.signedOut && current.epoch == m.epoch && current.transition == m.transition && current.active == m.active
    }
    static func lifetime(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let v = n.doubleValue
        return v.isFinite && v > 0 && v <= 10 * 366 * 86400 ? v : nil
    }
    private static func token(_ value: Any?) -> String? {
        guard let s = value as? String, !s.isEmpty, s.utf8.count <= 16384,
              s.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 }) else { return nil }
        return s
    }
    static func parse(_ response: [String: Any], epoch: String, generation: String, now: Double,
                      previousIdentity: GitHubCredentialV2? = nil, rotating: Bool = false) -> GitHubCredentialV2 {
        let access = token(response["access_token"]), refresh = token(response["refresh_token"])
        let suppliedType = response["token_type"] == nil ? "bearer" : (response["token_type"] as? String)?.lowercased() ?? "invalid"
        let type = suppliedType == "bearer" ? "bearer" : "invalid"
        let complete = access != nil && (!rotating || refresh != nil) && type == "bearer"
        return GitHubCredentialV2(kind: complete ? "credential" : "incomplete", epoch: epoch,
            generation: generation, accessToken: access, refreshToken: refresh, obtainedAt: now,
            accessExpiresAt: lifetime(response["expires_in"]).map { now + $0 },
            refreshExpiresAt: lifetime(response["refresh_token_expires_in"]).map { now + $0 },
            tokenType: type, userID: previousIdentity?.userID, login: previousIdentity?.login)
    }
    private func read(_ m: GitHubAuthManifest) throws -> GitHubAuthRead {
        guard m.formatVersion == 2 else { return .corrupt }
        if m.signedOut { return .signedOut }
        guard let ref = m.active else { return .missing }
        let result = try readStore(ref)
        if case .ready(var c) = result {
            guard c.schema == 2, c.kind == "credential", c.epoch == m.epoch,
                  c.generation == ref.generation, c.accessToken != nil, c.tokenType == "bearer" else { return .corrupt }
            // A late first write may lack identity metadata. The published manifest is
            // authoritative; no later envelope writer can erase or switch this identity.
            c.userID = m.userID ?? c.userID; c.login = m.login ?? c.login
            guard c.userID?.isEmpty == false, c.login?.isEmpty == false,
                  (c.userID?.utf8.count ?? 0) <= 1024, (c.login?.utf8.count ?? 0) <= 1024 else { return .corrupt }
            return .ready(c)
        }
        return result
    }
    func readCredential() -> GitHubAuthRead {
        var result: GitHubAuthRead = .unreachable
        do {
            try withAuthLock {
                if let m = try self.dependencies.loadManifest() { result = try self.read(m) }
                else { result = try self.readLegacy() }
            }
        } catch {
            if case GitHubStoreUnavailable.access("locked") = error { result = .locked }
            else if case GitHubStoreUnavailable.access("timeout") = error { result = .timeout }
            else { result = .unreachable }
        }
        return result
    }
    private func ready(_ c: GitHubCredentialV2, manifest: GitHubAuthManifest? = nil) -> GitHubAuthResult {
        guard let token = c.accessToken else { return .actionRequired("missing") }
        if c.epoch == "legacy", legacyCacheSession?.token != token {
            legacyCacheSession = (token: token, epoch: "legacy-cache-" + UUID().uuidString.lowercased())
        }
        present(manifest?.failureReason == nil ? "healthy" : "renewalUnavailable", manifest?.failureReason, credential: c, manifest: manifest)
        return .ready(GitHubAuthAccess(token: token, epoch: c.epoch, generation: c.generation, refreshable: c.refreshToken != nil, userID: c.userID))
    }
    private func unavailable(_ read: GitHubAuthRead, manifest: GitHubAuthManifest? = nil) -> GitHubAuthResult {
        let reason: String
        switch read {
        case .missing: reason = "missing"
        case .locked: reason = "locked"
        case .timeout: reason = "timeout"
        case .corrupt: reason = "corrupt"
        case .changed: reason = "changed"
        case .revoked: reason = "revoked"
        case .signedOut: present("signedOut"); return .signedOut
        default: reason = "unreachable"
        }
        let terminal = reason == "missing" || reason == "corrupt" || reason == "revoked"
        present(terminal ? "actionRequired" : "unavailable", reason, manifest: manifest)
        return terminal ? .actionRequired(reason) : .temporary(reason)
    }
    private func due(_ c: GitHubCredentialV2, now: Double) -> Bool {
        guard let expires = c.accessExpiresAt else { return false }
        let lead = min(900, max(0, expires - c.obtainedAt) / 4)
        return now >= expires - lead
    }
    private func usable(_ c: GitHubCredentialV2, now: Double, reason: String) -> Bool {
        reason != "unauthorized" && c.accessToken != nil && (c.accessExpiresAt == nil || now < c.accessExpiresAt!)
    }
    private func retryBlocked(_ m: GitHubAuthManifest, now: Double, skipLocal: Bool) -> Bool {
        if let server = m.serverRetryAt, now < server { return true }
        guard !skipLocal, let deadline = m.retryAt else { return false }
        return now < deadline
    }
    private func fail(_ m: inout GitHubAuthManifest, _ reason: String, now: Double,
                      serverDeadline: Double? = nil, refused: Bool = false) throws -> GitHubAuthResult {
        try checkStoreAccess()
        guard try isCurrent(m) else { return .temporary("changed") }
        m.failureCount = min(max(0, m.failureCount), Int.max - 1) + 1
        let transportFailure: Bool = reason == "response_unknown" || reason == "network_unavailable"
        let localOnly: Bool = serverDeadline == nil && !refused
        let fast: Bool = transportFailure && localOnly
        let steps: [Double] = fast ? [10, 30, 60, 300, 600] : [60, 300, 600]
        let delay: Double = steps[min(m.failureCount, steps.count) - 1]
        let jitterLimit: Double = delay <= 30 ? 3 : 30
        let jitter: Double = min(jitterLimit, max(0, dependencies.jitter()))
        let localDeadline: Double = now + min(600, delay + jitter)
        m.retryAt = max(localDeadline, serverDeadline ?? localDeadline)
        m.serverRetryAt = serverDeadline
        if refused, serverDeadline == nil { m.serverRetryAt = m.retryAt }
        m.failureReason = reason
        try saveManifest(&m)
        present(m.transition == nil ? "unavailable" : "candidatePending", reason, manifest: m)
        return .temporary(reason)
    }
    private func terminal(_ m: inout GitHubAuthManifest, _ reason: String, canPublish: () -> Bool) throws -> GitHubAuthResult {
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard try isCurrent(m) else { return .temporary("changed") }
        // Keep both the active pointer and durable transition: later secure-store recovery
        // can still discover a late candidate. Terminal is never credential deletion.
        m.failureReason = reason; m.retryAt = nil; m.serverRetryAt = nil
        try saveManifest(&m)
        present("actionRequired", reason, manifest: m)
        return .actionRequired(reason)
    }
    private func retire(_ m: inout GitHubAuthManifest, force: Bool = false) throws {
        let now = dependencies.monotonicClock()
        guard force || now >= cleanupRetryAt else { return }
        let eligible = m.cleanupRefs.filter { $0 != m.active && $0 != m.transition?.from && $0 != m.transition?.to && $0 != m.transition?.probe }
        guard !eligible.isEmpty, dependencies.storeIdle() else { return }
        cleanupRetryAt = now + 60
        for ref in eligible.prefix(3) {
            try checkpoint("before_retire", m, ref)
            guard try dependencies.loadManifest() == m, dependencies.storeIdle() else { return }
            // Neither quiet attributes nor deletion can consume a user permission,
            // read secrets, or poison the active credential's store cooldown.
            let preflight = dependencies.cleanupPreflight(ref)
            if m.uncertainRefs.contains(ref), dependencies.settled(ref) {
                m.uncertainRefs.removeAll { $0 == ref }; try saveManifest(&m)
            }
            // For UUID generations, deleteStore succeeds only after attributes
            // confirm that every matching copy is missing.
            let status = preflight == .success ? dependencies.deleteStore(ref) : preflight
            guard try dependencies.loadManifest() == m else { return }
            m.cleanupRefs.removeAll { $0 == ref }
            if status != .success || m.uncertainRefs.contains(ref) { m.cleanupRefs.append(ref) }
            else { m.securityWriterRefs?.removeAll { $0 == ref }; m.permitWriterRefs?.removeAll { $0 == ref } }
            try saveManifest(&m)
            snapshotLock.lock(); presentation.cleanupPending = !m.cleanupRefs.isEmpty; snapshotLock.unlock()
            try checkpoint("after_retire", m, ref)
            if status != .success { return }
        }
    }
    private func presentSignedOut(_ m: GitHubAuthManifest) {
        present("signedOut", m.cleanupRefs.isEmpty ? nil : "cleanup_pending", manifest: m)
    }
    private func tombstone(_ m: inout GitHubAuthManifest) throws {
        if let ref = m.active { remember(ref, in: &m) }
        if let t = m.transition { remember(t.to, in: &m); if let source = t.from { remember(source, in: &m) }; if let p = t.probe { remember(p, in: &m) } }
        remember(GitHubAuthRef(generation: "legacy", backend: "legacy-keychain"), in: &m)
        m.epoch = UUID().uuidString.lowercased(); m.signedOut = true
        m.active = nil; m.transition = nil; m.userID = nil; m.login = nil
        m.failureReason = nil; m.retryAt = nil; m.serverRetryAt = nil
        try saveManifest(&m); pending.removeAll(); responseLock.lock(); pendingLoginResponses.removeAll(); responseLock.unlock()
        presentSignedOut(m)
    }
    // Carry the original device-attempt fence through every successor operation.
    // Cancellation must be durable before returning or publishing: an outer cleanup
    // after completeLogin returns cannot protect a crash during nested renewal.
    private func cancelIfRequested(_ m: inout GitHubAuthManifest, canPublish: () -> Bool) throws -> Bool {
        guard !canPublish() else { return false }
        guard try isCurrent(m) else { return true }
        try tombstone(&m)
        try? retire(&m, force: true)
        presentSignedOut(m)
        return true
    }
    private func remember(_ ref: GitHubAuthRef, in m: inout GitHubAuthManifest) {
        if !m.cleanupRefs.contains(ref) { m.cleanupRefs.append(ref) }
    }
    private func durableStage(_ ref: GitHubAuthRef, _ credential: GitHubCredentialV2,
                              manifest m: inout GitHubAuthManifest) throws -> GitHubAuthStoreStatus {
        try checkStoreAccess()
        guard try isCurrent(m) else { return .failed }
        var wasUncertain = m.uncertainRefs.contains(ref)
        if wasUncertain {
            // Never start a second writer until the preceding operation acknowledged
            // completion. A ready read alone does not establish writer settlement.
            guard dependencies.settled(ref) else { return .timeout }
            m.uncertainRefs.removeAll { $0 == ref }; try saveManifest(&m)
            wasUncertain = false
        }
        if !wasUncertain {
            // Journal a potentially still-running writer before starting it. A later
            // successful write/read never proves that an earlier timed-out writer ended.
            m.uncertainRefs.append(ref)
            if !(m.permitWriterRefs ?? []).contains(ref) {
                if m.permitWriterRefs == nil { m.permitWriterRefs = [] }; m.permitWriterRefs!.append(ref)
                if dependencies.usesSecurityWriter {
                    if m.securityWriterRefs == nil { m.securityWriterRefs = [] }
                    m.securityWriterRefs!.append(ref)
                }
            }
            try saveManifest(&m)
        }
        let status = try checkedStatus { didInteract in
            stageStore(ref, credential, didInteract: &didInteract)
        }
        // All non-timeout results mean the adapter returned synchronously with no
        // worker outstanding. Timeout alone is explicitly indeterminate.
        if status != .timeout && !wasUncertain {
            guard try isCurrent(m) else { return status }
            m.uncertainRefs.removeAll { $0 == ref }; try saveManifest(&m)
        }
        return status
    }
    private func renewCandidate(_ candidate: GitHubCredentialV2, manifest m: inout GitHubAuthManifest,
                                now: Double, canPublish: () -> Bool) throws -> GitHubAuthResult {
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard let previous = m.transition, try isCurrent(m) else { return .temporary("changed") }
        guard candidate.refreshToken != nil else { return try terminal(&m, "access_expired", canPublish: canPublish) }
        if let expires = candidate.refreshExpiresAt, now >= expires { return try terminal(&m, "refresh_expired", canPublish: canPublish) }
        let next = GitHubAuthRef(generation: UUID().uuidString.lowercased(), backend: previous.to.backend)
        let probe = GitHubAuthRef(generation: UUID().uuidString.lowercased(), backend: previous.to.backend)
        try checkpoint("before_intent", m, next)
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard try isCurrent(m) else { return .temporary("changed") }
        if let source = previous.from { remember(source, in: &m) }
        if let oldProbe = previous.probe { remember(oldProbe, in: &m) }
        remember(previous.to, in: &m); remember(probe, in: &m)
        // The unpublished candidate is now the only refresh source. The committed
        // active pointer remains unchanged until its successor validates and publishes.
        m.transition = GitHubAuthTransition(from: previous.to, to: next, phase: "prepared", kind: "refresh", probe: probe)
        m.failureReason = issuerPostsInOperation == 0 ? nil : "candidate_renewal"
        m.retryAt = issuerPostsInOperation == 0 ? nil : now + 60
        m.serverRetryAt = nil
        m.failureCount = 0
        try saveManifest(&m); try checkpoint("after_intent", m, next)
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        present("renewing", "candidate_renewal", manifest: m)
        // At most one actual issuer POST per outer operation, even if a newly issued
        // access is rejected too. The next durable prepared step runs on maintenance.
        guard issuerPostsInOperation == 0 else { return .temporary("candidate_renewal") }
        return try recover(&m, now: now, canPublish: canPublish) ?? .temporary("candidate_renewal")
    }
    private func refreshSource(_ m: GitHubAuthManifest) throws -> GitHubAuthRead {
        guard let source = m.transition?.from else { return .missing }
        if source == m.active { return try read(m) }
        let result = try readStore(source)
        guard case .ready(var candidate) = result else { return result }
        guard candidate.schema == 2, candidate.kind == "credential", candidate.epoch == m.epoch,
              candidate.generation == source.generation, candidate.tokenType == "bearer",
              candidate.accessToken != nil, candidate.refreshToken != nil else { return .corrupt }
        candidate.userID = m.userID ?? candidate.userID; candidate.login = m.login ?? candidate.login
        return .ready(candidate)
    }
    private func validateCandidate(_ candidate: GitHubCredentialV2, manifest m: inout GitHubAuthManifest,
                                   now: Double, canPublish: () -> Bool) throws -> GitHubAuthResult {
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard let t = m.transition, candidate.schema == 2, candidate.epoch == m.epoch,
              candidate.generation == t.to.generation else { return try fail(&m, "corrupt", now: now) }
        guard candidate.kind == "credential", candidate.tokenType == "bearer", let token = candidate.accessToken else {
            return try terminal(&m, "incomplete_candidate", canPublish: canPublish)
        }
        guard try isCurrent(m) else { return .temporary("changed") }
        if let expires = candidate.accessExpiresAt, now >= expires {
            return try renewCandidate(candidate, manifest: &m, now: now, canPublish: canPublish)
        }
        m.transition?.phase = "validationPending"; try saveManifest(&m)
        try checkpoint("before_identity", m)
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        let identity = dependencies.identity(token)
        try checkpoint("after_identity", m)
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard try isCurrent(m) else { return .temporary("changed") }
        switch identity {
        case .temporary: return try fail(&m, "identity_unavailable", now: now)
        case .limited(let until):
            return try fail(&m, "identity_unavailable", now: dependencies.clock(),
                            serverDeadline: until, refused: true)
        case .unauthorized:
            if candidate.refreshToken != nil { return try renewCandidate(candidate, manifest: &m, now: now, canPublish: canPublish) }
            return try fail(&m, "candidate_unauthorized", now: now)
        case .ready(let userID, let login):
            guard !userID.isEmpty, !login.isEmpty, userID.utf8.count <= 1024, login.utf8.count <= 1024 else {
                return try fail(&m, "identity_unavailable", now: now)
            }
            if let oldID = m.userID ?? candidate.userID, oldID != userID { return try terminal(&m, "identity_changed", canPublish: canPublish) }
            var verified = candidate; verified.userID = userID; verified.login = login
            // Publish identity in the same atomic manifest update as active. The secure
            // payload remains immutable, so a late writer can only replay the same pair.
            try checkpoint("before_publish", m)
            guard try isCurrent(m) else { return .temporary("changed") }
            if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
            if let old = t.from { remember(old, in: &m) }
            if let active = m.active { remember(active, in: &m) }
            if let probe = t.probe { remember(probe, in: &m) }
            m.active = t.to; m.userID = userID; m.login = login
            m.transition = nil; m.failureReason = nil; m.retryAt = nil; m.serverRetryAt = nil; m.failureCount = 0
            try saveManifest(&m)
            pending.removeValue(forKey: t.to)
            responseLock.lock(); pendingLoginResponses.removeValue(forKey: m.epoch); responseLock.unlock()
            try checkpoint("after_publish", m, t.to)
            // GC is a separate pass after the caller's authenticated work completes.
            return ready(verified, manifest: m)
        }
    }
    private func stage(_ candidate: GitHubCredentialV2, manifest m: inout GitHubAuthManifest, now: Double, canPublish: () -> Bool) throws -> GitHubAuthResult {
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard let ref = m.transition?.to, try isCurrent(m) else { return .temporary("changed") }
        pending[ref] = candidate
        let status = try durableStage(ref, candidate, manifest: &m)
        try checkpoint("after_stage", m)
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard try isCurrent(m) else { return .temporary("changed") }
        // A failed store call defers readback to a later admitted pass. Its candidate
        // and uncertain-writer journal remain intact; never reinterpret deferral as missing.
        let readback = try readStore(ref)
        try checkpoint("after_readback", m)
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard case .ready(let stored) = readback, stored == candidate else {
            return try fail(&m, status == .timeout ? "storage_timeout" : "storage_unavailable", now: now)
        }
        m.transition?.phase = "ready"; try saveManifest(&m)
        pending.removeValue(forKey: ref)
        return try validateCandidate(stored, manifest: &m, now: now, canPublish: canPublish)
    }
    private func request(_ credential: GitHubCredentialV2, manifest m: inout GitHubAuthManifest,
                         now: Double, recovery: Bool, canPublish: () -> Bool) throws -> GitHubAuthResult {
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard try isCurrent(m) else { return .temporary("changed") }
        guard let refresh = credential.refreshToken, m.transition != nil else { return try terminal(&m, "missing_refresh", canPublish: canPublish) }
        guard issuerPostsInOperation == 0 else { return .temporary("candidate_renewal") }
        let previousPhase = m.transition!.phase
        let previousAttempts = m.transition!.recoveryAttempts
        if recovery {
            guard m.transition!.recoveryAttempts < Self.refreshRecoveryAttemptLimit else {
                return try terminal(&m, "lost_result", canPublish: canPublish)
            }
            m.transition!.recoveryAttempts += 1
        }
        m.transition!.phase = "requestStarted"; try saveManifest(&m)
        try checkpoint("after_request_started", m)
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard try isCurrent(m) else { return .temporary("changed") }
        let capturedEpoch = m.epoch, capturedRef = m.transition!.to
        issuerPostsInOperation += 1
        let response = dependencies.transport(["client_id": clientID, "grant_type": "refresh_token", "refresh_token": refresh])
        // Capture the complete known response before ANY fallible checkpoint, manifest
        // reload or storage operation. Metadata failure must never lose a live pair.
        var capturedCandidate: GitHubCredentialV2?
        if let json = response.json, (200..<300).contains(response.status),
           json["access_token"] != nil || json["refresh_token"] != nil {
            let candidate = Self.parse(json, epoch: capturedEpoch, generation: capturedRef.generation,
                                       now: now, previousIdentity: credential, rotating: true)
            pending[capturedRef] = candidate; capturedCandidate = candidate
        }
        // Start the delay after the transport returns, even for a long read timeout.
        let receivedAt: Double = dependencies.clock()
        try checkpoint("after_response", m)
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard try isCurrent(m) else { return .temporary("changed") }
        let unsent: Bool = response.knownNotSent && response.status == 0
        let refused: Bool = response.status == 403 || response.status == 429
        let deadline: Double? = githubAuthRetryDeadline(response.headers, now: receivedAt)
        if unsent || refused {
            m.transition!.phase = previousPhase
            // Only a proven unsent attempt refunds the durable recovery reservation.
            if unsent { m.transition!.recoveryAttempts = previousAttempts }
            try saveManifest(&m)
            return try fail(&m, "network_unavailable", now: receivedAt, serverDeadline: deadline, refused: refused)
        }
        if let c = capturedCandidate {
            try checkpoint("after_parse", m)
            return try stage(c, manifest: &m, now: now, canPublish: canPublish)
        }
        // Always recover durable evidence again before declaring a one-use refresh lost.
        if let ref = m.transition?.to, case .ready(let c) = try readStore(ref) {
            return try validateCandidate(c, manifest: &m, now: now, canPublish: canPublish)
        }
        if [200, 400].contains(response.status), response.json?["error"] as? String == "bad_refresh_token" {
            return try terminal(&m, recovery ? "lost_result" : "bad_refresh_token", canPublish: canPublish)
        }
        return try fail(&m, "response_unknown", now: receivedAt, serverDeadline: deadline)
    }
    private func probeSettled(_ ref: GitHubAuthRef, manifest m: inout GitHubAuthManifest, now: Double) throws -> Bool {
        if m.uncertainRefs.contains(ref) {
            guard dependencies.settled(ref) else { _ = try fail(&m, "probe_pending", now: now); return false }
            m.uncertainRefs.removeAll { $0 == ref }; try saveManifest(&m)
        }
        return true
    }
    private func probe(_ m: inout GitHubAuthManifest, now: Double) throws -> Bool {
        guard let ref = m.transition?.probe else { return true }
        switch try readStore(ref) {
        case .ready(let stored):
            if stored.kind == "probe", stored.epoch == m.epoch, stored.generation == ref.generation {
                return try probeSettled(ref, manifest: &m, now: now)
            }
            _ = try fail(&m, "storage_corrupt", now: now); return false
        case .missing:
            let c = GitHubCredentialV2(kind: "probe", epoch: m.epoch, generation: ref.generation,
                accessToken: nil, refreshToken: nil, obtainedAt: now)
            let status = try durableStage(ref, c, manifest: &m)
            if case .ready(let stored) = try readStore(ref), stored == c {
                return try probeSettled(ref, manifest: &m, now: now)
            }
            _ = try fail(&m, status == .timeout ? "probe_timeout" : "storage_unavailable", now: now); return false
        default: _ = try fail(&m, "storage_unavailable", now: now); return false
        }
    }
    private func recover(_ m: inout GitHubAuthManifest, now: Double, skipLocal: Bool = false,
                         canPublish: () -> Bool) throws -> GitHubAuthResult? {
        if try cancelIfRequested(&m, canPublish: canPublish) { return .signedOut }
        guard let t = m.transition else { return nil }
        try checkStoreAccess()
        // A login response can also survive a transient manifest failure before the
        // caller learned the target ref. Bind it only after the original epoch reloads.
        responseLock.lock(); let loginResponse = pendingLoginResponses[m.epoch]; responseLock.unlock()
        if t.kind == "login", let response = loginResponse, pending[t.to] == nil {
            pending[t.to] = Self.parse(response, epoch: m.epoch, generation: t.to.generation, now: now)
        }
        // Every phase must consult toRef before budgets, retry gates or another POST.
        let readback = try readStore(t.to)
        if retryBlocked(m, now: now, skipLocal: skipLocal) {
            present("candidatePending", m.failureReason, manifest: m)
            return .temporary(m.failureReason ?? "backoff")
        }
        if case .ready(let c) = readback {
            return try validateCandidate(c, manifest: &m, now: now, canPublish: canPublish)
        }
        if let c = pending[t.to] {
            return try stage(c, manifest: &m, now: now, canPublish: canPublish)
        }
        // A helper can still be staging the consumed grant after this process
        // restarted. Missing at this instant is not permission to spend recovery budget.
        let unresolved = [t.to, t.probe].compactMap { $0 }.filter { m.uncertainRefs.contains($0) }
        for ref in unresolved {
            guard dependencies.settled(ref) else {
                if ref == t.probe, t.phase == "prepared", dependencies.storeIdle(), try isCurrent(m) {
                    // A killed/unknown writer cannot prove settlement. A probe has
                    // no secrets or issuer result: retire its address, never reuse it.
                    // Keep the old uncertain ref durably tracked, including late writes.
                    let replacement = GitHubAuthRef(generation: UUID().uuidString.lowercased(), backend: ref.backend)
                    remember(ref, in: &m); remember(replacement, in: &m)
                    m.transition!.probe = replacement
                    try saveManifest(&m)
                }
                return try fail(&m, "storage_pending", now: now)
            }
            m.uncertainRefs.removeAll { $0 == ref }; try saveManifest(&m)
        }
        if !unresolved.isEmpty {
            // Settlement and our earlier missing read can race; consult toRef again.
            switch try readStore(t.to) {
            case .ready(let c): return try validateCandidate(c, manifest: &m, now: now, canPublish: canPublish)
            case .missing: break
            default: return try fail(&m, "storage_unavailable", now: now)
            }
        }
        if t.kind == "login", t.phase == "prepared", !m.uncertainRefs.contains(t.to) {
            // No candidate was ever durably staged: this is an interrupted device flow,
            // not a saved sign-in awaiting validation. Keep the explicit login available.
            present("actionRequired", "login_incomplete", manifest: m)
            return .actionRequired("login_incomplete")
        }
        guard case .missing = readback else { return try fail(&m, "storage_unavailable", now: now) }
        if ["bad_refresh_token", "lost_result", "incomplete_candidate", "identity_changed"].contains(m.failureReason ?? "") {
            present("actionRequired", m.failureReason, manifest: m)
            return .actionRequired(m.failureReason!)
        }
        if t.kind == "securityMigration", let source = t.from {
            let read = source == m.active ? try self.read(m) : try readStore(source)
            guard case .ready(var credential) = read else { return unavailable(read, manifest: m) }
            credential.generation = t.to.generation
            return try stage(credential, manifest: &m, now: now, canPublish: canPublish)
        }
        guard t.kind == "refresh" else { present("candidatePending", "login_pending", manifest: m); return .temporary("login_pending") }
        let source = try refreshSource(m)
        guard case .ready(let c) = source else { return unavailable(source, manifest: m) }
        if t.phase == "prepared" {
            guard try probe(&m, now: now) else { return .temporary(m.failureReason ?? "storage_unavailable") }
            return try request(c, manifest: &m, now: now, recovery: false, canPublish: canPublish)
        }
        return try request(c, manifest: &m, now: now, recovery: true, canPublish: canPublish)
    }
    // Moving a 3.4.0 generation to the security writer is an optional improvement.
    // A readable, usable active credential always serves the pass; a failed write
    // never stops sync. Permanent failure declines this generation for good;
    // temporary failure retries at most once per interval and a bounded number of times.
    private func resumeSecurityMigration(_ m: inout GitHubAuthManifest, now: Double, reason: String,
                                         skipLocal: Bool) throws -> GitHubAuthResult? {
        let activeRead = try read(m)
        // Without a readable source there is nothing to copy; keep prior recovery.
        guard case .ready(let c) = activeRead else {
            return try recover(&m, now: now, skipLocal: skipLocal, canPublish: { () -> Bool in true })
        }
        guard usable(c, now: now, reason: reason), !due(c, now: now) else {
            // Renewal stages its fresh generation through the same security writer.
            guard try endSecurityMigration(&m, decline: false) else { return .temporary("changed") }
            return nil
        }
        guard let t = m.transition else { return ready(c, manifest: m) }
        if t.recoveryAttempts >= Self.securityMigrationAttemptLimit {
            guard try endSecurityMigration(&m, decline: true) else { return .temporary("changed") }
            return ready(c, manifest: m)
        }
        // A rolled-back wall clock cannot postpone the next attempt beyond one interval.
        if let notBefore = t.notBefore, now < notBefore, notBefore - now <= Self.securityMigrationRetryInterval {
            return ready(c, manifest: m)
        }
        return try attemptSecurityMigration(&m, active: c, now: now)
    }
    private func attemptSecurityMigration(_ m: inout GitHubAuthManifest, active c: GitHubCredentialV2, now: Double) throws -> GitHubAuthResult {
        guard var t = m.transition, t.kind == "securityMigration", t.from == m.active else { return ready(c, manifest: m) }
        // A still-terminating helper is not an attempt; a later pass retries.
        guard dependencies.storeIdle() else { return ready(c, manifest: m) }
        guard try isCurrent(m) else { return .temporary("changed") }
        let resumed = t.recoveryAttempts > 0 || m.uncertainRefs.contains(t.to)
        t.recoveryAttempts += 1; t.notBefore = now + Self.securityMigrationRetryInterval
        m.transition = t; try saveManifest(&m)
        var candidate = c; candidate.generation = t.to.generation
        do {
            if resumed {
                // A late or earlier write may already hold the copy; add-only never overwrites.
                switch optionalReadStore(t.to) {
                case .ready(let stored):
                    if stored == candidate { return try publishSecurityMigration(&m, candidate: candidate) }
                    return try failSecurityMigration(&m, active: c, permanent: true)
                case .missing: break
                default: return try failSecurityMigration(&m, active: c, permanent: false)
                }
            }
            let status = try optionalStage(t.to, candidate, manifest: &m)
            guard try isCurrent(m) else { return .temporary("changed") }
            switch status {
            case .success: break
            // Deterministic adapter rejections (oversized command, unencodable envelope).
            case .inputTooLarge, .failed: return try failSecurityMigration(&m, active: c, permanent: true)
            case .locked, .timeout, .unreachable: return try failSecurityMigration(&m, active: c, permanent: false)
            }
            guard case .ready(let stored) = optionalReadStore(t.to) else {
                return try failSecurityMigration(&m, active: c, permanent: false)
            }
            guard stored == candidate else { return try failSecurityMigration(&m, active: c, permanent: true) }
            return try publishSecurityMigration(&m, candidate: candidate)
        } catch GitHubStoreUnavailable.access(_) {
            // Optional staging can lose store admission after the active read.
            return try failSecurityMigration(&m, active: c, permanent: false)
        }
    }
    private func optionalReadStore(_ ref: GitHubAuthRef) -> GitHubAuthRead {
        // The source was already read successfully. A quiet candidate readback
        // must not consume permission or change the active credential's store gate.
        guard dependencies.storeIdle() else { return .timeout }
        return dependencies.readStore(ref)
    }
    private func optionalStage(_ ref: GitHubAuthRef, _ credential: GitHubCredentialV2,
                               manifest m: inout GitHubAuthManifest) throws -> GitHubAuthStoreStatus {
        optionalStoreWrite = true; defer { optionalStoreWrite = false }
        return try durableStage(ref, credential, manifest: &m)
    }
    private func failSecurityMigration(_ m: inout GitHubAuthManifest, active c: GitHubCredentialV2, permanent: Bool) throws -> GitHubAuthResult {
        if permanent || (m.transition?.recoveryAttempts ?? 0) >= Self.securityMigrationAttemptLimit {
            guard try endSecurityMigration(&m, decline: true) else { return .temporary("changed") }
        }
        return ready(c, manifest: m)
    }
    @discardableResult private func endSecurityMigration(_ m: inout GitHubAuthManifest, decline: Bool) throws -> Bool {
        guard let t = m.transition, t.kind == "securityMigration", try isCurrent(m) else { return false }
        // The candidate address may hold a (late) copy: retain it for quiet cleanup.
        remember(t.to, in: &m)
        if decline, let source = t.from { m.securityMigrationDeclinedRefs = [source] }
        m.transition = nil
        try saveManifest(&m)
        pending.removeValue(forKey: t.to)
        return true
    }
    private func publishSecurityMigration(_ m: inout GitHubAuthManifest, candidate: GitHubCredentialV2) throws -> GitHubAuthResult {
        // Same epoch, identity and pair as the readable active credential: no OAuth or identity call.
        guard let t = m.transition, try isCurrent(m) else { return .temporary("changed") }
        try checkpoint("before_publish", m)
        guard try isCurrent(m) else { return .temporary("changed") }
        if let old = t.from { remember(old, in: &m) }
        m.active = t.to; m.transition = nil; m.securityMigrationDeclinedRefs = nil
        try saveManifest(&m)
        pending.removeValue(forKey: t.to)
        try checkpoint("after_publish", m, t.to)
        return ready(candidate, manifest: m)
    }
    func retryKeychainAccess(action: GitHubAuthUserAction = GitHubAuthUserAction()) -> GitHubAuthResult {
        ensureAccess(reason: "keychain_manual", manual: true, action: action)
    }
    func ensureAccess(reason: String, now suppliedNow: Double? = nil) -> GitHubAuthResult {
        ensureAccess(reason: reason, now: suppliedNow, manual: false)
    }
    // A relative timer can outlive a wall-clock rollback. Only its own local
    // deadline has elapsed. A replacement deadline and any server gate still win.
    func retryAccess(at deadline: Double) -> GitHubAuthResult {
        ensureAccess(reason: "sync", manual: false, elapsedRetryAt: deadline)
    }
    private func ensureAccess(reason: String, now suppliedNow: Double? = nil, manual: Bool,
                              action: GitHubAuthUserAction? = nil, elapsedRetryAt: Double? = nil) -> GitHubAuthResult {
        var result: GitHubAuthResult = .temporary("storage_unavailable")
        do {
            try withAuthLock(manual: manual, action: action) {
                self.issuerPostsInOperation = 0
                self.directManualRead = manual && reason == "keychain_manual"
                let now = suppliedNow ?? self.dependencies.clock()
                guard var m = try self.dependencies.loadManifest() else {
                    let legacy = try self.readLegacy()
                    if case .ready(let c) = legacy { result = self.ready(c) } else { result = self.unavailable(legacy) }
                    return
                }
                guard m.formatVersion == 2 else { result = self.unavailable(.corrupt, manifest: m); return }
                if m.signedOut {
                    // Explicit retry bypasses only GC's local throttle.
                    // Deletion is always quiet and independent of the active store gate.
                    try? self.retire(&m, force: manual)
                    self.presentSignedOut(m); result = .signedOut; return
                }
                if m.failureReason == "revoked" {
                    try? self.retireRevoked(&m)
                    result = .actionRequired("revoked")
                    self.present("actionRequired", "revoked", manifest: m); return
                }
                if self.directManualRead, m.transition != nil, let active = m.active {
                    // Recovery may inspect a missing candidate first. Give the
                    // user's one permission to the active source immediately,
                    // and reuse that result within this locked pass.
                    self.interactionTarget = active
                    self.manualReadCache[active] = try self.readStore(active)
                }
                let elapsed: Bool = elapsedRetryAt != nil && elapsedRetryAt == m.retryAt
                let skipLocal: Bool = reason == "manual_refresh" || elapsed
                if m.transition?.kind == "securityMigration", m.transition?.from != nil, m.transition?.from == m.active,
                   let migrated = try self.resumeSecurityMigration(&m, now: now, reason: reason, skipLocal: skipLocal) {
                    result = migrated; return
                }
                if let recovered = try self.recover(&m, now: now, skipLocal: skipLocal, canPublish: { () -> Bool in true }) {
                    if case .ready = recovered { result = recovered; return }
                    // An issuer has potentially invalidated the old access in requestStarted.
                    // Only a positively rejected refresh permits continuing a known usable access.
                    if m.failureReason == "bad_refresh_token", m.transition?.from == m.active, case .ready(let c) = try self.read(m), self.usable(c, now: now, reason: reason) {
                        result = self.ready(c, manifest: m)
                    } else { result = recovered }
                    return
                }
                let read = try self.read(m)
                guard case .ready(let c) = read else { result = self.unavailable(read, manifest: m); return }
                if self.dependencies.usesSecurityWriter, let active = m.active,
                   !(m.securityWriterRefs ?? []).contains(active),
                   !(m.securityMigrationDeclinedRefs ?? []).contains(active),
                   self.usable(c, now: now, reason: reason), !self.due(c, now: now) {
                    let to = GitHubAuthRef(generation: UUID().uuidString.lowercased(), backend: active.backend)
                    try self.checkpoint("before_intent", m, to)
                    guard try self.isCurrent(m) else { result = .temporary("changed"); return }
                    m.transition = GitHubAuthTransition(from: active, to: to, phase: "prepared", kind: "securityMigration")
                    try self.saveManifest(&m); try self.checkpoint("after_intent", m, to)
                    result = try self.attemptSecurityMigration(&m, active: c, now: now)
                    return
                }
                if !self.due(c, now: now) && reason != "unauthorized" { result = self.ready(c, manifest: m); return }
                guard c.refreshToken != nil else {
                    if c.accessExpiresAt == nil || now < c.accessExpiresAt! { result = self.ready(c, manifest: m) }
                    else { result = try self.terminal(&m, "access_expired", canPublish: { true }) }
                    return
                }
                if let expires = c.refreshExpiresAt, now >= expires {
                    if self.usable(c, now: now, reason: reason) { result = self.ready(c, manifest: m) }
                    else { result = try self.terminal(&m, "refresh_expired", canPublish: { true }) }; return
                }
                if self.retryBlocked(m, now: now, skipLocal: skipLocal) {
                    if self.usable(c, now: now, reason: reason) { result = self.ready(c, manifest: m) }
                    else {
                        self.present("unavailable", "backoff", manifest: m)
                        result = .temporary("backoff")
                    }
                    return
                }
                let to = GitHubAuthRef(generation: UUID().uuidString.lowercased(), backend: m.active!.backend)
                let probe = GitHubAuthRef(generation: UUID().uuidString.lowercased(), backend: m.active!.backend)
                try self.checkpoint("before_intent", m, to)
                guard try self.isCurrent(m) else { result = .temporary("changed"); return }
                m.transition = GitHubAuthTransition(from: m.active, to: to, phase: "prepared", probe: probe)
                self.remember(probe, in: &m)
                try self.saveManifest(&m); try self.checkpoint("after_intent", m)
                self.present("renewing", credential: c, manifest: m)
                let recovered: GitHubAuthResult? = try self.recover(&m, now: now, skipLocal: skipLocal,
                                                                    canPublish: { () -> Bool in true })
                result = recovered ?? .temporary("storage_unavailable")
                if m.failureReason == "bad_refresh_token", m.transition?.from == m.active, self.usable(c, now: now, reason: reason) {
                    result = self.ready(c, manifest: m)
                }
            }
        } catch { result = storeErrorResult(error) }
        return result
    }
    /// Explicit login owns a fresh durable epoch before the device request is sent.
    func beginLogin(action: GitHubAuthUserAction = GitHubAuthUserAction()) -> String? {
        var epoch: String?
        do { try withAuthLock(manual: true, action: action) {
            guard !action.isCancelled else { return }
            try self.checkStoreAccess()
            let old = try self.dependencies.loadManifest()
            var m = GitHubAuthManifest(epoch: UUID().uuidString.lowercased())
            m.cleanupRefs = old?.cleanupRefs ?? []
            m.uncertainRefs = old?.uncertainRefs ?? []
            m.permitWriterRefs = old?.permitWriterRefs
            m.securityWriterRefs = old?.securityWriterRefs
            self.remember(GitHubAuthRef(generation: "legacy", backend: "legacy-keychain"), in: &m)
            if let active = old?.active { self.remember(active, in: &m) }
            if let t = old?.transition { self.remember(t.to, in: &m); if let source = t.from { self.remember(source, in: &m) }; if let p = t.probe { self.remember(p, in: &m) } }
            let ref = GitHubAuthRef(generation: UUID().uuidString.lowercased())
            let probe = GitHubAuthRef(generation: UUID().uuidString.lowercased())
            self.interactionTarget = probe
            m.transition = GitHubAuthTransition(to: ref, phase: "prepared", kind: "login", probe: probe)
            self.remember(probe, in: &m)
            try self.saveManifest(&m)
            guard try self.probe(&m, now: self.dependencies.clock()) else { return }
            epoch = m.epoch
            self.present("loginPending", manifest: m)
        } } catch { _ = storeErrorResult(error) }
        return epoch
    }
    func completeLogin(response: [String: Any], epoch: String, isCurrent: () -> Bool = { true }) -> GitHubAuthResult {
        // Secrets remain in this owner's memory even if the very first lock/manifest
        // operation fails. Recovery binds them to this exact explicit-login epoch.
        responseLock.lock(); pendingLoginResponses[epoch] = response; responseLock.unlock()
        var result: GitHubAuthResult = .temporary("changed")
        do { try withAuthLock {
            self.issuerPostsInOperation = 0
            guard var m = try self.dependencies.loadManifest(), !m.signedOut, m.epoch == epoch,
                  let t = m.transition, t.kind == "login" else { return }
            let now = self.dependencies.clock()
            let c = Self.parse(response, epoch: epoch, generation: t.to.generation, now: now)
            self.pending[t.to] = c
            try self.checkpoint("after_parse", m)
            result = try self.stage(c, manifest: &m, now: now, canPublish: isCurrent)
        } } catch { result = storeErrorResult(error) }
        // This check covers timeout/storage failure returns too, not only /user/publish.
        if !isCurrent(), cancelLogin(epoch: epoch) { return .signedOut }
        return result
    }
    /// Abort only a device flow with no issued/staged candidate. Never abandon a pair
    /// whose first write timed out: cancelLogin performs a fenced tombstone for that case.
    @discardableResult func abortLogin(epoch: String) -> Bool {
        var aborted = false
        do { try withAuthLock {
            guard var m = try self.dependencies.loadManifest(), !m.signedOut, m.epoch == epoch,
                  let t = m.transition, t.kind == "login", t.phase == "prepared",
                  !m.uncertainRefs.contains(t.to), self.pending[t.to] == nil,
                  case .missing = try self.readStore(t.to) else { return }
            try self.tombstone(&m); aborted = true
            try? self.retire(&m, force: true); self.presentSignedOut(m)
        } } catch { }
        return aborted
    }
    @discardableResult func cancelLogin(epoch: String) -> Bool {
        var cancelled = false
        do { try withAuthLock {
            guard var m = try self.dependencies.loadManifest(), !m.signedOut, m.epoch == epoch else { return }
            try self.tombstone(&m); cancelled = true
            try? self.retire(&m, force: true); self.presentSignedOut(m)
        } } catch { }
        return cancelled
    }
    /// Fence publication of account-scoped derived data under the same process lock
    /// as login/logout/refresh. The callback must not call this owner recursively.
    func withCurrentAccess(_ access: GitHubAuthAccess, _ body: () throws -> Void) -> Bool {
        var published = false
        do { try withAuthLock {
            if let m = try self.dependencies.loadManifest() {
                guard !m.signedOut, m.epoch == access.epoch,
                      m.active?.generation == access.generation,
                      (m.transition == nil || m.failureReason == "bad_refresh_token"
                       || (m.transition?.kind == "securityMigration" && m.transition?.from == m.active)),
                      m.failureReason != "revoked",
                      case .ready(let c) = try self.read(m), c.userID == access.userID, c.accessToken == access.token else { return }
            } else {
                guard access.epoch == "legacy", case .ready(let c) = try self.readLegacy(),
                      c.accessToken == access.token else { return }
            }
            try body(); published = true
        } } catch { }
        return published
    }
    /// Optional GC must run only after the whole sync/authenticated operation has
    /// finished, never between ensureAccess and its subsequent API/publication fence.
    /// GC uses its own retry clock and never changes active storage availability.
    func cleanupRetiredCredentials() {
        do { try withAuthLock {
            guard var m = try self.dependencies.loadManifest(), !m.signedOut,
                  m.active != nil, m.transition == nil else { return }
            // Cleanup failure is optional and must not replace healthy presentation.
            try? self.retire(&m)
        } } catch { }
    }
    /// A confirmed access-only revocation stays terminal even if deletion fails.
    /// Journal its active ref for the existing bounded GC before clearing the pointer;
    /// this also repairs revoked manifests left by older versions. Never read it for access.
    private func retireRevoked(_ m: inout GitHubAuthManifest) throws {
        guard !m.signedOut, m.failureReason == "revoked", m.transition == nil,
              try dependencies.loadManifest() == m else { return }
        if let ref = m.active {
            remember(ref, in: &m); m.active = nil
            try saveManifest(&m)
        }
        // Cleanup retains its own throttle even for a revoked credential.
        try retire(&m)
    }
    /// Only an independently confirmed access-only 401 chain reaches this method.
    @discardableResult func confirmedUnauthorized(_ access: GitHubAuthAccess) -> Bool {
        var changed = false
        do { try withAuthLock {
            guard var m = try self.dependencies.loadManifest(), !m.signedOut,
                  m.epoch == access.epoch, m.active?.generation == access.generation,
                  m.transition == nil, case .ready(let c) = try self.read(m),
                  c.refreshToken == nil, c.accessToken == access.token else { return }
            m.failureReason = "revoked"; m.retryAt = nil; m.serverRetryAt = nil
            try self.saveManifest(&m)
            changed = true
            try? self.retireRevoked(&m)
            self.present("actionRequired", "revoked", manifest: m)
        } } catch { }
        return changed
    }
    @discardableResult func logoutDetailed() -> GitHubAuthLogoutResult {
        var result = GitHubAuthLogoutResult(accessDisabled: false, cleanupPending: true)
        do { try withAuthLock {
            var m = try self.dependencies.loadManifest() ?? GitHubAuthManifest(epoch: UUID().uuidString.lowercased())
            try self.tombstone(&m)
            result.accessDisabled = true
            try self.checkpoint("after_logout_tombstone", m)
            try? self.retire(&m, force: true)
            result.cleanupPending = !m.cleanupRefs.isEmpty
            self.presentSignedOut(m)
        } } catch { if !result.accessDisabled { present("unavailable", "storage_unavailable") } }
        return result
    }
    /// Compatibility API: success means both disabled and physically cleaned up.
    @discardableResult func logout() -> Bool {
        let result = logoutDetailed()
        return result.accessDisabled && !result.cleanupPending
    }
}
