// LimitsMonitor.swift
// Standalone macOS menu-bar app: shows remaining Claude Code + Codex usage limits
// as "session%(5h) / weekly%(7d)" with each brand icon to its left.
// No SwiftBar, no third-party deps — Foundation + AppKit + CoreText + ImageIO.

import Foundation
import AppKit
import CoreText
import ImageIO
import Darwin
import Security
import CryptoKit

// Configure before any selftest output (including early helper/auth suites).
if CommandLine.arguments.contains(where: { $0.hasSuffix("-selftest") }) {
    setvbuf(stdout, nil, _IOLBF, 0)
    setvbuf(stderr, nil, _IOLBF, 0)
}

// Never depend on the main run loop: AppKit control/menu tracking can block it.
final class AppKitSelfTestWatchdog {
    static let shared = AppKitSelfTestWatchdog()
    private let lock = NSLock()
    private var phase: String? = nil
    private var deadline: UInt64 = 0
    private let timer: DispatchSourceTimer
    private init() {
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ccl.selftest.watchdog", qos: .userInitiated))
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
    }
    func begin(_ name: String) {
        lock.lock()
        phase = name
        deadline = DispatchTime.now().uptimeNanoseconds + 30_000_000_000
        lock.unlock()
        print("BEGIN \(name) (watchdog 30s)")
    }
    func stop() {
        lock.lock(); phase = nil; lock.unlock()
        timer.cancel()
    }
    private func tick() {
        lock.lock()
        let expired = phase != nil && DispatchTime.now().uptimeNanoseconds >= deadline
        let name = phase
        if expired { phase = nil }
        lock.unlock()
        guard expired, let name = name else { return }
        fputs("FAIL \(name) watchdog timeout\n", stderr)
        fflush(stdout); fflush(stderr)
        // A main-thread modal loop cannot run cleanup; do not wait for it at exit.
        _exit(124)
    }
}

// Reserved helper modes fail closed BEFORE selftests and ordinary globals, even
// for malformed/mixed flags. No helper failure can fall through into app startup.
if CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--claude-quota-keychain-") }) {
    guard let request = ClaudeQuotaHelperRequest.parse(CommandLine.arguments) else { exit(64) }
    exit(claudeQuotaKeychainHelper(request))
}
if CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--github-auth-") }) {
    if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--github-auth-store-helper" {
        exit(githubAuthNativeStoreHelper())
    }
    if GitHubKeychainHelperRequest.parse(CommandLine.arguments) != nil {
        exit(githubAuthNativeKeychainHelper())
    }
    exit(64)
}
if CommandLine.arguments.contains("--auth-selftest") {
    runGitHubAuthSelfTests()
    exit(0)
}

// MARK: - Constants

let HOME       = NSHomeDirectory()
let DATA_DIR   = HOME + "/.claude-limits-monitor"
let CACHE_PATH = DATA_DIR + "/cache.json"
let LOCK_PATH  = DATA_DIR + "/app.lock"
let CLIENT_ID  = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
let UA         = "claude-cli/2.1.357 (external, cli)"
let KC_SERVICE = "Claude Code-credentials"
let BUNDLE_ID  = "com.arrivarus.claudecodexlimits"
let AGENT_PLIST = HOME + "/Library/LaunchAgents/\(BUNDLE_ID).plist"

// The directory protects all local usage/account files, including existing 0644 files.
func ensurePrivateDataDirectory(_ path: String) throws {
    let fm = FileManager.default
    try fm.createDirectory(atPath: path, withIntermediateDirectories: true,
                           attributes: [.posixPermissions: 0o700])
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
}

// Run before any data writer or single-instance lock. Selftests use temporary paths.
if !CommandLine.arguments.contains(where: { $0.hasSuffix("-selftest") }) {
    do { try ensurePrivateDataDirectory(DATA_DIR) }
    catch {
        fputs("Cannot secure the application data directory (0700).\n", stderr)
        exit(1)
    }
}

// Set only by an isolated selftest before drawing; nil preserves production I/O.
private var isolatedSelfTestAssets: String? = nil

func assetPath(_ name: String) -> String {
    if let res = Bundle.main.resourcePath {
        let p = res + "/" + name
        if FileManager.default.fileExists(atPath: p) { return p }
    }
    if let fixtures = isolatedSelfTestAssets { return fixtures + "/" + name }
    return DATA_DIR + "/assets/" + name
}

// MARK: - Shell

@discardableResult
func shell(_ path: String, _ args: [String]) -> (code: Int32, out: String, err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let o = Pipe(); let e = Pipe()
    p.standardOutput = o; p.standardError = e
    do { try p.run() } catch { return (-1, "", "\(error)") }
    let od = o.fileHandleForReading.readDataToEndOfFile()
    let ed = e.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus,
            String(data: od, encoding: .utf8) ?? "",
            String(data: ed, encoding: .utf8) ?? "")
}

// MARK: - HTTP (synchronous; call off the main thread)

func http(_ url: String, method: String, headers: [String: String], body: Data?, timeout: Double = 15) -> (status: Int, data: Data?, err: String?) {
    let r = requestHTTP(url, method: method, headers: headers, body: body, timeout: timeout)
    return (r.status, r.data, r.err)
}

private final class SyncNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private let syncMaxGistBody = 16 * 1024 * 1024
private let syncMaxMachineBody = 8 * 1024 * 1024
private let syncMaxTotalBody = 64 * 1024 * 1024
private let syncRawReadDeadline: TimeInterval = 60
private let syncBodyTooLarge = "Sync response exceeds body limit"
// An internal transport option, stripped before making a network request.
private let syncBodyLimitHeader = "X-CCL-Body-Limit"

/// The serialized delegate queue owns the result until completion signals the waiter.
/// Retain at most cap + 1 bytes, including when a server ignores Content-Length.
private final class SyncBoundedHTTP: NSObject, URLSessionDataDelegate {
    let cap: Int
    let done = DispatchSemaphore(value: 0)
    var status = 0
    var data = Data()
    var headers: [String: String] = [:]
    var error: String?
    init(cap: Int) { self.cap = cap }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // Raw redirects are validated one hop at a time by the reader.
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let h = response as? HTTPURLResponse {
            status = h.statusCode
            for (k, v) in h.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
        }
        // Never consume a redirect's body, even for a refused hop.
        completionHandler((300..<400).contains(status) ? .cancel : .allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let remaining = max(0, cap + 1 - data.count)
        data.append(contentsOf: chunk.prefix(remaining))
        if data.count > cap { error = syncBodyTooLarge; dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError failure: Error?) {
        if error == nil, !(300..<400).contains(status) { error = failure?.localizedDescription }
        done.signal()
    }
}

private func boundedSyncHTTP(_ request: URLRequest, cap: Int, timeout: Double) -> SyncHTTPResult {
    let delegate = SyncBoundedHTTP(cap: cap)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.timeoutIntervalForResource = timeout
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: request)
    task.resume()
    guard delegate.done.wait(timeout: .now() + timeout) != .timedOut else {
        task.cancel(); return (0, nil, "timeout", [:])
    }
    return (delegate.status, delegate.data, delegate.error, delegate.headers)
}

private func requestHTTP(_ url: String, method: String, headers: [String: String], body: Data?,
                         timeout: Double, noRedirects: Bool = false) -> SyncHTTPResult {
    guard let u = URL(string: url) else { return (0, nil, "bad url", [:]) }
    var r = URLRequest(url: u, timeoutInterval: timeout)
    r.httpMethod = method
    for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
    r.httpBody = body
    let sem = DispatchSemaphore(value: 0)
    var st = 0; var dat: Data?; var er: String?; var responseHeaders: [String: String] = [:]
    let session = noRedirects ? URLSession(configuration: .ephemeral, delegate: SyncNoRedirects(), delegateQueue: nil) : URLSession.shared
    defer { if noRedirects { session.invalidateAndCancel() } }
    let task = session.dataTask(with: r) { d, resp, e in
        if let e = e { er = e.localizedDescription }
        if let h = resp as? HTTPURLResponse {
            st = h.statusCode
            for (key, value) in h.allHeaderFields { responseHeaders[String(describing: key).lowercased()] = String(describing: value) }
        }
        dat = d
        sem.signal()
    }
    task.resume()
    if sem.wait(timeout: .now() + timeout + 5) == .timedOut { task.cancel(); return (0, nil, "timeout", [:]) }
    return (st, dat, er, responseHeaders)
}

// MARK: - Model

// A missing preference keeps existing installations monitoring both products.
func productEnabled(_ product: String, defaults: UserDefaults = .standard) -> Bool {
    defaults.object(forKey: "monitor_" + product) as? Bool ?? true
}
func selectedLimits(_ data: LimitData, product: String) -> LimitData {
    productEnabled(product) ? data : LimitData(present: false)
}
func monitoringPaused() -> Bool { !productEnabled("claude") && !productEnabled("codex") }

// MARK: - Date helpers

func parseISOmicroOffset(_ s: String) -> Date? {
    let cleaned = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
    return f.date(from: cleaned)
}

func parseISOmillisZ(_ s: String) -> Date? {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: s) ?? {
        let g = ISO8601DateFormatter(); g.formatOptions = [.withInternetDateTime]
        return g.date(from: s)
    }()
}

// MARK: - Claude Code

/// Key under which the fingerprint of an already-rejected refresh token is remembered.
let DEAD_REFRESH_KEY = "deadRefresh"

/// A stable, one-way fingerprint of a token. `String.hashValue` is seeded per process and
/// would differ every launch; this (FNV-1a) is the same every time. It only ever answers
/// "is this the same token the server already refused?" — it is never stored anywhere it
/// could be read back as a credential, and never leaves the machine.
func fnv64(_ s: String) -> UInt64 {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
    return h
}
func tokenFingerprint(_ s: String) -> String { String(fnv64(s), radix: 16) }

// Only a one-shot explicit read may interact. Updates never inherit its permission.
// No add/delete, service argument, or ACL mutation.
// Run before ordinary startup; literals avoid accessing not-yet-initialized globals.
private func claudeQuotaKeychainHelper(_ request: ClaudeQuotaHelperRequest) -> Int32 {
    quotaHelperInteraction(request, setAllowed: { SecKeychainSetUserInteractionAllowed($0) == errSecSuccess }) {
    let operation = request.operation
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Claude Code-credentials",
        kSecReturnData as String: true, kSecReturnPersistentRef as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne]
    var found: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &found)
    guard status == errSecSuccess else {
        // Only these two native statuses justify the dedicated permission action.
        if status == errSecInteractionNotAllowed || status == errSecInteractionRequired { return 36 }
        return status == errSecItemNotFound ? 44 : status == errSecUserCanceled ? 37 : 1
    }
    guard let item = found as? [String: Any], let data = item[kSecValueData as String] as? Data,
          data.count <= 128 * 1024 else { return 65 }
    if operation == "read" {
        do { try FileHandle.standardOutput.write(contentsOf: data); return 0 } catch { return 74 }
    }
    guard operation == "update", let input = githubAuthHelperInput(limit: 384 * 1024),
          let envelope = try? JSONDecoder().decode(ClaudeQuotaUpdate.self, from: input),
          envelope.expected == data, envelope.replacement.count <= 128 * 1024,
          let json = (try? JSONSerialization.jsonObject(with: envelope.replacement)) as? [String: Any],
          json["claudeAiOauth"] is [String: Any],
          let reference = item[kSecValuePersistentRef as String] as? Data else { return 65 }
    // Target exactly the item read. Do not create one or change access control.
    return githubAuthNativeExit(SecItemUpdate([kSecValuePersistentRef as String: reference] as CFDictionary,
        [kSecValueData as String: envelope.replacement] as CFDictionary))
    }
}
private let claudeQuotaKeychainFence = GitHubAuthProcessFence()
private func claudeQuotaKeychain(_ operation: String, input: String? = nil) -> (status: SyncKeychainStatus, out: String) {
    githubKeychainProcess(["--claude-quota-keychain-helper", operation, "quiet"], input: input, lifetime: claudeQuotaKeychainFence)
}

/// Retain a rotated pair until the quiet update is confirmed or a newer CLI login is read.
/// No diagnostic, defaults or unprotected file ever receives this candidate.
private final class ClaudeQuotaPendingCredential {
    private let lock = NSLock()
    private var candidate: ClaudeQuotaUpdate?
    func snapshot() -> ClaudeQuotaUpdate? { lock.lock(); defer { lock.unlock() }; return candidate }
    func set(_ value: ClaudeQuotaUpdate) { lock.lock(); candidate = value; lock.unlock() }
    func clear(_ expected: ClaudeQuotaUpdate) {
        lock.lock(); defer { lock.unlock() }
        if candidate == expected { candidate = nil }
    }
}
private let claudeQuotaPendingCredential = ClaudeQuotaPendingCredential()
private func persistClaudeQuotaUpdate(_ update: ClaudeQuotaUpdate, io: ClaudeQuotaIO) -> SyncKeychainStatus {
    guard ["guarded", "legacy"].contains(io.credentialWrite()) else { return .failure(65) }
    guard let envelope = try? JSONEncoder().encode(update), let input = String(data: envelope, encoding: .utf8) else { return .failure(65) }
    let status = io.keychain("update", input).status
    if status == .success {
        io.emit(["ev": "token_refresh", "ts": io.now().timeIntervalSince1970,
                 "product": "claude", "credentialWrite": 1, "policy": "guarded"])
    }
    return status
}
private func readClaudeQuotaCredential(_ permit: QuotaKeychainReadPermit?, io: ClaudeQuotaIO) -> QuotaCredentialRead {
    let result = permit.map { io.permissionRead($0) } ?? io.keychain("read", nil)
    switch result.status {
    case .success: return .credentials(Data(result.out.utf8))
    case .missing: return .missing
    case .timedOut: return .failed(.readTimedOut)
    case .failure(36): return .failed(.readInteractionRequired)
    case .failure(37): return .failed(.cancelled)
    case .failure: return .failed(.readUnavailable)
    }
}

/// Dedicated interactive READ adapter. Cancellation is checked while waiting, and the
/// native child is terminated; the process fence stays held until actual termination.
private func claudeQuotaPermissionRead(_ permit: QuotaKeychainReadPermit) -> (status: SyncKeychainStatus, out: String) {
    guard claudeQuotaKeychainFence.begin() else { return (.timedOut, "") }
    let process = Process(), output = Pipe(), ended = DispatchSemaphore(value: 0), drained = DispatchSemaphore(value: 0)
    let result = SyncSecurityOutput()
    guard let executable = Bundle.main.executableURL else { claudeQuotaKeychainFence.ended(); return (.failure(1), "") }
    process.executableURL = executable
    process.arguments = ["--claude-quota-keychain-helper", "read", "interactive"]
    process.standardInput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice; process.standardOutput = output
    process.terminationHandler = { _ in claudeQuotaKeychainFence.ended(); ended.signal() }
    do {
        guard try permit.admit(now: ProcessInfo.processInfo.systemUptime, launch: { try process.run() }) else {
            claudeQuotaKeychainFence.ended(); return (.failure(37), "")
        }
    } catch { claudeQuotaKeychainFence.ended(); return (.failure(1), "") }
    DispatchQueue.global(qos: .utility).async {
        result.store(output.fileHandleForReading.readDataToEndOfFile())
        try? output.fileHandleForReading.close(); drained.signal()
    }
    let deadline = DispatchTime.now() + max(0, min(15, permit.expiresAt - ProcessInfo.processInfo.systemUptime))
    var finished = false
    while !permit.isCancelled, DispatchTime.now() < deadline {
        if ended.wait(timeout: min(deadline, DispatchTime.now() + 0.05)) == .success { finished = true; break }
    }
    guard finished, !permit.isCancelled, drained.wait(timeout: deadline) == .success else {
        if process.isRunning { process.terminate() }
        if ended.wait(timeout: .now() + 0.2) != .success, process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        return (permit.isCancelled ? .failure(37) : .timedOut, "")
    }
    guard process.terminationReason == .exit else { return (.failure(1), "") }
    let code = process.terminationStatus
    return (code == 0 ? .success : code == 44 ? .missing : .failure(code), result.string())
}

func quotaFailureData(_ response: SyncHTTPResult, tokenEndpoint: Bool = false, now: Double = Date().timeIntervalSince1970) -> LimitData {
    let error = response.data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }?["error"] as? String
    let failure = QuotaHTTPFailure(status: response.status, headers: response.headers,
                                  now: now, tokenEndpoint: tokenEndpoint, oauthError: error)
    var result = LimitData()
    result.error = response.status == 0 ? "network unavailable" : "HTTP \(response.status)"
    result.serverRetryAt = failure.retryAt
    result.httpStatus = response.status
    result.failureKind = response.status == 0 ? "network" : "http"
    result.auth = failure.authenticationRequired ? .expired : .ok
    return result
}

struct ClaudeQuotaIO {
    var keychain: (_ operation: String, _ input: String?) -> (status: SyncKeychainStatus, out: String)
    var permissionRead: (_ permit: QuotaKeychainReadPermit) -> (status: SyncKeychainStatus, out: String)
    var http: (_ url: String, _ method: String, _ headers: [String: String], _ body: Data?, _ timeout: Double,
               _ noRedirects: Bool) -> SyncHTTPResult
    var now: () -> Date = { Date() }
    var credentialWrite: () -> String = { credentialWritePolicy() }
    var emit: ([String: Any]) -> Void = { _ in }

    static let live: ClaudeQuotaIO = ClaudeQuotaIO(keychain: { operation, input in
        if CommandLine.arguments.contains("--sync-selftest") || CommandLine.arguments.contains("--subscriptions-selftest") {
            preconditionFailure("selftest cannot launch a Claude Keychain helper")
        }
        return claudeQuotaKeychain(operation, input: input)
    }, permissionRead: { permit in
        if CommandLine.arguments.contains("--sync-selftest") || CommandLine.arguments.contains("--subscriptions-selftest") {
            preconditionFailure("selftest cannot launch an interactive Claude Keychain helper")
        }
        return claudeQuotaPermissionRead(permit)
    }, http: { url, method, headers, body, timeout, noRedirects in
        if CommandLine.arguments.contains("--sync-selftest") || CommandLine.arguments.contains("--subscriptions-selftest") {
            preconditionFailure("selftest cannot request Claude provider endpoints")
        }
        return requestHTTP(url, method: method, headers: headers, body: body, timeout: timeout, noRedirects: noRedirects)
    }, emit: { _ = appendPollLog([$0]) })
}

/// Banked resets count even when they cannot be used immediately.
func claudeResetCredits(_ usage: [String: Any], now: Date) -> Int? {
    func isTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        let isBoolean: Bool = CFGetTypeID(number) == CFBooleanGetTypeID()
        return isBoolean && number.boolValue
    }
    guard let block = usage["cedar_ember"] as? [String: Any],
          isTrue(block["eligible"]), let grants = block["grants"] as? [Any] else { return nil }

    var total: Int = 0
    for case let grant as [String: Any] in grants {
        guard !isTrue(grant["paused"]), let left = grant["resets_left"] as? NSNumber else { continue }
        let isBoolean: Bool = CFGetTypeID(left) == CFBooleanGetTypeID()
        let isFloat: Bool = ["f", "d"].contains(String(cString: left.objCType))
        guard !isBoolean, !isFloat, left.doubleValue > 0 else { continue }
        if let raw = grant["starts_at"] as? String, let start = parseISOmicroOffset(raw), start > now { continue }
        if let raw = grant["ends_at"] as? String, let end = parseISOmicroOffset(raw), end < now { continue }
        // Cap before conversion and addition, even for unsigned values larger than Int.max.
        if left.doubleValue >= Double(1000 - total) { return 1000 }
        total += left.intValue
    }
    return total
}

func fetchClaude(readPermit: QuotaKeychainReadPermit? = nil, io: ClaudeQuotaIO = .live) -> LimitData {
    guard productEnabled("claude") else { return LimitData(present: false) }
    var d = LimitData()
    let canWrite = ["guarded", "legacy"].contains(io.credentialWrite())
    let pending = canWrite ? claudeQuotaPendingCredential.snapshot() : nil
    let resolution = quotaReconcilePendingCredential(pending,
        read: { readClaudeQuotaCredential(readPermit, io: io) },
        quietUpdate: { canWrite && persistClaudeQuotaUpdate($0, io: io) == .success },
        cancelled: { readPermit?.isCancelled == true })
    if resolution.retirePending, let pending = pending { claudeQuotaPendingCredential.clear(pending) }
    let data: Data
    switch resolution.read {
    case .credentials(let current): data = current
    case .missing: d.auth = .loggedOut; d.error = "no CLI sign-in"; return d
    case .failed(let issue):
        return LimitData(error: "credential operation failed", credentialIssue: issue, auth: .keychainError)
    }
    guard var creds = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { d.auth = .keychainError; d.error = "invalid credentials"; d.credentialIssue = .invalidCredentials; return d }
    // State (1) "not signed in", half B: the item exists but has NO Claude Code login
    // block (only e.g. mcpOAuth, or credentials written by the desktop app, which the
    // monitor can't use). Same user-facing state as a missing item: "sign in via the CLI".
    guard var oauth = creds["claudeAiOauth"] as? [String: Any] else { d.auth = .loggedOut; d.error = "no CLI sign-in"; return d }

    d.plan = oauth["subscriptionType"] as? String
    if let tier = oauth["rateLimitTier"] as? String { UserDefaults.standard.set(tier, forKey: "claudeTier") }
    var at = oauth["accessToken"] as? String ?? ""
    let exp = (oauth["expiresAt"] as? Double) ?? 0
    let nowMs = io.now().timeIntervalSince1970 * 1000

    // A token that expires in under two minutes is treated as spent — a reading started now
    // could outlive it. `usable` is the honest question: is there still something to ask with
    // if the refresh doesn't work out?
    if at.isEmpty || exp - nowMs < 120_000 {
        let usable = !at.isEmpty && exp > nowMs
        if !canWrite {
            if usable { /* Use the still-valid CLI access without rotating it. */ }
            else { d.auth = .expired; d.error = "cli_refresh_pending"; d.expiredReason = "cli_refresh_pending"; d.failureKind = "auth"; return d }
        }
        let rt = (oauth["refreshToken"] as? String) ?? ""
        if rt.isEmpty {
            if !usable { d.auth = .expired; d.error = "no refresh token"; return d }
        } else if canWrite {
            let fp = tokenFingerprint(rt)
            // A refresh token the server has already refused never recovers. Asking again every
            // five minutes is how a dead login earned a 429 after one night, so once refused we
            // stop asking. A fresh CLI login rewrites the keychain, which changes the
            // fingerprint and re-arms the check on its own — no manual reset needed.
            let refused = UserDefaults.standard.string(forKey: DEAD_REFRESH_KEY) == fp
            if !refused {
                let bodyObj: [String: Any] = ["grant_type": "refresh_token",
                                              "refresh_token": rt, "client_id": CLIENT_ID]
                let body = try? JSONSerialization.data(withJSONObject: bodyObj)
                if readPermit?.isCancelled == true { return LimitData(error: "permission cancelled", credentialIssue: .cancelled, auth: .keychainError) }
                let resp = io.http("https://api.anthropic.com/v1/oauth/token", "POST",
                                ["Content-Type": "application/json",
                                          "User-Agent": UA, "Accept": "application/json"], body, 15, true)
                if resp.status == 200, let rd = resp.data,
                   let tok = (try? JSONSerialization.jsonObject(with: rd)) as? [String: Any],
                   let newAt = tok["access_token"] as? String, !newAt.isEmpty {
                    at = newAt
                    oauth["accessToken"] = newAt
                    if let newRt = tok["refresh_token"] as? String { oauth["refreshToken"] = newRt }
                    let ein = (tok["expires_in"] as? Double) ?? 28800
                    oauth["expiresAt"] = (io.now().timeIntervalSince1970 + ein) * 1000
                    creds["claudeAiOauth"] = oauth
                    guard let outData = try? JSONSerialization.data(withJSONObject: creds) else {
                        d.auth = .keychainError; d.error = "credential encoding failed"; d.credentialIssue = .writeUnavailable; return d
                    }
                    let candidate = ClaudeQuotaUpdate(expected: data, replacement: outData)
                    claudeQuotaPendingCredential.set(candidate)
                    guard persistClaudeQuotaUpdate(candidate, io: io) == .success else {
                        d.auth = .keychainError; d.error = "credential update unavailable"; d.credentialIssue = .writeUnavailable; return d
                    }
                    claudeQuotaPendingCredential.clear(candidate)
                    UserDefaults.standard.removeObject(forKey: DEAD_REFRESH_KEY)
                } else {
                    // `invalid_grant` is the server saying this login is finished — unlike a
                    // timeout or a 5xx, which is worth retrying on the next tick.
                    let err = resp.data
                        .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }?["error"] as? String
                    if err == "invalid_grant" || resp.status == 401 {
                        UserDefaults.standard.set(fp, forKey: DEAD_REFRESH_KEY)
                    }
                    // A network/rate-limit failure is not proof that the login expired.
                    return quotaFailureData(resp, tokenEndpoint: true, now: io.now().timeIntervalSince1970)
                }
            }
            // Nothing left to ask with. Say the login expired instead of quietly serving
            // yesterday's numbers behind a grey card — and don't spend the call on a token
            // that is already known to be dead.
            if refused, !usable { d.auth = .expired; d.error = "sign-in expired"; return d }
        }
    }

    if readPermit?.isCancelled == true { return LimitData(error: "permission cancelled", credentialIssue: .cancelled, auth: .keychainError) }
    let resp = io.http("https://api.anthropic.com/api/oauth/usage?cedar_ember=1", "GET",
                    ["Authorization": "Bearer \(at)", "User-Agent": UA,
                              "Accept": "application/json",
                              "anthropic-beta": "oauth-2025-04-20",
                              "anthropic-version": "2023-06-01"], nil, 15, true)
    guard resp.status == 200, let ud = resp.data,
          let j = (try? JSONSerialization.jsonObject(with: ud)) as? [String: Any]
    else {
        return quotaFailureData(resp, now: io.now().timeIntervalSince1970)
    }

    if let fh = j["five_hour"] as? [String: Any] {
        d.session = fh["utilization"] as? Double
        if let rs = fh["resets_at"] as? String { d.sessionReset = parseISOmicroOffset(rs) }
    }
    if let sd = j["seven_day"] as? [String: Any] {
        d.weekly = sd["utilization"] as? Double
        if let rs = sd["resets_at"] as? String { d.weeklyReset = parseISOmicroOffset(rs) }
    }

    // `limits[]` is the newer, structured view of the same quotas. It carries something the
    // flat fields can't express: per-model weekly limits (`weekly_scoped`), which is how a
    // model like Fable can sit at 100% while the overall weekly is still at 84%. The old
    // per-model fields (`seven_day_opus`/`seven_day_sonnet`) now come back null, so this
    // array is the only source for that. Also used to backfill session/weekly if Anthropic
    // ever drops the flat fields the way they dropped the per-model ones.
    if let limits = j["limits"] as? [[String: Any]] {
        func pct(_ e: [String: Any]) -> Double? {
            (e["percent"] as? Double) ?? (e["percent"] as? Int).map(Double.init)
        }
        func reset(_ e: [String: Any]) -> Date? {
            (e["resets_at"] as? String).flatMap(parseISOmicroOffset)
        }
        for e in limits where e["kind"] as? String == "session" {
            if d.session == nil { d.session = pct(e) }
            if d.sessionReset == nil { d.sessionReset = reset(e) }
            d.sessionReportedWithoutUsage = d.session == nil
        }
        for e in limits where e["kind"] as? String == "weekly_all" {
            if d.weekly == nil { d.weekly = pct(e) }
            if d.weeklyReset == nil { d.weeklyReset = reset(e) }
        }
        // Pick the one that actually constrains you: the backend's own `is_active` flag wins,
        // otherwise the highest percentage. (There may be several scoped limits in play.)
        let scopedEntries = limits.filter { $0["kind"] as? String == "weekly_scoped" }
        let chosen = scopedEntries.first { $0["is_active"] as? Bool == true }
            ?? scopedEntries.max { (pct($0) ?? 0) < (pct($1) ?? 0) }
        if let e = chosen,
           let name = ((e["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String,
           let p = pct(e) {
            d.scoped = ScopedLimit(name: name, percent: p, reset: reset(e),
                                   severity: e["severity"] as? String)
            // Remembered so Settings can name the option ("Fable") on the next launch too.
            UserDefaults.standard.set(name, forKey: "scopedName")
        }
    }
    let parsedAt: Date = io.now()
    d.resetCredits = claudeResetCredits(j, now: parsedAt)
    guard d.session != nil || d.weekly != nil || d.scoped != nil else {
        d.resetCredits = nil
        d.error = "invalid usage response"
        return d
    }
    if !d.hasSessionWindow { d.sessionReset = nil }
    d.asOf = parsedAt
    d.apiFresh = true
    return d
}

// MARK: - Codex

/// Assign a Codex usage window to Session or Week by its DURATION — the ~5-hour window
/// feeds Session, the ~7-day window feeds Week — so the labels stay correct no matter
/// which slot (primary/secondary) the backend put it in, or if it returned only one.
/// Falls back to the positional guess when the duration field is absent. Handles both
/// shapes: live (`limit_window_seconds`, `reset_at`) and rollout (`window_minutes`, `resets_at`).
func codexApplyWindow(_ win: [String: Any], _ d: inout LimitData, positionalWeekly: Bool) {
    let used = win["used_percent"] as? Double
    let resetTs = (win["reset_at"] as? Double) ?? (win["resets_at"] as? Double)
    let reset = resetTs.map { Date(timeIntervalSince1970: $0) }
    let durSec = (win["limit_window_seconds"] as? Double) ?? (win["window_minutes"] as? Double).map { $0 * 60 }
    let isWeekly = durSec.map { $0 >= 2 * 86400 } ?? positionalWeekly   // ≥ 2 days ⇒ the weekly window
    if isWeekly {
        if let u = used { d.weekly = u }
        if let r = reset { d.weeklyReset = r }
    } else {
        if let u = used { d.session = u }
        if let r = reset { d.sessionReset = r }
    }
}

func codexFromRollout() -> LimitData {
    var d = LimitData()
    let base = HOME + "/.codex/sessions"
    let fm = FileManager.default
    guard let en = fm.enumerator(atPath: base) else { d.present = false; return d }   // no ~/.codex → Codex not set up
    var files: [(String, Date)] = []
    for case let rel as String in en {
        if rel.hasSuffix(".jsonl"), rel.contains("rollout-") {
            let full = base + "/" + rel
            if let attr = try? fm.attributesOfItem(atPath: full),
               let m = attr[.modificationDate] as? Date { files.append((full, m)) }
        }
    }
    if files.isEmpty { d.error = "нет rollout-файлов Codex"; return d }
    files.sort { $0.1 > $1.1 }

    var bestTs = ""
    var bestRL: [String: Any]?
    var lastPlan: String?
    var lastPlanTs = ""
    for (path, _) in files.prefix(6) {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
        content.enumerateLines { line, _ in
            guard line.contains("\"rate_limits\"") else { return }
            guard let ld = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: ld)) as? [String: Any],
                  let ts = obj["timestamp"] as? String,
                  let payload = obj["payload"] as? [String: Any],
                  let rl = payload["rate_limits"] as? [String: Any] else { return }
            if ts > bestTs { bestTs = ts; bestRL = rl }
            if let p = rl["plan_type"] as? String, ts > lastPlanTs { lastPlanTs = ts; lastPlan = p }
        }
    }
    guard let rl = bestRL else { d.error = "нет данных лимитов в rollout"; return d }
    if let p = rl["primary"] as? [String: Any] { codexApplyWindow(p, &d, positionalWeekly: false) }
    if let s = rl["secondary"] as? [String: Any] { codexApplyWindow(s, &d, positionalWeekly: true) }
    d.plan = (rl["plan_type"] as? String) ?? lastPlan
    d.asOf = parseISOmillisZ(bestTs)
    if let a = d.asOf, Date().timeIntervalSince(a) > 2 * 3600 { d.stale = true }
    return d
}

// MARK: - Codex live usage (same backend the Codex CLI uses)

let CODEX_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann"   // openai/codex login::CLIENT_ID
let CODEX_AUTH_PATH = HOME + "/.codex/auth.json"

func jwtExp(_ jwt: String) -> Double? {
    let parts = jwt.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var p = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while p.count % 4 != 0 { p += "=" }
    guard let data = Data(base64Encoded: p),
          let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    return j["exp"] as? Double
}

/// CLI credential writes are opt-in. Invalid/unset values are read-only.
func credentialWritePolicy(_ defaults: UserDefaults = .standard) -> String {
    let value = defaults.string(forKey: "credentialWrite") ?? "never"
    return ["guarded", "legacy"].contains(value) ? value : "never"
}
struct CodexCredentialIO {
    var authPath: String
    var now: () -> Date
    var policy: () -> String
    var http: (String, String, [String: String], Data?, Double, Bool) -> SyncHTTPResult
    var emit: ([String: Any]) -> Void = { _ in }
    static var live: CodexCredentialIO {
        precondition(!CommandLine.arguments.contains(where: { $0.contains("selftest") || $0.contains("preview") }), "selftest requires injected Codex IO")
        return CodexCredentialIO(authPath: CODEX_AUTH_PATH, now: { Date() }, policy: { credentialWritePolicy() },
            http: { requestHTTP($0, method: $1, headers: $2, body: $3, timeout: $4, noRedirects: $5) },
            emit: { _ = appendPollLog([$0]) })
    }
}
private func persistCodexTokens(_ replacement: [String: Any], expectedAccess: String, expectedRefresh: String,
                                io: CodexCredentialIO) -> String? {
    guard ["guarded", "legacy"].contains(io.policy()) else { return "credential policy" }
    guard let bytes = FileManager.default.contents(atPath: io.authPath),
          var root = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
          var tokens = root["tokens"] as? [String: Any],
          tokens["access_token"] as? String == expectedAccess,
          tokens["refresh_token"] as? String == expectedRefresh else { return "superseded" }
    for key in ["access_token", "refresh_token", "id_token"] {
        if let value = replacement[key] as? String { tokens[key] = value }
    }
    root["tokens"] = tokens; root["last_refresh"] = ISO8601DateFormatter().string(from: io.now())
    guard let output = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return "credential encoding" }
    var rejected: String?
    let saved = c4AtomicWrite(output, path: io.authPath) {
        guard ["guarded", "legacy"].contains(io.policy()) else { rejected = "credential policy"; return false }
        guard let latest = FileManager.default.contents(atPath: io.authPath),
              let object = (try? JSONSerialization.jsonObject(with: latest)) as? [String: Any],
              let pair = object["tokens"] as? [String: Any],
              pair["access_token"] as? String == expectedAccess, pair["refresh_token"] as? String == expectedRefresh,
              latest == bytes else { rejected = "superseded"; return false }
        return true
    }
    if saved {
        // legacy is the guarded opt-in alias in the shared O1 vocabulary.
        io.emit(["ev": "token_refresh", "ts": io.now().timeIntervalSince1970,
                 "product": "codex", "credentialWrite": 1, "policy": "guarded"])
    }
    return saved ? nil : (rejected ?? "credential write failed")
}
func codexAccessToken(io supplied: CodexCredentialIO? = nil) -> (credential: (token: String, account: String)?, failure: LimitData?) {
    let io = supplied ?? .live
    guard let data = FileManager.default.contents(atPath: io.authPath), data.count <= 8 * 1024 * 1024,
          let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let tokens = root["tokens"] as? [String: Any], let acc = tokens["account_id"] as? String,
          let at = tokens["access_token"] as? String else { return (nil, LimitData(error: "no CLI sign-in", auth: .loggedOut)) }
    let identity = acc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    func owned(_ result: LimitData) -> LimitData { var value = result; value.localAccountId = identity; return value }
    if let exp = jwtExp(at), exp > io.now().timeIntervalSince1970 { return ((at, acc), nil) }
    guard ["guarded", "legacy"].contains(io.policy()) else {
        var result = LimitData(error: "cli_refresh_pending", auth: .expired)
        result.expiredReason = "cli_refresh_pending"; result.failureKind = "auth"; return (nil, owned(result))
    }
    guard let rt = tokens["refresh_token"] as? String, !rt.isEmpty else {
        var result = LimitData(error: "no refresh token", auth: .expired); result.expiredReason = "signin_required"; return (nil, owned(result))
    }
    let body = try? JSONSerialization.data(withJSONObject: ["client_id": CODEX_CLIENT_ID, "grant_type": "refresh_token", "refresh_token": rt])
    let response = io.http("https://auth.openai.com/oauth/token", "POST",
        ["Content-Type": "application/json", "Accept": "application/json", "User-Agent": "codex_cli_rs/0.20.0 (Mac OS 26.0.0; arm64) Apple_Terminal"], body, 15, true)
    guard response.status == 200, let bytes = response.data,
          let replacement = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
          let newAccess = replacement["access_token"] as? String, !newAccess.isEmpty else {
        return (nil, owned(quotaFailureData(response, tokenEndpoint: true, now: io.now().timeIntervalSince1970)))
    }
    if let failure = persistCodexTokens(replacement, expectedAccess: at, expectedRefresh: rt, io: io) {
        var result = LimitData(error: failure); result.failureKind = "credentials"; return (nil, owned(result))
    }
    return ((newAccess, acc), nil)
}

func codexUsageLive(io supplied: CodexCredentialIO? = nil) -> LimitData {
    let io = supplied ?? .live
    let token = codexAccessToken(io: io)
    guard let (at, acc) = token.credential else { return token.failure ?? LimitData(error: "credential unavailable") }
    let identity = acc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let response = io.http("https://chatgpt.com/backend-api/wham/usage", "GET",
        ["Authorization": "Bearer \(at)", "chatgpt-account-id": acc,
         "User-Agent": "codex_cli_rs/0.20.0 (Mac OS 26.0.0; arm64) Apple_Terminal", "originator": "codex_cli_rs", "Accept": "application/json"], nil, 15, true)
    guard response.status == 200, let bytes = response.data,
          let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
          let limits = object["rate_limit"] as? [String: Any] else {
        var failure = quotaFailureData(response, now: io.now().timeIntervalSince1970)
        failure.localAccountId = identity; return failure
    }
    var result = LimitData(); result.httpStatus = response.status; result.localAccountId = identity
    if let value = limits["primary_window"] as? [String: Any] { codexApplyWindow(value, &result, positionalWeekly: false) }
    if let value = limits["secondary_window"] as? [String: Any] { codexApplyWindow(value, &result, positionalWeekly: true) }
    result.plan = object["plan_type"] as? String
    result.resetCredits = (object["rate_limit_reset_credits"] as? [String: Any])?["available_count"] as? Int
    guard result.session != nil || result.weekly != nil else { result.error = "invalid usage response"; result.failureKind = "invalid_response"; return result }
    result.asOf = io.now(); result.apiFresh = true; result.localAccountId = acc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return result
}

func loadCodexCache() -> LimitData? {
    guard let cm = loadQuotaCache()?["codex"] as? [String: Any] else { return nil }
    return dict2ld(cm)
}

/// Codex limits. `live` (panel-open / manual refresh) hits the ChatGPT backend;
/// otherwise uses the freshest of the local rollout files and the last cached reading.
func fetchCodex(live: Bool) -> LimitData {
    guard productEnabled("codex") else { return LimitData(present: false) }
    if live {
        let identity = readLocalAccountIds(products: ["codex"])["codex"]
        let result = codexUsageLive()
        if result.apiFresh { return result }
        guard let identity = identity, result.localAccountId == identity,
              readLocalAccountIds(products: ["codex"])["codex"] == identity else { return result }
        return quotaFallback(result, previous: c4StoredReading(c4ProductionStore.state(identity)))
    }
    var best = codexFromRollout()
    if let cached = loadCodexCache() { best = quotaSelectSnapshot(best, previous: cached) }
    if let at = best.asOf, Date().timeIntervalSince(at) > 2 * 3600 { best.stale = true }
    return best
}

// MARK: - Cache

func loadQuotaCache(path: String = CACHE_PATH) -> [String: Any]? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func ld2dict(_ d: LimitData) -> [String: Any] {
    var m = [String: Any]()
    if let v = d.session { m["session"] = v }
    if d.sessionReportedWithoutUsage { m["sessionReported"] = true }
    if let v = d.weekly { m["weekly"] = v }
    if let v = d.sessionReset { m["sReset"] = v.timeIntervalSince1970 }
    if let v = d.weeklyReset { m["wReset"] = v.timeIntervalSince1970 }
    if let v = d.plan { m["plan"] = v }
    if let v = d.resetCredits { m["resetCredits"] = v }
    if let s = d.scoped {
        var sm: [String: Any] = ["name": s.name, "percent": s.percent]
        if let r = s.reset { sm["reset"] = r.timeIntervalSince1970 }
        if let sev = s.severity { sm["severity"] = sev }
        m["scoped"] = sm
    }
    if let v = d.asOf { m["asOf"] = v.timeIntervalSince1970 }
    return m
}

func dict2ld(_ m: [String: Any]) -> LimitData {
    var d = LimitData()
    d.session = m["session"] as? Double
    d.sessionReportedWithoutUsage = m["sessionReported"] as? Bool ?? false
    d.weekly = m["weekly"] as? Double
    if let v = m["sReset"] as? Double { d.sessionReset = Date(timeIntervalSince1970: v) }
    if let v = m["wReset"] as? Double { d.weeklyReset = Date(timeIntervalSince1970: v) }
    d.plan = m["plan"] as? String
    d.resetCredits = m["resetCredits"] as? Int
    if let sm = m["scoped"] as? [String: Any],
       let name = sm["name"] as? String, let p = sm["percent"] as? Double {
        d.scoped = ScopedLimit(name: name, percent: p,
                               reset: (sm["reset"] as? Double).map { Date(timeIntervalSince1970: $0) },
                               severity: sm["severity"] as? String)
    }
    if let v = m["asOf"] as? Double { d.asOf = Date(timeIntervalSince1970: v) }
    d.fromCache = true
    return d
}

func applyCache(_ claude: inout LimitData, _ codex: inout LimitData, path: String = CACHE_PATH) {
    var cache = loadQuotaCache(path: path) ?? [:]
    if claude.present, !claude.apiFresh, let cm = cache["claude"] as? [String: Any] {
        claude = quotaSelectSnapshot(claude, previous: dict2ld(cm))
    }
    if codex.present, !codex.apiFresh, let cm = cache["codex"] as? [String: Any] {
        codex = quotaSelectSnapshot(codex, previous: dict2ld(cm))
    }
    if claude.present, claude.apiFresh { cache["claude"] = ld2dict(claude) }
    if codex.present, codex.apiFresh { cache["codex"] = ld2dict(codex) }
    if let outD = try? JSONSerialization.data(withJSONObject: cache) {
        try? outD.write(to: URL(fileURLWithPath: path))
    }
}

/// Callers serialize quota completions before updating the shared file.
func cacheQuotaCompletion(_ product: String, response: LimitData, previous: LimitData,
                          previousId: String?, readingId: String?, path: String = CACHE_PATH) -> (data: LimitData, id: String?) {
    if product == "codex" {
        return c4CacheQuotaCompletion(product: product, response: response, previous: previous,
            previousId: previousId, readingId: readingId, path: path)
    }
    var cache = loadQuotaCache(path: path) ?? [:]
    let selected = readerQuotaCompletion(response, previous: previous, previousId: previousId, readingId: readingId,
        cached: (cache[product] as? [String: Any]).map(dict2ld))
    if selected.data.apiFresh {
        var entry = ld2dict(selected.data); entry["accountId"] = selected.id; cache[product] = entry
        if let data = try? JSONSerialization.data(withJSONObject: cache) { _ = c4AtomicWrite(data, path: path) }
    }
    return selected
}

// MARK: - Advanced mode: data layer (history samples, local usage logs, pace, money)
//
// The API only ever answers "how much of each window is used RIGHT NOW". Everything the
// Advanced view adds — pace against a linear plan, when a window runs out, per-day and
// per-model consumption, what the same tokens would cost on the API — comes from two local
// sources this layer maintains:
//   1. `UsageHistory`  — one utilization sample per product per poll, appended to a JSONL
//      file and kept for 35 days. Feeds the "recent pace" figure and, later, real curves.
//   2. `UsageLogs`     — an incremental index over the CLIs' own transcripts: Claude Code's
//      `~/.claude/projects/*/*.jsonl` and Codex's `~/.codex/sessions/**/rollout-*.jsonl`,
//      which carry every turn's token counts and model. Files are append-only, so each
//      rescan reads only the bytes added since the last mark.

let HISTORY_PATH = DATA_DIR + "/history.jsonl"
let USAGE_INDEX_PATH = DATA_DIR + "/usage-index.json"
let HISTORY_KEEP_DAYS: Double = 35

func advancedEnabled() -> Bool { UserDefaults.standard.bool(forKey: "advanced") }

/// Local-calendar day key ("2026-09-24") — the day boundaries the user actually lives in.
let dayKeyFormatter: DateFormatter = {
    let f = DateFormatter(); f.calendar = Calendar.current; f.timeZone = TimeZone.current
    f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
}()
func dayKey(_ d: Date) -> String { dayKeyFormatter.string(from: d) }

struct UsageSample: Sendable {
    let t: Double                 // epoch seconds
    let product: String           // "claude" | "codex"
    let session: Double?, weekly: Double?, scoped: Double?
    let scopedName: String?
    let sessionReset: Double?, weeklyReset: Double?
    var acct: String = "l:legacy"
}

// `all` and file access are confined to q; the queue and path never change.
final class UsageHistory: @unchecked Sendable {
    static let shared = UsageHistory(path: HISTORY_PATH)
    private let q = DispatchQueue(label: "ccl.history")
    private let path: String
    private var all: [UsageSample] = []

    init(path: String) { self.path = path }

    func load(now: Date = Date()) {
        q.sync {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
            let cutoff = now.timeIntervalSince1970 - HISTORY_KEEP_DAYS * 86400
            var out: [UsageSample] = []
            for line in data.split(separator: 0x0A) {
                guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let t = o["t"] as? Double, t.isFinite, t >= cutoff, let p = o["p"] as? String else { continue }
                let acct = o["a"] as? String ?? "l:legacy"
                out.append(UsageSample(t: t, product: p, session: o["s"] as? Double, weekly: o["w"] as? Double,
                                       scoped: o["m"] as? Double, scopedName: o["mn"] as? String,
                                       sessionReset: o["sr"] as? Double, weeklyReset: o["wr"] as? Double, acct: acct))
            }
            all = out.sorted { $0.t < $1.t }
            try? all.map { UsageHistory.line($0) }.joined().write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    private static func line(_ s: UsageSample) -> String {
        var o: [String: Any] = ["t": s.t, "p": s.product, "a": s.acct]
        if let v = s.session { o["s"] = v }; if let v = s.weekly { o["w"] = v }
        if let v = s.scoped { o["m"] = v }; if let v = s.scopedName { o["mn"] = v }
        if let v = s.sessionReset { o["sr"] = v }; if let v = s.weeklyReset { o["wr"] = v }
        guard let d = try? JSONSerialization.data(withJSONObject: o), let str = String(data: d, encoding: .utf8) else { return "" }
        return str + "\n"
    }

    // Runs only on q, so a repeat cannot append another file line.
    private func append(_ s: UsageSample) {
        guard !all.contains(where: { $0.acct == s.acct && $0.t == s.t && (s.acct != "l:legacy" || $0.product == s.product) }) else { return }
        let text = UsageHistory.line(s)
        guard !text.isEmpty, let data = text.data(using: .utf8) else { return }
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if let file = FileHandle(forWritingAtPath: path) {
                defer { file.closeFile() }
                file.seekToEndOfFile(); file.write(data)
            } else { try data.write(to: URL(fileURLWithPath: path)) }
            all.append(s)
            all.sort { $0.t < $1.t }
        } catch { return }
    }

    /// Local polling keeps its own product gate; imported readings do not share it.
    func record(_ d: LimitData, product: String, acct: String, now: Date = Date()) {
        guard productEnabled(product), d.present, d.error == nil, d.auth == .ok, !d.fromCache,
              d.session != nil || d.weekly != nil || d.scoped != nil,
              !d.pollFailed, let at = d.asOf, at.timeIntervalSince1970.isFinite, at <= now else { return }
        let s = UsageSample(t: at.timeIntervalSince1970, product: product, session: d.session, weekly: d.weekly,
                            scoped: d.scoped?.percent, scopedName: d.scoped?.name,
                            sessionReset: d.sessionReset?.timeIntervalSince1970, weeklyReset: d.weeklyReset?.timeIntervalSince1970, acct: acct)
        q.async {
            guard productEnabled(product) else { return }
            self.append(s)
        }
    }

    func recordRemote(product: String, label: String, _ s: UsageSample) {
        guard s.product == product, s.t.isFinite, label.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil else { return }
        var sample = s; sample.acct = label
        q.async { [sample] in self.append(sample) }
    }

    /// Docs screenshots only: in-memory samples, nothing written.
    func useForPreview(_ s: [UsageSample]) { q.sync { all = s } }

    func samples(_ product: String, acct: String, since: Date) -> [UsageSample] {
        let cutoff = since.timeIntervalSince1970
        return q.sync { all.filter { $0.product == product && $0.acct == acct && $0.t >= cutoff } }
    }

    func recentRate(_ product: String, acct: String, metric: (UsageSample) -> Double?, minutes: Double, now: Date) -> Double? {
        let pts = samples(product, acct: acct, since: now.addingTimeInterval(-minutes * 60))
            .filter { $0.t <= now.timeIntervalSince1970 }.compactMap { s in metric(s).map { (s.t, $0) } }
        guard let first = pts.first, let last = pts.last, last.0 - first.0 >= 600 else { return nil }
        let dv = last.1 - first.1
        guard dv >= 0 else { return nil }
        return dv / ((last.0 - first.0) / 3600)
    }
}

// ---- Local usage logs → per-day, per-model token counts ----------------------------------

/// Ignore an overflowing contribution, including when combining a previously cached total.
private func usageSum(_ a: Int, _ b: Int) -> Int {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return min(overflow ? a : sum, 1_000_000_000_000_000)
}

struct DayModelUsage: Codable {
    var input = 0, output = 0, cacheRead = 0, cacheWrite5m = 0, cacheWrite1h = 0, turns = 0
    mutating func add(_ o: DayModelUsage) {
        input = usageSum(input, o.input); output = usageSum(output, o.output); cacheRead = usageSum(cacheRead, o.cacheRead)
        cacheWrite5m = usageSum(cacheWrite5m, o.cacheWrite5m); cacheWrite1h = usageSum(cacheWrite1h, o.cacheWrite1h); turns = usageSum(turns, o.turns)
    }
    var totalTokens: Int { [input, output, cacheRead, cacheWrite5m, cacheWrite1h].reduce(0, usageSum) }
}

struct FileMark: Codable { var size: Int; var lastId: String?; var model: String? }

struct UsageIndex: Codable {
    var accountByDay: [String: [String: String]]? = nil
    var activity: [String: [Double]]? = nil  // optional for compatibility with existing indexes
    var files: [String: FileMark] = [:]
    /// product → day → model → usage
    var days: [String: [String: [String: DayModelUsage]]] = [:]
    /// day → hashes of Claude message ids already counted. A transcript repeats a message
    /// (same id, same usage) far from its first copy after a resume or compaction, so the
    /// check has to reach across the whole day, not just the previous line.
    var seen: [String: [UInt64]] = [:]
    mutating func add(_ product: String, _ day: String, _ model: String, _ u: DayModelUsage) {
        var cur = days[product, default: [:]][day, default: [:]][model, default: DayModelUsage()]
        cur.add(u)
        days[product, default: [:]][day, default: [:]][model] = cur
    }
}

final class UsageLogs {
    static let shared = UsageLogs()
    private let lock = NSLock()
    private var index = UsageIndex()
    private var scanning = false
    private(set) var lastScan: Date?

    func snapshot() -> UsageIndex { lock.lock(); defer { lock.unlock() }; return index }
    /// Docs screenshots only: an in-memory index that never touches the file on disk.
    func useForPreview(_ ix: UsageIndex) { lock.lock(); index = ix; lock.unlock() }

    func load() {
        if let d = try? Data(contentsOf: URL(fileURLWithPath: USAGE_INDEX_PATH)),
           let ix = try? JSONDecoder().decode(UsageIndex.self, from: d) {
            lock.lock(); index = ix; lock.unlock()
        }
    }

    /// Same as `scanAsync`, on the calling thread — for command-line hooks with no run loop.
    @discardableResult
    func scanSync(persist: Bool = true) -> Bool {
        lock.lock(); var ix = index; lock.unlock()
        let changed = UsageLogs.scan(&ix)
        lock.lock(); index = ix; lastScan = Date(); lock.unlock()
        if persist && changed, let d = try? JSONEncoder().encode(ix) { try? d.write(to: URL(fileURLWithPath: USAGE_INDEX_PATH)) }
        return changed
    }

    /// Completion always runs on main; an already-running scan reports no new change.
    func scanAsync(done: ((Bool) -> Void)? = nil) {
        lock.lock()
        if scanning { lock.unlock(); DispatchQueue.main.async { done?(false) }; return }
        scanning = true
        var ix = index
        lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            let changed = UsageLogs.scan(&ix)
            // Forget days beyond the retention window so the index can't grow forever.
            let cutoff = dayKey(Date().addingTimeInterval(-45 * 86400))
            for p in ix.days.keys { ix.days[p] = ix.days[p]?.filter { $0.key >= cutoff } }
            ix.seen = ix.seen.filter { $0.key >= cutoff }
            self.lock.lock(); self.index = ix; self.scanning = false; self.lastScan = Date(); self.lock.unlock()
            if changed, let d = try? JSONEncoder().encode(ix) { try? d.write(to: URL(fileURLWithPath: USAGE_INDEX_PATH)) }
            DispatchQueue.main.async { done?(changed) }
        }
    }

    static func scan(_ ix: inout UsageIndex, home: String = HOME,
                     isEnabled: (String) -> Bool = { productEnabled($0) }) -> Bool {
        var changed = false
        let originalCodexDays = Set(ix.days["codex"]?.keys.map { $0 } ?? [])
        let identities = isEnabled("codex") ? readLocalAccountIds(products: ["codex"], paths: ["codex": home + "/.codex/auth.json"]) : [:]
        var seen: [String: Set<UInt64>] = ix.seen.mapValues { Set($0) }
        defer { ix.seen = seen.mapValues { Array($0) } }
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-45 * 86400)
        func recent(_ path: String) -> Bool {
            ((try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date).map { $0 >= cutoff } ?? false
        }
        // Claude Code: ~/.claude/projects/<project>/<session>.jsonl — PLUS the subagent
        // transcripts under <project>/<session>/subagents/agent-*.jsonl. Subagents are where
        // a different model often runs (an Opus reviewer under a Fable session), and they
        // burn the same quota; skipping them hid a whole model from the per-model bars.
        let cRoot = home + "/.claude/projects"
        if isEnabled("claude"), let e = fm.enumerator(atPath: cRoot) {
            while let rel = e.nextObject() as? String {
                guard isEnabled("claude") else { break }
                guard rel.hasSuffix(".jsonl") else { continue }
                let path = cRoot + "/" + rel
                if recent(path), scanFile(path, product: "claude", &ix, &seen) { changed = true }
            }
        }
        // Codex: ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl
        let xRoot = home + "/.codex/sessions"
        if isEnabled("codex"), let e = fm.enumerator(atPath: xRoot) {
            while let rel = e.nextObject() as? String {
                guard isEnabled("codex") else { break }
                guard rel.hasSuffix(".jsonl"), rel.contains("rollout-") else { continue }
                let path = xRoot + "/" + rel
                if recent(path), scanFile(path, product: "codex", &ix, &seen) { changed = true }
            }
        }
        for day in ix.days["codex"]?.keys.map({ $0 }) ?? [] where ix.accountByDay?["codex"]?[day] == nil {
            var attribution = ix.accountByDay ?? [:]
            attribution["codex", default: [:]][day] = originalCodexDays.contains(day) ? "" : identities["codex"] ?? ""
            ix.accountByDay = attribution; changed = true
        }
        return changed
    }

    /// Read whatever was appended since the last mark; parse only the lines that matter.
    /// Files are tens of MB, so the hot path is a C `memmem` for the needle, then a parse
    /// of just the enclosing line — not a per-line split and search.
    private static func scanFile(_ path: String, product: String, _ ix: inout UsageIndex, _ seen: inout [String: Set<UInt64>]) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int else { return false }
        var mark = ix.files[path] ?? FileMark(size: 0)
        if size < mark.size { mark = FileMark(size: 0) }               // truncated/rewritten → start over
        guard size > mark.size, let fh = FileHandle(forReadingAtPath: path) else { return false }
        fh.seek(toFileOffset: UInt64(mark.size))
        let data = fh.readDataToEndOfFile(); fh.closeFile()
        // Only consume complete lines — the CLI may be mid-write on the last one.
        var end = data.count
        if data.last != 0x0A { end = data.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0 }
        guard end > 0 else { return false }
        let bytes = [UInt8](data.prefix(end))
        var lastId = mark.lastId, model = mark.model
        let needles: [(String, Bool)] = product == "claude" ? [("\"usage\"", false)] : [("\"token_count\"", false), ("\"turn_context\"", true)]
        // Collect every needle hit as (offset, isContext), then walk them in file order so a
        // Codex turn_context (which names the model) is applied before the token_count it precedes.
        var hits: [(Int, Bool)] = []
        bytes.withUnsafeBufferPointer { buf in
            for (needle, isCtx) in needles {
                let n = Array(needle.utf8)
                var pos = 0
                while pos < buf.count, let found = memmem(buf.baseAddress! + pos, buf.count - pos, n, n.count) {
                    let off = UnsafeRawPointer(found) - UnsafeRawPointer(buf.baseAddress!)
                    hits.append((off, isCtx)); pos = off + n.count
                }
            }
        }
        hits.sort { $0.0 < $1.0 }
        var lineEndSeen = -1                                             // skip a second hit inside the same line
        for (off, isCtx) in hits {
            if off < lineEndSeen { continue }
            var ls = off; while ls > 0 && bytes[ls - 1] != 0x0A { ls -= 1 }
            var le = off; while le < bytes.count && bytes[le] != 0x0A { le += 1 }
            lineEndSeen = le
            let line = Data(bytes[ls..<le])
            guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            if isCtx {
                if let m = (o["payload"] as? [String: Any])?["model"] as? String { model = m }
                continue
            }
            guard let ts = o["timestamp"] as? String, let when = parseISOmillisZ(ts) ?? parseISOmicroOffset(ts) else { continue }
            var u = DayModelUsage(); var m = model ?? "?"
            if product == "claude" {
                guard o["type"] as? String == "assistant", let msg = o["message"] as? [String: Any],
                      let usage = msg["usage"] as? [String: Any] else { continue }
                // A message with several content blocks is written as several lines that
                // repeat the same id and the same usage — count each message once.
                let id = msg["id"] as? String
                if id != nil, id == lastId { continue }
                lastId = id
                if let id = id {
                    let day = dayKey(when), h = fnv64(id)
                    if seen[day, default: []].contains(h) { continue }
                    seen[day, default: []].insert(h)
                }
                m = msg["model"] as? String ?? "?"
                if m == "<synthetic>" { continue }
                u.input = usage["input_tokens"] as? Int ?? 0; u.output = usage["output_tokens"] as? Int ?? 0
                u.cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
                if let cc = usage["cache_creation"] as? [String: Any] {
                    u.cacheWrite5m = cc["ephemeral_5m_input_tokens"] as? Int ?? 0
                    u.cacheWrite1h = cc["ephemeral_1h_input_tokens"] as? Int ?? 0
                } else { u.cacheWrite5m = usage["cache_creation_input_tokens"] as? Int ?? 0 }
            } else {
                guard let p = o["payload"] as? [String: Any], p["type"] as? String == "token_count",
                      let lu = (p["info"] as? [String: Any])?["last_token_usage"] as? [String: Any] else { continue }
                // OpenAI's input_tokens INCLUDES the cached part — split it out for pricing.
                let inp = lu["input_tokens"] as? Int ?? 0, cached = lu["cached_input_tokens"] as? Int ?? 0
                u.input = max(0, inp - cached); u.cacheRead = cached
                u.cacheWrite5m = lu["cache_write_input_tokens"] as? Int ?? 0
                u.output = lu["output_tokens"] as? Int ?? 0        // reasoning tokens are included in output_tokens
            }
            u.turns = 1
            ix.add(product, dayKey(when), m, u)
            let timestamp = when.timeIntervalSince1970, now = Date().timeIntervalSince1970
            if u.totalTokens > 0, timestamp >= now - 900, timestamp <= now {
                var recent = Set((ix.activity?[product] ?? []).filter { $0 >= now - 900 && $0 <= now })
                recent.insert(timestamp)
                if ix.activity == nil { ix.activity = [:] }
                ix.activity?[product] = Array(recent.sorted().suffix(128))
            }
        }
        ix.files[path] = FileMark(size: mark.size + end, lastId: lastId, model: model)
        return true
    }
}

// ---- Prices & money -----------------------------------------------------------------------

/// USD per 1M tokens. Cache writes use the 5-minute Anthropic or 30-minute OpenAI rate.
/// Anthropic's 1-hour writes are billed at 2× input in `apiCost`.
struct ModelPrice { let input, output, cacheRead, cacheWrite: Double }

/// Match prefixes first, most specific first. Unlisted GPT versions of Astra and Sol
/// use the newest listed version of their family. Other unmatched models stay unpriced.
let MODEL_PRICES: [(prefix: String, price: ModelPrice)] = [
    ("claude-fable-5-1", ModelPrice(input: 10, output: 50, cacheRead: 0.25, cacheWrite: 12.5)),
    ("claude-fable",     ModelPrice(input: 10, output: 50, cacheRead: 1.0,  cacheWrite: 12.5)),
    ("claude-opus",      ModelPrice(input: 5,  output: 25, cacheRead: 0.5,  cacheWrite: 6.25)),
    ("claude-sonnet",    ModelPrice(input: 2,  output: 10, cacheRead: 0.2,  cacheWrite: 2.5)),
    ("claude-haiku",     ModelPrice(input: 1,  output: 5,  cacheRead: 0.1,  cacheWrite: 1.25)),
    // https://developers.openai.com/api/docs/models/gpt-6.3-astra
    ("gpt-6.3-astra",    ModelPrice(input: 8,  output: 40, cacheRead: 0.40, cacheWrite: 10)),
    // https://developers.openai.com/api/docs/models/gpt-6.2-astra
    ("gpt-6.2-astra",    ModelPrice(input: 8,  output: 40, cacheRead: 0.40, cacheWrite: 10)),
    ("gpt-6-astra",      ModelPrice(input: 10, output: 50, cacheRead: 1.0,  cacheWrite: 12.5)),
    // https://developers.openai.com/api/docs/models/gpt-6.2-sol
    ("gpt-6.2-sol",      ModelPrice(input: 2,  output: 10, cacheRead: 0.10, cacheWrite: 2.50)),
    // https://developers.openai.com/api/docs/models/gpt-6.1-sol
    ("gpt-6.1-sol",      ModelPrice(input: 2,  output: 10, cacheRead: 0.10, cacheWrite: 2.50)),
    ("gpt-6-sol",        ModelPrice(input: 4,  output: 20, cacheRead: 0.4,  cacheWrite: 5.0)),
    ("gpt-6-luna",       ModelPrice(input: 1,  output: 5,  cacheRead: 0.1,  cacheWrite: 1.25)),
    ("gpt-5.6",          ModelPrice(input: 4,  output: 20, cacheRead: 0.4,  cacheWrite: 5.0)),
    ("gpt-reserve",      ModelPrice(input: 4,  output: 20, cacheRead: 0.4,  cacheWrite: 5.0)),
    ("codex-auto-review", ModelPrice(input: 4, output: 20, cacheRead: 0.4,  cacheWrite: 5.0)),
]

/// gpt-<numeric version>-<family> with an optional hyphenated suffix.
private func codexFamilyVersion(_ id: String) -> (family: Substring, version: [Int])? {
    let fields = id.split(separator: "-", maxSplits: 3, omittingEmptySubsequences: false)
    guard fields.count >= 3, fields[0] == "gpt", fields[2] == "astra" || fields[2] == "sol" else { return nil }
    var version: [Int] = []
    for part in fields[1].split(separator: ".", omittingEmptySubsequences: false) {
        guard part.first?.isNumber == true, let number = Int(part) else { return nil }
        version.append(number)
    }
    return (fields[2], version)
}

func modelPrice(_ model: String, table: [(prefix: String, price: ModelPrice)] = MODEL_PRICES) -> ModelPrice? {
    for entry in table where model.hasPrefix(entry.prefix) {
        // Only Astra and Sol require a family boundary before a suffix.
        if model == entry.prefix || codexFamilyVersion(entry.prefix) == nil || model.hasPrefix(entry.prefix + "-") {
            return entry.price
        }
    }
    guard let family = codexFamilyVersion(model)?.family else { return nil }
    var newest: [Int] = []
    var price: ModelPrice?
    for entry in table {
        guard let candidate = codexFamilyVersion(entry.prefix), candidate.family == family,
              newest.lexicographicallyPrecedes(candidate.version) else { continue }
        newest = candidate.version
        price = entry.price
    }
    return price
}
func apiCost(_ model: String, _ u: DayModelUsage) -> Double? {
    guard let p = modelPrice(model) else { return nil }
    return (Double(u.input) * p.input + Double(u.output) * p.output + Double(u.cacheRead) * p.cacheRead
            + Double(u.cacheWrite5m) * p.cacheWrite + Double(u.cacheWrite1h) * p.input * 2) / 1e6
}

/// Short human name for a model id ("claude-fable-5-1" → "Fable 5.1", "gpt-6-astra" → "Astra 6").
func modelDisplayName(_ id: String) -> String {
    var s = id
    for pre in ["claude-", "gpt-"] where s.hasPrefix(pre) { s = String(s.dropFirst(pre.count)) }
    var parts = s.split(separator: "-").map(String.init)
    if parts.first == "codex" { return parts.dropFirst().joined(separator: "-") }
    // move a leading version ("6", "5.6") behind the family name: "6-astra" → "Astra 6"
    if let first = parts.first, first.first?.isNumber == true, parts.count >= 2 {
        let ver = parts.removeFirst()
        let name = parts.removeFirst()
        return name.capitalized + " " + ([ver] + parts).joined(separator: ".")
    }
    let name = parts.removeFirst()
    return parts.isEmpty ? name.capitalized : name.capitalized + " " + parts.joined(separator: ".")
}

/// Monthly subscription price in USD — the user's own setting first, else an inference
/// from what the backends tell us about the plan. Codex plan names aren't public pricing,
/// so that side is an estimate until the user sets it (`flag` says which).
func subscriptionUSD(_ product: String, plan: String?) -> (usd: Double, estimated: Bool) {
    subscriptionUSD(product, plan: plan, tier: nil, isLocal: true)
}

func subscriptionUSD(_ product: String, plan: String?, tier: String?, isLocal: Bool) -> (usd: Double, estimated: Bool) {
    let d = UserDefaults.standard
    let key = product == "claude" ? "subClaude" : "subCodex"
    if isLocal, d.object(forKey: key) != nil { return (d.double(forKey: key), false) }
    if product == "claude" {
        let tier = (isLocal ? d.string(forKey: "claudeTier") : tier) ?? ""
        if tier.contains("max_20x") || (!isLocal && plan?.contains("max_20x") == true) { return (200, false) }
        if tier.contains("max_5x") || (!isLocal && plan?.contains("max_5x") == true) { return (100, false) }
        if tier.contains("pro") || plan == "pro" { return (20, false) }
        return (200, true)
    }
    switch plan ?? "" {
    case "free": return (0, false)
    case "go": return (8, false)
    case "plus": return (20, false)
    case "pro": return (200, true)
    default: return (100, true)      // "prolite" and anything else: Pro 5x-shaped guess
    }
}

struct DayUsage { let day: String; let byModel: [(model: String, tokens: Int, usd: Double)]; let usd: Double; let tokens: Int; let turns: Int }

/// Per-day rollup for the last `days` calendar days (oldest first), with per-model splits
/// sorted by cost so the biggest consumer sits at the bottom of a stacked bar.
func dailyUsage(_ product: String, days: Int, index: UsageIndex, now: Date = Date()) -> [DayUsage] {
    let calendar = remoteRenderCalendar()
    let today = calendar.startOfDay(for: now)
    return (0..<days).reversed().map { back -> DayUsage in
        let d = calendar.date(byAdding: .day, value: -back, to: today)!
        let key = dayKey(d)
        let models = index.days[product]?[key] ?? [:]
        var rows: [(String, Int, Double)] = []
        var usd = 0.0, tokens = 0, turns = 0
        for (m, u) in models where m != "?" {
            let c = apiCost(m, u) ?? 0
            rows.append((m, u.totalTokens, c)); usd += c; tokens = usageSum(tokens, u.totalTokens); turns = usageSum(turns, u.turns)
        }
        rows.sort { $0.2 > $1.2 }
        return DayUsage(day: key, byModel: rows.map { (model: $0.0, tokens: $0.1, usd: $0.2) }, usd: usd, tokens: tokens, turns: turns)
    }
}

struct MoneySummary {
    let days: Int, activeDays: Int
    let usdApi: Double, perCalendarDay: Double, perActiveDay: Double
    let subMonthly: Double, subEstimated: Bool
    var hasSubscriptionPrice: Bool = true
    var subPerDay: Double { subMonthly / 30 }
    var subPerWeek: Double { subMonthly * 12 / 52 }
    var ratio: Double { subMonthly > 0 ? usdApi / (subMonthly * Double(days) / 30) : 0 }
}
func moneySummary(_ product: String, plan: String?, index: UsageIndex, days: Int = 35) -> MoneySummary {
    let rows = dailyUsage(product, days: days, index: index, now: remoteRenderNow())
    let active = rows.filter { $0.turns > 0 }
    let total = rows.reduce(0) { $0 + $1.usd }
    let sub = subscriptionUSD(product, plan: plan)
    return MoneySummary(days: days, activeDays: active.count, usdApi: total,
                        perCalendarDay: total / Double(days), perActiveDay: active.isEmpty ? 0 : total / Double(active.count),
                        subMonthly: sub.usd, subEstimated: sub.estimated)
}

// ---- Text formatting for the Advanced screen ----------------------------------------------

/// "13,4" in Russian, "13.4" in English — one decimal, no trailing zero for whole numbers.
func fmtNum(_ v: Double, decimals: Int = 1) -> String {
    let rounded = (v * pow(10, Double(decimals))).rounded() / pow(10, Double(decimals))
    var str = rounded == rounded.rounded() && decimals <= 1 ? String(format: "%.0f", rounded) : String(format: "%.\(decimals)f", rounded)
    if appLang() == "ru" { str = str.replacingOccurrences(of: ".", with: ",") }
    return str
}
func fmtPct(_ v: Double, decimals: Int = 1) -> String { fmtNum(v, decimals: decimals) + "%" }
func fmtSignedPts(_ v: Double) -> String { (v >= 0 ? "+" : "−") + fmtNum(abs(v)) + tr(" п.", " pts") }
func fmtUSD(_ v: Double) -> String {
    if v >= 100 { return "$" + String(format: "%.0f", v.rounded()) }
    return "$" + fmtNum(v, decimals: 2)
}

func remoteMoneyDailyParts(_ usd: Double, language: String) -> (text: String, number: String) {
    let whole: Bool = usd >= 10
    let format: String = whole ? "%.0f" : "%.2f"
    let number: String = String(format: format, usd)
    let russian: Bool = language == "ru"
    let localized: String = russian ? number.replacingOccurrences(of: ".", with: ",") : number
    return ("$" + localized, number)
}
func remoteMoneyDaily(_ usd: Double, language: String) -> String {
    remoteMoneyDailyParts(usd, language: language).text
}
func remoteMoneyValue(_ ratio: Double, language: String) -> String {
    guard ratio.isFinite else { return "—" }
    let number = String(format: ratio >= 100 ? "%.0f" : "%.1f", ratio)
    return "×" + (language == "ru" ? number.replacingOccurrences(of: ".", with: ",") : number)
}

/// "2 ч 13 мин" / "3,7 дня" / "45 мин" — the way you'd say a remaining span out loud.
func fmtSpan(_ hours: Double) -> String {
    if hours >= 24 {
        let days = (hours / 24 * 10).rounded() / 10
        if days == days.rounded() {
            let n = Int(days)
            if appLang() == "ru" { return "\(n) " + (n == 1 ? "день" : (2...4).contains(n) ? "дня" : "дней") }
            return "\(n) " + (n == 1 ? "day" : "days")
        }
        return fmtNum(days) + tr(" дня", " days")
    }
    if hours >= 1 {
        let h = Int(hours), m = Int(((hours - Double(h)) * 60).rounded())
        return m == 0 ? "\(h)" + tr(" ч", " h") : "\(h)" + tr(" ч ", " h ") + "\(m)" + tr(" мин", " min")
    }
    return "\(max(1, Int((hours * 60).rounded())))" + tr(" мин", " min")
}
/// "3 д 19 ч" — the compact form for a "time left" column.
func fmtSpanShort(_ hours: Double) -> String {
    if hours >= 24 { return "\(Int(hours / 24))" + tr(" д ", " d ") + "\(Int(hours.truncatingRemainder(dividingBy: 24)))" + tr(" ч", " h") }
    if hours >= 1 { return "\(Int(hours))" + tr(" ч ", " h ") + "\(Int(((hours - Double(Int(hours))) * 60).rounded()))" + tr(" мин", " min") }
    return "\(max(1, Int((hours * 60).rounded())))" + tr(" мин", " min")
}

/// A moment as people say it: "09:37" today, "сб 15:33" within the week, else "26 сен, 15:33".
func fmtMoment(_ d: Date) -> String {
    let cal = remoteRenderCalendar()
    let f = DateFormatter(); f.timeZone = remoteRenderTimeZone(); f.locale = Locale(identifier: appLang() == "ru" ? "ru_RU" : "en_US")
    if cal.isDate(d, inSameDayAs: remoteRenderNow()) { f.dateFormat = "HH:mm"; return f.string(from: d) }
    if let week = cal.date(byAdding: .day, value: 6, to: remoteRenderNow()), d < week {
        f.dateFormat = "EEE HH:mm"; return f.string(from: d).replacingOccurrences(of: ".", with: "")
    }
    f.dateFormat = "d MMM, HH:mm"; return f.string(from: d).replacingOccurrences(of: ".", with: "")
}

/// Burn rate in the unit that reads naturally for the window: %/hour for a 5-hour
/// window, %/day for a weekly one.
func fmtRate(_ pace: WindowPace) -> String {
    pace.windowH <= 24 ? fmtNum(pace.avgRatePerH) + tr("%/ч", "%/h")
                       : fmtNum(pace.avgRatePerH * 24) + tr("%/день", "%/day")
}

/// The verdict line: what actually happens to this window if you keep going like this.
func paceVerdict(_ p: WindowPace) -> String {
    if p.used >= 100 { return tr("Лимит исчерпан", "Limit reached") }
    if let at = p.runsOutAt {
        let before = p.reset.timeIntervalSince(at) / 3600
        return tr("Кончится в ", "Runs out at ") + fmtMoment(at) + tr(", за ", ", ") + fmtSpan(before) + tr(" до сброса", " before reset")
    }
    if let proj = p.projectedPct { return tr("Хватит до сброса (прогноз ", "Lasts to reset (projected ") + fmtPct(proj, decimals: 0) + ")" }
    return tr("Хватит до сброса", "Lasts to reset")
}

// ---- View model for the Advanced screen ---------------------------------------------------

/// Keep the model IDs of visible families until drawing. Families outside the weekly
/// top three or below 3% of this day's spend are folded into "other".
struct StackedDay {
    let day: String, weekday: Int          // weekday: 1 = Monday … 7 = Sunday
    let usd: Double, turns: Int
    let parts: [(model: String, usd: Double)]
    let isToday: Bool
}

struct AdvancedProduct {
    let product: String
    let limits: [PacedLimit]
    let resetCredits: Int?
    let days7: [StackedDay]
    let legend: [String]                   // visible families by 7-day spend, "other" last when present
    let calendar: [DayUsage]               // last 42 calendar days, oldest first
    let calendarMax: Double
}

func advancedProduct(_ d: LimitData, product: String, index: UsageIndex, acct: String? = nil) -> AdvancedProduct {
    let days = dailyUsage(product, days: 42, index: index, now: remoteRenderNow())
    let last7 = Array(days.suffix(7))
    let todayKey = dayKey(remoteRenderNow())
    // Apply both cutoffs to family totals, leaving the calendar's per-model rows intact.
    let otherName = advModelFamily("other", product: product).name
    var spend: [String: Double] = [:]
    let dailySpend = last7.map { day -> [String: Double] in
        var totals: [String: Double] = [:]
        for row in day.byModel where row.usd > 0 {
            let family = advModelFamily(row.model, product: product).name
            totals[family, default: 0] += row.usd
            if family != otherName { spend[family, default: 0] += row.usd }
        }
        return totals
    }
    let top = spend.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        .prefix(3).map { $0.key }
    // Allow for rounding when separately summed family and day costs give exactly 3%.
    let minimumShare = 0.03 - 1e-12
    var visible = Set<String>()
    var hasOther = false
    let stacked: [StackedDay] = zip(last7, dailySpend).map { dd, totals in
        var parts: [(model: String, usd: Double)] = []
        var other = 0.0
        for r in dd.byModel where r.usd != 0 {
            // Keep negative counters from damaged logs in the day's signed remainder.
            if r.usd < 0 { other += r.usd; continue }
            let family = advModelFamily(r.model, product: product).name
            if top.contains(family), dd.usd > 0, totals[family, default: 0] / dd.usd >= minimumShare {
                parts.append((r.model, r.usd))
                visible.insert(family)
            } else { other += r.usd }
        }
        if other != 0 {
            parts.append(("other", other))
            if other > 0 { hasOther = true }
        }
        let wd = remoteRenderCalendar().component(.weekday, from: dayKeyFormatter.date(from: dd.day) ?? remoteRenderNow())
        return StackedDay(day: dd.day, weekday: wd == 1 ? 7 : wd - 1, usd: dd.usd, turns: dd.turns,
                          parts: parts, isToday: dd.day == todayKey)
    }
    return AdvancedProduct(product: product, limits: pacedLimits(d, product: product, acct: acct), resetCredits: d.resetCredits,
                           days7: stacked, legend: top.filter { visible.contains($0) } + (hasOther ? ["other"] : []),
                           calendar: days, calendarMax: days.map { $0.usd }.max() ?? 0)
}

/// Calendar cell brightness 0…1 on a square-root scale, so a couple of heavy days don't
/// turn every other day black.
func calendarIntensity(_ usd: Double, max: Double) -> Double {
    guard max > 0, usd > 0 else { return 0 }
    return Swift.max(0.12, (usd / max).squareRoot())
}

// ---- Pace ---------------------------------------------------------------------------------

/// Everything the Advanced view says about one rate-limit window, derived from a single
/// reading: where a linear plan (0% at open → 100% at reset) says you should be, how far
/// off it you are, the average burn since the window opened, and — extrapolating that —
/// whether the window lasts to its reset or when it runs out.
struct WindowPace {
    let used: Double
    let start: Date, reset: Date, windowH: Double
    let elapsedH: Double, remainingH: Double
    let planPct: Double            // where the linear plan is right now
    let deltaPts: Double           // used − plan; positive = burning faster than plan
    let avgRatePerH: Double        // % per hour since the window opened
    let projectedPct: Double?      // used ÷ elapsed fraction — where you'd land at reset
    let runsOutAt: Date?           // when 100% is reached at the average rate, if before reset
    let recentRatePerH: Double?    // % per hour over the last hour of samples, when known
    var lasts: Bool { runsOutAt == nil }
    /// Severity for colour: 2 = runs out before reset, 1 = projected 85–100% ("впритык"), 0 = fine.
    var severity: Int {
        if runsOutAt != nil { return 2 }
        if let p = projectedPct, p >= 85 { return 1 }
        return 0
    }
}

func windowPace(used: Double?, reset: Date?, windowH: Double, recentRate: Double? = nil, now: Date = Date()) -> WindowPace? {
    guard let used = used, let reset = reset else { return nil }
    let start = reset.addingTimeInterval(-windowH * 3600)
    let elapsedH = max(0, min(windowH, now.timeIntervalSince(start) / 3600))
    let frac = elapsedH / windowH
    let plan = frac * 100
    // Ten minutes into a window the average is noise; hold off on projecting until then.
    let rate = elapsedH >= 10.0 / 60 ? used / elapsedH : 0
    let projected: Double? = elapsedH >= 10.0 / 60 && frac > 0 ? used / frac : nil
    var runsOut: Date? = nil
    if rate > 0 {
        let at = start.addingTimeInterval(100 / rate * 3600)
        if at < reset { runsOut = at }
    }
    if used >= 100 { runsOut = now }
    return WindowPace(used: used, start: start, reset: reset, windowH: windowH, elapsedH: elapsedH,
                      remainingH: windowH - elapsedH, planPct: plan, deltaPts: used - plan, avgRatePerH: rate,
                      projectedPct: projected, runsOutAt: runsOut, recentRatePerH: recentRate)
}

/// The windows the Advanced view lists for a product, in display order.
struct PacedLimit { let id: String; let name: String; let pace: WindowPace?; let color: Int; var used: Double? = nil }   // color: 0 session, 1 weekly, 2 scoped
func pacedLimits(_ d: LimitData, product: String, acct: String? = nil, now: Date = Date()) -> [PacedLimit] {
    let now = REMOTE_ACCOUNT_FRAME?.now ?? now
    let h: UsageHistory? = REMOTE_RENDER_ISOLATED ? nil : UsageHistory.shared
    let historyKey = acct ?? (REMOTE_RENDER_ISOLATED ? "l:preview" : localHistoryKey(product))
    let paceNow: Date? = d.source == nil ? nil : now
    var out: [PacedLimit] = []
    if limitShowsSessionRow(product: product, data: d) {
        out.append(PacedLimit(id: "session", name: tr("Сессия · 5 ч", "Session · 5 h"),
                              pace: snapshotWindowPace(used: d.session, reset: d.sessionReset, windowH: 5,
                                               asOf: d.asOf, recentRate: d.asOf.flatMap { h?.recentRate(product, acct: historyKey, metric: { $0.session }, minutes: 60, now: $0) }, now: paceNow), color: 0, used: d.session))
    }
    // Order (Alex, 2026-09-24): session → per-model week (Fable) → all-models week. The
    // per-model limit is the one that actually bites first, so it sits right under the session.
    if let s = d.scoped {
        out.append(PacedLimit(id: "scoped", name: tr("Неделя · ", "Week · ") + s.name,
                              pace: snapshotWindowPace(used: s.percent, reset: s.reset, windowH: 168,
                                               asOf: d.asOf, recentRate: d.asOf.flatMap { h?.recentRate(product, acct: historyKey, metric: { $0.scoped }, minutes: 180, now: $0) }, now: paceNow), color: 2, used: s.percent))
    }
    out.append(PacedLimit(id: "weekly", name: product == "claude" ? tr("Неделя · все модели", "Week · all models") : tr("Неделя", "Week"),
                          pace: snapshotWindowPace(used: d.weekly, reset: d.weeklyReset, windowH: 168,
                                           asOf: d.asOf, recentRate: d.asOf.flatMap { h?.recentRate(product, acct: historyKey, metric: { $0.weekly }, minutes: 180, now: $0) }, now: paceNow), color: 1, used: d.weekly))
    return out
}

// MARK: - Cross-machine sync through a GitHub gist (docs/sync-protocol.md)
//
// Each computer writes one whole-snapshot file of daily per-model token totals into a secret
// gist and reads everyone else's. Only aggregates travel; the token never leaves the Keychain
// except in the Authorization header, and is never logged.

let GITHUB_CLIENT_ID = "Ov23lipk8voUWUAr59qS"
let SYNC_KC_SERVICE = "Claude Codex Limits GitHub"
let SYNC_REMOTE_PATH = DATA_DIR + "/sync-remote.json"
let MACHINE_ID_PATH = DATA_DIR + "/machine-id"
let SYNC_KEEP_DAYS: Double = 45
let SYNC_STALE_MACHINE_DAYS: Double = 14
let SYNC_MANIFEST = "ccl-sync.json"
let SYNC_KEYCHAIN_BACKOFF: TimeInterval = 30 * 60
let SYNC_INTERVAL: TimeInterval = 600

private func syncAPIOrigin(_ url: String) -> Bool {
    guard let c = URLComponents(string: url), c.scheme == "https",
          let host = c.host, host.unicodeScalars.allSatisfy({ $0.isASCII }),
          host.lowercased() == "api.github.com", !host.contains("%"),
          let encodedHost = c.percentEncodedHost, !encodedHost.contains("%"),
          c.port == nil || c.port == 443, c.user == nil, c.password == nil else { return false }
    return true
}

/// JSONSerialization bridges 0/1 to Bool too; only CFBoolean is a JSON boolean.
private func syncIsPrivate(_ value: Any?) -> Bool {
    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
    return n.boolValue == false
}

private func syncCount(_ value: Any?) -> Int? {
    guard let value = value else { return 0 }
    if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
    guard let n = value as? Int, (0...1_000_000_000_000_000).contains(n) else { return nil }
    return n
}

/// Keychain secrets use private pipes. V2 reads use the already-trusted system
/// tool; writes use its stdin under the permit helper, deletes stay native and quiet.
enum SyncKeychainRead {
    case token(String), missing, timedOut, failure(Int32)
}
enum SyncKeychainStatus: Equatable {
    case success, missing, timedOut, failure(Int32)
}
func githubSecurityReadStatus(exitCode: Int32?, timedOut: Bool = false) -> SyncKeychainStatus {
    if timedOut { return .timedOut }
    switch exitCode {
    case 0: return .success
    case 44: return .failure(44) // SecurityTool can collapse search failures to not-found.
    // OSStatus modulo 256: interaction-not-allowed/required, auth failed,
    // user cancelled. They need permission, never an automatic sign-out.
    case 36, 29, 51, 128: return .failure(36)
    default: return .failure(exitCode ?? -1)
    }
}
protocol SyncKeychain {
    func read() -> SyncKeychainRead
    func write(_ token: String) -> SyncKeychainStatus
    func delete() -> SyncKeychainStatus
}

/// One child call with a shared 15 s background / 120 s explicit-action deadline.
/// Pipes are pumped on helper threads. SIGTERM is followed by SIGKILL after 2 s; the process fence is held
/// until actual termination, including after a timeout in an explicit action.
private final class SyncSecurityOutput {
    private let lock = NSLock()
    private var data = Data()
    private var corrupt = false
    func store(_ value: Data) { lock.lock(); data = value; lock.unlock() }
    func store(_ value: Data, corrupt: Bool) { lock.lock(); data = value; self.corrupt = corrupt; lock.unlock() }
    var isCorrupt: Bool { lock.lock(); defer { lock.unlock() }; return corrupt }
    func string() -> String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}
func githubBoundedReadOutput(limit: Int = 128 * 1024, read: (Int) throws -> Data?, stop: () -> Void) -> (data: Data, corrupt: Bool) {
    var data = Data()
    do {
        while let chunk = try read(min(8192, max(1, limit + 1 - data.count))), !chunk.isEmpty {
            guard chunk.count <= limit - data.count else { stop(); return (Data(), true) }
            data.append(chunk)
        }
    } catch { stop(); return (Data(), true) }
    return (data, false)
}
func githubKeychainProcessTimeout(action: GitHubAuthUserAction?, remaining: Double? = nil) -> Double {
    min(githubKeychainTimeoutSeconds(interactive: action != nil), max(0, remaining ?? .infinity))
}
private func githubKeychainProcess(_ args: [String], input: String? = nil, lifetime: GitHubAuthProcessFence? = nil, action: GitHubAuthUserAction? = nil, systemTool: Bool = false, remaining: Double? = nil) -> (status: SyncKeychainStatus, out: String) {
    let timeout = githubKeychainProcessTimeout(action: action, remaining: remaining)
    guard timeout > 0 else { return (.timedOut, "") }
    guard lifetime?.begin() != false else { return (.timedOut, "") }
    let p = Process(), output = Pipe(), stdin = Pipe()
    let ended = DispatchSemaphore(value: 0), drained = DispatchSemaphore(value: 0)
    let result = SyncSecurityOutput()
    guard let executable = systemTool ? URL(fileURLWithPath: "/usr/bin/security") : Bundle.main.executableURL else { lifetime?.ended(); return (.failure(-1), "") }
    p.executableURL = executable; p.arguments = args
    p.standardOutput = output; p.standardError = FileHandle.nullDevice
    if input == nil { p.standardInput = FileHandle.nullDevice } else { p.standardInput = stdin }
    p.terminationHandler = { _ in lifetime?.ended(); ended.signal() }
    do {
        if let action = action {
            guard try action.admit({ try p.run() }) else { lifetime?.ended(); return (.failure(36), "") }
        } else { try p.run() }
    } catch { lifetime?.ended(); return (.failure(-1), "") }
    DispatchQueue.global(qos: .utility).async {
        let bounded = githubBoundedReadOutput(read: { try output.fileHandleForReading.read(upToCount: $0) }, stop: {
            if p.isRunning { p.terminate() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if p.isRunning { _ = kill(p.processIdentifier, SIGKILL) }
            }
        })
        result.store(bounded.data, corrupt: bounded.corrupt)
        try? output.fileHandleForReading.close()
        drained.signal()
    }
    if let input = input {
        // A child that already died must not SIGPIPE the whole app: EPIPE is just an error here.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        DispatchQueue.global(qos: .utility).async {
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
    }
    guard githubKeychainWait(timeout: timeout, now: { ProcessInfo.processInfo.systemUptime }, waits: [
        { ended.wait(timeout: .now() + $0) == .success },
        { drained.wait(timeout: .now() + $0) == .success }
    ]) else {
        if p.isRunning { p.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if p.isRunning { _ = kill(p.processIdentifier, SIGKILL) }
        }
        return (result.isCorrupt ? .failure(65) : .timedOut, "")
    }
    guard !result.isCorrupt else { return (.failure(65), "") }
    guard p.terminationReason == .exit else { return (.failure(-1), "") }
    let code = p.terminationStatus
    let status = systemTool ? githubSecurityReadStatus(exitCode: code)
        : (code == 0 ? .success : code == 44 ? .missing : .failure(code))
    return (status, status == .success ? result.string() : "")
}
struct SecuritySyncKeychain: SyncKeychain {
    var lifetime: GitHubAuthProcessFence? = nil
    var action: GitHubAuthUserAction? = nil
    func read() -> SyncKeychainRead {
        let r = githubKeychainProcess(["--github-auth-keychain-helper", "read", "legacy", action != nil ? "interactive" : "quiet"], lifetime: lifetime, action: action)
        switch r.status {
        case .success:
            let token = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            return token.isEmpty ? .failure(-1) : .token(token)
        case .missing: return .missing
        case .timedOut: return .timedOut
        case .failure(let code): return .failure(code)
        }
    }
    func write(_ token: String) -> SyncKeychainStatus {
        guard !token.isEmpty, token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return .failure(-1) }
        return githubKeychainProcess(["--github-auth-keychain-helper", "legacy-write", "legacy", "quiet"],
                                     input: token, lifetime: lifetime).status
    }
    func delete() -> SyncKeychainStatus {
        githubKeychainProcess(["--github-auth-keychain-helper", "delete", "legacy", "quiet"], lifetime: lifetime).status
    }
}
typealias SyncHTTPResult = (status: Int, data: Data?, err: String?, headers: [String: String])
typealias SyncHTTP = (String, String, [String: String], Data?, Double) -> SyncHTTPResult

private func syncHTTP(_ url: String, _ method: String, _ headers: [String: String], _ body: Data?, _ timeout: Double) -> SyncHTTPResult {
    let authenticated = headers.keys.contains { $0.lowercased() == "authorization" }
    guard !authenticated || syncAPIOrigin(url) else { return (0, nil, "GitHub API origin required", [:]) }
    let oauth = method == "POST" && syncOAuthEndpoint(url)
    if method == "POST", body != nil, !authenticated, !oauth { return (0, nil, "OAuth endpoint required", [:]) }
    if method == "GET", !authenticated, !syncRawURL(url) { return (0, nil, "Raw URL refused", [:]) }
    guard let u = URL(string: url) else { return (0, nil, "bad url", [:]) }
    let maximum = method == "GET" && !authenticated ? syncMaxMachineBody : syncMaxGistBody
    let requested = headers[syncBodyLimitHeader].flatMap { Int($0) } ?? maximum
    var request = URLRequest(url: u, timeoutInterval: timeout)
    request.httpMethod = method
    request.httpBody = body
    for (k, v) in headers where k != syncBodyLimitHeader { request.setValue(v, forHTTPHeaderField: k) }
    return boundedSyncHTTP(request, cap: min(maximum, max(0, requested)), timeout: timeout)
}

/// Exact ASCII authority and slash, with no userinfo, alternate port, fragment or controls.
private func syncRawURL(_ value: String) -> Bool {
    guard value.hasPrefix("https://gist.githubusercontent.com/"),
          value.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value < 127 }),
          let url = URLComponents(string: value), url.scheme == "https",
          url.host == "gist.githubusercontent.com", url.percentEncodedHost == "gist.githubusercontent.com",
          url.user == nil, url.password == nil, url.port == nil, url.fragment == nil else { return false }
    return true
}

func syncKeychainTimeout() -> String { githubAuthMessage("permission_required", language: appLang()) }
func syncKeychainReadError(_ result: SyncKeychainRead) -> String {
    switch result {
    case .timedOut: return syncKeychainTimeout()
    case .missing: return tr("Вход не найден в Связке ключей", "Sign-in not found in Keychain")
    case .failure(let code): return tr("Ошибка Связки ключей: \(code)", "Keychain error: \(code)")
    case .token: return tr("Вход в Связке ключей изменился; повторим синхронизацию", "Keychain sign-in changed; sync will retry")
    }
}

func syncMachineIsStale(updated: Date?, now: Date) -> Bool {
    guard let updated = updated else { return false }
    return updated < now.addingTimeInterval(-SYNC_STALE_MACHINE_DAYS * 86400)
}

struct SyncCachedMachine: Codable {
    var id: String; var name: String; var os: String; var updated: Date?
    var lastSeenAt: Date? = nil
}
struct SyncRemoteCache: Codable {
    var authEpoch: String?
    var authUserID: String?
    var machines: [SyncCachedMachine] = []
    var days: [String: [String: [String: DayModelUsage]]] = [:]
    var gistId: String? = nil // Legacy in-memory adapter; never encoded.
    var labelKey: String? = nil
    var accounts: [RemoteAccount]? = nil
    var captions: [String: RemoteCaption]? = nil
    var unattributedDays: [String: [String: [String: DayModelUsage]]]? = nil
}

// Keep the synthesized memberwise/default initializers available to existing callers.
// Legacy caches may be read once, but only the one-way label key is written back.
extension SyncRemoteCache {
    private enum CodingKeys: String, CodingKey {
        case authEpoch, authUserID, machines, days, gistId, labelKey, accounts, captions, unattributedDays
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        authEpoch = try c.decodeIfPresent(String.self, forKey: .authEpoch)
        authUserID = try c.decodeIfPresent(String.self, forKey: .authUserID)
        machines = try c.decodeIfPresent([SyncCachedMachine].self, forKey: .machines) ?? []
        days = try c.decodeIfPresent([String: [String: [String: DayModelUsage]]].self, forKey: .days) ?? [:]
        labelKey = try c.decodeIfPresent(String.self, forKey: .labelKey)
        gistId = try c.decodeIfPresent(String.self, forKey: .gistId)
        if labelKey == nil, let legacyId = gistId { labelKey = accountLabelKey(gistId: legacyId) }
        accounts = try c.decodeIfPresent([RemoteAccount].self, forKey: .accounts)
        captions = try c.decodeIfPresent([String: RemoteCaption].self, forKey: .captions)
        unattributedDays = try c.decodeIfPresent([String: [String: [String: DayModelUsage]]].self, forKey: .unattributedDays)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(authEpoch, forKey: .authEpoch)
        try c.encodeIfPresent(authUserID, forKey: .authUserID)
        try c.encode(machines, forKey: .machines)
        try c.encode(days, forKey: .days)
        let key = labelKey ?? gistId.flatMap { accountLabelKey(gistId: $0) }
        try c.encodeIfPresent(key, forKey: .labelKey)
        try c.encodeIfPresent(accounts, forKey: .accounts)
        try c.encodeIfPresent(captions, forKey: .captions)
        try c.encodeIfPresent(unattributedDays, forKey: .unattributedDays)
    }
}

/// Pure account-binding check shared by loading, cached render reads and fixtures.
func syncCacheMatches(_ cache: SyncRemoteCache, snapshot: GitHubAuthSnapshot?) -> Bool {
    guard let snapshot = snapshot else { return true } // Explicit ownerless legacy test adapter.
    guard let epoch = snapshot.epoch, cache.authEpoch == epoch,
          cache.authUserID == snapshot.userID else { return false }
    // Legacy sessions have no stable user ID. Their per-process nonce is never restored
    // after restart; only a captured-token-fenced in-memory cache may match it.
    return epoch.hasPrefix("legacy-cache-") || snapshot.userID?.isEmpty == false
}

// Exact OAuth endpoints; redirects are disabled for all secret-bearing POSTs.
func syncOAuthEndpoint(_ url: String) -> Bool {
    guard let c = URLComponents(string: url), c.scheme == "https", c.host == "github.com",
          c.percentEncodedHost == "github.com", c.user == nil, c.password == nil,
          c.port == nil || c.port == 443, c.query == nil, c.fragment == nil else { return false }
    return ["/login/device/code", "/login/oauth/access_token"].contains(c.percentEncodedPath)
}
private enum GitHubAuthPersistenceError: Error { case unavailable, corrupt }
private let githubAuthProcessFence = GitHubAuthProcessFence()
private let GITHUB_AUTH_SERVICE = "Claude Codex Limits GitHub Credential V2"

private func githubAuthRefSafe(_ ref: GitHubAuthRef) -> Bool {
    ref.backend == "keychain" && UUID(uuidString: ref.generation)?.uuidString.lowercased() == ref.generation
}
struct GitHubAuthReadCommand {
    var arguments: [String]
    var systemTool: Bool
    var timeout: Double
    var diagnostic: String { systemTool ? "GitHub Keychain read: system tool" : "GitHub Keychain read: native legacy" }
}
func githubAuthReadCommand(_ ref: GitHubAuthRef, interactive: Bool) -> GitHubAuthReadCommand? {
    let timeout = githubKeychainTimeoutSeconds(interactive: interactive)
    if ref == GitHubAuthRef(generation: "legacy", backend: "legacy-keychain"),
       let args = githubAuthKeychainArguments(operation: "read", ref: ref, interactive: interactive) {
        return GitHubAuthReadCommand(arguments: args, systemTool: false, timeout: timeout)
    }
    guard githubAuthRefSafe(ref) else { return nil }
    return GitHubAuthReadCommand(arguments: ["find-generic-password", "-s", GITHUB_AUTH_SERVICE, "-a", ref.generation, "-w"],
        systemTool: true, timeout: timeout)
}
/// Pure orchestration: model tests supply the runner and collect nonsecret diagnostics.
func githubAuthReadWithCommand(_ ref: GitHubAuthRef, interactive: Bool,
    probe: (Bool) -> SyncKeychainStatus,
    run: (GitHubAuthReadCommand) -> (status: SyncKeychainStatus, out: String), log: (String) -> Void = { _ in }) -> GitHubAuthRead {
    guard let command = githubAuthReadCommand(ref, interactive: interactive) else { return .corrupt }
    func unavailable(_ status: SyncKeychainStatus) -> GitHubAuthRead {
        switch status {
        case .missing: return .missing // Only the native attributes query can confirm this.
        case .timedOut: return .timeout
        case .failure(36): return .locked
        default: return .unreachable
        }
    }
    if command.systemTool && !interactive {
        let status = probe(true)
        if status != .success { return unavailable(status) }
    }
    log(command.diagnostic)
    let result = run(command)
    switch result.status {
    case .missing:
        if command.systemTool {
            let status = probe(false)
            return status == .success ? .locked : unavailable(status)
        }
        return .missing
    case .timedOut: return .timeout
    case .failure(44) where command.systemTool:
        let status = probe(false)
        return status == .success ? .locked : unavailable(status)
    case .failure(65): return .corrupt
    case .failure(let code): return code == 36 ? .locked : .unreachable
    case .success:
        let encoded = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if !command.systemTool {
            guard !encoded.isEmpty else { return .unreachable }
            return .ready(GitHubCredentialV2(epoch: "legacy", generation: "legacy", accessToken: encoded, refreshToken: nil, obtainedAt: 0))
        }
        guard let c = githubAuthHelperEnvelope(Data(encoded.utf8), generation: ref.generation) else { return .corrupt }
        return .ready(c)
    }
}
/// A system permission prompt must sit above our menu panel. Preserve window
/// visibility and restore only the levels we changed, including failure/cancel.
final class GitHubKeychainPanelSuspension {
    private var levels: [(NSWindow, NSWindow.Level)] = []
    init(windows: [NSWindow]) {
        precondition(Thread.isMainThread)
        for window in windows where window.isVisible && window.level == .popUpMenu {
            levels.append((window, window.level)); window.level = .normal
        }
    }
    func restore() {
        precondition(Thread.isMainThread)
        for (window, level) in levels { window.level = level }
        levels.removeAll()
    }
}
private func githubAuthRead(_ ref: GitHubAuthRef, action: GitHubAuthUserAction? = nil) -> GitHubAuthRead {
    var suspension: GitHubKeychainPanelSuspension?
    if action != nil {
        let lower = { suspension = GitHubKeychainPanelSuspension(windows: NSApp?.windows ?? []) }
        if Thread.isMainThread { lower() } else { DispatchQueue.main.sync(execute: lower) }
    }
    defer {
        if let suspension = suspension {
            if Thread.isMainThread { suspension.restore() }
            else { DispatchQueue.main.sync { suspension.restore() } }
        }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + githubKeychainProcessTimeout(action: action)
    return githubAuthReadWithCommand(ref, interactive: action != nil, probe: { unlocked in
        guard let args = githubAuthKeychainArguments(operation: unlocked ? "preflight" : "attributes", ref: ref) else { return .failure(1) }
        return githubKeychainProcess(args, lifetime: githubAuthProcessFence,
            remaining: deadline - ProcessInfo.processInfo.systemUptime).status
    }, run: { command in
        githubKeychainProcess(command.arguments, lifetime: githubAuthProcessFence, action: action, systemTool: command.systemTool,
            remaining: deadline - ProcessInfo.processInfo.systemUptime)
    })
}
private func githubAuthStatus(_ status: SyncKeychainStatus) -> GitHubAuthStoreStatus {
    switch status {
    case .success, .missing: return .success
    case .timedOut: return .timeout
    case .failure(let code): return code == 36 ? .locked : .unreachable
    }
}
/// Pure validation shared by the private native writer and offline fixtures.
func githubAuthHelperEnvelope(_ input: Data, generation: String) -> GitHubCredentialV2? {
    guard UUID(uuidString: generation)?.uuidString.lowercased() == generation,
          input.count <= 128 * 1024, let encoded = String(data: input, encoding: .ascii),
          !encoded.isEmpty, encoded.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }) else { return nil }
    var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    guard let data = Data(base64Encoded: base64), let credential = try? JSONDecoder().decode(GitHubCredentialV2.self, from: data),
          credential.schema == 2, credential.generation == generation,
          UUID(uuidString: credential.epoch) != nil,
          ["probe", "credential", "incomplete"].contains(credential.kind) else { return nil }
    for token in [credential.accessToken, credential.refreshToken].compactMap({ $0 }) {
        guard !token.isEmpty, token.utf8.count <= 16384,
              token.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 }) else { return nil }
    }
    return credential
}
struct GitHubAuthSecurityWriteCommand {
    let arguments: [String]
    let input: String
}
enum GitHubAuthSecurityWriteError: Error { case invalidInput, lineTooLong }
private func githubAuthSecurityQuoted(_ value: String) throws -> String {
    guard !value.isEmpty, !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
        throw GitHubAuthSecurityWriteError.invalidInput
    }
    return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"") + "\""
}
/// security's interactive parser understands double quotes and backslash escapes.
/// This is NOT shell syntax; the secret travels only through stdin.
func githubAuthSecurityWriteCommand(service: String, generation: String, envelope: String,
                                    keychainPath: String? = nil) throws -> GitHubAuthSecurityWriteCommand {
    guard githubAuthHelperEnvelope(Data(envelope.utf8), generation: generation) != nil else {
        throw GitHubAuthSecurityWriteError.invalidInput
    }
    var line = "add-generic-password -s " + (try githubAuthSecurityQuoted(service)) + " -a " + generation
        + " -T /usr/bin/security -w " + envelope
    // Only the isolated test harness supplies a path. Production never accepts one.
    if let path = keychainPath { line += " " + (try githubAuthSecurityQuoted(path)) }
    line += "\n"
    guard line.utf8.count <= 2048 else { throw GitHubAuthSecurityWriteError.lineTooLong }
    return GitHubAuthSecurityWriteCommand(arguments: ["-i"], input: line)
}
/// Shared helper/test boundary. An interactive security process can return zero
/// despite a failed subcommand; quiet attributes, never a data read, prove presence.
func githubAuthSecurityWrite(service: String, generation: String, envelope: String,
                             keychainPath: String? = nil,
                             run: ([String], String) -> SyncKeychainStatus,
                             attributes: () -> SyncKeychainStatus) throws -> SyncKeychainStatus {
    let command = try githubAuthSecurityWriteCommand(service: service, generation: generation,
        envelope: envelope, keychainPath: keychainPath)
    let status = run(command.arguments, command.input)
    if status == .timedOut { return status } // Never certify an unsettled child.
    let presence = attributes()
    if presence == .success { return .success } // Add-only duplicate keeps its original value/ACL.
    if presence == .missing { return status == .success ? .failure(1) : status }
    return presence
}

/// Prefer quiet native deletion for application-created 3.4.0 items, then use
/// security for remaining copies trusted to that binary. Never read credential data.
/// Only confirmed absence retires the whole generation, including duplicate items.
func githubAuthSecurityDelete(service: String, generation: String, keychainPath: String? = nil,
                              nativeDelete: (() -> SyncKeychainStatus)? = nil,
                              run: ([String], String) -> SyncKeychainStatus,
                              attributes: () -> SyncKeychainStatus) throws -> SyncKeychainStatus {
    guard UUID(uuidString: generation)?.uuidString.lowercased() == generation else {
        throw GitHubAuthSecurityWriteError.invalidInput
    }
    var line = "delete-generic-password -s " + (try githubAuthSecurityQuoted(service))
        + " -a " + (try githubAuthSecurityQuoted(generation))
    // Only the isolated test harness supplies a path, exactly as for the writer.
    if let path = keychainPath { line += " " + (try githubAuthSecurityQuoted(path)) }
    line += "\n"
    guard line.utf8.count <= 2048 else { throw GitHubAuthSecurityWriteError.lineTooLong }
    var presence = attributes()
    if presence == .missing { return .success }
    guard presence == .success else { return presence }
    if let nativeDelete = nativeDelete {
        for _ in 0..<4 {
            let status = nativeDelete()
            if status == .timedOut { return status }
            presence = attributes()
            if presence == .missing { return .success }
            guard presence == .success else { return presence }
            // A settled native denial may be an ACL owned by security instead.
            if status != .success { break }
        }
    }
    for _ in 0..<4 {
        let status = run(["-i"], line)
        if status == .timedOut { return status } // Never certify an unsettled child.
        presence = attributes()
        if presence == .missing { return .success }
        guard presence == .success else { return presence }
    }
    // security -i may return zero even when its delete subcommand failed.
    return .failure(1)
}

/// Actual process boundary shared with the opt-in temporary-keychain harness.
/// No application globals, user files, or credential output are accessed here.
func githubAuthRunSecurityWriter(arguments: [String], input: String) -> SyncKeychainStatus {
    guard arguments == ["-i"], input.utf8.count <= 2048, input.hasSuffix("\n"),
          !input.dropLast().contains("\n"), !input.contains("\r") else { return .failure(66) }
    let child = Process(), pipe = Pipe(), ended = DispatchSemaphore(value: 0)
    child.terminationHandler = { _ in ended.signal() }
    child.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    child.arguments = arguments
    child.standardInput = pipe
    child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
    do { try child.run() } catch { return .failure(1) }
    _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    var written = true
    do { try pipe.fileHandleForWriting.write(contentsOf: Data(input.utf8)) } catch { written = false }
    try? pipe.fileHandleForWriting.close()
    if ended.wait(timeout: .now() + 10) != .success {
        if child.isRunning { child.terminate() }
        if ended.wait(timeout: .now() + 2) != .success, child.isRunning {
            _ = kill(child.processIdentifier, SIGKILL)
        }
        // Never release the permit or claim completion until even a
        // forcibly stopped security process has really terminated.
        child.waitUntilExit()
        return .timedOut
    }
    child.waitUntilExit()
    guard written, child.terminationReason == .exit else { return .failure(1) }
    return child.terminationStatus == 0 ? .success : .failure(child.terminationStatus)
}

enum GitHubAuthWriterPhase: String, Codable { case prepared, rpcStarted, completed, notStarted }
struct GitHubAuthWriterRecord: Codable {
    var schema: Int = 1
    var generation: String
    var operation: String
    var phase: GitHubAuthWriterPhase
    var epoch: String?
    var status: Int32?
}
/// Strict pure protocol parser for offline fixtures. Unknown/old records never prove no RPC.
func githubAuthWriterRecord(_ data: Data, generation: String) -> GitHubAuthWriterRecord? {
    guard let record = try? JSONDecoder().decode(GitHubAuthWriterRecord.self, from: data),
          record.schema == 1, record.generation == generation,
          UUID(uuidString: record.operation)?.uuidString.lowercased() == record.operation else { return nil }
    switch record.phase {
    case .prepared, .rpcStarted:
        guard record.status == nil, record.epoch.flatMap({ UUID(uuidString: $0) }) != nil else { return nil }
    case .completed:
        guard record.status != nil, record.epoch.flatMap({ UUID(uuidString: $0) }) != nil else { return nil }
    case .notStarted:
        guard record.status == nil, record.epoch == nil || record.epoch.flatMap({ UUID(uuidString: $0) }) != nil else { return nil }
    }
    return record
}
func githubAuthWriterPermitAllows(_ record: GitHubAuthWriterRecord, generation: String, operation: String, epoch: String) -> Bool {
    record.schema == 1 && record.generation == generation && record.operation == operation
        && record.epoch == epoch && record.phase == .prepared && record.status == nil
}
private func githubAuthWriterDirectory() -> String { NSHomeDirectory() + "/.claude-limits-monitor/github-auth-writers" }
private func githubAuthWriterLock(_ generation: String) -> Int32? {
    guard UUID(uuidString: generation)?.uuidString.lowercased() == generation else { return nil }
    let directory = githubAuthWriterDirectory()
    do { try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    catch { return nil }
    let fd = open(directory + "/" + generation + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { return nil }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
    return fd
}
private func githubAuthWriterLoad(_ generation: String) throws -> GitHubAuthWriterRecord? {
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: githubAuthWriterDirectory() + "/" + generation + ".json"))
        guard let record = githubAuthWriterRecord(data, generation: generation) else { throw GitHubAuthPersistenceError.corrupt }
        return record
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
}
private func githubAuthWriterSave(_ record: GitHubAuthWriterRecord) throws {
    // This helper is also reachable before main globals initialize. Every path is
    // derived from the fixed private directory and a validated generation UUID.
    guard UUID(uuidString: record.generation)?.uuidString.lowercased() == record.generation else { throw GitHubAuthPersistenceError.corrupt }
    let directory = githubAuthWriterDirectory()
    let path = directory + "/" + record.generation + ".json"
    let temporary = directory + "/." + UUID().uuidString.lowercased() + ".tmp"
    let data = try JSONEncoder().encode(record)
    let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { throw GitHubAuthPersistenceError.unavailable }
    defer { close(fd); unlink(temporary) }
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw GitHubAuthPersistenceError.unavailable }; offset += count
        }
    }
    guard fsync(fd) == 0, rename(temporary, path) == 0 else { throw GitHubAuthPersistenceError.unavailable }
    let dirFD = open(directory, O_RDONLY)
    guard dirFD >= 0 else { throw GitHubAuthPersistenceError.unavailable }
    defer { close(dirFD) }
    guard fsync(dirFD) == 0 else { throw GitHubAuthPersistenceError.unavailable }
}

private func githubAuthNativeExit(_ status: OSStatus) -> Int32 {
    if status == errSecSuccess || status == errSecDuplicateItem { return 0 }
    if status == errSecItemNotFound { return 44 }
    if [errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed, errSecUserCanceled].contains(status) { return 36 }
    return 1
}
private func githubAuthHelperInput(limit: Int) -> Data? {
    var input = Data()
    do {
        while let chunk = try FileHandle.standardInput.read(upToCount: min(8192, limit + 1 - input.count)), !chunk.isEmpty {
            input.append(chunk)
            guard input.count <= limit else { return nil }
        }
    } catch { return nil }
    return input
}
// The isolated harness supplies its own keychain to exercise the native delete adapter.
func githubAuthNativePresence(service: String, generation: String,
                              requireUnlocked: Bool, delete: Bool = false,
                              keychain: SecKeychain? = nil) -> Int32 {
    var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service, kSecReturnAttributes as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
        kSecUseDataProtectionKeychain as String: false,
        kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
    // Only the isolated temporary-keychain harness supplies a search scope.
    if let keychain = keychain { query[kSecMatchSearchList as String] = [keychain] }
    if generation != "legacy" { query[kSecAttrAccount as String] = generation }
    if requireUnlocked { query[kSecReturnRef as String] = true }
    if delete { query[kSecReturnPersistentRef as String] = true }
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess else { return githubAuthNativeExit(status) }
    guard let attributes = item as? [String: Any] else { return 1 }
    if requireUnlocked {
        guard let value = attributes[kSecValueRef as String],
              CFGetTypeID(value as CFTypeRef) == SecKeychainItemGetTypeID() else { return 1 }
        let reference = value as! SecKeychainItem
        var keychain: SecKeychain?
        guard SecKeychainItemCopyKeychain(reference, &keychain) == errSecSuccess, let keychain = keychain else { return 1 }
        var flags: SecKeychainStatus = 0
        guard SecKeychainGetStatus(keychain, &flags) == errSecSuccess else { return 1 }
        guard flags & SecKeychainStatus(kSecUnlockStateStatus) != 0 else { return 36 }
    }
    if delete {
        guard let reference = attributes[kSecValuePersistentRef as String] as? Data, !reference.isEmpty else { return 65 }
        return githubAuthNativeExit(SecItemDelete([kSecValuePersistentRef as String: reference,
            kSecUseDataProtectionKeychain as String: false,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail] as CFDictionary))
    }
    return 0
}
private func githubAuthNativeKeychainHelper() -> Int32 {
    guard let request = GitHubKeychainHelperRequest.parse(CommandLine.arguments) else { return 64 }
    return githubAuthHelperInteraction(interactive: request.interactive,
        setAllowed: { SecKeychainSetUserInteractionAllowed($0) == errSecSuccess }) {
        // kSecUseAuthenticationUI alone does not suppress file-keychain UI.
        // All queries are fixed-service and exact UUID (legacy has its historic service).
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: request.service]
        if request.generation != "legacy" { query[kSecAttrAccount as String] = request.generation }
        switch request.operation {
        case "attributes", "preflight":
            return githubAuthNativePresence(service: request.service, generation: request.generation,
                requireUnlocked: request.operation == "preflight")
        case "read":
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            guard status == errSecSuccess else { return githubAuthNativeExit(status) }
            guard let data = item as? Data, !data.isEmpty, data.count <= 128 * 1024 else { return 65 }
            // stdout is a private, drained pipe to the parent, never diagnostics.
            do { try FileHandle.standardOutput.write(contentsOf: data) } catch { return 74 }
            return 0
        case "delete":
            if request.generation == "legacy" {
                return githubAuthNativePresence(service: request.service, generation: request.generation,
                    requireUnlocked: true, delete: true)
            }
            let preflight = githubAuthNativePresence(service: request.service, generation: request.generation,
                requireUnlocked: true)
            guard preflight == 0 || preflight == 44 else { return preflight }
            do {
                let result = try githubAuthSecurityDelete(service: request.service, generation: request.generation,
                    nativeDelete: {
                        let code = githubAuthNativePresence(service: request.service, generation: request.generation,
                            requireUnlocked: true, delete: true)
                        return code == 0 ? .success : code == 44 ? .missing : .failure(code)
                    },
                    run: githubAuthRunSecurityWriter, attributes: {
                        let code = githubAuthNativePresence(service: request.service, generation: request.generation,
                            requireUnlocked: true)
                        return code == 0 ? .success : code == 44 ? .missing : .failure(code)
                    })
                switch result {
                case .success: return 0
                case .missing: return 44
                case .timedOut: return 76
                case .failure(let code): return code == 36 ? 36 : 1
                }
            } catch { return 65 }
        case "legacy-write":
            guard let data = githubAuthHelperInput(limit: 16384),
                  let token = String(data: data, encoding: .ascii), !token.isEmpty,
                  token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return 65 }
            query[kSecAttrAccount as String] = NSUserName()
            let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard status == errSecItemNotFound else { return githubAuthNativeExit(status) }
            query[kSecValueData as String] = data
            return githubAuthNativeExit(SecItemAdd(query as CFDictionary, nil))
        default: return 64
        }
    }
}

private func githubAuthNativeStoreHelper() -> Int32 {
    // This private entry point cannot choose a service, account other than a UUID,
    // marker path or credential file. It runs before all ordinary application globals.
    guard CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--github-auth-store-helper",
          ["quiet", "interactive"].contains(CommandLine.arguments[4]) else { return 64 }
    let generation = CommandLine.arguments[2], operation = CommandLine.arguments[3]
    guard UUID(uuidString: generation)?.uuidString.lowercased() == generation,
          UUID(uuidString: operation)?.uuidString.lowercased() == operation else { return 64 }
    return githubAuthHelperInteraction(interactive: false,
        setAllowed: { SecKeychainSetUserInteractionAllowed($0) == errSecSuccess }) {
        guard let input = githubAuthHelperInput(limit: 128 * 1024),
              let credential = githubAuthHelperEnvelope(input, generation: generation) else { return 65 }
        let service = "Claude Codex Limits GitHub Credential V2"
        guard let envelope = String(data: input, encoding: .ascii) else { return 65 }
        // Validate length before publishing rpcStarted or launching the child.
        do { _ = try githubAuthSecurityWriteCommand(service: service, generation: generation, envelope: envelope) }
        catch GitHubAuthSecurityWriteError.lineTooLong { return 66 }
        catch { return 65 }
        // security does not inherit this helper's no-UI policy. A quiet writer
        // must not launch it against a locked default file keychain.
        if CommandLine.arguments[4] == "quiet" {
            var keychain: SecKeychain?
            let status = SecKeychainCopyDefault(&keychain)
            guard status == errSecSuccess, let keychain = keychain else { return githubAuthNativeExit(status == errSecSuccess ? errSecNotAvailable : status) }
            var flags: SecKeychainStatus = 0
            let checked = SecKeychainGetStatus(keychain, &flags)
            guard checked == errSecSuccess else { return githubAuthNativeExit(checked) }
            guard flags & SecKeychainStatus(kSecUnlockStateStatus) != 0 else { return 36 }
        }
        // The permit lock is held across the child RPC. Recovery can close an absent or
        // prepared permit before any delayed helper gets here; operation UUIDs prevent ABA.
        guard let writerFD = githubAuthWriterLock(generation) else { return 69 }
        defer { flock(writerFD, LOCK_UN); close(writerFD) }
        var record: GitHubAuthWriterRecord
        do {
            guard let value = try githubAuthWriterLoad(generation),
                  githubAuthWriterPermitAllows(value, generation: generation, operation: operation, epoch: credential.epoch) else { return 78 }
            record = value; record.phase = .rpcStarted
            try githubAuthWriterSave(record)
        } catch { return 75 }
        // Keep the permit locked until the child has actually exited. A killed
        // helper leaves rpcStarted uncertain; it never certifies a late writer.
        let result: SyncKeychainStatus
        do {
            result = try githubAuthSecurityWrite(service: service, generation: generation, envelope: envelope,
                run: githubAuthRunSecurityWriter, attributes: {
                    let code = githubAuthNativePresence(service: service, generation: generation, requireUnlocked: false)
                    return code == 0 ? .success : code == 44 ? .missing : .failure(code)
                })
        } catch { result = .failure(1) }
        let code: Int32
        switch result {
        case .success: code = 0
        case .missing: code = 44
        case .timedOut: code = 76
        case .failure(let value): code = value == 36 ? 36 : 1
        }
        record.phase = .completed; record.status = code
        do { try githubAuthWriterSave(record) } catch { return 75 }
        return code
    }
}

private final class GitHubAuthWriters: @unchecked Sendable {
    static let shared = GitHubAuthWriters()
    private let lock = NSLock()
    private var running: [String: Process] = [:]
    private var completed: [String: Int32] = [:]
    func completion(operation: String) -> Int32? { lock.lock(); defer { lock.unlock() }; return completed[operation] }
    func completed(operation: String, status: Int32) { lock.lock(); completed[operation] = status; lock.unlock() }
    func retain(_ process: Process, generation: String) { lock.lock(); running[generation] = process; lock.unlock() }
    func release(generation: String) { lock.lock(); running.removeValue(forKey: generation); lock.unlock() }
}
private func githubAuthWriterMarker(_ ref: GitHubAuthRef) -> String {
    DATA_DIR + "/github-auth-writers/" + ref.generation + ".done"
}
private func githubAuthSettled(_ ref: GitHubAuthRef) -> Bool {
    guard githubAuthRefSafe(ref) else { return false }
    // Only the journal flag written BEFORE stage opts a ref into the permit protocol.
    // Older helpers without a permit must still supply their original completion proof.
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: DATA_DIR + "/github-auth-state.json")),
          let manifest = try? JSONDecoder().decode(GitHubAuthManifest.self, from: data) else { return false }
    if !(manifest.permitWriterRefs ?? []).contains(ref) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: githubAuthWriterMarker(ref))),
              let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let complete = value["completed"] as? NSNumber, CFGetTypeID(complete) == CFBooleanGetTypeID(), complete.boolValue,
              let status = value["status"] as? NSNumber, CFGetTypeID(status) != CFBooleanGetTypeID() else { return false }
        return Int32(exactly: status.int64Value) != nil
    }
    guard let fd = githubAuthWriterLock(ref.generation) else { return false }
    defer { flock(fd, LOCK_UN); close(fd) }
    do {
        if var record = try githubAuthWriterLoad(ref.generation) {
            switch record.phase {
            case .rpcStarted:
                // A normally returned helper proves the synchronous RPC is over even
                // if its final record write failed. A signal/kill never supplies this.
                guard let status = GitHubAuthWriters.shared.completion(operation: record.operation) else { return false }
                record.phase = .completed; record.status = status
                try githubAuthWriterSave(record); return true
            case .completed, .notStarted: return true
            case .prepared:
                // Closing this exact operation while holding the same lock as the helper
                // proves no RPC and prevents it from being started after this return.
                record.phase = .notStarted; try githubAuthWriterSave(record); return true
            }
        }
        // Crash in auth journal -> stage handoff. No permit was ever published, so no
        // protocol-aware helper could issue an RPC; close the slot before releasing it.
        let closed = GitHubAuthWriterRecord(generation: ref.generation, operation: UUID().uuidString.lowercased(), phase: .notStarted)
        try githubAuthWriterSave(closed); return true
    } catch { return false }
}
private func githubAuthStage(_ ref: GitHubAuthRef, _ c: GitHubCredentialV2, action: GitHubAuthUserAction? = nil) -> GitHubAuthStoreStatus {
    guard githubAuthRefSafe(ref), c.generation == ref.generation,
          let data = try? JSONEncoder().encode(c) else { return .failed }
    let encoded = data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    // Reject an overlong interactive command before launching even the writer helper.
    guard githubAuthHelperEnvelope(Data(encoded.utf8), generation: ref.generation) != nil else { return .failed }
    do { _ = try githubAuthSecurityWriteCommand(service: GITHUB_AUTH_SERVICE, generation: ref.generation, envelope: encoded) }
    catch GitHubAuthSecurityWriteError.lineTooLong { return .inputTooLarge }
    catch { return .failed }
    guard githubAuthProcessFence.begin() else { return .timeout }
    var launched = false
    defer { if !launched { githubAuthProcessFence.ended() } }
    let operation = UUID().uuidString.lowercased()
    guard let fd = githubAuthWriterLock(ref.generation) else { return .timeout }
    do {
        if let previous = try githubAuthWriterLoad(ref.generation), previous.phase == .rpcStarted {
            flock(fd, LOCK_UN); close(fd); return .timeout
        }
        let record = GitHubAuthWriterRecord(generation: ref.generation, operation: operation, phase: .prepared, epoch: c.epoch)
        try githubAuthWriterSave(record)
    } catch { flock(fd, LOCK_UN); close(fd); return .unreachable }
    flock(fd, LOCK_UN); close(fd)
    let process = Process(), input = Pipe(), ended = DispatchSemaphore(value: 0)
    // The permit helper sends one bounded add-only command to security stdin.
    // Secrets are stdin only; argv contains a private operation and immutable UUID.
    guard let executable = Bundle.main.executableURL else { return .failed }
    process.executableURL = executable
    process.arguments = ["--github-auth-store-helper", ref.generation, operation, action != nil ? "interactive" : "quiet"]
    process.standardInput = input; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
    let writers = GitHubAuthWriters.shared
    let jobID = UUID().uuidString
    writers.retain(process, generation: jobID)
    process.terminationHandler = { process in
        if process.terminationReason == .exit, (0..<128).contains(process.terminationStatus) {
            writers.completed(operation: operation, status: process.terminationStatus)
        }
        writers.release(generation: jobID); githubAuthProcessFence.ended(); ended.signal()
    }
    do {
        if let action = action {
            guard try action.admit({ try process.run() }) else { writers.release(generation: jobID); return .locked }
        } else { try process.run() }
        launched = true
    } catch { writers.release(generation: jobID); return .unreachable }
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    DispatchQueue.global(qos: .utility).async {
        try? input.fileHandleForWriting.write(contentsOf: Data(encoded.utf8))
        try? input.fileHandleForWriting.close()
    }
    guard ended.wait(timeout: .now() + 15) == .success else {
        // The helper supervises its child and owns the permit until child exit.
        // Killing the helper here could orphan a still-writing security process.
        // Retain it and the process fence; recovery must await actual completion.
        return .timeout
    }
    guard process.terminationReason == .exit, (0..<128).contains(process.terminationStatus),
          githubAuthSettled(ref) else { return .timeout }
    if process.terminationStatus == 36 { return .locked }
    if process.terminationStatus == 66 { return .inputTooLarge }
    if process.terminationStatus == 76 { return .timeout }
    return process.terminationStatus == 0 ? .success : .unreachable
}
private func githubAuthDelete(_ ref: GitHubAuthRef, action: GitHubAuthUserAction? = nil) -> GitHubAuthStoreStatus {
    guard let args = githubAuthKeychainArguments(operation: "delete", ref: ref) else { return .failed }
    let status = githubKeychainProcess(args, lifetime: githubAuthProcessFence).status
    return status == .failure(76) ? .timeout : githubAuthStatus(status)
}
private func githubAuthAtomicSave(_ manifest: GitHubAuthManifest, path: String) throws {
    let directory = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let temporary = directory + "/.github-auth-" + UUID().uuidString
    let data = try JSONEncoder().encode(manifest)
    let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { throw GitHubAuthPersistenceError.unavailable }
    var closed = false
    defer { if !closed { close(fd) }; unlink(temporary) }
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw GitHubAuthPersistenceError.unavailable }; offset += count
        }
    }
    guard fsync(fd) == 0 else { throw GitHubAuthPersistenceError.unavailable }
    close(fd); closed = true
    guard rename(temporary, path) == 0 else { throw GitHubAuthPersistenceError.unavailable }
    let dirFD = open(directory, O_RDONLY)
    guard dirFD >= 0 else { throw GitHubAuthPersistenceError.unavailable }
    defer { close(dirFD) }
    guard fsync(dirFD) == 0 else { throw GitHubAuthPersistenceError.unavailable }
}
private final class GitHubAuthTransportReply: @unchecked Sendable {
    let lock = NSLock()
    var value = GitHubAuthHTTP(status: 0, json: nil)
    func set(_ response: GitHubAuthHTTP) { lock.lock(); value = response; lock.unlock() }
    func get() -> GitHubAuthHTTP { lock.lock(); defer { lock.unlock() }; return value }
}
private func githubAuthOAuthTransport(_ fields: [String: String]) -> GitHubAuthHTTP {
    let endpoint = "https://github.com/login/oauth/access_token"
    guard syncOAuthEndpoint(endpoint), let url = URL(string: endpoint) else { return GitHubAuthHTTP(status: 0, json: nil, knownNotSent: true) }
    var request = URLRequest(url: url, timeoutInterval: 15)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("ClaudeCodexLimits", forHTTPHeaderField: "User-Agent")
    request.httpBody = Data(fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")" }.joined(separator: "&").utf8)
    let response = GitHubAuthTransportReply(), semaphore = DispatchSemaphore(value: 0)
    let session = URLSession(configuration: .ephemeral, delegate: SyncNoRedirects(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: request) { data, reply, error in
        let http = reply as? HTTPURLResponse
        let e = error as NSError?
        // These transport failures prove there was no connection on which to send the
        // grant. Read timeouts, connection loss and cancellation are deliberately unknown.
        let notSent = http == nil && e?.domain == NSURLErrorDomain &&
            [NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
             NSURLErrorCannotConnectToHost].contains(e?.code ?? 0)
        var headers: [String: String] = [:]
        for (key, value) in http?.allHeaderFields ?? [:] { headers[String(describing: key).lowercased()] = String(describing: value) }
        response.set(GitHubAuthHTTP(status: http?.statusCode ?? 0,
            json: data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] },
            headers: headers, knownNotSent: notSent))
        semaphore.signal()
    }
    task.resume()
    guard semaphore.wait(timeout: .now() + 20) == .success else { task.cancel(); return GitHubAuthHTTP(status: 0, json: nil) }
    return response.get()
}
private func makeProductionGitHubAuth() -> GitHubAuthOwner {
    let path = DATA_DIR + "/github-auth-state.json"
    let dependencies = GitHubAuthDependencies(
        clock: { Date().timeIntervalSince1970 },
        loadManifest: {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                let value = try JSONDecoder().decode(GitHubAuthManifest.self, from: data)
                guard value.formatVersion == 2 else { throw GitHubAuthPersistenceError.corrupt }; return value
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
        },
        saveManifest: { try githubAuthAtomicSave($0, path: path) },
        readStore: { githubAuthRead($0) }, stageStore: { githubAuthStage($0, $1) }, deleteStore: { githubAuthDelete($0) },
        transport: githubAuthOAuthTransport, identity: { (token: String) -> GitHubAuthIdentity in
            let r = syncHTTP("https://api.github.com/user", "GET",
                ["Authorization": "Bearer \(token)", "Accept": "application/vnd.github+json", "User-Agent": "ClaudeCodexLimits"], nil, 20)
            if r.status == 401 { return .unauthorized }
            let limited: Bool = r.status == 403 || r.status == 429
            if limited {
                let now: Double = Date().timeIntervalSince1970
                let until: Double? = githubAuthRetryDeadline(r.headers, now: now)
                return .limited(until: until)
            }
            guard r.status == 200, let data = r.data,
                  let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let id = j["id"] as? NSNumber, CFGetTypeID(id) != CFBooleanGetTypeID(),
                  id.doubleValue.isFinite, id.doubleValue > 0,
                  let login = j["login"] as? String, !login.isEmpty else { return .temporary }
            return .ready(userID: id.stringValue, login: login)
        }, withLock: { body in
            try FileManager.default.createDirectory(atPath: DATA_DIR, withIntermediateDirectories: true)
            let fd = open(DATA_DIR + "/github-auth.lock", O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw GitHubAuthPersistenceError.unavailable }
            defer { close(fd) }
            // A crashed process releases flock. Bound contention without ever proceeding unlocked.
            let deadline = Date().addingTimeInterval(60)
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard (errno == EWOULDBLOCK || errno == EINTR), Date() < deadline else { throw GitHubAuthPersistenceError.unavailable }
                Thread.sleep(forTimeInterval: 0.05)
            }
            defer { flock(fd, LOCK_UN) }; try body()
        }, checkpoint: { _, _, _ in }, jitter: { Double.random(in: 0...15) }, legacy: { githubAuthLegacy() },
        settled: githubAuthSettled,
        interactiveReadStore: { githubAuthRead($0, action: $1) },
        interactiveStageStore: { githubAuthStage($0, $1, action: $2) },
        interactiveDeleteStore: { githubAuthDelete($0, action: $1) },
        interactiveLegacy: { githubAuthLegacy(action: $0) },
        storeIdle: { githubAuthProcessFence.isIdle },
        cleanupPreflight: { ref in
            guard let args = githubAuthKeychainArguments(operation: "preflight", ref: ref) else { return .failed }
            return githubAuthStatus(githubKeychainProcess(args, lifetime: githubAuthProcessFence).status)
        }, usesSecurityWriter: true)
    return GitHubAuthOwner(dependencies: dependencies, clientID: GITHUB_CLIENT_ID)
}

private func githubAuthLegacy(action: GitHubAuthUserAction? = nil) -> GitHubAuthRead {
    let d = UserDefaults.standard
    if d.bool(forKey: "syncRevoked") { return .revoked }
    guard let login = d.string(forKey: "syncLogin") else { return .signedOut }
    let result = githubAuthRead(GitHubAuthRef(generation: "legacy", backend: "legacy-keychain"), action: action)
    if case .ready(var credential) = result { credential.login = login; return .ready(credential) }
    return result
}

func githubAuthMessage(_ reason: String, language: String) -> String {
    let english = language == "en"
    switch reason {
    case "cleanup_pending": return english ? "Signed out here; secure-storage cleanup is pending. Retrying automatically." : "Вход на этом компьютере отключён; очистка хранилища ещё не завершена. Повторим автоматически."
    case "login_incomplete": return english ? "Sign-in was not completed. Try signing in again." : "Вход не завершён. Попробуйте войти заново."
    case "renewing": return english ? "Connecting to GitHub…" : "Подключаемся к GitHub…"
    case "missing": return english ? "Sign-in is missing from secure storage. Sign in again." : "Вход не найден в защищённом хранилище. Войдите заново."
    case "lost_result": return english ? "GitHub sign-in has expired. Sign in again." : "Вход в GitHub устарел. Войдите заново."
    case "bad_refresh_token", "refresh_expired", "access_expired", "revoked": return english ? "GitHub sign-in needs renewal. Sign in again." : "Необходимо обновить вход в GitHub. Войдите заново."
    case "incomplete_candidate", "identity_changed", "corrupt": return english ? "Couldn't verify the saved sign-in. Sign in again." : "Не удалось проверить сохранённый вход. Войдите заново."
    case "locked", "permission_required", "timeout": return english ? "Keychain needs permission. Click Retry Keychain access, then choose “Always Allow” in the “security” prompt" : "Связке ключей нужно разрешение. Нажмите «Повторить доступ к Связке ключей» и в окне «security» нажмите «Разрешать всегда»"
    case "credential_too_large": return english ? "Couldn't save sign-in: the Keychain command exceeds 2048 bytes." : "Не удалось сохранить вход: команда Связки ключей превышает 2048 байт."
    case "unreachable": return english ? "No access to Keychain. Click Retry Keychain access." : "Нет доступа к Связке ключей. Нажмите «Повторить доступ к Связке ключей»."
    case "response_unknown", "network_unavailable", "backoff":
        return english ? "No reply from GitHub. Retrying; or click Refresh." : "GitHub не ответил. Повторяем, можно нажать «Обновить»."
    case "identity_unavailable", "candidate_unauthorized", "login_pending": return english ? "Sign-in is saved; waiting for GitHub verification." : "Вход сохранён; ждём проверки GitHub."
    default: return english ? "Sign-in is temporarily unavailable; retrying automatically." : "Вход временно недоступен; повторим автоматически."
    }
}

/// Old defaults store localized error text, not authReason. Match only our
/// exact messages (both languages), so a successful token read cannot strand
/// the still-visible persisted Keychain error without its recovery action.
func githubKeychainIssue(forMessage message: String?) -> String? {
    guard let message = message else { return nil }
    for issue in ["permission_required", "locked", "unreachable", "timeout"] {
        if ["ru", "en"].contains(where: { githubAuthMessage(issue, language: $0) == message }) { return issue }
    }
    if ["Keychain did not respond. Click Retry Keychain access to try again.",
        "Связка ключей не ответила. Для новой попытки нажмите «Повторить доступ к Связке ключей»."].contains(message) { return "timeout" }
    if ["Keychain needs permission. Click Retry Keychain access to allow it.",
        "Связке ключей нужно разрешение. Нажмите «Повторить доступ к Связке ключей»."].contains(message) { return "locked" }
    if ["Связка ключей не ответила за 15 с", "Keychain didn't answer in 15 s"].contains(message) { return "timeout" }
    for prefix in ["Ошибка Связки ключей: ", "Keychain error: "] where message.hasPrefix(prefix) {
        if let code = Int32(message.dropFirst(prefix.count)) { return code == 36 ? "locked" : "unreachable" }
    }
    return nil
}

// Pure deadline admission; all runtime state is owned by GitHubSync.q.
// The short retry floor handles a still-terminating child or an owner-busy pass;
// it never replaces or extends the owner's monotonic storage cooldown.
enum KeychainRetryDecision: Equatable { case cancel, keep, arm(Double), retry }
struct KeychainRetryDeadline {
    private var deadline: Double?
    private var retryNotBefore: Double = 0
    static let busyRecheck: Double = 30

    mutating func update(remaining: Double?, now: Double, fired: Bool = false,
                         force: Bool = false, storeIdle: Bool = true) -> KeychainRetryDecision {
        guard let remaining = remaining, remaining.isFinite, now.isFinite else {
            deadline = nil; retryNotBefore = 0
            return .cancel
        }
        if fired && remaining <= 0 && now >= retryNotBefore {
            retryNotBefore = now + Self.busyRecheck
            deadline = nil
            if storeIdle { return .retry }
            deadline = retryNotBefore
            return .arm(Self.busyRecheck)
        }
        let target = max(now + max(0, remaining), retryNotBefore)
        if !fired && !force, let deadline = deadline, abs(deadline - target) < 0.05 { return .keep }
        deadline = target
        return .arm(max(0.01, target - now))
    }
}

final class GitHubSync {
    static let shared = GitHubSync(authOwner: makeProductionGitHubAuth())
    private let q = DispatchQueue(label: "ccl.sync", qos: .utility)
    private let lock = NSLock()
    private var _ui = SyncUIState()
    private var _remote = SyncRemoteCache()
    private var loginID: UUID?
    private var loginEpoch: (id: UUID, epoch: String)?
    private(set) var verifyURL = "https://github.com/login/device"
    private var backoffUntil = Date.distantPast
    private var keychainBackoffUntil = Date.distantPast
    private var retryWork: DispatchWorkItem?
    private var authRetry: (at: Double, work: DispatchWorkItem)?
    var authRetryScheduler: ((TimeInterval, DispatchWorkItem) -> Void)? = nil
    // Under lock, including time waiting for q and a deferred Codex publication.
    private enum RefreshButton { case idle(Double), connecting(epoch: String?), syncing(Double, read: Bool) }
    private var refreshButton: RefreshButton = .idle(-Double.infinity)
    private var transientFailure = false
    private var keychainRetryDeadline = KeychainRetryDeadline()
    private var keychainRetryWork: DispatchWorkItem?
    private var keychainRetryID: UUID?
    var onChange: (() -> Void)?
    var onRead: ((SyncRemoteCache, Date) -> Void)?
    // Actual complete network reads only: never disk load, failed/partial reads or drawing.
    var onActivityRead: ((SyncRemoteCache, Date) -> Void)?
    // Offline race tests only; checkpoints run on q, outside the UI lock.
    var selfTestLoginCheckpoint: ((String) -> Void)?
    private func loginCheckpoint(_ point: String) {
        if CommandLine.arguments.contains("--sync-selftest") { selfTestLoginCheckpoint?(point) }
    }

    private let authOwner: GitHubAuthOwner?
    private var keychainUserAction: GitHubAuthUserAction? // guarded by UI lock
    private var keychainManualRetryPending = false // guarded by UI lock, including queue wait
    // Scheduler owner consumes this delay and rechecks it after wake; no wall-clock conversion.
    var keychainRetryDelay: Double? { authOwner?.keychainRetryDelay() }
    func retryKeychainAccess() {
        guard let owner = authOwner else { return }
        lock.lock()
        guard !keychainManualRetryPending, _ui.phase != .awaitingCode else { lock.unlock(); return }
        let action = GitHubAuthUserAction()
        keychainUserAction = action; keychainManualRetryPending = true; lock.unlock()
        q.async {
            defer { self.lock.lock(); self.keychainManualRetryPending = false; self.lock.unlock() }
            _ = self.projectAuth(owner.retryKeychainAccess(action: action))
        }
    }
    private var capturedAccess: GitHubAuthAccess?
    private let transport: SyncHTTP
    private let keychain: SyncKeychain
    private let defaults: UserDefaults
    private let remotePath: String
    private let suppliedMachineId: String?
    private let revokeRecheckDelay: TimeInterval
    private let clock: () -> Date
    private let publisherSnapshot: (() -> C4PublisherSnapshot)?
    private let pollLogPath: String?
    private var validatingSession: (gistId: String, token: String, at: Date, cache: SyncRemoteCache, access: GitHubAuthAccess?, pass: UUID)?
    private(set) var writeFailure: String?
    private var sampledClock = false
    private var observedPass: UUID?
    private var machineIdNeedsSave = false

    init(transport: @escaping SyncHTTP = syncHTTP,
         keychain: SyncKeychain = SecuritySyncKeychain(), defaults: UserDefaults = .standard,
         remotePath: String = SYNC_REMOTE_PATH, machineId: String? = nil, revokeRecheckDelay: TimeInterval = 4,
         authOwner: GitHubAuthOwner? = nil, clock: @escaping () -> Date = { Date() },
         publisherSnapshot: (() -> C4PublisherSnapshot)? = nil, pollLogPath: String? = nil) {
        self.authOwner = authOwner
        self.transport = transport; self.keychain = keychain; self.defaults = defaults
        self.remotePath = remotePath; self.suppliedMachineId = machineId
        self.revokeRecheckDelay = revokeRecheckDelay
        self.clock = clock; self.publisherSnapshot = publisherSnapshot; self.pollLogPath = pollLogPath
        _ui.clockSkew = defaults.object(forKey: "clockSkew") as? Double
        _ui.clockSkewAt = defaults.object(forKey: "clockSkewAt") as? Date
        _ui.login = defaults.string(forKey: "syncLogin")
        _ui.phase = defaults.bool(forKey: "syncRevoked") ? .revoked : (_ui.login == nil ? .off : .on)
        _ui.lastSync = defaults.object(forKey: "syncLastOkAt") as? Date
        _ui.lastAttemptAt = defaults.object(forKey: "syncLastAttemptAt") as? Date
        _ui.lastUploadAt = defaults.object(forKey: "syncPushedAt") as? Date
        _ui.lastError = defaults.string(forKey: "syncLastError")
        _ui.lastErrorAt = defaults.object(forKey: "syncLastErrorAt") as? Date
    }

    var ui: SyncUIState {
        lock.lock()
        var state: SyncUIState = _ui
        let button: RefreshButton = refreshButton
        lock.unlock()
        // Overlay only. A queued click must never persist a progress message.
        if case .connecting = button, state.phase == .on, state.keychainIssue == nil {
            let renewing: Bool = authOwner?.snapshot().state == "renewing"
            if state.authReason != nil || renewing {
                state.authState = "renewing"
                state.authReason = "renewing"
            }
        }
        return state
    }
    func remoteDays() -> [String: [String: [String: DayModelUsage]]] {
        let snapshot = authOwner?.snapshot() // Nonsecret memory snapshot; no credential I/O.
        lock.lock(); defer { lock.unlock() }
        return _ui.phase == .on && syncCacheMatches(_remote, snapshot: snapshot) ? _remote.days : [:]
    }
    func remoteSnapshot() -> SyncRemoteCache {
        let snapshot = authOwner?.snapshot()
        lock.lock(); defer { lock.unlock() }
        return _ui.phase == .on && syncCacheMatches(_remote, snapshot: snapshot) ? _remote : SyncRemoteCache()
    }
    /// `f` runs under the lock — it must not call anything that takes the lock again
    /// (machineList(), ui, remoteDays()); compute those first and capture the values.
    private func setUI(_ f: (inout SyncUIState) -> Void) {
        lock.lock(); f(&_ui); lock.unlock()
        DispatchQueue.main.async { self.onChange?() }
    }

    lazy var machineId: String = {
        if let id = suppliedMachineId { return id }
        if let s = try? String(contentsOfFile: MACHINE_ID_PATH, encoding: .utf8) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        let id = UUID().uuidString.lowercased()
        machineIdNeedsSave = true   // Persist only in a real sync cycle; selftest stays read-only.
        return id
    }()
    lazy var machineName: String = machineTag(setting: defaults.string(forKey: "machineName") ?? "macbook",
                                               hostname: "mac")
    var osName: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion)"
    }

    /// Restore the matching cache in full for offline use. The next successful gist read
    /// replaces it with a fresh merge that excludes stale machines.
    func load() { q.async { self.loadSynchronously() } }

    private func startupRemoteCache(_ data: Data?) -> SyncRemoteCache {
        guard let data = data,
              let cache = try? JSONDecoder().decode(SyncRemoteCache.self, from: data),
              syncCacheMatches(cache, snapshot: authOwner?.snapshot()) else { return SyncRemoteCache() }
        return cache
    }

    /// For isolated callers without a run loop; do not overlap with queued operations.
    func loadSynchronously() {
        let d = defaults
        let cachedData = readRemoteCacheData()
        if let owner = authOwner {
            let result = owner.ensureAccess(reason: "startup")
            let cache = startupRemoteCache(cachedData)
            lock.lock(); _remote = cache; lock.unlock()
            _ = projectAuth(result)
            return
        }
        let cache = startupRemoteCache(cachedData)
        lock.lock(); _remote = cache; lock.unlock()
        // «Revoked» wins over a token still in the Keychain: a confirmed-dead token may stay
        // there when its deletion timed out. Only a new sign-in clears the flag.
        // A missing token with a known login needs a new sign-in; transient Keychain
        // failures stay «on» so the next cycle can retry.
        let phase: SyncPhase
        var keychainError: String? = nil
        let result = readKeychain()
        let itemLeft: Bool
        if case .missing = result { itemLeft = false } else { itemLeft = true }
        if d.bool(forKey: "syncRevoked") { phase = .revoked }
        else {
            if d.string(forKey: "syncLogin") == nil { phase = .off }
            else if case .token = result { phase = .on }
            else {
                if case .missing = result { phase = .revoked } else { phase = .on }
                keychainError = syncKeychainReadError(result)
            }
        }
        let ms = machineList()
        setUI {
            if $0.phase != .awaitingCode { $0.phase = phase }
            $0.login = d.string(forKey: "syncLogin"); $0.machines = ms
            $0.keychainItemLeft = itemLeft
        }
        if let e = keychainError { recordError(e) }
    }

    /// Disk-only redaction runs on q before any account-binding decision. It never
    /// publishes account data or changes which cache may be exposed to the UI.
    private func readRemoteCacheData() -> Data? {
        let url = URL(fileURLWithPath: remotePath)
        guard let original = try? Data(contentsOf: url) else { return nil }
        guard var json = (try? JSONSerialization.jsonObject(with: original)) as? [String: Any],
              let legacyId = json["gistId"] as? String else { return original }
        json.removeValue(forKey: "gistId")
        if json["labelKey"] == nil || json["labelKey"] is NSNull {
            if let key = accountLabelKey(gistId: legacyId) { json["labelKey"] = key }
        }
        do {
            let redacted = try JSONSerialization.data(withJSONObject: json)
            // Do not overwrite a cache replaced since this read, or restore stale data.
            guard try Data(contentsOf: url) == original else { return nil }
            try redacted.write(to: url, options: .atomic)
            return redacted
        } catch {
            recordError(tr("Не удалось обновить кеш синхронизации", "Couldn't update sync cache"))
            return nil
        }
    }

    private func writeRemoteCache(_ cache: SyncRemoteCache) throws {
        let data = try JSONEncoder().encode(cache)
        try data.write(to: URL(fileURLWithPath: remotePath), options: .atomic)
    }

    /// Only nonsecret snapshots reach rendering. All owner/store I/O runs on the sync queue.
    @discardableResult private func projectAuth(_ result: GitHubAuthResult, fromRetry: Bool = false) -> String? {
        guard let owner = authOwner else { return nil }
        let snapshot = owner.snapshot()
        let storePaused: Bool = owner.keychainRetryDelay() != nil
        if case .temporary(let reason) = result, !storePaused {
            // An unrelated temporary failure may have no manifest snapshot.
            if let at = snapshot.retryAt, at.isFinite, !syncShowsKeychainRetry(reason) {
                scheduleAuthRetry(at: at, fromRetry: fromRetry)
            }
        } else {
            cancelAuthRetry()
        }
        setUI { (state: inout SyncUIState) -> Void in state.keychainRetryAvailable = storePaused }
        let ms = machineList()
        switch result {
        case .ready(let access):
            capturedAccess = access
            if let login = snapshot.login { defaults.set(login, forKey: "syncLogin") }
            defaults.set(false, forKey: "syncRevoked")
            setUI { state in
                if state.phase != .awaitingCode { state.phase = .on }
                state.login = snapshot.login; state.authState = snapshot.state
                state.authReason = snapshot.reason; state.keychainItemLeft = true; state.machines = ms
            }
            return access.token
        case .signedOut:
            capturedAccess = nil
            setUI {
                if $0.phase != .awaitingCode { $0.phase = .off }
                $0.authState = "signedOut"; $0.authReason = snapshot.reason
                $0.keychainItemLeft = snapshot.cleanupPending; $0.login = nil
                $0.error = snapshot.cleanupPending ? githubAuthMessage("cleanup_pending", language: appLang()) : nil
            }
        case .temporary(let reason), .actionRequired(let reason):
            capturedAccess = nil
            // An old transient gist retry must not compete with auth recovery.
            retryWork?.cancel()
            retryWork = nil
            let action: Bool
            if case .actionRequired = result { action = true } else { action = false }
            setUI {
                if $0.phase != .awaitingCode { $0.phase = action ? .revoked : .on }
                $0.login = snapshot.login ?? $0.login; $0.authState = snapshot.state
                $0.authReason = reason; $0.keychainItemLeft = snapshot.hasCredential; $0.machines = ms
            }
            recordError(githubAuthMessage(reason, language: appLang()))
        }
        return nil
    }

    private func machineList() -> [SyncMachine] {
        let snapshot = authOwner?.snapshot()
        lock.lock(); let r = syncCacheMatches(_remote, snapshot: snapshot) ? _remote : SyncRemoteCache(); lock.unlock()
        let pushed = defaults.object(forKey: "syncPushedAt") as? Date
        var out = [SyncMachine(name: machineName, os: osName, updated: pushed, isSelf: true)]
        out += r.machines.sorted { $0.name < $1.name }.map { SyncMachine(name: $0.name, os: $0.os, updated: $0.updated, isSelf: false) }
        return out
    }

    private func gh(_ path: String, _ method: String = "GET", token: String, body: Any? = nil) -> (status: Int, json: Any?, headers: [String: String], err: String?) {
        let c = URLComponents(string: path)
        let url = c?.scheme == nil && c?.host == nil && path.first == "/" ? "https://api.github.com" + path : path
        guard syncAPIOrigin(url) else { return (0, nil, [:], "GitHub API origin required") }
        let currentToken: String
        if let owner = authOwner {
            guard let value = projectAuth(owner.ensureAccess(reason: "api")) else { return (0, nil, [:], "Sign-in unavailable") }
            currentToken = value
        } else { currentToken = token }
        var h = ["Authorization": "Bearer \(currentToken)", "Accept": "application/vnd.github+json",
                 "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "ClaudeCodexLimits"]
        var data: Data? = nil
        if let b = body { data = try? JSONSerialization.data(withJSONObject: b); h["Content-Type"] = "application/json" }
        let r = transport(url, method, h, data, 20)
        observeGitHubClock(r.headers)
        if r.err == syncBodyTooLarge || (r.data?.count ?? 0) > syncMaxGistBody {
            // PATCH needs only the confirmed status, never its potentially huge echo.
            if method == "PATCH", (200..<300).contains(r.status) { return (r.status, nil, r.headers, nil) }
            return (0, nil, r.headers, syncBodyTooLarge)
        }
        return (r.status, r.data.flatMap { try? JSONSerialization.jsonObject(with: $0) }, r.headers, r.err)
    }

    /// No bearer/cookies are carried across hops. Refusals are file-level failures.
    private func readRaw(_ raw: String, cap: Int, deadline: Date) -> (reply: SyncHTTPResult, refused: Bool) {
        var url = raw
        for hop in 0...3 {
            guard syncRawURL(url) else { return ((0, nil, "Raw URL refused", [:]), true) }
            let remaining = deadline.timeIntervalSince(clock())
            guard remaining > 0 else { return ((0, nil, "Raw read deadline exceeded", [:]), false) }
            let reply = transport(url, "GET", ["User-Agent": "ClaudeCodexLimits", syncBodyLimitHeader: String(cap)], nil, min(20, remaining))
            guard (300..<400).contains(reply.status) else { return (reply, false) }
            let headers = GitHubSync.normalizedHeaders(reply.headers)
            guard hop < 3, [301, 302, 303, 307, 308].contains(reply.status),
                  let location = headers["location"],
                  location.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value < 127 }),
                  let next = URL(string: location, relativeTo: URL(string: url))?.absoluteURL.absoluteString,
                  syncRawURL(next) else { return (reply, true) }
            url = next
        }
        return ((0, nil, "Raw redirect refused", [:]), true)
    }

    private func rejectedRaw(now: Date) -> [String: Double] {
        let stored = defaults.dictionary(forKey: "syncRejectedRaw") ?? [:]
        var result: [String: Double] = [:]
        for (key, value) in stored {
            guard key.count == 16, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let time = value as? Double, time.isFinite,
                  time <= now.timeIntervalSince1970, time > now.timeIntervalSince1970 - 86400 else { continue }
            result[key] = time
        }
        return result
    }

    private func rejectRaw(_ raw: String, in rejected: inout [String: Double], now: Date) {
        let key = SHA256.hash(data: Data(raw.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        rejected[key] = now.timeIntervalSince1970
        while rejected.count > 64 {
            guard let oldest = rejected.keys.min(by: { (rejected[$0] ?? 0, $0) < (rejected[$1] ?? 0, $1) }) else { break }
            rejected.removeValue(forKey: oldest)
        }
        defaults.set(rejected, forKey: "syncRejectedRaw")
    }

    // MARK: sign-in (OAuth Device Flow)

    func startLogin() {
        let attempt = GitHubAuthLoginAttempt()
        var accepted = false
        setUI {
            guard $0.phase != .awaitingCode, !keychainManualRetryPending else { return }
            keychainUserAction = attempt.action
            loginID = attempt.id; $0.prepareForGitHubLogin()
            accepted = true
        }
        if accepted { q.async { () -> Void in
            self.cancelAuthRetry()
            if githubKeychainIssue(forMessage: self.defaults.string(forKey: "syncLastError")) != nil {
                self.defaults.removeObject(forKey: "syncLastError"); self.defaults.removeObject(forKey: "syncLastErrorAt")
            }
            self.runLogin(attempt)
        } }
    }
    private var cancelledLoginPhase: SyncPhase {
        defaults.bool(forKey: "syncRevoked") || defaults.string(forKey: "syncLogin") != nil ? .revoked : .off
    }
    func cancelLogin() {
        var cancelledID: UUID?
        setUI {
            guard let id = loginID else { return }
            cancelledID = id
            let phase = cancelledLoginPhase
            keychainUserAction?.cancel()
            loginID = nil; $0.phase = phase; $0.userCode = nil
        }
        if let cancelledID = cancelledID, let owner = authOwner { q.async {
            // This cancellation also belongs to the captured attempt, never to
            // whichever login happened to reach the serial queue in the meantime.
            guard let captured = self.loginEpoch, captured.id == cancelledID else { return }
            _ = owner.cancelLogin(epoch: captured.epoch)
            _ = self.projectAuth(owner.ensureAccess(reason: "cancel"))
        } }
    }
    private func loginIsCurrent(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }; return loginID == id
    }
    private func loginFailed(_ id: UUID, _ error: String) {
        if let owner = authOwner, let captured = loginEpoch, captured.id == id {
            _ = owner.abortLogin(epoch: captured.epoch)
        }
        let phase = cancelledLoginPhase
        let keychainPaused = authOwner?.keychainRetryDelay() != nil
        let snapshot = authOwner?.snapshot()
        setUI {
            guard loginID == id else { return }
            loginID = nil; $0.phase = phase; $0.userCode = nil; $0.error = error
            if keychainPaused {
                $0.keychainRetryAvailable = true; $0.authReason = snapshot?.reason
                $0.keychainItemLeft = snapshot?.hasCredential ?? $0.keychainItemLeft
                $0.error = githubAuthMessage(snapshot?.reason ?? "unreachable", language: appLang())
            }
        }
    }
    private func form(_ url: String, _ fields: [String: String]) -> [String: Any]? {
        guard syncOAuthEndpoint(url) else { return nil }
        let body = fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0.value)" }.joined(separator: "&")
        let r = transport(url, "POST", ["Accept": "application/json", "User-Agent": "ClaudeCodexLimits",
                                                  "Content-Type": "application/x-www-form-urlencoded"], Data(body.utf8), 15)
        guard (200..<300).contains(r.status), r.err == nil,
              (r.data?.count ?? 0) <= syncMaxGistBody else { return nil }
        return r.data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }
    private func runLogin(_ attempt: GitHubAuthLoginAttempt) {
        let id = attempt.id
        guard loginIsCurrent(id) else { return }
        let authEpoch = authOwner?.beginLogin(action: attempt.action)
        loginEpoch = authEpoch.map { (id: id, epoch: $0) }
        // Quiet I/O may have outlived cancellation. Recheck BEFORE clearing saved
        // UI/cache/defaults or asking GitHub for a device code.
        guard loginIsCurrent(id) else {
            if let epoch = authEpoch { _ = authOwner?.cancelLogin(epoch: epoch) }
            return
        }
        if authOwner != nil && authEpoch == nil {
            loginFailed(id, githubAuthMessage("storage_unavailable", language: appLang())); return
        }
        if authEpoch != nil {
            // An explicit account change cannot reuse another account's gist or totals,
            // including while a durably saved candidate waits for identity validation.
            for key in ["syncLogin", "syncGistId", "syncPushHash", "syncMetaHash", "syncHeartbeatAt", "syncDiscoveredAt", "syncPushedAt", "syncLastOkAt", "syncRevoked"] { defaults.removeObject(forKey: key) }
            lock.lock(); _remote = SyncRemoteCache(); lock.unlock()
            try? FileManager.default.removeItem(atPath: remotePath)
            setUI { $0.login = nil; $0.machines = []; $0.lastSync = nil; $0.lastUploadAt = nil }
        }
        guard loginIsCurrent(id) else { return }
        guard let j = form("https://github.com/login/device/code", ["client_id": GITHUB_CLIENT_ID, "scope": "gist offline_access"]),
              let deviceCode = j["device_code"] as? String, let userCode = j["user_code"] as? String else {
            loginFailed(id, tr("GitHub не ответил. Попробуйте ещё раз.", "GitHub didn't answer. Try again."))
            return
        }
        guard loginIsCurrent(id) else { return }
        // Do not open an issuer-supplied arbitrary URL.
        verifyURL = "https://github.com/login/device"
        var interval = (j["interval"] as? Double) ?? 5
        let deadline = Date().addingTimeInterval((j["expires_in"] as? Double) ?? 900)
        setUI { if loginID == id { $0.userCode = userCode } }
        while loginIsCurrent(id), Date() < deadline {
            Thread.sleep(forTimeInterval: interval)
            guard loginIsCurrent(id) else { return }
            guard let t = form("https://github.com/login/oauth/access_token",
                               ["client_id": GITHUB_CLIENT_ID, "device_code": deviceCode,
                                "grant_type": "urn:ietf:params:oauth:grant-type:device_code"]) else { continue }
            guard loginIsCurrent(id) else { return }
            if let owner = authOwner, let epoch = authEpoch, t["access_token"] != nil || t["refresh_token"] != nil {
                let result = owner.completeLogin(response: t, epoch: epoch, isCurrent: { self.loginIsCurrent(id) })
                guard loginIsCurrent(id) else { _ = owner.cancelLogin(epoch: epoch); return }
                setUI { loginID = nil; $0.userCode = nil; $0.error = nil; $0.phase = .on }
                if projectAuth(result) != nil { syncBody(force: true) }
                return
            }
            if let token = t["access_token"] as? String {
                let me = gh("/user", token: token)
                // Cancellation while /user was in flight must never save the issued token.
                guard loginIsCurrent(id) else { return }
                guard me.status == 200, let login = (me.json as? [String: Any])?["login"] as? String, !login.isEmpty else {
                    loginFailed(id, tr("GitHub не ответил. Попробуйте ещё раз.", "GitHub didn't answer. Try again."))
                    return
                }
                guard loginIsCurrent(id) else { return }
                let saved = writeKeychain(token, userInitiated: true)
                // A cancelled login may have written a token without publishing syncLogin.
                // Never delete a newer login's token, and never do Keychain work in setUI.
                func removeUnpublishedToken() {
                    // Without a published login, the serial queue owns any leftover item.
                    if defaults.string(forKey: "syncLogin") != nil {
                        switch readKeychain(userInitiated: true) {
                        case .token(let s) where s == token: break
                        case .missing:
                            setUI { $0.keychainItemLeft = false }; return
                        case .token, .timedOut, .failure:
                            setUI { $0.keychainItemLeft = true }; return
                        }
                    }
                    let result = deleteKeychain(userInitiated: true)
                    setUI { $0.keychainItemLeft = result != .success && result != .missing }
                }
                loginCheckpoint("afterWrite")
                guard loginIsCurrent(id) else { removeUnpublishedToken(); return }
                let verified = saved == .success ? readKeychain(userInitiated: true) : .missing
                loginCheckpoint("afterRead")
                guard loginIsCurrent(id) else { removeUnpublishedToken(); return }
                guard saved == .success, case .token(let stored) = verified, stored == token else {
                    loginFailed(id, saved == .timedOut ? syncKeychainTimeout() : tr("Не удалось сохранить вход в Связку ключей.", "Couldn't save the sign-in to the Keychain."))
                    return
                }
                let d = defaults
                let ms = machineList()
                var published = false
                loginCheckpoint("beforePublish")
                setUI {
                    guard loginID == id else { return }
                    d.set(login, forKey: "syncLogin"); d.set(false, forKey: "syncRevoked")
                    loginID = nil; $0.phase = .on; $0.login = login; $0.userCode = nil; $0.error = nil; $0.machines = ms
                    $0.keychainItemLeft = true; published = true
                }
                guard published else { removeUnpublishedToken(); return }
                syncBody(force: true)
                return
            }
            switch t["error"] as? String {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            case "access_denied":
                loginFailed(id, tr("Вход отклонён в GitHub.", "Sign-in was declined on GitHub."))
                return
            default:
                loginFailed(id, tr("Код устарел. Попробуйте ещё раз.", "The code expired. Try again."))
                return
            }
        }
        loginFailed(id, tr("Код устарел. Попробуйте ещё раз.", "The code expired. Try again."))
    }

    func logout() {
        setUI { _ in keychainUserAction?.cancel(); loginID = nil }
        q.async { () -> Void in
            if let owner = self.authOwner {
                let result = owner.logoutDetailed()
                guard result.accessDisabled else { self.recordError(githubAuthMessage("storage_unavailable", language: appLang())); return }
                self.cancelAuthRetry()
                // Physical deletion can remain pending while the durable tombstone already
                // disables every old ref. A fresh explicit login uses a new epoch/ref.
            }
            let result = self.authOwner == nil ? self.deleteKeychain(userInitiated: true) : .success
            guard result == .success || result == .missing else {
                self.recordError(result == .timedOut ? syncKeychainTimeout() : tr("Не удалось удалить вход из Связки ключей", "Couldn't delete the sign-in from Keychain"))
                return
            }
            let d = self.defaults
            for k in ["syncLogin", "syncGistId", "syncPushHash", "syncMetaHash", "syncHeartbeatAt", "syncPushedAt", "syncRevoked", "syncDiscoveredAt", "syncLastOkAt", "syncLastAttemptAt", "syncLastError", "syncLastErrorAt", "syncRejectedRaw"] { d.removeObject(forKey: k) }
            self.lock.lock(); self._remote = SyncRemoteCache(); self.lock.unlock()
            try? FileManager.default.removeItem(atPath: self.remotePath)
            self.setUI { $0 = SyncUIState() }
            if self.authOwner != nil { _ = self.projectAuth(.signedOut) }
        }
    }

    private func recordError(_ message: String) {
        let now = clock()
        defaults.set(message, forKey: "syncLastError"); defaults.set(now, forKey: "syncLastErrorAt")
        let pushed = defaults.object(forKey: "syncPushedAt") as? Date
        setUI { $0.lastError = message; $0.lastErrorAt = now; $0.lastUploadAt = pushed }
    }

    private func keychainTimedOut() {
        keychainBackoffUntil = clock().addingTimeInterval(SYNC_KEYCHAIN_BACKOFF)
        recordError(syncKeychainTimeout())
    }

    private func readKeychain(userInitiated: Bool = false) -> SyncKeychainRead {
        guard userInitiated || clock() >= keychainBackoffUntil else { return .timedOut }
        let result = keychain.read()
        if userInitiated {
            switch result {
            case .token, .missing: keychainBackoffUntil = .distantPast
            default: break
            }
        }
        if case .timedOut = result { keychainTimedOut() }
        return result
    }

    private func writeKeychain(_ token: String, userInitiated: Bool = false) -> SyncKeychainStatus {
        guard userInitiated || clock() >= keychainBackoffUntil else { return .timedOut }
        let result = keychain.write(token)
        if userInitiated && result == .success { keychainBackoffUntil = .distantPast }
        if result == .timedOut { keychainTimedOut() }
        return result
    }

    private func deleteKeychain(userInitiated: Bool = false) -> SyncKeychainStatus {
        guard userInitiated || clock() >= keychainBackoffUntil else { return .timedOut }
        let result = keychain.delete()
        if userInitiated && (result == .success || result == .missing) { keychainBackoffUntil = .distantPast }
        if result == .timedOut { keychainTimedOut() }
        return result
    }

    /// Two `GET /user` calls answered 401 with `token`. The Keychain item is
    /// deleted only when it still holds exactly that token; a different token there means a
    /// newer sign-in, so nothing is revoked and the next cycle uses it.
    private func revoked(token: String) {
        let current = readKeychain()
        if case .token(let stored) = current, stored != token {
            recordError(syncKeychainReadError(current)); return
        }
        // Persist the revoked state and publish the phase before a potentially slow delete.
        let d = defaults
        d.set(true, forKey: "syncRevoked"); d.removeObject(forKey: "syncGistId"); d.removeObject(forKey: "syncPushHash")
        d.removeObject(forKey: "syncDiscoveredAt")
        setUI { $0.phase = .revoked; $0.keychainItemLeft = true }
        var note = tr("Вход в GitHub отозван", "GitHub sign-in revoked")
        recordError(note)
        var itemLeft = true
        switch current {
        case .token:
            let result = deleteKeychain()
            itemLeft = result != .success && result != .missing
            if result != .success && result != .missing {
                note += " · " + (result == .timedOut ? syncKeychainTimeout() : tr("не удалось удалить вход из Связки ключей", "couldn't delete the sign-in from Keychain"))
            }
        case .missing:
            itemLeft = false
        case .timedOut, .failure:
            // Can't tell which token is stored, so it stays; syncRevoked keeps it unused.
            note += " · " + syncKeychainReadError(current)
        }
        setUI { $0.keychainItemLeft = itemLeft }
        recordError(note)
    }

    /// true = stop this cycle. A gist 401 alone never proves token revocation.
    private func handle(_ status: Int, headers: [String: String] = [:], request: String, token: String?) -> Bool {
        if status == 0 || (500...599).contains(status) { transientFailure = true }
        if status == 401, let token = token {
            if let owner = authOwner, let access = capturedAccess, access.refreshable {
                let result = owner.ensureAccess(reason: "unauthorized")
                if projectAuth(result) != nil { transientFailure = true }
                return true
            }
            var me = gh("/user", token: token)
            if me.status == 401 {
                Thread.sleep(forTimeInterval: revokeRecheckDelay)
                me = gh("/user", token: token)
            }
            switch me.status {
            case 200: recordError(tr("401 на \(request), вход подтверждён", "401 on \(request), sign-in confirmed"))
            case 401:
                if let owner = authOwner, let access = capturedAccess, access.epoch != "legacy" {
                    _ = owner.confirmedUnauthorized(access)
                    _ = projectAuth(.actionRequired("revoked"))
                } else { revoked(token: token) }
            default:
                // Couldn't confirm either way (network, 5xx, rate limit): keep the token, retry.
                if me.status == 0 || (500...599).contains(me.status) { transientFailure = true }
                applyBackoff(me.status, headers: me.headers)
                recordError(tr("401 на \(request), проверка входа не прошла (\(GitHubSync.statusText(me.status, headers: me.headers)))",
                               "401 on \(request), sign-in check failed (\(GitHubSync.statusText(me.status, headers: me.headers)))"))
            }
            return true
        }
        applyBackoff(status, headers: headers)
        guard status == 200 || status == 201 else {
            let detail = GitHubSync.statusText(status, headers: headers)
            recordError("\(request): \(detail)"); return true
        }
        return false
    }

    /// Status for a human: 0 is a transport failure (no network, timeout), not an HTTP code.
    static func statusText(_ status: Int, headers: [String: String] = [:]) -> String {
        if status == 403 && !rateLimited(status, headers: headers) { return tr("доступ запрещён (403)", "access denied (403)") }
        return status == 0 ? tr("нет связи с GitHub", "no connection to GitHub") : tr("ответ \(status)", "HTTP \(status)")
    }

    private static func normalizedHeaders(_ headers: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in headers { result[key.lowercased()] = value.trimmingCharacters(in: .whitespacesAndNewlines) }
        return result
    }

    private static func rateLimited(_ status: Int, headers: [String: String]) -> Bool {
        let h = normalizedHeaders(headers)
        return status == 429 || (status == 403 && (h["retry-after"] != nil || h["x-ratelimit-remaining"] == "0"))
    }

    private func applyBackoff(_ status: Int, headers: [String: String]) {
        guard GitHubSync.rateLimited(status, headers: headers) else { return }
        let h = GitHubSync.normalizedHeaders(headers), now = clock()
        var delay: TimeInterval = 15 * 60
        if let raw = h["retry-after"], let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
            delay = seconds
        } else if h["x-ratelimit-remaining"] == "0", let raw = h["x-ratelimit-reset"],
                  let reset = Double(raw), reset.isFinite, reset >= 0 {
            delay = max(0, reset - now.timeIntervalSince1970)
        }
        backoffUntil = now.addingTimeInterval(min(delay, 60 * 60))
    }

    // Only q mutates this slot. A second observation of the same deadline must
    // not keep pushing the work out (e.g. several sync requests at startup).
    private func cancelAuthRetry() {
        authRetry?.work.cancel()
        authRetry = nil
    }

    private func scheduleAuthRetry(at deadline: Double, fromRetry: Bool) {
        guard let owner = authOwner, authRetry?.at != deadline else { return }
        cancelAuthRetry()
        let now: Double = owner.dependencies.clock()
        let remaining: Double = deadline - now + 0.5
        let floor: Double = fromRetry ? 10 : 1
        let delay: Double = remaining.isFinite ? min(600, max(floor, remaining)) : 600
        let work: DispatchWorkItem = DispatchWorkItem { [weak self] () -> Void in
            guard let self = self, self.authRetry?.at == deadline else { return }
            self.authRetry = nil
            guard self.ui.phase == .on, self.keychainRetryDelay == nil else { return }
            self.syncBody(force: false, elapsedRetryAt: deadline)
        }
        authRetry = (deadline, work)
        if let schedule = authRetryScheduler {
            schedule(delay, work)
        } else {
            q.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    // One relative deadline on the existing serial sync queue; UI changes only
    // request a recheck. Stale/cancelled callbacks cannot admit another pass.
    func recheckKeychainRetry(afterWake: Bool = false) {
        q.async { () -> Void in
            // workspaceDidWake already requests a full sync after network warmup.
            // It re-reads retryAt, including time spent asleep.
            if afterWake { self.cancelAuthRetry() }
            self.updateKeychainRetry(force: afterWake)
        }
    }

    private func updateKeychainRetry(fired: Bool = false, force: Bool = false) {
        let decision = keychainRetryDeadline.update(
            remaining: keychainRetryDelay,
            now: authOwner?.dependencies.monotonicClock() ?? 0,
            fired: fired, force: force,
            storeIdle: authOwner?.dependencies.storeIdle() ?? true)
        if decision == .keep { return }
        keychainRetryWork?.cancel(); keychainRetryWork = nil; keychainRetryID = nil
        switch decision {
        case .cancel, .keep: break
        case .arm(let delay):
            let id = UUID()
            keychainRetryID = id
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.keychainRetryID == id else { return }
                self.keychainRetryWork = nil; self.keychainRetryID = nil
                self.updateKeychainRetry(fired: true)
            }
            keychainRetryWork = work
            q.asyncAfter(deadline: .now() + delay, execute: work)
        case .retry:
            // Existing recovery/sync path owns single flight and network backoff.
            // No manual bypass. A still-zero owner delay gets a bounded recheck.
            syncBody(force: false)
            updateKeychainRetry()
        }
    }

    // MARK: push + pull

    private func buttonClock() -> Double {
        authOwner?.dependencies.monotonicClock() ?? ProcessInfo.processInfo.systemUptime
    }

    // Reserve synchronously, before queueing any work, so a slow first click
    // cannot turn subsequent clicks into a backlog on the serial queue.
    fileprivate func reserveRefresh() -> Bool {
        let now: Double = buttonClock()
        let epoch: String? = authOwner?.snapshot().epoch
        lock.lock(); defer { lock.unlock() }
        guard _ui.phase == .on, case .idle(let previous) = refreshButton, now - previous >= 5 else { return false }
        refreshButton = .connecting(epoch: epoch)
        DispatchQueue.main.async { () -> Void in self.onChange?() }
        return true
    }

    func refreshNow(reader: RemoteManualRefreshController? = nil) {
        guard reserveRefresh() else { return }
        finishRefresh(completion: reader?.trackRefresh())
    }

    // The controller can finish before reading, after just the GET, or after
    // its own announcement/result writes. Complete only the missing work.
    fileprivate func finishRefresh(unwrittenPass: UUID? = nil, completion: ((Bool) -> Void)? = nil) {
        q.async { () -> Void in
            self.lock.lock()
            let button: RefreshButton = self.refreshButton
            self.lock.unlock()
            var readable: Bool = false
            switch button {
            case .idle: break
            case .connecting:
                self.syncBody(force: true, manualRefresh: true)
            case .syncing:
                if let pass = unwrittenPass, self.validatingSession?.pass == pass, self.clock() >= self.backoffUntil {
                    _ = self.writePublisher(passId: pass)
                }
            }
            self.setUI { (_: inout SyncUIState) -> Void in
                if case .syncing(let start, let didRead) = self.refreshButton {
                    readable = didRead
                    self.refreshButton = .idle(start)
                }
            }
            if let completion = completion {
                let result: Bool = readable
                DispatchQueue.main.async { () -> Void in completion(result) }
            }
        }
    }

    func syncNow(force: Bool = false, mode: SyncMode = .full, deferWrite: Bool = false, passId: UUID? = nil,
                 manualRefresh: Bool = false, completion: ((SyncOutcome) -> Void)? = nil) {
        q.async { () -> Void in
            let allowRetry: Bool = mode == .full && !deferWrite
            self.syncBody(force: force, allowRetry: allowRetry, mode: mode, deferWrite: deferWrite,
                          passId: passId, manualRefresh: manualRefresh) { (outcome: SyncOutcome) -> Void in
                if let completion = completion { DispatchQueue.main.async { () -> Void in completion(outcome) } }
            }
        }
    }
    func readNow(completion: @escaping (Bool) -> Void) {
        syncNow(mode: .readOnly) { outcome in
            completion(outcome.readable)
        }
    }
    func readSynchronously() -> Bool {
        syncSynchronously(mode: .readOnly).readable
    }
    @discardableResult func syncSynchronously(force: Bool = false, mode: SyncMode = .full,
                                               deferWrite: Bool = false, passId: UUID? = nil) -> SyncOutcome {
        var outcome = SyncOutcome.failed
        syncBody(force: force, allowRetry: false, mode: mode, deferWrite: deferWrite, passId: passId) { outcome = $0 }
        return outcome
    }
    private func publisherInput() -> C4PublisherSnapshot {
        if let snapshot = publisherSnapshot { return snapshot() }
        if CommandLine.arguments.contains(where: { $0.contains("selftest") || $0.contains("preview") }) {
            // Existing C1 fixtures may publish UsageLogs' explicit in-memory preview,
            // but never inspect CLI identities or account-bound files.
            return C4PublisherSnapshot(days: snapshotJSON().days, accountByDay: [:], localId: nil,
                codex: LimitData(present: false), poll: AutoPollState())
        }
        let ids = readLocalAccountIds(products: ["codex"]), index = UsageLogs.shared.snapshot()
        let state = ids["codex"].map { c4ProductionStore.state($0) } ?? C4TickState()
        return C4PublisherSnapshot(days: snapshotJSON().days, accountByDay: index.accountByDay ?? [:],
            localId: ids["codex"], codex: c4StoredReading(state), poll: state.poll,
            attemptKind: state.attemptKind, automatic: autoPollEnabled())
    }
    private func snapshotJSON() -> (days: [String: Any], hash: String) {
        let index = UsageLogs.shared.snapshot()
        let cutoff = dayKey(clock().addingTimeInterval(-SYNC_KEEP_DAYS * 86400))
        var days: [String: Any] = [:]
        for (product, byDay) in index.days where productEnabled(product, defaults: defaults) {
            var pd: [String: Any] = [:]
            for (day, byModel) in byDay where day >= cutoff {
                var md: [String: Any] = [:]
                for (model, usage) in byModel {
                    md[model] = ["input": usage.input, "output": usage.output, "cacheRead": usage.cacheRead,
                        "cacheWrite5m": usage.cacheWrite5m, "cacheWrite1h": usage.cacheWrite1h, "turns": usage.turns]
                }
                pd[day] = md
            }
            days[product] = pd
        }
        let file: [String: Any] = ["days": days]
        return (days, c4Fingerprints(file).push)
    }
    private func machineFile(_ days: [String: Any]? = nil) -> String {
        var input = publisherInput()
        if let days = days { input.days = days }
        let object = machineObject(input, gistId: defaults.string(forKey: "syncGistId"))
        let bytes = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: bytes, as: UTF8.self)
    }
    private func machineObject(_ input: C4PublisherSnapshot, gistId: String?) -> [String: Any] {
        var object = c4MachineFile(days: input.days, accountByDay: input.accountByDay, localId: input.localId, codex: input.codex,
            poll: input.poll, gistId: gistId, machineId: machineId, machineName: machineName, osName: osName,
            now: clock(), attemptKind: input.attemptKind, automatic: input.automatic)
        object["captions"] = remoteCaptionWire(localAccountCaptions(defaults: defaults), now: clock())
        return object
    }
    private func publisherEvent(_ event: [String: Any]) {
        if let path = pollLogPath { _ = appendPollLog([event], path: path) }
        else if !CommandLine.arguments.contains(where: { $0.contains("selftest") || $0.contains("preview") }) { _ = appendPollLog([event]) }
    }
    private func observeGitHubClock(_ headers: [String: String]) {
        guard !sampledClock, let raw = headers.first(where: { $0.key.lowercased() == "date" })?.value else { return }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let server = formatter.date(from: raw) else { return }
        sampledClock = true
        let now = clock(), skew = server.timeIntervalSince(now)
        defaults.set(skew, forKey: "clockSkew"); defaults.set(now, forKey: "clockSkewAt")
        setUI { $0.clockSkew = skew; $0.clockSkewAt = now }
        if abs(skew) > 60 { publisherEvent(["ev": "clock_skew", "ts": now.timeIntervalSince1970, "seconds": skew]) }
    }
    private func writePublisher(passId: UUID? = nil) -> SyncOutcome {
        writeFailure = nil
        guard let session = validatingSession, defaults.string(forKey: "syncGistId") == session.gistId,
              ui.phase == .on, clock().timeIntervalSince(session.at) >= 0,
              clock().timeIntervalSince(session.at) <= 120 else { writeFailure = "stale"; return .failed }
        if let passId = passId, passId != session.pass { writeFailure = "busy"; return .failed }
        let object = machineObject(publisherInput(), gistId: session.gistId), hashes = c4Fingerprints(object)
        let now = clock(), pushed = defaults.object(forKey: "syncPushedAt") as? Date ?? .distantPast
        let heartbeat = defaults.object(forKey: "syncHeartbeatAt") as? Date ?? .distantPast
        let due = defaults.string(forKey: "syncMetaHash") != hashes.meta
            || (defaults.string(forKey: "syncPushHash") != hashes.push && now.timeIntervalSince(pushed) >= 570)
            || now.timeIntervalSince(heartbeat) >= 600
        guard due else { return .success(session.cache) }
        guard let bytes = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), bytes.count <= syncMaxMachineBody else { return .failed }
        let body: [String: Any] = ["files": ["machine-\(machineId).json": ["content": String(decoding: bytes, as: UTF8.self)]]]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return .failed }
        let headers = ["Authorization": "Bearer \(session.token)", "Accept": "application/vnd.github+json",
            "Content-Type": "application/json", "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "ClaudeCodexLimits"]
        var response: SyncHTTPResult = (0, nil, "stale identity", [:])
        var dispatched = false
        let request = {
            let age = self.clock().timeIntervalSince(session.at)
            guard age >= 0 && age <= 120, self.defaults.string(forKey: "syncGistId") == session.gistId,
                  self.validatingSession?.pass == session.pass else { self.writeFailure = "stale"; return }
            dispatched = true
            response = self.transport("https://api.github.com/gists/\(session.gistId)", "PATCH", headers, payload, 20)
        }
        // A write-only continuation may never rotate/revalidate auth behind its
        // caller's back. Fence the exact GET issuance through dispatch of PATCH.
        if let owner = authOwner {
            guard let access = session.access, owner.withCurrentAccess(access, request) else { validatingSession = nil; return .failed }
        } else {
            guard case .token(let current) = keychain.read(), current == session.token else { validatingSession = nil; return .failed }
            request()
        }
        guard dispatched else { return .failed }
        observeGitHubClock(response.headers)
        if response.status == 404 {
            for key in ["syncGistId", "syncPushHash", "syncMetaHash", "syncHeartbeatAt", "syncDiscoveredAt"] { defaults.removeObject(forKey: key) }
            validatingSession = nil
        }
        applyBackoff(response.status, headers: response.headers)
        guard (200..<300).contains(response.status) else {
            recordError("PATCH /gists/{id}: " + GitHubSync.statusText(response.status, headers: response.headers))
            writeFailure = "http"; publisherEvent(["ev": "publish", "ts": now.timeIntervalSince1970, "result": "failed"]); return .failed
        }
        if let owner = authOwner {
            guard let access = session.access, owner.withCurrentAccess(access, {}) else { validatingSession = nil; return .failed }
        } else {
            guard case .token(let current) = keychain.read(), current == session.token else { validatingSession = nil; return .failed }
        }
        defaults.set(hashes.push, forKey: "syncPushHash"); defaults.set(hashes.meta, forKey: "syncMetaHash")
        defaults.set(now, forKey: "syncPushedAt"); defaults.set(now, forKey: "syncHeartbeatAt")
        setUI { $0.lastUploadAt = now }
        publisherEvent(["ev": "publish", "ts": now.timeIntervalSince1970, "result": "ok"])
        return .success(session.cache)
    }

    /// Oldest gist holding the manifest, or nil. Errors are recorded here; `failed` = stop the cycle.
    private func findGist(_ token: String) -> (id: String?, failed: Bool) {
        var best: (id: String, created: String)?
        for page in 1...10 {
            let r = gh("/gists?per_page=100&page=\(page)", token: token)
            if handle(r.status, headers: r.headers, request: "GET /gists?page=\(page)", token: token) { return (nil, true) }
            guard let arr = r.json as? [[String: Any]] else {
                recordError(tr("Некорректный ответ GET /gists", "Invalid GET /gists response")); return (nil, true)
            }
            for g in arr {
                guard syncIsPrivate(g["public"]), let files = g["files"] as? [String: Any], files[SYNC_MANIFEST] != nil,
                      let id = g["id"] as? String else { continue }
                let created = g["created_at"] as? String ?? ""
                if best == nil || created < best!.created { best = (id, created) }
            }
            if arr.count < 100 { break }
        }
        return (best?.id, false)
    }

    private func syncBody(force: Bool, allowRetry: Bool = true, mode: SyncMode = .full, deferWrite: Bool = false, passId: UUID? = nil,
                          elapsedRetryAt: Double? = nil, manualRefresh: Bool = false,
                          completion: ((SyncOutcome) -> Void)? = nil) {
        var outcome = SyncOutcome.failed
        defer { completion?(outcome) }
        if mode == .writeOnly { outcome = writePublisher(passId: passId); return }
        let readOnly = mode == .readOnly, pass = passId ?? UUID()
        if observedPass != pass { sampledClock = false; observedPass = pass }; validatingSession = nil

        let ownedToken: String?
        if manualRefresh {
            lock.lock()
            let button: RefreshButton = refreshButton
            lock.unlock()
            guard case .connecting(let epoch) = button else { return }
            let start: Double = buttonClock()
            defer {
                setUI { (_: inout SyncUIState) -> Void in self.refreshButton = .syncing(start, read: false) }
            }
            guard ui.phase == .on, clock() >= backoffUntil else { return }
            if let epoch = epoch, authOwner?.snapshot().epoch != epoch { return }
            if let owner = authOwner {
                ownedToken = projectAuth(owner.ensureAccess(reason: "manual_refresh"))
            } else { ownedToken = nil }
        } else if let owner = authOwner {
            if let deadline = elapsedRetryAt {
                ownedToken = projectAuth(owner.retryAccess(at: deadline), fromRetry: true)
            } else {
                ownedToken = projectAuth(owner.ensureAccess(reason: "sync"))
            }
        } else { ownedToken = nil }
        if authOwner != nil {
            guard ownedToken != nil, ui.phase != .awaitingCode, clock() >= backoffUntil else { return }
        } else {
            guard ui.phase == .on, clock() >= backoffUntil, clock() >= keychainBackoffUntil else { return }
        }
        let cycleAccess = capturedAccess
        let cycleBinding = authOwner?.snapshot()
        if !readOnly { retryWork?.cancel(); retryWork = nil }
        transientFailure = false
        defer {
            let hasAccess: Bool = authOwner == nil || capturedAccess != nil
            if allowRetry, transientFailure, hasAccess {
                let retry = DispatchWorkItem { [weak self] in self?.syncBody(force: force, allowRetry: false, mode: mode, deferWrite: deferWrite) }
                retryWork = retry
                q.asyncAfter(deadline: .now() + 60, execute: retry)
            }
        }
        let d = defaults, attempt = clock()
        d.set(attempt, forKey: "syncLastAttemptAt")
        setUI { $0.lastAttemptAt = attempt; if $0.firstAttemptAt == nil { $0.firstAttemptAt = attempt } }
        let credential: SyncKeychainRead = ownedToken.map { .token($0) } ?? readKeychain()
        guard case .token(let token) = credential else {
            if case .missing = credential, d.string(forKey: "syncLogin") != nil { setUI { $0.phase = .revoked } }
            recordError(syncKeychainReadError(credential)); return
        }
        let input = readOnly ? nil : publisherInput()
        let snap = (days: input?.days ?? [:], hash: "")
        let myFile = "machine-\(machineId).json"
        if !readOnly && machineIdNeedsSave {
            do {
                try FileManager.default.createDirectory(atPath: DATA_DIR, withIntermediateDirectories: true)
                try (machineId + "\n").write(toFile: MACHINE_ID_PATH, atomically: true, encoding: .utf8)
                machineIdNeedsSave = false
            } catch { /* Keep machineIdNeedsSave set for the next cycle. */ }
        }

        var gistId = d.string(forKey: "syncGistId")
        // Earliest-created wins must keep being applied, not only on first discovery: two
        // machines that each created a gist would otherwise never see each other's files
        // (issue #3). Re-check once a day; on a switch, forget the push hash so our file is
        // written into the gist we moved to.
        if let cur = gistId {
            let last = d.object(forKey: "syncDiscoveredAt") as? Date ?? .distantPast
            if clock().timeIntervalSince(last) > 86400 {
                let f = findGist(token)
                if f.failed { return }
                d.set(clock(), forKey: "syncDiscoveredAt")
                if let id = f.id, id != cur {
                    gistId = id
                    d.set(id, forKey: "syncGistId")
                    for key in ["syncPushHash", "syncMetaHash", "syncHeartbeatAt"] { d.removeObject(forKey: key) }
                }
            }
        }
        if gistId == nil {
            for key in ["syncPushHash", "syncMetaHash", "syncHeartbeatAt"] { d.removeObject(forKey: key) }
            let f = findGist(token)
            if f.failed { return }
            if let id = f.id { gistId = id }
            else {
                guard !readOnly else { return }
                let manifest = "{\"about\":\"https://github.com/ArrivaRUS/claude-codex-limits/blob/main/docs/sync-protocol.md\",\"created\":\"\(ISO8601DateFormatter().string(from: clock()))\",\"schema\":1}"
                let c = gh("/gists", "POST", token: token, body: [
                    "description": "Claude Codex Limits — usage sync (do not edit)", "public": false,
                    "files": [SYNC_MANIFEST: ["content": manifest], myFile: ["content": machineFile(snap.days)]]])
                if handle(c.status, headers: c.headers, request: "POST /gists", token: token) { return }
                guard let id = (c.json as? [String: Any])?["id"] as? String else {
                    recordError(tr("Некорректный ответ POST /gists", "Invalid POST /gists response")); return
                }
                gistId = id
                d.set(snap.hash, forKey: "syncPushHash"); d.set(clock(), forKey: "syncPushedAt")
                // Did another machine create one at the same moment? Converge on the earliest.
                let again = findGist(token)
                if again.failed { return }
                if let a = again.id, a != id {
                    gistId = a
                    for key in ["syncPushHash", "syncMetaHash", "syncHeartbeatAt"] { d.removeObject(forKey: key) }
                }
            }
            d.set(clock(), forKey: "syncDiscoveredAt")
            d.set(gistId, forKey: "syncGistId")
        }
        guard let gid = gistId else { return }

        let validatedAt = clock()
        let g = gh("/gists/\(gid)", token: token)
        if g.status == 404 {
            for key in ["syncGistId", "syncPushHash", "syncMetaHash", "syncHeartbeatAt", "syncDiscoveredAt"] { d.removeObject(forKey: key) }
        }
        if g.err == syncBodyTooLarge {
            recordError(tr("Слишком большой ответ синхронизации (предел 16 МиБ)", "Sync response too large (16 MiB limit)")); return
        }
        if handle(g.status, headers: g.headers, request: "GET /gists/{id}", token: token) { return }
        guard let gist = g.json as? [String: Any], syncIsPrivate(gist["public"]) else {
            // Rediscover on the next cycle; never write into a public/unknown-visibility gist.
            for key in ["syncGistId", "syncPushHash", "syncMetaHash", "syncHeartbeatAt", "syncDiscoveredAt"] { d.removeObject(forKey: key) }
            recordError(tr("Некорректный ответ GET /gists/{id}", "Invalid GET /gists/{id} response"))
            return
        }
        guard let files = gist["files"] as? [String: Any] else {
            recordError(tr("Некорректный ответ GET /gists/{id}", "Invalid GET /gists/{id} response")); return
        }

        var contents: [String: String] = [:]
        let names = files.keys.filter { $0.hasPrefix("machine-") && $0.hasSuffix(".json") }.sorted()
        var readWarning: String? = names.count > 64
            ? tr("Слишком большой ответ синхронизации (предел 64 файла)", "Sync response too large (64 file limit)") : nil
        var total = 0
        let readAt = clock()
        let readDeadline = readAt.addingTimeInterval(syncRawReadDeadline)
        var rejected = rejectedRaw(now: readAt)
        defaults.set(rejected, forKey: "syncRejectedRaw")
        // Read captions from every selected file; mergeV11 excludes own usage/accounts.
        for name in names.prefix(64) {
            guard let f = files[name] as? [String: Any] else { continue }
            guard total < syncMaxTotalBody else {
                readWarning = tr("Слишком большой ответ синхронизации (предел 64 МиБ)", "Sync response too large (64 MiB limit)"); break
            }
            var content = f["content"] as? String
            var countedRawBytes = false
            if (f["truncated"] as? Bool) == true || (content == nil && f["raw_url"] != nil) {
                guard let raw = f["raw_url"] as? String else {
                    recordError(tr("Нет raw_url у усечённого файла", "Truncated file has no raw_url")); return
                }
                let key = SHA256.hash(data: Data(raw.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
                if rejected[key] != nil {
                    readWarning = tr("Файл синхронизации пропущен: raw ранее отклонён", "Sync file skipped: previously refused raw URL"); continue
                }
                guard clock() < readDeadline else {
                    readWarning = tr("Истёк срок чтения файлов синхронизации (60 с)", "Sync file read deadline exceeded (60 s)"); break
                }
                let cap = min(syncMaxMachineBody, syncMaxTotalBody - total)
                let result = readRaw(raw, cap: cap, deadline: readDeadline)
                if result.refused {
                    rejectRaw(raw, in: &rejected, now: readAt)
                    readWarning = tr("Файл синхронизации пропущен: недопустимый raw URL или редирект", "Sync file skipped: invalid raw URL or refused redirect"); continue
                }
                let r = result.reply
                if r.err == syncBodyTooLarge || (r.data?.count ?? 0) > cap {
                    if cap == syncMaxMachineBody { rejectRaw(raw, in: &rejected, now: readAt) }
                    total += cap + 1
                    readWarning = total > syncMaxTotalBody
                        ? tr("Слишком большой ответ синхронизации (предел 64 МиБ)", "Sync response too large (64 MiB limit)")
                        : tr("Слишком большой файл синхронизации (предел 8 МиБ)", "Sync file too large (8 MiB limit)")
                    continue
                }
                let readFailed = r.status == 0 || r.err != nil
                if r.err == "Raw read deadline exceeded" || (readFailed && clock() >= readDeadline) {
                    readWarning = tr("Истёк срок чтения файлов синхронизации (60 с)", "Sync file read deadline exceeded (60 s)"); break
                }
                // HTTP/network failures invalidate the whole read. File-level refusal,
                // limits and the shared deadline have already been handled above.
                if handle(r.status, headers: r.headers, request: "GET raw_url", token: nil) { return }
                if r.err != nil {
                    _ = handle(0, request: "GET raw_url", token: nil); return
                }
                guard r.status == 200 else {
                    recordError(tr("GET raw_url: некорректный ответ чтения файла синхронизации", "GET raw_url: invalid sync file response")); return
                }
                let data = r.data ?? Data()
                total += data.count
                countedRawBytes = true
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else {
                    readWarning = tr("Файл синхронизации пропущен: нечитаемый ответ", "Sync file skipped: unreadable response"); continue
                }
                content = text
            }
            if let c = content {
                let size = c.utf8.count
                if !countedRawBytes { total += size }
                if total > syncMaxTotalBody {
                    readWarning = tr("Слишком большой ответ синхронизации (предел 64 МиБ)", "Sync response too large (64 MiB limit)"); break
                }
                if size > syncMaxMachineBody {
                    readWarning = tr("Слишком большой файл синхронизации (предел 8 МиБ)", "Sync file too large (8 MiB limit)"); continue
                }
                contents[name] = c
            }
        }
        var cache = mergeV11(contents, excluding: machineId, now: readAt)
        cache.labelKey = accountLabelKey(gistId: gid)
        cache.authEpoch = cycleBinding?.epoch; cache.authUserID = cycleBinding?.userID
        let publish = {
            // Both file and memory publication are fenced. A stale callback may neither
            // replace B's durable cache with A's data nor expose A's cached totals in UI.
            if self.authOwner == nil || cycleAccess?.epoch != "legacy" {
                try self.writeRemoteCache(cache)
            }
            self.lock.lock()
            self._remote = cache
            // A later PATCH can fail without invalidating the published read.
            if manualRefresh, case .syncing(let start, _) = self.refreshButton {
                self.refreshButton = .syncing(start, read: true)
            }
            self.lock.unlock()
            let ms = self.machineList()
            let ok = readAt, pushed = d.object(forKey: "syncPushedAt") as? Date
            d.set(ok, forKey: "syncLastOkAt")
            d.removeObject(forKey: "syncLastError"); d.removeObject(forKey: "syncLastErrorAt")
            self.setUI { $0.machines = ms; $0.lastSync = ok; $0.lastUploadAt = pushed; $0.lastError = nil; $0.lastErrorAt = nil }
            if let warning = readWarning { self.recordError(warning) }
        }
        if let owner = authOwner {
            guard let access = cycleAccess, owner.withCurrentAccess(access, publish) else {
                recordError(tr("Вход изменился или кеш недоступен; повторим синхронизацию", "Sign-in changed or cache is unavailable; sync will retry")); return
            }
            // No more authenticated work follows: optional GC cannot close the store
            // gate between this cycle's access check, API calls and publication.
            owner.cleanupRetiredCredentials()
            setUI { $0.keychainRetryAvailable = owner.keychainRetryDelay() != nil }
        } else {
            do { try publish() } catch { return }
        }
        // The auth owner's publication fence has been released. A reader callback may
        // inspect UI/auth state without recursively acquiring that fence.
        onRead?(cache, readAt)
        if readWarning == nil { onActivityRead?(cache, clock()) }
        validatingSession = (gid, token, validatedAt, cache, capturedAccess, pass)
        if !readOnly && !deferWrite {
            outcome = writePublisher(passId: pass)
            if outcome.readable && readWarning != nil { outcome = .partial(cache) }
        } else {
            outcome = readWarning == nil ? .success(cache) : .partial(cache)
        }

    }

    /// Parse other machines' files (name → JSON text) into one summed cache. Pure — no network.
    static func merge(_ contents: [String: String], excluding myId: String, now: Date = Date()) -> SyncRemoteCache {
        var cache = SyncRemoteCache()
        var seen = Set<String>()
        let iso = ISO8601DateFormatter(), fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for name in contents.keys.sorted() {
            guard let c = contents[name] else { continue }
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(c.utf8))) as? [String: Any],
                  syncCount(obj["schema"]) == 1,
                  let m = obj["machine"] as? [String: Any], let id = m["id"] as? String, !id.isEmpty,
                  id != myId, name == "machine-\(id).json", !seen.contains(id) else { continue }
            let updated = (obj["updated"] as? String).flatMap { iso.date(from: $0) ?? fractionalISO.date(from: $0) }
            if obj["updated"] != nil && updated == nil { continue }
            if syncMachineIsStale(updated: updated, now: now) { continue }
            seen.insert(id)
            cache.machines.append(SyncCachedMachine(id: id, name: m["name"] as? String ?? "?", os: m["os"] as? String ?? "", updated: updated))
            guard let days = obj["days"] as? [String: [String: [String: [String: Any]]]] else { continue }
            for (p, byDay) in days {
                for (day, byModel) in byDay {
                    for (model, v) in byModel {
                        guard let input = syncCount(v["input"]), let output = syncCount(v["output"]),
                              let cacheRead = syncCount(v["cacheRead"]), let cacheWrite5m = syncCount(v["cacheWrite5m"]),
                              let cacheWrite1h = syncCount(v["cacheWrite1h"]), let turns = syncCount(v["turns"]) else { continue }
                        let u = DayModelUsage(input: input, output: output, cacheRead: cacheRead,
                                              cacheWrite5m: cacheWrite5m, cacheWrite1h: cacheWrite1h, turns: turns)
                        var cur = cache.days[p, default: [:]][day, default: [:]][model, default: DayModelUsage()]
                        cur.add(u)
                        cache.days[p, default: [:]][day, default: [:]][model] = cur
                    }
                }
            }
        }
        return cache
    }
    /// Test seam: the file this machine would write, and the merge of arbitrary files.
    func selfTestFile() -> String { machineFile() }
    func setRemoteForPreview(_ c: SyncRemoteCache) { lock.lock(); _remote = c; _ui.phase = .on; lock.unlock() }
}

/// Local index plus every other machine's days from the gist — what the history draws from.
func mergedUsageIndex(_ sync: GitHubSync = .shared) -> UsageIndex {
    historyUsageIndex(local: UsageLogs.shared.snapshot(), remote: sync.remoteSnapshot())
}

/// Select data and its identity together, including the second selection against disk cache.
/// A failed request's current login cannot identify readings from rollout/legacy cache.
func readerQuotaCompletion(_ response: LimitData, previous: LimitData, previousId: String?,
                           readingId: String?, cached: LimitData? = nil) -> (data: LimitData, id: String?) {
    func select(_ current: (data: LimitData, id: String?), old: LimitData, oldId: String?) -> (data: LimitData, id: String?) {
        // These are quotaSelectSnapshot's exact previous-selection conditions. Equal
        // values/timestamps do not prove provenance: ties belong to the new result.
        let oldIsNewer = old.asOf.map { oldTime in current.data.asOf.map { oldTime > $0 } ?? true } ?? false
        let keepsOld = !current.data.apiFresh && quotaHasReadings(old)
            && (!quotaHasReadings(current.data) || oldIsNewer)
        return (quotaSelectSnapshot(current.data, previous: old), keepsOld ? oldId : current.id)
    }
    var selected = select((response, response.apiFresh && !response.fromCache ? readingId : nil),
                          old: previous, oldId: previousId)
    if let cached = cached { selected = select(selected, old: cached, oldId: nil) }
    return selected
}

// The sync queue consumes a memory snapshot, never main-thread AppKit state.
final class ReaderLocalSnapshot {
    private let lock = NSLock()
    private var local = (LimitData(present: false), LimitData(present: false))
    private var ids: [String: String] = [:]
    /// Startup uses the same in-memory model as the panel and offline selftests.
    @discardableResult func restore(cache: [String: Any]) -> (LimitData, LimitData) {
        let claude = (cache["claude"] as? [String: Any]).map(dict2ld) ?? LimitData(present: false)
        let codex = (cache["codex"] as? [String: Any]).map(dict2ld) ?? LimitData(present: false)
        var restoredIds: [String: String] = [:]
        for (product, reading) in [("claude", claude), ("codex", codex)] {
            // Only the identity saved WITH these values proves their provenance.
            // Never infer it from today's CLI login or a foreign account's label.
            guard quotaHasReadings(reading), let at = reading.asOf, at.timeIntervalSince1970.isFinite,
                  let entry = cache[product] as? [String: Any], let raw = entry["accountId"] as? String else { continue }
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard id.range(of: "^[0-9a-z-]{8,64}$", options: .regularExpression) != nil else { continue }
            restoredIds[product] = id
        }
        update(local: (claude, codex), ids: restoredIds, identityProducts: ["claude", "codex"])
        return (claude, codex)
    }
    func update(local: (LimitData, LimitData), ids: [String: String], identityProducts: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        self.local = local
        // Each completed product supplies the identity of its selected reading, even
        // when nil. UI-only re-renders have no identityProducts and keep their IDs.
        for product in identityProducts { self.ids[product] = ids[product] }
    }
    func snapshot() -> (local: (LimitData, LimitData), ids: [String: String]) {
        lock.lock(); defer { lock.unlock() }; return (local, ids)
    }
}
private let readerLocalSnapshot = ReaderLocalSnapshot()
private enum C4ProductionStorage {
    static let store = C4PublisherStore(path: DATA_DIR + "/publisher-state.json")
}
private var c4ProductionStore: C4PublisherStore {
    precondition(!CommandLine.arguments.contains(where: { $0.contains("selftest") || $0.contains("preview") }), "selftest must inject C4 storage")
    return C4ProductionStorage.store
}
private let c4PollQueue = DispatchQueue(label: "ccl.codex-publisher", qos: .utility)
private var c4CodexManualPhase: RemoteManualPhase? // main-thread presentation only
private var c4CodexManualStartedAt: Date?


/// Decode only the requested identity string. Other JSON values are skipped in place,
/// with bounded recursion; CLI projects, tokens and unrelated account fields are not retained.
private struct LocalIdentityJSON {
    let bytes: [UInt8]
    var offset = 0
    var identity: String?
    enum Invalid: Error { case json }
    mutating func whitespace() {
        while offset < bytes.count && [UInt8(9), 10, 13, 32].contains(bytes[offset]) { offset += 1 }
    }
    mutating func string(decode: Bool) throws -> String? {
        guard offset < bytes.count, bytes[offset] == 34 else { throw Invalid.json }
        let start = offset; offset += 1
        while offset < bytes.count {
            if bytes[offset] == 92 {
                offset += 1
                guard offset < bytes.count else { throw Invalid.json }
                if bytes[offset] == 117 {
                    guard offset + 4 < bytes.count else { throw Invalid.json }
                    for digit in bytes[(offset + 1)...(offset + 4)] {
                        guard (48...57).contains(digit) || (65...70).contains(digit) || (97...102).contains(digit) else { throw Invalid.json }
                    }
                    offset += 5
                } else {
                    guard [UInt8(34), 92, 47, 98, 102, 110, 114, 116].contains(bytes[offset]) else { throw Invalid.json }
                    offset += 1
                }
            }
            else if bytes[offset] == 34 {
                offset += 1
                if !decode { return nil }
                guard let text = (try? JSONSerialization.jsonObject(with: Data(bytes[start..<offset]), options: [.fragmentsAllowed])) as? String
                else { throw Invalid.json }
                return text
            } else {
                guard bytes[offset] >= 32 else { throw Invalid.json }
                offset += 1
            }
        }
        throw Invalid.json
    }
    mutating func value(path: ArraySlice<String>, depth: Int = 0) throws {
        guard depth <= 64 else { throw Invalid.json }
        whitespace()
        guard offset < bytes.count else { throw Invalid.json }
        switch bytes[offset] {
        case 123: // object
            offset += 1; whitespace()
            if offset < bytes.count, bytes[offset] == 125 { offset += 1; return }
            while true {
                whitespace()
                let key = try string(decode: !path.isEmpty)
                whitespace()
                guard offset < bytes.count, bytes[offset] == 58 else { throw Invalid.json }
                offset += 1
                if let first = path.first, key == first {
                    identity = nil
                    if path.count == 1 {
                        whitespace(); identity = nil
                        if offset < bytes.count, bytes[offset] == 34 { identity = try string(decode: true) }
                        else { try value(path: [], depth: depth + 1) }
                    } else { try value(path: path.dropFirst(), depth: depth + 1) }
                } else { try value(path: [], depth: depth + 1) }
                whitespace()
                guard offset < bytes.count else { throw Invalid.json }
                if bytes[offset] == 125 { offset += 1; return }
                guard bytes[offset] == 44 else { throw Invalid.json }; offset += 1
            }
        case 91: // array: it cannot contain the requested object path
            offset += 1; whitespace()
            if offset < bytes.count, bytes[offset] == 93 { offset += 1; return }
            while true {
                try value(path: [], depth: depth + 1); whitespace()
                guard offset < bytes.count else { throw Invalid.json }
                if bytes[offset] == 93 { offset += 1; return }
                guard bytes[offset] == 44 else { throw Invalid.json }; offset += 1
            }
        case 34: _ = try string(decode: false)
        default:
            let start = offset
            while offset < bytes.count && ![UInt8(9), 10, 13, 32, 44, 93, 125].contains(bytes[offset]) { offset += 1 }
            guard offset > start,
                  (try? JSONSerialization.jsonObject(with: Data(bytes[start..<offset]), options: [.fragmentsAllowed])) != nil else { throw Invalid.json }
        }
    }
    mutating func read(_ path: [String]) -> String? {
        do {
            try value(path: path[...]); whitespace()
            guard offset == bytes.count, let id = identity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  id.range(of: "^[0-9a-z-]{8,64}$", options: .regularExpression) != nil else { return nil }
            return id
        } catch { return nil }
    }
}

func readLocalAccountIds(products: Set<String> = ["claude", "codex"], paths: [String: String]? = nil) -> [String: String] {
    // Selftests and previews never inspect the user's login files.
    guard paths != nil || !CommandLine.arguments.contains(where: { $0.contains("selftest") || $0.contains("preview") }) else { return [:] }
    var ids: [String: String] = [:]
    for (product, file, path) in [("claude", paths?["claude"] ?? HOME + "/.claude.json", ["oauthAccount", "accountUuid"]),
                                  ("codex", paths?["codex"] ?? CODEX_AUTH_PATH, ["tokens", "account_id"])] where products.contains(product) && (paths == nil ? productEnabled(product) : paths?[product] != nil) {
        guard let handle = FileHandle(forReadingAtPath: file) else { continue }
        let data = try? handle.read(upToCount: 8 * 1024 * 1024 + 1)
        try? handle.close()
        guard let data = data, data.count <= 8 * 1024 * 1024, String(data: data, encoding: .utf8) != nil else { continue }
        var parser = LocalIdentityJSON(bytes: Array(data))
        ids[product] = parser.read(path)
    }
    return ids
}

private func localHistoryKey(_ product: String) -> String {
    let snapshot = readerLocalSnapshot.snapshot()
    // Hidden labels and the active gist must not change the local history identity.
    // Identity-only resolution has no remote accounts or successful read to report.
    let views = resolveAccounts(local: (LimitData(), LimitData()), localIds: snapshot.ids, remote: SyncRemoteCache(),
                                hidden: [], menu: [:], sync: ReaderSyncState(phase: .on, lastReadOkAt: nil), now: Date())
    return views.first { $0.product == product && $0.isLocal }?.historyKey ?? "l:legacy"
}

let POLL_LOG_PATH = DATA_DIR + "/poll-log.jsonl"
private let pollLogQueue = DispatchQueue(label: "ccl.poll-log")

private struct PollLogCardKey: Hashable {
    var path: String
    var product: String
    var identity: String
}
private struct PollLogReaderRow {
    var label: String?
    var state: Int
    var writtenAt: ContinuousClock.Instant
    var order: UInt64
}
// Queue-confined, process-only metadata; none of these keys enter the journal.
private var pollLogReaderRows: [PollLogCardKey: PollLogReaderRow] = [:]
private var pollLogDisplayedCards: [PollLogCardKey: PollLogReaderRow] = [:]
private var pollLogReaderOrder: UInt64 = 0

private func pollLogReaderKey(_ event: [String: Any], path: String) -> PollLogCardKey? {
    guard event["ev"] as? String == "reader_card_state", let product = event["product"] as? String,
          event["state"] is Int else { return nil }
    return PollLogCardKey(path: path, product: product, identity: event["label"] as? String ?? "unlabelled")
}

@discardableResult func appendPollLog(_ events: [[String: Any]], path: String = POLL_LOG_PATH) -> Bool {
    pollLogQueue.sync { appendPollLogOnQueue(events, path: path) }
}

func appendPollLogAsync(_ events: [[String: Any]], path: String = POLL_LOG_PATH) {
    pollLogQueue.async { _ = appendPollLogOnQueue(events, path: path) }
}

// Shared launch writer; bundle/path/time parameters keep selftests out of the live journal.
func appendAppStartLog(bundle: Bundle = .main, path: String = POLL_LOG_PATH, now: Date = Date()) {
    let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? APP_VERSION
    appendPollLogAsync([["ev": "app_start", "version": version, "ts": now.timeIntervalSince1970]], path: path)
}

func appendDisplayedReaderCardStates(_ views: [AccountView], now: Date, path: String = POLL_LOG_PATH,
                                     clockNow: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now }) {
    pollLogQueue.async {
        let events = readerCardStateEvents(views, now: now)
        // Continuous time includes sleep; wall-clock changes cannot extend the throttle.
        var pending: [[String: Any]] = []
        var cards: [(PollLogCardKey, PollLogCardKey)] = []
        for (view, event) in zip(views, events) {
            guard let rowKey = pollLogReaderKey(event, path: path), let state = event["state"] as? Int else { continue }
            let cardKey = PollLogCardKey(path: path, product: view.product, identity: view.historyKey)
            // A sync may have logged this label since the previous display. A
            // stable local history key also lets us notice a changed/null label.
            let last = [pollLogReaderRows[rowKey], pollLogDisplayedCards[cardKey]].compactMap { $0 }
                .max { $0.order < $1.order }
            if let last = last {
                pollLogDisplayedCards[cardKey] = last
                if last.state == state, last.label == (event["label"] as? String),
                   last.writtenAt.duration(to: clockNow()) < .seconds(60) { continue }
            }
            pending.append(event); cards.append((cardKey, rowKey))
        }
        guard !pending.isEmpty, appendPollLogOnQueue(pending, path: path, clockNow: clockNow) else { return }
        for (cardKey, rowKey) in cards { pollLogDisplayedCards[cardKey] = pollLogReaderRows[rowKey] }
    }
}

// All entry points arrive on pollLogQueue; synchronous callers retain their Bool result.
private func appendPollLogOnQueue(_ events: [[String: Any]], path: String,
                                 clockNow: () -> ContinuousClock.Instant = { ContinuousClock().now }) -> Bool {
    let written = { () -> Bool in
        var payload = Data()
        for event in events {
            guard let line = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return false }
            payload.append(line); payload.append(10)
        }
        do {
            let directory = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let lockFD = open(directory + "/poll-log.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard lockFD >= 0 else { return false }
            defer { close(lockFD) }
            var lockInfo = stat()
            guard fstat(lockFD, &lockInfo) == 0, (lockInfo.st_mode & S_IFMT) == S_IFREG,
                  fchmod(lockFD, 0o600) == 0 else { return false }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            while flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
                guard (errno == EWOULDBLOCK || errno == EINTR), clock.now < deadline else { return false }
                Thread.sleep(forTimeInterval: 0.01)
            }
            defer { flock(lockFD, LOCK_UN) }
            // Open only after locking: a concurrent rotation may replace the inode.
            let fd = open(path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
            guard fchmod(fd, 0o600) == 0 else { return false }
            func writeAll(_ output: Int32, _ data: Data) -> Bool {
                data.withUnsafeBytes { bytes -> Bool in
                    var offset = 0
                    while offset < bytes.count {
                        let n = Darwin.write(output, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else { return false }
                        offset += n
                    }
                    return true
                }
            }
            func truncate(to length: off_t) -> Bool {
                while ftruncate(fd, length) != 0 {
                    if errno != EINTR { return false }
                }
                return true
            }
            let end = lseek(fd, 0, SEEK_END)
            guard end >= 0 else { return false }
            // Recover a crash/failed rollback tail before appending another JSON line.
            // Scan backwards in bounded chunks, keeping only newline-terminated data.
            var validEnd: off_t = 0
            var cursor = end
            var buffer = [UInt8](repeating: 0, count: 4096)
            while cursor > 0 {
                let count = Int(min(cursor, off_t(buffer.count)))
                let start = cursor - off_t(count)
                let readOK = buffer.withUnsafeMutableBytes { bytes -> Bool in
                    var offset = 0
                    while offset < count {
                        let n = pread(fd, bytes.baseAddress!.advanced(by: offset), count - offset, start + off_t(offset))
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else { return false }
                        offset += n
                    }
                    return true
                }
                guard readOK else { return false }
                if let newline = buffer[..<count].lastIndex(of: 10) {
                    validEnd = start + off_t(newline) + 1
                    break
                }
                cursor = start
            }
            guard validEnd == end || truncate(to: validEnd) else { return false }
            if validEnd + off_t(payload.count) > 40 * 1024 * 1024 {
                // Include incoming events in the 30 MiB budget, as on Linux.
                let budget = 30 * 1024 * 1024 - payload.count
                guard budget >= 0 else { return false }
                let start = max(0, validEnd - off_t(budget))
                var tail = Data(count: Int(validEnd - start))
                let readOK = tail.withUnsafeMutableBytes { bytes -> Bool in
                    var offset = 0
                    while offset < bytes.count {
                        let n = pread(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, start + off_t(offset))
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else { return false }
                        offset += n
                    }
                    return true
                }
                guard readOK else { return false }
                if start > 0 {
                    if let newline = tail.firstIndex(of: 10) { tail = Data(tail.suffix(from: newline + 1)) }
                    else { tail = Data() }
                }
                let cutoff = Date().timeIntervalSince1970 - 45 * 86400
                let iso = ISO8601DateFormatter()
                let fractionalISO = ISO8601DateFormatter()
                fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                var kept = Data()
                for line in tail.split(separator: 10) {
                    guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
                    let stamp: TimeInterval?
                    if let number = row["ts"] as? NSNumber { stamp = number.doubleValue }
                    else if let text = row["ts"] as? String {
                        stamp = (iso.date(from: text) ?? fractionalISO.date(from: text))?.timeIntervalSince1970
                    } else { stamp = nil }
                    guard let stamp = stamp, stamp.isFinite, stamp >= cutoff else { continue }
                    kept.append(contentsOf: line); kept.append(10)
                }
                kept.append(payload)
                let temporary = directory + "/.poll-log-" + UUID().uuidString
                let output = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard output >= 0 else { return false }
                defer { close(output); unlink(temporary) }
                guard fchmod(output, 0o600) == 0, writeAll(output, kept), fsync(output) == 0 else { return false }
                // Same-directory rename never exposes partial contents or follows
                // a destination symlink. Until this succeeds, the old log survives.
                guard rename(temporary, path) == 0 else { return false }
                let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard directoryFD >= 0 else { return false }
                defer { close(directoryFD) }
                return fsync(directoryFD) == 0
            }
            let written = writeAll(fd, payload)
            if !written { _ = truncate(to: validEnd) }
            return written
        } catch { return false }
    }()
    if written {
        for event in events {
            guard let key = pollLogReaderKey(event, path: path), let state = event["state"] as? Int else { continue }
            pollLogReaderOrder += 1
            pollLogReaderRows[key] = PollLogReaderRow(label: event["label"] as? String, state: state,
                writtenAt: clockNow(), order: pollLogReaderOrder)
        }
    }
    return written
}

// MARK: - Severity & colors

func severity(_ v: Double?) -> Int {
    guard let v = v else { return 0 }
    if v >= 80 { return 2 }; if v >= 50 { return 1 }; return 0
}

func sevColor(_ s: Int, dark: Bool) -> NSColor {
    switch s {
    case 2:  return NSColor(srgbRed: 0.91, green: 0.27, blue: 0.30, alpha: 1)
    case 1:  return NSColor(srgbRed: 0.89, green: 0.62, blue: 0.04, alpha: 1)
    default: return dark ? .white : .black
    }
}

/// The per-model metric keeps its own ramp in the menu bar too (teal → coral → magenta), the
/// same way it does on the card, so a model at its limit can never be read as the weekly one.
/// Teal goes dark on a light menu bar, where the bright variant would be unreadable.
func trayScopedColor(_ pct: Double, dark: Bool) -> NSColor {
    if pct >= 80 { return NSColor(srgbRed: 0.90, green: 0.18, blue: 0.50, alpha: 1) }
    if pct >= 50 { return NSColor(srgbRed: 0.93, green: 0.42, blue: 0.28, alpha: 1) }
    return dark ? NSColor(srgbRed: 0.30, green: 0.88, blue: 0.76, alpha: 1)
                : NSColor(srgbRed: 0.00, green: 0.45, blue: 0.38, alpha: 1)
}

// MARK: - What the menu bar shows

/// Which percentages make it into the menu-bar strip. The popover always shows everything —
/// the tray is narrow, so the user picks what earns the space (Settings → «В строке меню»).
enum TrayMetric: String, CaseIterable { case session, weekly, model }

let TRAY_METRICS_DEFAULT: [TrayMetric] = [.session, .weekly]

/// The picked metrics **in the user's own order** — the stored order is the left-to-right
/// order in the tray, so "Fable / week" and "week / Fable" are different settings.
func trayMetrics() -> [TrayMetric] {
    guard let raw = UserDefaults.standard.string(forKey: "trayMetrics") else { return TRAY_METRICS_DEFAULT }
    var out: [TrayMetric] = []
    for p in raw.split(separator: ",") {
        if let m = TrayMetric(rawValue: String(p)), !out.contains(m) { out.append(m) }
    }
    return out.isEmpty ? TRAY_METRICS_DEFAULT : out              // never leave the tray blank
}

func setTrayMetrics(_ m: [TrayMetric]) {
    var out: [TrayMetric] = []
    for x in m where !out.contains(x) { out.append(x) }
    guard !out.isEmpty else { return }
    UserDefaults.standard.set(out.map { $0.rawValue }.joined(separator: ","), forKey: "trayMetrics")
}

/// Assign one side of the strip. The left side always carries a value; the right may be
/// cleared ("—") to show a single number. Picking the metric that already sits on the other
/// side swaps the two rather than showing it twice.
func trayApplySlot(_ slot: Int, _ pick: TrayMetric?) {
    let cur = Array(trayMetrics().prefix(2))
    let left = cur.first, right = cur.count > 1 ? cur[1] : nil
    var out: [TrayMetric?]
    if slot == 0 {
        guard let v = pick else { return }
        out = (right == v) ? [v, left] : [v, right]
    } else {
        guard let v = pick else { setTrayMetrics([left].compactMap { $0 }); return }
        if left == v {
            guard let r = right else { return }                 // nothing to swap with → ignore
            out = [r, v]
        } else {
            out = [left, v]
        }
    }
    setTrayMetrics(out.compactMap { $0 })
}

/// Short tray-strip name of a metric, for the settings segments.
func trayMetricShort(_ m: TrayMetric?) -> String {
    switch m {
    case .session: return tr("5ч", "5h")
    case .weekly:  return tr("нед", "wk")
    case .model:
        let n = trayModelLabel()                                // a long display_name would
        return n.count > 7 ? String(n.prefix(6)) + "…" : n      // overflow its segment
    case nil:      return "—"
    }
}

// MARK: - Rendering (CoreGraphics + CoreText)

func numText(_ v: Double?) -> String {
    guard let v = v else { return "–" }
    return String(Int(v.rounded()))
}

// MARK: - Localization (RU default, EN optional)

func appLang() -> String {
    if CommandLine.arguments.contains("--sync-selftest") { return "ru" } // No real defaults in isolated tests.
    return UserDefaults.standard.string(forKey: "lang") == "en" ? "en" : "ru"
}
/// Pick the string for the current UI language. Default is Russian.
func tr(_ ru: String, _ en: String) -> String { appLang() == "en" ? en : ru }

/// Name of the per-model limit ("Fable"), remembered from the last successful fetch so the
/// settings screen can label the option even before the first refresh of this launch.
func trayModelLabel() -> String {
    UserDefaults.standard.string(forKey: "scopedName") ?? tr("Модель", "Model")
}

func cg(_ c: NSColor) -> CGColor {
    let r = c.usingColorSpace(.sRGB) ?? c
    return CGColor(srgbRed: r.redComponent, green: r.greenComponent, blue: r.blueComponent, alpha: r.alphaComponent)
}

func ctFont(_ size: CGFloat, _ weight: NSFont.Weight) -> CTFont {
    let ns = NSFont.systemFont(ofSize: size, weight: weight)
    return CTFontCreateWithFontDescriptor(ns.fontDescriptor as CTFontDescriptor, size, nil)
}

func ctMono(_ size: CGFloat, _ weight: NSFont.Weight) -> CTFont {
    let ns = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    return CTFontCreateWithFontDescriptor(ns.fontDescriptor as CTFontDescriptor, size, nil)
}

/// Height a paragraph occupies when wrapped to `width` (CoreText measurement).
func wrappedHeight(_ a: NSAttributedString, width: CGFloat) -> CGFloat {
    let fs = CTFramesetterCreateWithAttributedString(a)
    let sz = CTFramesetterSuggestFrameSizeWithConstraints(
        fs, CFRangeMake(0, 0), nil, CGSize(width: width, height: .greatestFiniteMagnitude), nil)
    return ceil(sz.height)
}

func ctAttr(_ s: String, _ font: CTFont, _ color: CGColor) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    ])
}

/// The tray number for a product, or nil when there is nothing meaningful to show
/// (a "not signed in" product, or one carrying none of the picked metrics) — the caller
/// then draws just a faint icon. Only the metrics the user picked are drawn, and only
/// those this product actually has, so a Codex row never shows a "–" for a per-model
/// limit that exists on the Claude side alone.
func groupString(_ d: LimitData, dark: Bool, font: CTFont, menuLine: RemoteMenuLine? = nil) -> NSAttributedString? {
    if d.auth == .loggedOut && d.source == nil && menuLine == nil { return nil }                       // "sign in" → faint icon, no number
    let base = dark ? NSColor.white : NSColor.black
    // Fade each invalid/reset window independently; keep a valid weekly reading visible.
    let now = remoteRenderNow()
    let stale = isStale(d, now)
    let dim = cg(base.withAlphaComponent(menuLine?.punctuationAlpha ?? (stale ? 0.4 : 0.95)))
    let faint = cg(base.withAlphaComponent(0.4))
    let sessionStale = menuLine.map { $0.sessionAlpha == 0.4 } ?? metricIsStale(d, metric: "session", now: now)
    let weeklyStale = menuLine.map { $0.weeklyAlpha == 0.4 } ?? metricIsStale(d, metric: "weekly", now: now)
    let modelStale = menuLine.map { $0.scopedAlpha == 0.4 } ?? metricIsStale(d, metric: "model", now: now)
    var parts: [(value: Double, color: CGColor)] = []
    for metric in trayMetrics() {
        switch metric {
        case .session:
            if let v = d.session { parts.append((v, sessionStale ? faint : cg(sevColor(severity(v), dark: dark)))) }
        case .weekly:
            if let v = d.weekly { parts.append((v, weeklyStale ? faint : cg(sevColor(severity(v), dark: dark)))) }
        case .model:
            if let s = d.scoped { parts.append((s.percent, modelStale ? faint : cg(trayScopedColor(s.percent, dark: dark)))) }
        }
    }
    // Codex has no per-model limit, so a "weekly + model" pick would leave its row numberless.
    // Fall back to whatever that product does have rather than showing a bare icon.
    if parts.isEmpty {
        if let v = d.session { parts.append((v, sessionStale ? faint : cg(sevColor(severity(v), dark: dark)))) }
        if let v = d.weekly { parts.append((v, weeklyStale ? faint : cg(sevColor(severity(v), dark: dark)))) }
    }
    if parts.isEmpty { return nil }                              // genuinely no data → icon only
    let m = NSMutableAttributedString()
    for (i, p) in parts.enumerated() {
        if i > 0 { m.append(ctAttr("/", font, dim)) }
        m.append(ctAttr(numText(p.value), font, p.color))
    }
    m.append(ctAttr("%", font, dim))
    return m
}

func lineWidth(_ line: CTLine) -> CGFloat { CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) }

func bitmapContext(_ wpx: Int, _ hpx: Int) -> CGContext? {
    CGContext(data: nil, width: wpx, height: hpx, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
}

func loadCGImage(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

/// Menu-bar strip for the products that are present — transparent bg, supersample `s` (2 = retina).
/// Two products → two compact stacked rows; one product → a single larger row; none → a dim "—".
func renderStrip(_ products: [(LimitData, String)], dark: Bool, s: CGFloat = 2, badge: Bool = false) -> CGImage? {
    let frame = REMOTE_ACCOUNT_FRAME
    let presentation = frame.map { remoteMenuPresentation(views: $0.visibleViews, selected: menuAccountSelection(),
        language: appLang(), dark: dark, now: $0.now, timeZone: remoteRenderTimeZone(), metrics: trayMetrics().map { $0.rawValue }) }
    let products = frame.map { scene in
        ["claude", "codex"].compactMap { product -> (LimitData, String)? in
            guard let view = menuAccount(product, views: scene.visibleViews, selected: menuAccountSelection()) else { return nil }
            return (view.data, product + "_128.png")
        }
    } ?? products
    let H: CGFloat = 22 * s            // full menu-bar height
    let padX: CGFloat = 1 * s
    let fg = cg(dark ? .white : .black)

    if products.isEmpty {
        let font = ctFont(12 * s, .regular)
        let line = CTLineCreateWithAttributedString(ctAttr("—", font, fg))
        let W = ceil(lineWidth(line)) + 8 * s
        guard let ctx = bitmapContext(Int(W), Int(H)) else { return nil }
        ctx.textMatrix = .identity
        var a: CGFloat = 0, dd: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &a, &dd, nil)
        ctx.textPosition = CGPoint(x: 4 * s, y: (H - a - dd) / 2 + dd)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }

    let two = products.count >= 2
    let rowH = two ? H / 2 : H
    let iconSz: CGFloat = (two ? 12 : 19) * s    // single product → fill the bar
    let gapIcon: CGFloat = (two ? 2.5 : 4) * s
    let font = ctFont((two ? 9 : 14.5) * s, two ? .regular : .medium)

    // A nil line = "no number for this product" (not signed in / no data) → icon only.
    let lines: [CTLine?] = products.map { p in
        groupString(p.0, dark: dark, font: font, menuLine: p.0.source == nil && p.0.auth == .loggedOut ? nil : presentation?.lines.first { p.1.hasPrefix($0.product) }).map { CTLineCreateWithAttributedString($0) }
    }
    let textW = lines.compactMap { $0.map { ceil(lineWidth($0)) } }.max() ?? 0
    let textX = padX + iconSz + gapIcon
    let dotR: CGFloat = 2.4 * s
    let dotZone: CGFloat = badge ? (dotR * 2 + 5 * s) : 0   // "update available" dot to the right
    let W = ceil(textX + textW + padX + dotZone)

    guard let ctx = bitmapContext(Int(W), Int(H)) else { return nil }
    ctx.interpolationQuality = .high
    ctx.textMatrix = .identity
    // Vertical metrics come from the font (a reference glyph), not lines[0] — which may be nil.
    var asc: CGFloat = 0, desc: CGFloat = 0
    _ = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(ctAttr("0%", font, fg)), &asc, &desc, nil)

    // CG origin is bottom-left → first product on top.
    for (i, prod) in products.enumerated() {
        let y0 = two ? (i == 0 ? rowH : 0) : 0
        let iconY = (y0 + (rowH - iconSz) / 2).rounded()
        if let img = loadCGImage(assetPath(prod.1)) {
            // A "not signed in" product shows a faint icon so the row reads as inactive.
            let dimIcon = prod.0.auth == .loggedOut && prod.0.source == nil
            if dimIcon { ctx.saveGState(); ctx.setAlpha(0.4) }
            ctx.draw(img, in: CGRect(x: padX, y: iconY, width: iconSz, height: iconSz))
            if dimIcon { ctx.restoreGState() }
        }
        if let line = lines[i] {
            let baseY = (y0 + (rowH - asc - desc) / 2 + desc).rounded()
            ctx.textPosition = CGPoint(x: textX, y: baseY)
            CTLineDraw(line, ctx)
        }
    }
    if badge {
        let cxd = W - padX - dotR
        ctx.setFillColor(cg(NSColor(srgbRed: 1, green: 0.62, blue: 0.18, alpha: 1)))
        ctx.fillEllipse(in: CGRect(x: cxd - dotR, y: H / 2 - dotR, width: dotR * 2, height: dotR * 2))
    }
    return ctx.makeImage()
}

/// Renders the strip onto a menu-bar-like background and saves a PNG (for `--preview`).
func writePreview(_ products: [(LimitData, String)], dark: Bool, to path: String) {
    guard let strip = renderStrip(products, dark: dark, s: 6) else { return }
    let pad = 12 * 6, barH = 24 * 6
    let W = strip.width + pad * 2, H = barH
    guard let ctx = bitmapContext(W, H) else { return }
    let bg = dark ? NSColor(white: 0.14, alpha: 1) : NSColor(white: 0.96, alpha: 1)
    ctx.setFillColor(cg(bg)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    ctx.interpolationQuality = .high
    ctx.draw(strip, in: CGRect(x: pad, y: (H - strip.height) / 2, width: strip.width, height: strip.height))
    guard let out = ctx.makeImage() else { return }
    let data = NSMutableData()
    if let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, out, nil)
        if CGImageDestinationFinalize(dest) { try? (data as Data).write(to: URL(fileURLWithPath: path)) }
    }
}

func menuIcon(_ name: String, _ pt: CGFloat) -> NSImage? {
    guard let img = NSImage(contentsOfFile: assetPath(name)) else { return nil }
    img.size = NSSize(width: pt, height: pt)
    return img
}

// MARK: - Formatting

func fmtReset(_ d: Date?, now: Date = Date()) -> String {
    let now = REMOTE_ACCOUNT_FRAME?.now ?? now
    guard let d = d else { return "—" }
    let df = DateFormatter(); df.locale = Locale(identifier: appLang() == "en" ? "en_US" : "ru_RU")
    df.timeZone = remoteRenderTimeZone()
    if remoteRenderCalendar().isDate(d, inSameDayAs: now) { df.setLocalizedDateFormatFromTemplate("HH:mm") }
    else { df.setLocalizedDateFormatFromTemplate("d MMM HH:mm") }
    return df.string(from: d)
}

/// True when a card is showing a frozen / aged snapshot instead of live data — so the UI
/// can say so plainly instead of passing off old numbers (and a past reset time) as current.
/// Freshness is the age of the observation, independent of a later failed request.
let SNAPSHOT_MAX_AGE: TimeInterval = 14400
func snapshotWindowPace(used: Double?, reset: Date?, windowH: Double, asOf: Date?, recentRate: Double? = nil, now: Date? = nil) -> WindowPace? {
    guard let at = asOf, at.timeIntervalSince1970.isFinite,
          now.map({ at <= $0.addingTimeInterval(300) }) ?? true,
          let used = used, used.isFinite, used >= 0,
          let reset = reset, reset.timeIntervalSince1970.isFinite,
          reset > at, reset.timeIntervalSince(at) <= windowH * 3600 else { return nil }
    return windowPace(used: used, reset: reset, windowH: windowH, recentRate: recentRate, now: at)
}
func metricIsStale(_ d: LimitData, metric: String, now: Date = Date()) -> Bool {
    guard let at = d.asOf, at.timeIntervalSince1970.isFinite else { return true }
    let age = d.source == nil ? now.timeIntervalSince(at) : max(0, now.timeIntervalSince(at))
    guard (0...snapshotHorizon(d)).contains(age) else { return true }
    let used: Double?, reset: Date?, hours: Double
    switch metric {
    case "session": (used, reset, hours) = (d.session, d.sessionReset, 5)
    case "model": (used, reset, hours) = (d.scoped?.percent, d.scoped?.reset, 168)
    default: (used, reset, hours) = (d.weekly, d.weeklyReset, 168)
    }
    guard let reset = reset, reset > now else { return true }
    return snapshotWindowPace(used: used, reset: reset, windowH: hours, asOf: at, now: d.source == nil ? nil : now) == nil
}
func isStale(_ d: LimitData, _ now: Date = Date()) -> Bool {
    d.present && ["session", "weekly", "model"].allSatisfy { metricIsStale(d, metric: $0, now: now) }
}
func limitResetText(_ reset: Date?, now: Date = Date()) -> String {
    if let reset = reset, reset <= now { return tr("окно сброшено", "window reset") }
    return fmtReset(reset, now: now)
}

func pctText(_ v: Double?) -> String {
    guard let v = v else { return "—" }
    return "\(Int(v.rounded()))%"
}

func clockText(_ d: Date) -> String {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: d)
}

// MARK: - Login item (LaunchAgent)

func loginEnabled() -> Bool {
    if isolatedSelfTestAssets != nil { return false }
    return FileManager.default.fileExists(atPath: AGENT_PLIST)
}

func setLoginEnabled(_ on: Bool) {
    let fm = FileManager.default
    if on {
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(BUNDLE_ID)</string>
            <key>ProgramArguments</key>
            <array><string>\(exe)</string></array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key><false/>
            <key>ProcessType</key><string>Interactive</string>
        </dict>
        </plist>
        """
        try? fm.createDirectory(atPath: HOME + "/Library/LaunchAgents", withIntermediateDirectories: true)
        try? plist.write(toFile: AGENT_PLIST, atomically: true, encoding: .utf8)
    } else {
        try? fm.removeItem(atPath: AGENT_PLIST)
    }
}

// MARK: - Panel rendering (custom dark popover, System-Control style)

struct Hit {
    let id: String
    let rect: CGRect
    var tooltip: String? = nil
}
func isQuotaAction(_ id: String) -> Bool {
    let isHeaderButton: Bool = id == "refresh" || id == "snapshot"
    return isHeaderButton || id.hasPrefix("syncsettings:") || ["retryquota:", "restorequota:", "allowquota:", "cancelquota:"].contains { id.hasPrefix($0) }
}
/// Inline actions precede their enclosing card; passive feedback never consumes a click.
func panelHit(at point: CGPoint, hits: [Hit]) -> Hit? {
    hits.first { isQuotaAction($0.id) && $0.rect.contains(point) }
        ?? hits.first { !$0.id.hasPrefix("quotafeedback:") && !$0.id.hasPrefix("sourceheader:") && !$0.id.hasPrefix("moneysubscription:") && !$0.id.hasPrefix("syncerror:") && $0.rect.contains(point) }
}

/// Shared by the actual NSView tooltip callback and rendered-hit tests.
func panelTooltip(at point: CGPoint, hits: [Hit]) -> String? {
    if let header = hits.first(where: { $0.id.hasPrefix("sourceheader:") && $0.rect.contains(point) }) { return header.tooltip ?? "" }
    if let feedback = hits.first(where: { $0.id.hasPrefix("quotafeedback:") && $0.rect.contains(point) }) { return feedback.tooltip ?? "" }
    return hits.first { $0.tooltip != nil && $0.rect.contains(point) }?.tooltip
}

let PANEL_W: CGFloat = 360
let PANEL_H: CGFloat = 286

/// Identity colour of a per-model weekly limit — a third hue alongside session-blue and
/// weekly-purple.
let SCOPED_COLOR = NSColor(srgbRed: 0.20, green: 0.85, blue: 0.70, alpha: 1)
/// The "just copied" tick: a walkthrough command and the panel picture.
let COPIED_COLOR = NSColor(srgbRed: 0.3, green: 0.8, blue: 0.45, alpha: 1)

/// Severity ramp for a per-model limit — deliberately NOT the shared amber/red ramp.
/// The weekly limit goes amber then red as well, and two identically coloured readings on
/// one card can't be told apart: a red pill next to a red ring leaves you guessing whether
/// it's the model that ran out or the week. Coral and magenta stay unmistakably "hot" while
/// remaining distinct from the weekly's amber and red at every level.
func scopedColor(_ pct: Double) -> NSColor {
    if pct >= 80 { return NSColor(srgbRed: 0.98, green: 0.22, blue: 0.56, alpha: 1) }
    if pct >= 50 { return NSColor(srgbRed: 0.99, green: 0.47, blue: 0.38, alpha: 1) }
    return SCOPED_COLOR
}
/// Height of the extra card row a per-model limit adds.
let SCOPED_ROW_H: CGFloat = 15

// Settings layout. Both drawSettings() and settingsTotalHeight() derive their positions from
// these, so adding a row can't leave the two out of step (the way the footer divider once
// kept a hardcoded offset after the card grew).
let SET_ROW_H: CGFloat = 36              // language / toggle rows
let SET_SOUND_ROW_H: CGFloat = 29        // sound-picker rows
let SET_GAP: CGFloat = 14                // card bottom → next section caption
let SET_CAP_H: CGFloat = 16              // caption → its card
let SET_GEN_TOP: CGFloat = 66
let SET_GEN_H = SET_ROW_H * 3            // language · launch at login · panel view
let SET_PRODUCTS_CAP = SET_GEN_TOP + SET_GEN_H + SET_GAP
let SET_PRODUCTS_TOP = SET_PRODUCTS_CAP + SET_CAP_H
let SET_PRODUCTS_H = SET_ROW_H
let SET_TRAY_CAP = SET_PRODUCTS_TOP + SET_PRODUCTS_H + SET_GAP
let SET_TRAY_TOP = SET_TRAY_CAP + SET_CAP_H
let SET_TRAY_H: CGFloat = 44             // the menu-bar picker card
let SET_SUB_CAP = SET_TRAY_TOP + SET_TRAY_H + SET_GAP     // «ПОДПИСКИ» caption (Advanced only)
let SET_SUB_TOP = SET_SUB_CAP + SET_CAP_H
let SET_SUB_H = SET_ROW_H * 2
/// Height the subscriptions block adds — zero in the Simple view, where money isn't shown.
func setSubBlock() -> CGFloat { advancedEnabled() ? SET_CAP_H + SET_SUB_H + SET_GAP : 0 }

// Cross-machine sync through a GitHub gist (docs/sync-protocol.md). UI state only here; the
// transport lives in GitHubSync. Advanced view only — it feeds the history & money figures.
enum SyncPhase { case off, awaitingCode, on, revoked }
struct SyncMachine { var name: String; var os: String; var updated: Date?; var isSelf: Bool }
struct SyncUIState {
    var phase: SyncPhase = .off
    var authState: String? = nil
    var authReason: String? = nil
    var keychainItemLeft = false          // unknown after a timeout also allows a manual cleanup
    var login: String? = nil
    var userCode: String? = nil
    var machines: [SyncMachine] = []
    var lastSync: Date? = nil              // last successful gist read, before upload (syncLastOkAt)
    var error: String? = nil               // sign-in flow only
    var lastAttemptAt: Date? = nil         // syncLastAttemptAt
    var firstAttemptAt: Date? = nil        // this process only; never restored from defaults
    var lastUploadAt: Date? = nil          // last PATCH of this machine's file (syncPushedAt)
    var lastError: String? = nil           // syncLastError — cleared by a good cycle
    var lastErrorAt: Date? = nil
    var keychainRetryAvailable = false
    var clockSkew: Double? = nil
    var clockSkewAt: Date? = nil
    func clockSkewWarning(language: String) -> String? {
        guard let skew = clockSkew, abs(skew) > 120 else { return nil }
        return language == "en" ? "Computer and GitHub clocks differ; check time synchronization."
            : "Системные часы и GitHub расходятся; проверьте синхронизацию времени."
    }
    var keychainIssue: String? {
        guard phase != .awaitingCode else { return nil }
        if syncShowsKeychainRetry(authReason) { return authReason }
        return githubKeychainIssue(forMessage: lastError) ?? githubKeychainIssue(forMessage: error)
    }
    func presentedError(_ raw: String) -> String {
        keychainIssue.map { githubAuthMessage($0, language: appLang()) } ?? raw
    }
    var canRetryKeychain: Bool { keychainIssue != nil }
    /// The Settings error line: the persisted cycle error or, without one, the live
    /// Keychain issue (reason-only state). nil = no line; height and draw both use it.
    var settingsErrorText: String? {
        if authReason == "renewing" { return githubAuthMessage("renewing", language: appLang()) }
        if let error = lastError { return presentedError(error) }
        return keychainIssue.map { githubAuthMessage($0, language: appLang()) }
    }
    mutating func prepareForGitHubLogin() {
        if githubKeychainIssue(forMessage: lastError) != nil { lastError = nil; lastErrorAt = nil }
        if syncShowsKeychainRetry(authReason) { authReason = nil }
        keychainRetryAvailable = false
        phase = .awaitingCode; userCode = nil; error = nil
    }
    var canSignOut: Bool {
        phase == .on || ((phase == .off || phase == .revoked) && keychainItemLeft)
    }
}
var SYNC_PREVIEW: SyncUIState? = nil
/// No good cycle for this long while signed in → say so on the main screen (sync-protocol.md → Errors).
let SYNC_STALE_AFTER: TimeInterval = 30 * 60
/// The orange line for the main screen, or nil when sync is fine / off. Revoked always shows:
/// the totals silently lose the other computers otherwise.
func syncWarning(_ s: SyncUIState = syncUIState(), now: Date = Date()) -> String? {
    if s.phase == .on, s.authReason == "renewing" { return githubAuthMessage("renewing", language: appLang()) }
    if let clock = s.clockSkewWarning(language: appLang()) { return clock }
    if let issue = s.keychainIssue { return githubAuthMessage(issue, language: appLang()) }
    if let reason = s.authReason {
        if s.phase == .awaitingCode && syncShowsKeychainRetry(reason) { return nil }
        return githubAuthMessage(reason, language: appLang())
    }
    switch s.phase {
    case .revoked:
        return tr("Войдите в GitHub заново — суммы без других компьютеров", "Sign in to GitHub again — totals exclude other computers")
    case .on:
        guard let firstAttempt = s.firstAttemptAt, let errorAt = s.lastErrorAt,
              errorAt >= firstAttempt else { return nil }
        let cause = s.lastError ?? tr("ждём ответа GitHub", "waiting for GitHub")
        guard let since = s.lastSync ?? s.lastUploadAt else {
            return s.lastError.map { tr("Синхронизация не работает: ", "Sync isn't working: ") + $0 }
        }
        guard now.timeIntervalSince(since) > SYNC_STALE_AFTER,
              errorAt > since.addingTimeInterval(SYNC_STALE_AFTER) else { return nil }
        return tr("Синхронизация стоит с \(fmtMoment(since)): \(cause)", "Sync stalled since \(fmtMoment(since)): \(cause)")
    case .off, .awaitingCode:
        return nil
    }
}
/// `s` in one line no wider than `maxW`, cut with «…» when it doesn't fit.
/// `make` is the caller's own `attr` (each drawing routine styles text its own way).
func fitAttr(_ s: String, maxW: CGFloat, _ make: (String) -> NSAttributedString) -> NSAttributedString {
    func w(_ a: NSAttributedString) -> CGFloat { ceil(lineWidth(CTLineCreateWithAttributedString(a))) }
    var a = make(s)
    guard w(a) > maxW else { return a }
    var t = s
    while t.count > 1 {
        t.removeLast()
        a = make(t.trimmingCharacters(in: .whitespaces) + "…")
        if w(a) <= maxW { break }
    }
    return a
}
/// The settings block stays hidden until the GitHub transport is built — no dead buttons.
let SYNC_READY = true
func syncBlockShown() -> Bool { SYNC_READY || SYNC_PREVIEW != nil }
func syncUIState() -> SyncUIState { SYNC_PREVIEW ?? GitHubSync.shared.ui }
/// Other machines currently merged into the history (0 when sync is off).
func syncOtherMachines() -> Int {
    let s = syncUIState(); return s.phase == .on ? s.machines.filter { !$0.isSelf }.count : 0
}
let SET_SYNC_MROW_H: CGFloat = 30
let SET_SYNC_NOTE_H: CGFloat = 60
let SET_SYNC_SIGNOUT_HINT_H: CGFloat = 28
func syncSignOutHint(_ lang: String = appLang()) -> String {
    // Two lines at cardW - 28; keep the applications address whole.
    lang == "en"
        ? "Signs out only this computer. Revoke app access:\ngithub.com/settings/applications"
        : "Выход только на этом компьютере. Отзыв доступа:\ngithub.com/settings/applications"
}
func remoteSyncErrorPresentation(_ s: SyncUIState, width: CGFloat = PANEL_W - 60) -> RemoteSettingsErrorPresentation {
    // The time belongs to the persisted error; a reason-only Keychain issue has none.
    let stamp: String = s.lastError == nil ? "" : (s.lastErrorAt.map { fmtMoment($0) + ": " } ?? "")
    let prefix: String = s.authReason == "renewing" ? "" : tr("Ошибка ", "Error ") + stamp
    let full: String = s.settingsErrorText.map { (message: String) -> String in prefix + message } ?? ""
    return remoteSettingsErrorPresentation(full, availableWidth: Double(width)) { value in
        Double(lineWidth(CTLineCreateWithAttributedString(ctAttr(value, ctFont(10.5, .regular), cg(gray(1, 0.5))))))
    }
}
private func remoteSyncErrorExtraHeight(_ s: SyncUIState) -> CGFloat {
    max(0, CGFloat(remoteSyncErrorPresentation(s).height) - 14)
}
func setSyncCardH(_ s: SyncUIState = syncUIState()) -> CGFloat {
    let retryH: CGFloat = s.canRetryKeychain ? SET_ROW_H : 0
    switch s.phase {
    case .off:          return retryH + SET_ROW_H + SET_SYNC_NOTE_H + (s.canSignOut ? SET_SYNC_SIGNOUT_HINT_H : 0)
    case .revoked:      return retryH + SET_ROW_H + SET_SYNC_NOTE_H + (s.settingsErrorText != nil ? SET_SYNC_STATUS_H + remoteSyncErrorExtraHeight(s) : 0)
                                + (s.canSignOut ? SET_SYNC_SIGNOUT_HINT_H : 0)
    case .awaitingCode:  return retryH + SET_ROW_H + 44 + 26
    case .on:            return retryH + SET_ROW_H + CGFloat(max(1, s.machines.count)) * SET_SYNC_MROW_H + 4
                                + SET_SYNC_STATUS_H + (s.settingsErrorText != nil ? SET_SYNC_STATUS_H - 4 + remoteSyncErrorExtraHeight(s) : 0)
                                + SET_SYNC_SIGNOUT_HINT_H
    }
}
private func disconnectedSyncNote(_ s: SyncUIState) -> String {
    if s.phase == .off, let error = s.error { return s.presentedError(error) }
    return s.phase == .revoked
        ? tr("Расход других компьютеров не обновляется. Последние полученные данные остаются в истории.",
             "Other computers' usage isn't updating. The last data received stays in the history.")
        : tr("Столбики и деньги учтут компьютеры, вошедшие в тот же GitHub. Функция позволяет организовывать сводную статистику с нескольких компьютеров, на которых применяется один и тот же аккаунт.",
             "Bars and money will include every computer signed in to the same GitHub. It combines statistics from several computers that use the same account.")
}
/// Live Settings measure disconnected content; the legacy sync-height contract
/// remains available to the pre-existing C1 sync selftests.
func remoteSyncCardHeight(_ s: SyncUIState = syncUIState()) -> CGFloat {
    guard s.phase == .off || s.phase == .revoked else { return setSyncCardH(s) }
    let noteH = measuredTextHeight(disconnectedSyncNote(s), width: PANEL_W - 60, size: 10.5) + 8
    let errorH: CGFloat = s.phase == .revoked && s.settingsErrorText != nil ? SET_SYNC_STATUS_H + remoteSyncErrorExtraHeight(s) : 0
    return SET_ROW_H * 2 + noteH + errorH + (s.canSignOut ? SET_SYNC_SIGNOUT_HINT_H : 0)
        + (s.canRetryKeychain ? SET_ROW_H : 0)
}
let SET_SYNC_STATUS_H: CGFloat = 20      // «Последняя отправка · чтение» (+ the last error) under the machines
let SET_SYNC_CAP = SET_SUB_TOP + SET_SUB_H + SET_GAP
let SET_SYNC_TOP = SET_SYNC_CAP + SET_CAP_H
func setSyncBlock() -> CGFloat { syncBlockShown() ? SET_CAP_H + setSyncCardH() + SET_GAP : 0 }
/// Sounds are set once and forgotten, so in Settings they are one summary row «Звуки ›» that
/// opens their own screen (PanelMode.sounds) — unfolded in place they didn't fit the screen.
private struct AccountSettingsLayout {
    var model: RemoteSettingsModel
    var views: [AccountView]
    var subscriptions: [HistorySubscription]
    var accountsCap: CGFloat, accountsTop: CGFloat, accountsHeight: CGFloat
    var trayCap: CGFloat, trayTop: CGFloat, trayHeight: CGFloat
    var subCap: CGFloat, subTop: CGFloat, subHeight: CGFloat
    var syncCap: CGFloat, syncTop: CGFloat, soundsTop: CGFloat
    var aboutCap: CGFloat { soundsTop + SET_ROW_H + SET_GAP }
}
private func settingsAccountFrame() -> RemoteAccountFrame {
    if let frame = REMOTE_ACCOUNT_FRAME { return frame }
    let snapshot = readerLocalSnapshot.snapshot()
    return captureAccountFrame(snapshot.local.0, snapshot.local.1, now: remoteRenderNow())
}
private func accountSettingsLayout(frame: RemoteAccountFrame = settingsAccountFrame()) -> AccountSettingsLayout {
    let views = remoteSortedPresentationViews(views: frame.allViews.map { remotePresentationView($0, sync: frame.sync, now: frame.now) }, language: appLang())
    let model = remoteSettingsModel(views: views, hidden: hiddenAccounts(),
        polling: ["claude": productEnabled("claude"), "codex": productEnabled("codex")],
        sync: frame.sync, advanced: advancedEnabled(), language: appLang())
    var top = SET_PRODUCTS_TOP + SET_PRODUCTS_H + (model.showsV10 ? 20 : 0) + SET_GAP
    let ac = top, at = ac + SET_CAP_H
    let ah = CGFloat(model.accounts.count) * SET_ROW_H
    if model.showsAccounts { top = at + ah + SET_GAP }
    let tc = top, tt = tc + SET_CAP_H, th = SET_TRAY_H + CGFloat(model.menuProducts.count) * SET_ROW_H
    top = tt + th + SET_GAP
    let sc = top, st = sc + SET_CAP_H
    let subscriptions = frame.subscriptions ?? historySubscriptions(views: frame.allViews,
        index: historyPreviewIndex(frame.allViews), now: frame.now, language: appLang())
    let sh = CGFloat(subscriptions.count) * SET_ROW_H
    if advancedEnabled(), sh > 0 { top = st + sh + SET_GAP }
    let yc = top, yt = yc + SET_CAP_H
    if model.showsGitHub { top = yt + remoteSyncCardHeight() + SET_GAP }
    return AccountSettingsLayout(model: model, views: views, subscriptions: subscriptions, accountsCap: ac, accountsTop: at, accountsHeight: ah,
        trayCap: tc, trayTop: tt, trayHeight: th, subCap: sc, subTop: st, subHeight: sh,
        syncCap: yc, syncTop: yt, soundsTop: top)
}
func setSndTop() -> CGFloat { accountSettingsLayout().soundsTop }
/// Top of the «О ПРИЛОЖЕНИИ» caption, right under the sounds row.
func setAboutCap() -> CGFloat { accountSettingsLayout().aboutCap }
/// On the sounds screen the first caption sits where «ОБЩИЕ» sits in Settings.
func setCap1() -> CGFloat { 50 }

/// Visible session rows count even when they are placeholders.
/// Hidden accounts can still chime, so count them only if they report a 5-hour window.
func soundsShowSessionControls(frame: RemoteAccountFrame) -> Bool {
    for view in frame.visibleViews {
        let showsSession: Bool = limitShowsSessionRow(product: view.product, data: view.data)
        if showsSession { return true }
    }
    for view in frame.allViews {
        let hasWindow: Bool = view.data.hasSessionWindow
        if hasWindow { return true }
    }
    return false
}

private struct SoundsPageLayout {
    let showSession: Bool
    var togglesHeight: CGFloat { showSession ? SET_ROW_H * 2 : SET_ROW_H }
    var resetCaption: CGFloat { setC1Top() + togglesHeight + SET_GAP }
    var resetTop: CGFloat { resetCaption + SET_CAP_H }
    var resetHeight: CGFloat { SET_SOUND_ROW_H * CGFloat(RESET_SOUNDS.count) }
    var reachedCaption: CGFloat { resetTop + resetHeight + SET_GAP }
    var reachedTop: CGFloat { reachedCaption + SET_CAP_H }
    var reachedHeight: CGFloat { SET_ROW_H + SET_SOUND_ROW_H * CGFloat(REACHED_SOUNDS.count) }
    var height: CGFloat { reachedTop + reachedHeight + 16 }
}

func soundsPageHeight(frame: RemoteAccountFrame = settingsAccountFrame()) -> CGFloat {
    let showSession: Bool = soundsShowSessionControls(frame: frame)
    return SoundsPageLayout(showSession: showSession).height
}
func soundsSummary(frame: RemoteAccountFrame = settingsAccountFrame()) -> String {
    let d = UserDefaults.standard
    var parts: [String] = []
    let showSession: Bool = soundsShowSessionControls(frame: frame)
    let sessionEnabled: Bool = d.bool(forKey: "sound5h")
    let sessionReset: Bool = showSession && sessionEnabled
    let weekReset: Bool = d.bool(forKey: "sound7d")
    switch (sessionReset, weekReset) {
    case (true, true):  parts.append(tr("сброс 5 ч и недели", "5 h & week reset"))
    case (true, false): parts.append(tr("сброс 5 ч", "5 h reset"))
    case (false, true): parts.append(tr("сброс недели", "week reset"))
    default: break
    }
    if d.bool(forKey: "reachedOn") { parts.append(tr("лимит", "limit reached")) }
    return parts.isEmpty ? tr("выключены", "off") : parts.joined(separator: " · ")
}
func setC1Top() -> CGFloat { setCap1() + SET_CAP_H }

/// Does this card render the per-model row? Only a healthy, live card does — the
/// sign-in-problem and stale layouts replace the reset rows with a status message.
func showsScopedRow(_ d: LimitData, remote: Bool = false) -> Bool {
    d.present && d.scoped != nil && (remote || (d.auth == .ok && !isStale(d, remoteRenderNow())))
}
/// Extra height the cards (and so the panel) need for the per-model row.
func scopedRowExtra(_ claude: LimitData, _ codex: LimitData) -> CGFloat {
    (showsScopedRow(claude) || showsScopedRow(codex)) ? SCOPED_ROW_H : 0
}
/// Height of the main panel for the given data — grows when a per-model limit is shown.
func panelMainHeight(_ claude: LimitData, _ codex: LimitData) -> CGFloat {
    let views = simpleCardViews(claude, codex)
    if views.isEmpty { return PANEL_H }
    return CGFloat(remoteSimplePanelLayout(views: views, now: remoteRenderNow()).windowHeight)
}
enum PanelMode: Equatable {
    case main, settings, sounds, whatsnew, claudeFix
    case remoteSignIn(ClaudeFixCopy)

    var usesSettingsFrame: Bool {
        let isSettings: Bool = self == .settings
        let isSounds: Bool = self == .sounds
        return isSettings || isSounds
    }
}
let APP_VERSION = "3.4.9"
let APP_AUTHOR = "Alex Kovalev"
/// Poll only at one of the offered intervals. Old 1/5-minute settings migrate to 30 minutes.
let POLL_DEFAULT: TimeInterval = 1800
let POLL_CHOICES: [(ru: String, en: String, sec: TimeInterval)] = [
    ("15м", "15m", 900), ("30м", "30m", 1800), ("1ч", "1h", 3600), ("4ч", "4h", 14400)
]
func normalizedPollInterval(_ value: TimeInterval) -> TimeInterval {
    POLL_CHOICES.contains { $0.sec == value } ? value : POLL_DEFAULT
}
func storedPollInterval() -> TimeInterval {
    let d = UserDefaults.standard, old = d.double(forKey: "interval")
    let value = normalizedPollInterval(old)
    if old != value { d.set(value, forKey: "interval") }
    return value
}
// Adaptive schedules are per product and persist across launches. Local log activity never
// performs networking; it only shortens the next eligible API poll (15-minute minimum).
func autoPollEnabled() -> Bool { UserDefaults.standard.bool(forKey: "autoPoll") }
let AUTO_STEPS: [TimeInterval] = [900, 1800, 3600, 14400]
struct AutoReading: Codable { var used: Double; var reset: Double? }
struct AutoPollState: Codable {
    var interval: TimeInterval = 1800
    var lastAttempt: Double = 0
    var observedAt: Double = 0
    var readings: [String: AutoReading] = [:]
    var failed = false
    var serverRetryAt: Double? = nil

    mutating func due(_ now: Double, manual: Bool = false) -> Bool {
        if lastAttempt > now { lastAttempt = now } // clock moved backwards: restart the minimum wait
        return manual || lastAttempt == 0 || now - lastAttempt >= interval
    }
    func nextDelay(_ now: Double) -> TimeInterval {
        if lastAttempt == 0 { return 0.01 }
        if lastAttempt > now { return 60 }
        return max(0.01, min(60, lastAttempt + interval - now))
    }
    mutating func begin(_ now: Double) { lastAttempt = now }
    mutating func slowDown() {
        let i = AUTO_STEPS.firstIndex(of: interval) ?? 1
        interval = AUTO_STEPS[min(i + 1, AUTO_STEPS.count - 1)]
    }
    mutating func observe(_ data: LimitData, now: Double) {
        let fresh = data.apiFresh && data.present && data.error == nil && data.auth == .ok && !data.fromCache && !data.stale
            && (data.asOf?.timeIntervalSince1970 ?? 0) >= lastAttempt - 60
        var current: [String: AutoReading] = [:]
        if let v = data.session, v.isFinite { current["session"] = AutoReading(used: v, reset: data.sessionReset?.timeIntervalSince1970) }
        if let v = data.weekly, v.isFinite { current["weekly"] = AutoReading(used: v, reset: data.weeklyReset?.timeIntervalSince1970) }
        if let s = data.scoped, s.percent.isFinite { current["model:" + s.name] = AutoReading(used: s.percent, reset: s.reset?.timeIntervalSince1970) }
        lastAttempt = max(lastAttempt, now)  // the floor also covers time spent waiting for the response
        guard fresh, !current.isEmpty else { failed = true; slowDown(); return }
        failed = false
        let elapsed = now - observedAt
        var comparable = false, active = false, grew = false
        if observedAt > 0, elapsed > 0 {
            for (key, value) in current {
                guard let old = readings[key] else { continue }
                guard old.reset == value.reset else {
                    // The previous window ended before this reading, so the new one opened since the last
                    // poll and all of its usage is fresh consumption. A reset that merely moved (old one still
                    // in the future) or an empty new window is not activity.
                    if let oldReset = old.reset, oldReset <= now, value.used > 0 { active = true }
                    continue
                }
                comparable = true
                if value.used > old.used { grew = true }
                if autoReadingGrowth(previous: old, current: value, elapsed: elapsed) { active = true }
            }
        }
        if active {
            interval = 900
        } else if comparable {
            slowDown()
            // Slow growth (e.g. a weekly window) is still use somewhere: never sleep for 4 hours on it.
            if grew { interval = min(interval, 3600) }
        }
        readings = current; observedAt = now
    }
    @discardableResult
    mutating func localActivity(_ timestamps: [Double], now: Double) -> Bool {
        guard !failed else { return false }
        let recent = Set(timestamps.filter { $0.isFinite && $0 >= now - 900 && $0 <= now })
        guard recent.count >= 3, (recent.max() ?? 0) > lastAttempt, interval != 900 else { return false }
        interval = 900; return true
    }
}
// The same rate threshold is used for local and freshly read peer observations.
func autoReadingGrowth(previous: AutoReading, current: AutoReading, elapsed: Double) -> Bool {
    elapsed > 0 && elapsed.isFinite && previous.reset == current.reset
        && previous.used.isFinite && current.used.isFinite && (current.used - previous.used) * 900 >= elapsed
}
func autoReadingValues(_ data: LimitData) -> [String: AutoReading] {
    var result: [String: AutoReading] = [:]
    if let value = data.session, value.isFinite { result["session"] = AutoReading(used: value, reset: data.sessionReset?.timeIntervalSince1970) }
    if let value = data.weekly, value.isFinite { result["weekly"] = AutoReading(used: value, reset: data.weeklyReset?.timeIntervalSince1970) }
    if let value = data.scoped, value.percent.isFinite { result["model:" + value.name] = AutoReading(used: value.percent, reset: value.reset?.timeIntervalSince1970) }
    return result
}
struct RemoteAutoActivity {
    struct Sample { var label: String; var at: Double; var readings: [String: AutoReading] }
    private var samples: [String: Sample] = [:]
    private var awakeUntil: [String: Double] = [:]
    private var lastWakeClock: Double? = nil
    private mutating func advanceWakeClock(_ now: Double) {
        // Wall-clock hints must never gain lifetime when the clock moves back.
        // Expired hints are discarded permanently, not merely skipped by apply.
        guard now.isFinite else { awakeUntil.removeAll(); lastWakeClock = nil; return }
        if let previous = lastWakeClock, now < previous { awakeUntil.removeAll() }
        lastWakeClock = now
        awakeUntil = awakeUntil.filter { now < $0.value }
    }
    mutating func invalidate(products: Set<String>) {
        for product in products { samples.removeValue(forKey: product); awakeUntil.removeValue(forKey: product) }
    }
    mutating func retainIdentities(_ labels: [String: String]) {
        for product in Array(samples.keys) where samples[product]?.label != labels[product] {
            samples.removeValue(forKey: product); awakeUntil.removeValue(forKey: product)
        }
    }
    @discardableResult
    mutating func observe(product: String, label: String, data: LimitData, state: inout AutoPollState,
                          now: Double, baseline: LimitData? = nil) -> Bool {
        advanceWakeClock(now)
        guard data.present, data.apiFresh, !data.fromCache, !data.stale, data.auth == .ok,
              data.error == nil, !data.pollFailed, let at = data.asOf?.timeIntervalSince1970,
              at.isFinite, now.isFinite, at <= now, at >= now - 900 else { return false }
        let readings = autoReadingValues(data)
        guard !readings.isEmpty else { return false }
        if samples[product]?.label != label {
            samples.removeValue(forKey: product); awakeUntil.removeValue(forKey: product)
        }
        if samples[product] == nil, let own = baseline, own.apiFresh, !own.fromCache, !own.stale,
           own.auth == .ok, own.error == nil, !own.pollFailed,
           let ownAt = own.asOf?.timeIntervalSince1970, ownAt.isFinite, ownAt >= now - 900, ownAt < at {
            samples[product] = Sample(label: label, at: ownAt, readings: autoReadingValues(own))
        }
        let previous = samples[product]
        if let previous = previous, at <= previous.at { return false }
        samples[product] = Sample(label: label, at: at, readings: readings)
        guard let old = previous else { return false }
        let active = readings.contains { key, value in
            old.readings[key].map { autoReadingGrowth(previous: $0, current: value, elapsed: at - old.at) } ?? false
        }
        guard active else { return false }
        awakeUntil[product] = now + 900
        let changed = state.interval != 900
        state.interval = 900
        // Neither lastAttempt nor the local observation/failure state belongs to a peer.
        return changed
    }
    mutating func apply(to states: inout [String: AutoPollState], now: Double) {
        advanceWakeClock(now)
        // C4 can save an older poll mirror after its GET callback. Retain fresh
        // activity for one window so that save cannot undo the observed wakeup.
        for (product, until) in awakeUntil where now < until && states[product] != nil {
            states[product]?.interval = 900
        }
    }
}

func loadAutoPollStates() -> [String: AutoPollState] {
    guard let data = UserDefaults.standard.data(forKey: "autoPollState"),
          let states = try? JSONDecoder().decode([String: AutoPollState].self, from: data) else { return [:] }
    return states.filter { AUTO_STEPS.contains($0.value.interval) && $0.value.lastAttempt >= 0 }
}
func pollSegments() -> [(ru: String, en: String, sec: TimeInterval)] { POLL_CHOICES + [("А", "A", 0)] }
func pollSelected(_ sec: TimeInterval, manual: TimeInterval, autoIntervals: [String: TimeInterval] = [:], views: [AccountView]? = nil) -> Bool {
    if let views = views {
        if sec == 0 { return autoPollEnabled() }
        let model = remoteAutoFooter(views: views, enabled: Set(["claude", "codex"].filter { productEnabled($0) }), intervals: autoIntervals, language: appLang())
        guard !model.noSubscriptions else { return false }
        return autoPollEnabled() ? model.products.contains { autoIntervals[$0] == sec } : abs(manual - sec) < 1
    }
    if sec == 0 { return autoPollEnabled() }
    guard !monitoringPaused() else { return false }
    guard autoPollEnabled() else { return sec != 0 && abs(manual - sec) < 1 }
    return ["claude", "codex"].contains {
        productEnabled($0) && autoIntervals[$0] == sec
    }
}
func pollAccessibleTitle(_ sec: TimeInterval) -> String {
    remotePollAccessibleTitle(sec, language: appLang())
}
func pollTooltip(_ sec: TimeInterval, autoIntervals: [String: TimeInterval], views: [AccountView]? = nil) -> String {
    if let views = views {
        return remotePollTooltip(sec, views: views,
            enabled: Set(["claude", "codex"].filter { productEnabled($0) }),
            intervals: autoIntervals, auto: autoPollEnabled(), language: appLang())
    }
    guard !monitoringPaused() else { return tr("Нет включённых подписок", "No subscriptions enabled") }
    let title = pollAccessibleTitle(sec)
    guard autoPollEnabled() else { return title }
    let providers = [("claude", "Claude Code"), ("codex", "Codex")].compactMap { product, name -> String? in
        guard productEnabled(product), let value = autoIntervals[product], AUTO_STEPS.contains(value),
              sec == 0 || sec == value else { return nil }
        return sec == 0 ? name + " → " + pollAccessibleTitle(value) : name
    }
    guard !providers.isEmpty else { return title }
    return title + (sec == 0 ? ": " : tr("\nАвто: ", "\nAuto: ")) + providers.joined(separator: "; ")
}

/// Display-only values from the owner's snapshot, independent of the saved manual choice.
func autoPollLabelParts(auto: Bool, enabled: [String: Bool], intervals: [String: TimeInterval], lang: String) -> [String] {
    guard auto else { return [] }
    let products = ["claude", "codex"].filter { enabled[$0] == true }
    guard !products.isEmpty else { return [lang == "en" ? "no subscriptions" : "нет подписок"] }
    let values = products.map { intervals[$0] ?? POLL_DEFAULT }
    func label(_ sec: TimeInterval) -> String {
        switch sec {
        case 900: return lang == "en" ? "15m" : "15м"
        case 3600: return lang == "en" ? "1h" : "1ч"
        case 14400: return lang == "en" ? "4h" : "4ч"
        default: return lang == "en" ? "30m" : "30м"
        }
    }
    if values.count == 1 || values[0] == values[1] { return [label(values[0])] }
    return ["Claude " + label(values[0]), "Codex " + label(values[1])]
}

let REPO_URL = "https://github.com/ArrivaRUS/claude-codex-limits"
let CLAUDE_INSTALL_CMD = "curl -fsSL https://claude.ai/install.sh | bash"
// The installer drops the binary in ~/.local/bin but doesn't always add it to PATH
// (a real lesson from a user's Mac). This one line fixes it; the user then opens a new
// Terminal window so the updated PATH takes effect.
let CLAUDE_PATH_CMD = "echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> ~/.zshrc"

/// Localized walkthrough copy — a single source shared by
/// both the drawing pass (`drawClaudeFix`) and the height pass (`claudeFixHeight`).
struct ClaudeFixCopy: Equatable {
    let title: String        // panel title
    let intro: String        // why the CLI login (not the desktop app)
    let s1: String           // step 1 + its command box
    let cmd1: String
    let s2: String           // step 2 + its command box
    let cmd2: String
    let s3: String           // step 3 — sign in
    let s4: String           // step 4 — how the card updates
    let note: String
    let copy: String         // copy-button label
    let copied: String       // copied-confirmation label
    var showsRefresh: Bool = true
}

/// Two different problems reach this screen and they need different instructions. A login
/// that has *expired* means the CLI is already installed and working — walking that user
/// through `curl … install.sh` and a PATH fix is noise; they need `claude` → `/login` and
/// an explanation of why a working Claude Code session didn't keep the monitor alive.
func claudeFixStrings(expired: Bool = false) -> ClaudeFixCopy {
    if expired {
        return ClaudeFixCopy(
            title: tr("Вход устарел", "Sign-in expired"),
            intro: tr("Токен входа Claude Code CLI истёк, и обновить его больше нечем — такой токен живёт ограниченное время. Нужно войти заново, это займёт полминуты.",
                      "The Claude Code CLI sign-in has expired and can no longer be refreshed — that token has a limited lifetime. Signing in again takes half a minute."),
            s1: tr("1. Запустите Claude Code в Терминале:", "1. Start Claude Code in Terminal:"),
            cmd1: "claude",
            s2: tr("2. Внутри выполните команду входа:", "2. Inside, run the sign-in command:"),
            cmd2: "/login",
            s3: tr("3. Войдите через браузер — Claude Code перезапишет токен.",
                   "3. Sign in through the browser — Claude Code rewrites the token."),
            s4: tr("4. Вернитесь сюда и нажмите «Обновить».",
                   "4. Come back here and tap “Refresh”."),
            note: tr("Работающая сессия в настольном приложении Claude монитору не поможет: у него свой вход, а читается именно токен Claude Code CLI. Пока вы не войдёте заново, монитор не запрашивает лимиты — старые цифры остаются на карточке как есть.",
                     "An active session in the Claude desktop app won't help: it has its own sign-in, while the monitor reads the Claude Code CLI token. Until you sign in again the monitor stops asking for limits — the old numbers just stay on the card."),
            copy: tr("Скопировать", "Copy"),
            copied: tr("Скопировано", "Copied"))
    }
    return ClaudeFixCopy(
        title: tr("Подключить Claude Code", "Connect Claude Code"),
        intro: tr("Монитор читает лимиты из входа Claude Code CLI — не из настольного приложения Claude.",
                  "The monitor reads limits from the Claude Code CLI login — not the Claude desktop app."),
        s1: tr("1. Установите Claude Code CLI (если ещё не установлен):",
               "1. Install the Claude Code CLI (if you don’t have it yet):"),
        cmd1: CLAUDE_INSTALL_CMD,
        s2: tr("2. Если после установки команда claude не находится — добавьте её в PATH и откройте новое окно Терминала:",
               "2. If claude isn’t found afterward, add it to your PATH and open a new Terminal window:"),
        cmd2: CLAUDE_PATH_CMD,
        s3: tr("3. Запустите claude и войдите через браузер (или командой /login).",
               "3. Run claude and sign in through the browser (or the /login command)."),
        s4: tr("4. Вернитесь сюда и нажмите «Обновить».",
               "4. Come back here and tap “Refresh”."),
        note: tr("Вход в настольное приложение Claude не подходит: нужен именно вход Claude Code CLI — он создаёт токен, который читает монитор.",
                 "Signing into the Claude desktop app won’t work — you need the Claude Code CLI login, which creates the token the monitor reads."),
        copy: tr("Скопировать", "Copy"),
        copied: tr("Скопировано", "Copied"))
}

func remoteSignInStrings(product: String, machine: String, status: String?, expiredReason: String?) -> ClaudeFixCopy {
    let isClaude = product == "claude"
    let name = isClaude ? "Claude Code" : "Codex"
    let canRenew = status == "expired" && expiredReason == "cli_refresh_pending"
    let intro = canRenew
        ? tr("Машина \(machine) сообщила, что срок входа в \(name) истёк. \(name) может продлить вход на этой машине. На этом Mac ничего делать не нужно.",
             "The machine \(machine) reported that the \(name) sign-in has expired. \(name) can renew the sign-in on that machine. Nothing to do on this Mac.")
        : tr("Машина \(machine) сообщила о проблеме со входом в \(name). Войдите на \(machine). На этом Mac ничего делать не нужно.",
             "The machine \(machine) reported a \(name) sign-in problem. Sign in on \(machine). Nothing to do on this Mac.")
    let signInLink = isClaude
        ? tr("Команда входа покажет ссылку. Откройте её в браузере на любом компьютере и войдите в нужный аккаунт Claude. Если появится запрос кода, вставьте код в терминал на \(machine).",
             "The sign-in command shows a link. Open it in a browser on any computer and sign in to the right Claude account. If prompted for a code, paste it into the terminal on \(machine).")
        : tr("Команда входа покажет ссылку и код. Откройте ссылку в браузере на любом компьютере. Войдите в нужный аккаунт ChatGPT и введите код.",
             "The sign-in command shows a link and a code. Open the link in a browser on any computer. Sign in to the right ChatGPT account and enter the code.")
    let s1: String
    let s2: String
    if canRenew && isClaude {
        s1 = tr("1. Откройте терминал на \(machine) (например, по ssh) и запустите Claude Code — он сам продлит вход. Затем выйдите командой /exit:",
                "1. Open a terminal on \(machine) (for example, over ssh) and start Claude Code — it renews the sign-in itself. Then quit with /exit:")
        s2 = tr("2. Если Claude Code попросит войти заново, выполните:", "2. If Claude Code asks you to sign in again, run:")
    } else if canRenew {
        s1 = tr("1. Запустите Codex в терминале на \(machine) (например, по ssh). Если сессия открылась, введите /status и дождитесь результата. При проверке лимитов Codex попробует продлить вход. Затем выйдите командой /exit:",
                "1. Start Codex in a terminal on \(machine) (for example, over ssh). If the session opens, enter /status and wait for the result. Codex will try to renew the sign-in when it checks your limits. Then quit with /exit:")
        s2 = tr("2. Если Codex попросит войти заново или сообщит об ошибке входа, закройте его и выполните в терминале:",
                "2. If Codex asks you to sign in again or reports a sign-in error, quit Codex and run this in the terminal:")
    } else {
        s1 = tr("1. Откройте терминал на \(machine) (например, по ssh) и выполните:",
                "1. Open a terminal on \(machine) (for example, over ssh) and run:")
        s2 = tr("2. \(signInLink) Когда команда входа сообщит об успехе, проверьте вход в том же терминале:",
                "2. \(signInLink) When the sign-in command reports success, check the sign-in in the same terminal:")
    }
    let s3: String
    if isClaude {
        s3 = canRenew ? "3. " + signInLink
            : tr("3. Если вход не выполнен или указан другой аккаунт, повторите шаги 1–2 с нужным аккаунтом.",
                 "3. If you are signed out or the status shows a different account, repeat steps 1–2 with the right account.")
    } else {
        let deviceCodeHelp = tr("Если вход по коду устройства отключён, включите его в настройках безопасности личного аккаунта ChatGPT. Для рабочего аккаунта попросите администратора включить его в разрешениях рабочего пространства. После включения повторите команду входа.",
                                "If device code login is disabled, enable it in your personal ChatGPT account's security settings. For a work account, ask an admin to enable it in workspace permissions. After it is enabled, run the sign-in command again.")
        s3 = "3. " + (canRenew ? signInLink + " " : "") + deviceCodeHelp
    }
    let startCommand = isClaude ? "claude" : "codex"
    let loginCommand = isClaude ? "claude auth login" : "codex login --device-auth"
    let statusCommand = isClaude ? "claude auth status" : "codex login status"
    return ClaudeFixCopy(
        title: tr("Вход на \(machine)", "Sign in on \(machine)"),
        intro: intro,
        s1: s1,
        cmd1: canRenew ? startCommand : loginCommand,
        s2: s2,
        cmd2: canRenew ? loginCommand : statusCommand,
        s3: s3,
        s4: tr("4. Карточка обновится сама после следующего опроса на \(machine).",
               "4. The card updates by itself after the next poll on \(machine)."),
        note: tr("Вход в браузере или в приложении на этом Mac карточку не починит: лимиты публикует \(name) CLI на \(machine).",
                 "Signing in through a browser or an app on this Mac won't fix this card: \(machine) publishes the limits from its \(name) CLI."),
        copy: tr("Скопировать", "Copy"),
        copied: tr("Скопировано", "Copied"),
        showsRefresh: false)
}

func gray(_ w: CGFloat, _ a: CGFloat) -> NSColor { NSColor(white: w, alpha: a) }

func sfCGImage(_ name: String, _ pt: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> CGImage? {
    guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
    let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: weight)
        .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    guard let conf = base.withSymbolConfiguration(cfg) else { return nil }
    var r = CGRect(origin: .zero, size: conf.size)
    return conf.cgImage(forProposedRect: &r, context: nil, hints: nil)
}

func drawSF(_ ctx: CGContext, _ name: String, in rect: CGRect, _ color: NSColor, weight: NSFont.Weight = .regular) {
    guard let img = sfCGImage(name, rect.height, weight, color) else { return }
    let iw = CGFloat(img.width), ih = CGFloat(img.height)
    let scale = min(rect.width / iw, rect.height / ih)
    let w = iw * scale, h = ih * scale
    ctx.draw(img, in: CGRect(x: rect.midX - w/2, y: rect.midY - h/2, width: w, height: h))
}

func drawPower(_ ctx: CGContext, _ r: CGRect, _ color: NSColor) {
    let c = CGPoint(x: r.midX, y: r.midY)
    let rad = min(r.width, r.height) * 0.42
    ctx.saveGState()
    ctx.setStrokeColor(cg(color)); ctx.setLineWidth(1.7); ctx.setLineCap(.round)
    ctx.beginPath()
    ctx.addArc(center: c, radius: rad, startAngle: .pi * 110 / 180, endAngle: .pi * 70 / 180, clockwise: false)
    ctx.strokePath()
    ctx.beginPath()
    ctx.move(to: CGPoint(x: c.x, y: c.y + rad * 0.15))
    ctx.addLine(to: CGPoint(x: c.x, y: c.y + rad * 1.15))
    ctx.strokePath()
    ctx.restoreGState()
}

/// Auto legend, variant B of design/mockups/auto-poll-footer-2026-11-03: two lines in the
/// 218–318 zone between «А» (right edge 211) and power (left edge 324); height +0.
enum AutoLegendMetrics {
    static let x0: CGFloat = 218, x1: CGFloat = 318
    static let rowH: CGFloat = 11.5, font: CGFloat = 9.5
    static let nameGap: CGFloat = 5, valueGap: CGFloat = 4, dot: CGFloat = 6, dotGap: CGFloat = 3
}
/// Rects are top-down (y grows downward from the panel top), like `top` in drawPollFooter.
struct AutoLegendLine {
    var row: RemoteAutoLegendRow
    var top: CGFloat
    var name: NSAttributedString, nameRect: CGRect
    var machine: NSAttributedString?, machineRect: CGRect, dotRect: CGRect
    var value: NSAttributedString, valueRect: CGRect
}
func autoLegendLayout(_ rows: [RemoteAutoLegendRow], top: CGFloat) -> [AutoLegendLine] {
    typealias M = AutoLegendMetrics
    let shown = Array(rows.prefix(2))
    // One line is centred (F+6.25); two lines start at F+0.5 and F+12.
    let first = top + (shown.count == 1 ? (24 - M.rowH) / 2 : (24 - 2 * M.rowH) / 2)
    func width(_ a: NSAttributedString) -> CGFloat { lineWidth(CTLineCreateWithAttributedString(a)) }
    func make(_ s: String, _ weight: NSFont.Weight, _ alpha: CGFloat) -> NSAttributedString {
        ctAttr(s, ctFont(M.font, weight), cg(gray(1, alpha)))
    }
    var lines: [AutoLegendLine] = []
    for (index, row) in shown.enumerated() {
        let y = first + CGFloat(index) * M.rowH
        let name = make(row.name, .semibold, 0.62), nameW = width(name)
        let value = row.valueIsTime ? make(row.value, .regular, 0.5) : make(row.value, .semibold, 0.95)
        let valueW = width(value), valueX = M.x1 - valueW
        var machine: NSAttributedString? = nil
        var machineRect = CGRect.zero, dotRect = CGRect.zero
        if let full = row.machine {
            // Only the machine name is shortened; product name and value never are.
            let room = (M.x1 - M.x0) - (nameW + M.nameGap + valueW) - M.valueGap - M.dot - M.dotGap
            var fitted = fitAttr(full, maxW: max(0, room)) { make($0, .regular, 0.5) }
            if width(fitted) > room { fitted = make("", .regular, 0.5) }
            let machineW = width(fitted)
            let dotX = valueX - M.valueGap - machineW - M.dotGap - M.dot
            dotRect = CGRect(x: dotX, y: y + M.rowH / 2 + 0.5 - M.dot / 2, width: M.dot, height: M.dot)
            machineRect = CGRect(x: dotX + M.dot + M.dotGap, y: y, width: machineW, height: M.rowH)
            machine = fitted
        }
        lines.append(AutoLegendLine(row: row, top: y, name: name, nameRect: CGRect(x: M.x0, y: y, width: nameW, height: M.rowH),
                                    machine: machine, machineRect: machineRect, dotRect: dotRect,
                                    value: value, valueRect: CGRect(x: valueX, y: y, width: valueW, height: M.rowH)))
    }
    return lines
}

/// Shared 360-point footer; Auto paint only consumes an interval snapshot.
func drawPollFooter(_ ctx: CGContext, size: CGSize, top: CGFloat, interval: TimeInterval,
                    updated: Date?, autoIntervals: [String: TimeInterval], advanced: Bool = false, views: [AccountView]? = nil) -> [Hit] {
    let H = size.height, auto = autoPollEnabled()
    var hits: [Hit] = []
    func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: x, y: H - y - h, width: w, height: h)
    }
    func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: alpha)
    }
    func attr(_ s: String, _ sz: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        ctAttr(s, ctFont(sz, weight), cg(color))
    }
    func textC(_ a: NSAttributedString, x: CGFloat, y: CGFloat, h: CGFloat, align: Int = 0) {
        let line = CTLineCreateWithAttributedString(a)
        var asc: CGFloat = 0, desc: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
        let dx = align == 1 ? x - w / 2 : align == 2 ? x - w : x
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: dx, y: H - y - (h - asc - desc) / 2 - desc * 0.15 - asc)
        CTLineDraw(line, ctx)
    }
    func fill(_ r: CGRect, radius: CGFloat, color: NSColor) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.setFillColor(cg(color)); ctx.fillPath()
    }
    fill(rect(16, top, 160, 24), radius: 8, color: gray(1, 0.06))
    for (i, seg) in POLL_CHOICES.enumerated() {
        let r = rect(16 + CGFloat(i) * 40, top, 40, 24)
        let selected = pollSelected(seg.sec, manual: interval, autoIntervals: autoIntervals, views: views)
        if selected { fill(r.insetBy(dx: 2, dy: 2), radius: 6, color: gray(1, advanced ? 0.18 : 0.13)) }
        textC(attr(tr(seg.ru, seg.en), advanced ? 12 : 11, selected ? .semibold : advanced ? .medium : .regular,
                   gray(1, selected ? 0.95 : 0.5)), x: r.midX, y: top, h: 24, align: 1)
        hits.append(Hit(id: "iv\(Int(seg.sec))", rect: r, tooltip: pollTooltip(seg.sec, autoIntervals: autoIntervals, views: views)))
    }
    let autoHit = rect(176, top, 40, 24), capsule = rect(181, top + 2, 30, 20)
    let path = CGPath(roundedRect: capsule, cornerWidth: 10, cornerHeight: 10, transform: nil)
    if auto {
        ctx.saveGState(); ctx.addPath(path); ctx.clip()
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                    colors: [cg(color(52, 121, 239)), cg(color(121, 104, 232))] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: capsule.minX, y: capsule.maxY),
                                   end: CGPoint(x: capsule.maxX, y: capsule.minY), options: [])
        }
        ctx.restoreGState()
    } else { fill(capsule, radius: 10, color: color(38, 50, 74)) }
    ctx.addPath(CGPath(roundedRect: capsule.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 9.5, cornerHeight: 9.5, transform: nil))
    ctx.setStrokeColor(cg(auto ? color(184, 207, 255, 0.35) : color(130, 154, 213)))
    ctx.setLineWidth(1); ctx.strokePath()
    let labelColor = color(217, 229, 255)
    textC(attr(tr("А", "A"), 12, .semibold, auto ? gray(1, 1) : labelColor), x: autoHit.midX, y: top, h: 24, align: 1)
    hits.append(Hit(id: "iv0", rect: autoHit, tooltip: pollTooltip(0, autoIntervals: autoIntervals, views: views)))
    // Auto legend (variant B): only in Auto; foreign rows are text, never a lit segment.
    if auto, let views = views {
        let model = remoteAutoFooter(views: views, enabled: Set(["claude", "codex"].filter { productEnabled($0) }),
                                     intervals: autoIntervals, language: appLang(),
                                     now: remoteRenderNow(), timeZone: remoteRenderTimeZone())
        let lines = autoLegendLayout(model.legend, top: top)
        for line in lines {
            let h = AutoLegendMetrics.rowH
            textC(line.name, x: line.nameRect.minX, y: line.top, h: h)
            if let machine = line.machine {
                let d = line.dotRect
                ctx.setFillColor(cg(remoteFreshnessInk(line.row.tone)))
                ctx.fillEllipse(in: rect(d.minX, d.minY, d.width, d.height))
                textC(machine, x: line.machineRect.minX, y: line.top, h: h)
            }
            textC(line.value, x: line.valueRect.minX, y: line.top, h: h)
        }
        if !lines.isEmpty {
            hits.append(Hit(id: "autolegend", rect: rect(AutoLegendMetrics.x0, top, AutoLegendMetrics.x1 - AutoLegendMetrics.x0, 24),
                            tooltip: model.legendTooltip))
        }
    }
    let power = rect(320, top, 24, 24)
    drawPower(ctx, power.insetBy(dx: 4, dy: 4), gray(1, advanced ? 0.5 : 0.6))
    hits.append(Hit(id: "quit", rect: power))
    return hits
}

// Refresh feedback belongs to the provider card, never to a second panel background.
// All visible accounts feed the card layout. The menu projection stays separate.
// Preview seams never initialize live sync or credentials.
var REMOTE_ACCOUNT_VIEWS_PREVIEW: [AccountView]? = nil
var REMOTE_MANUAL_PHASE: RemoteManualPhase = .idle
private var REMOTE_READER_MANUAL_PHASE: RemoteManualPhase? = nil
private var remoteManualRefresh: RemoteManualRefreshController?
// Scoped to one NSView draw or an explicit isolated bitmap scene. Only the
// live NSView draw emits events; every scene restores its caller with defer.
private var REMOTE_ACCOUNT_FRAME: RemoteAccountFrame? = nil
private var REMOTE_RENDER_TIME_ZONE: TimeZone? = nil
private var REMOTE_RENDER_ISOLATED = false
func remoteRenderNow() -> Date { REMOTE_ACCOUNT_FRAME?.now ?? Date() }
func remoteRenderCalendar() -> Calendar {
    guard let zone = REMOTE_RENDER_TIME_ZONE else { return Calendar.current }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    return calendar
}
func remoteRenderTimeZone() -> TimeZone { REMOTE_RENDER_TIME_ZONE ?? .current }
func withRemoteRenderScene<T>(frame: RemoteAccountFrame, timeZone: TimeZone,
                              manual: RemoteManualPhase, readerManual: RemoteManualPhase? = nil, body: () -> T) -> T {
    let previousFrame = REMOTE_ACCOUNT_FRAME, previousZone = REMOTE_RENDER_TIME_ZONE
    let previousManual = REMOTE_MANUAL_PHASE, previousReaderManual = REMOTE_READER_MANUAL_PHASE
    let previousIsolation = REMOTE_RENDER_ISOLATED
    let previousDayCalendar = dayKeyFormatter.calendar, previousDayZone = dayKeyFormatter.timeZone
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
    dayKeyFormatter.calendar = calendar; dayKeyFormatter.timeZone = timeZone
    REMOTE_ACCOUNT_FRAME = frame; REMOTE_RENDER_TIME_ZONE = timeZone
    REMOTE_MANUAL_PHASE = manual; REMOTE_READER_MANUAL_PHASE = readerManual; REMOTE_RENDER_ISOLATED = true
    defer {
        REMOTE_ACCOUNT_FRAME = previousFrame; REMOTE_RENDER_TIME_ZONE = previousZone
        REMOTE_MANUAL_PHASE = previousManual; REMOTE_READER_MANUAL_PHASE = previousReaderManual
        REMOTE_RENDER_ISOLATED = previousIsolation
        dayKeyFormatter.calendar = previousDayCalendar; dayKeyFormatter.timeZone = previousDayZone
    }
    return body()
}
private func renderedHasHistory(_ subscription: HistorySubscription?) -> Bool {
    guard let subscription = subscription else { return false }
    if dailyUsage(subscription.product, days: 35, index: subscription.index, now: remoteRenderNow())
        .contains(where: { $0.tokens > 0 || $0.turns > 0 }) { return true }
    guard !REMOTE_RENDER_ISOLATED else { return false }
    return subscription.accounts.contains {
        !UsageHistory.shared.samples(subscription.product, acct: $0.historyKey, since: Date(timeIntervalSince1970: 0)).isEmpty
    }
}
struct HistorySubscriptionPrice {
    var usd: Double
    var estimated: Bool
    var ownerSet: Bool
}
/// One-time product migration: newest priced account, then own account, then stable ID.
/// Legacy dictionaries are retained verbatim, including prices that did not win.
func migratedProductSubscriptionPrices(_ subscriptions: [HistorySubscription], existing: [String: Double],
                                       legacy: [String: Double], local: [String: Double] = [:]) -> [String: Double] {
    var prices = existing
    let all = subscriptions.flatMap { $0.accounts }
    for subscription in subscriptions where prices[subscription.product] == nil {
        let accounts = subscription.accounts.sorted {
            let a = $0.data.asOf ?? .distantPast, b = $1.data.asOf ?? .distantPast
            if a != b { return a > b }
            if $0.isLocal != $1.isLocal { return $0.isLocal }
            return remoteAccountID($0) < remoteAccountID($1)
        }
        for account in accounts {
            let keys = [remoteAccountID(account)] + (all.filter { $0.historyKey == account.historyKey }.count == 1 ? [account.historyKey] : [])
            let price = keys.compactMap { legacy[$0] }.first { $0.isFinite && $0 >= 0 }
                ?? (account.isLocal ? local[subscription.product] : nil)
            if let price = price, price.isFinite, price >= 0 { prices[subscription.product] = price; break }
        }
    }
    return prices
}
func effectiveProductSubscriptionPrices(_ subscriptions: [HistorySubscription], defaults: UserDefaults = .standard) -> [String: Double] {
    var local: [String: Double] = [:]
    for product in ["claude", "codex"] {
        let key = product == "claude" ? "subClaude" : "subCodex"
        if defaults.object(forKey: key) != nil { local[product] = defaults.double(forKey: key) }
    }
    return migratedProductSubscriptionPrices(subscriptions,
        existing: defaults.object(forKey: "productSubscriptionUSD") as? [String: Double] ?? [:],
        legacy: defaults.object(forKey: "accountSubscriptionUSD") as? [String: Double] ?? [:], local: local)
}
func migrateProductSubscriptionPrices(_ subscriptions: [HistorySubscription], defaults: UserDefaults = .standard) {
    let prices = effectiveProductSubscriptionPrices(subscriptions, defaults: defaults)
    let stored = defaults.object(forKey: "productSubscriptionUSD") as? [String: Double] ?? [:]
    if prices != stored { defaults.set(prices, forKey: "productSubscriptionUSD") }
}
func subscriptionPriceChoices(_ product: String) -> [Double] {
    product == "claude" ? [20, 100, 200] : [20, 100, 200, 500]
}
func setProductSubscriptionPrice(_ product: String, usd: Double, defaults: UserDefaults = .standard) {
    guard ["claude", "codex"].contains(product), usd.isFinite, usd >= 0 else { return }
    var prices = defaults.object(forKey: "productSubscriptionUSD") as? [String: Double] ?? [:]
    prices[product] = usd
    defaults.set(prices, forKey: "productSubscriptionUSD")
}
func historySubscriptionPrice(_ subscription: HistorySubscription, overrides: [String: Double],
                              fallback: (usd: Double, estimated: Bool)) -> HistorySubscriptionPrice {
    if let price = overrides[subscription.product], price.isFinite, price >= 0 {
        return HistorySubscriptionPrice(usd: price, estimated: false, ownerSet: true)
    }
    let plan = subscription.representative?.data.plan?.lowercased() ?? ""
    let known = ["free", "go", "plus", "pro", "max", "max_5x", "max_20x"].contains(plan)
    return HistorySubscriptionPrice(usd: fallback.usd, estimated: known ? false : fallback.estimated, ownerSet: false)
}
func resolvedHistorySubscriptionPrice(_ subscription: HistorySubscription, in subscriptions: [HistorySubscription],
                                      defaults: UserDefaults = .standard) -> HistorySubscriptionPrice {
    let fallback = subscription.representative.map {
        subscriptionUSD($0.product, plan: $0.data.plan?.lowercased(), tier: $0.tier, isLocal: false)
    } ?? (usd: 0, estimated: false)
    return historySubscriptionPrice(subscription, overrides: effectiveProductSubscriptionPrices(subscriptions, defaults: defaults), fallback: fallback)
}
/// Settings and history resolve the same product, title and price through this path.
func historyMoneyRows(_ subscriptions: [HistorySubscription], defaults: UserDefaults = .standard) -> [RemoteMoneyRow] {
    return subscriptions.map { subscription in
        let price = resolvedHistorySubscriptionPrice(subscription, in: subscriptions, defaults: defaults)
        return remoteMoneyRow(subscription, summary: subscriptionMoneySummary(subscription,
            price: (price.usd, price.estimated), ownerPrice: price.ownerSet, now: remoteRenderNow()), language: appLang())
    }
}
private func subscriptionMigrationNote(_ subscription: HistorySubscription) -> String {
    let legacy = UserDefaults.standard.object(forKey: "accountSubscriptionUSD") as? [String: Double] ?? [:]
    let prices = Set(subscription.accounts.flatMap { [legacy[remoteAccountID($0)], legacy[$0.historyKey]].compactMap { $0 }
            .filter { $0.isFinite && $0 >= 0 && $0 < Double(Int.max) } }).sorted()
    guard prices.count > 1 else { return "" }
    return tr(" · прежние цены аккаунтов сохранены: ", " · previous account prices retained: ")
        + prices.map { "$" + String(Int($0)) }.joined(separator: ", ")
}
private func historyMoneyNotes(_ rows: [RemoteMoneyRow]) -> [String] {
    remoteMoneyNoteLines(rows, language: appLang(), width: Double(ADV_IW)) {
        Double(lineWidth(CTLineCreateWithAttributedString(ctAttr($0, ctFont(9.5, .regular), cg(gray(1, 0.5))))))
    }
}

func localAccountCaptions(defaults: UserDefaults = .standard) -> [String: RemoteCaption] {
    remoteCaptionStoredRecords(defaults.object(forKey: "localAccountCaptions") as? [String: Any] ?? [:])
}
private func applyingLocalCaptions(_ views: [AccountView], remote: [String: RemoteCaption] = [:], now: Date,
                                   local: [String: RemoteCaption]? = nil) -> [AccountView] {
    let captions = remoteCaptionMerge(local: local ?? localAccountCaptions(), remote: remote, now: now)
    return views.map { value in
        var value = remoteSanitizedView(value)
        if let label = value.label, let caption = captions[label] {
            value.customCaption = caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : caption.text
            value.caption = value.customCaption ?? remoteDefaultCaption(value)
        }
        return value
    }.sorted {
        if $0.product != $1.product { return $0.product == "claude" }
        if $0.isLocal != $1.isLocal { return $0.isLocal }
        let locale = Locale(identifier: appLang() == "en" ? "en_US" : "ru_RU")
        let order = $0.caption.compare($1.caption, options: [.caseInsensitive], locale: locale)
        return order == .orderedSame ? ($0.label ?? $0.historyKey) < ($1.label ?? $1.historyKey) : order == .orderedAscending
    }
}
/// Use the scheduler's initial Auto state for a product not persisted yet.
func localAccountIntervals(auto: Bool, states: [String: AutoPollState], manual: TimeInterval) -> [String: TimeInterval] {
    Dictionary(uniqueKeysWithValues: ["claude", "codex"].map { product in
        (product, auto ? (states[product] ?? AutoPollState()).interval : normalizedPollInterval(manual))
    })
}
private func captureAccountFrame(_ claude: LimitData, _ codex: LimitData, now: Date) -> RemoteAccountFrame {
    let isolated = CommandLine.arguments.contains { $0.contains("selftest") || $0.contains("preview") }
    let ui = isolated ? (SYNC_PREVIEW ?? SyncUIState()) : syncUIState()
    let sync = ReaderSyncState(phase: ui.phase, warning: syncWarning(ui, now: now), lastReadOkAt: ui.lastSync)
    let hidden = hiddenAccounts(), menu = menuAccountSelection()
    if let all = REMOTE_ACCOUNT_VIEWS_PREVIEW {
        let all = applyingLocalCaptions(all, now: now).map { remotePresentationView($0, sync: sync, now: now) }
        let visible = all.filter { !remoteAccountIsHidden($0, hidden: hidden) }
        var frame = RemoteAccountFrame(now: now, sync: sync, allViews: all, visibleViews: visible, displayedViews: visible)
        frame.subscriptions = historySubscriptions(views: all, index: historyPreviewIndex(all), now: now, language: appLang())
        return frame
    }
    let cache = isolated ? SyncRemoteCache() : GitHubSync.shared.remoteSnapshot()
    let resolved = remoteAccountFrame(local: (selectedLimits(claude, product: "claude"), selectedLimits(codex, product: "codex")),
        localIds: isolated ? [:] : readerLocalSnapshot.snapshot().ids, remote: cache, hidden: hidden, menu: menu,
        sync: sync, now: now,
        localMachineName: machineTag(setting: UserDefaults.standard.string(forKey: "machineName") ?? "macbook", hostname: "mac"),
        localMachineId: isolated ? "local" : GitHubSync.shared.machineId,
        localIntervals: localAccountIntervals(auto: autoPollEnabled(), states: loadAutoPollStates(),
            manual: UserDefaults.standard.double(forKey: "interval")))
    let all = applyingLocalCaptions(resolved.allViews, remote: cache.captions ?? [:], now: now)
        .map { remotePresentationView($0, sync: sync, now: now) }
    let visible = all.filter { !remoteAccountIsHidden($0, hidden: hidden) }
    var frame = RemoteAccountFrame(now: now, sync: sync, allViews: all, visibleViews: visible, displayedViews: visible)
    frame.subscriptions = historySubscriptions(views: all,
        index: historyUsageIndex(local: isolated ? UsageIndex() : UsageLogs.shared.snapshot(), remote: cache), now: now, language: appLang(),
        remoteAccounts: cache.accounts ?? [])
    return frame
}
func displayAccountViews(_ claude: LimitData, _ codex: LimitData, now: Date = Date(), includeHidden: Bool = false) -> [AccountView] {
    // Auto describes polling, which continues when a card is hidden (N1).
    // Card selection and reader-state logging keep the default visibility filter.
    let frame = REMOTE_ACCOUNT_FRAME ?? captureAccountFrame(claude, codex, now: now)
    return includeHidden ? frame.allViews : frame.visibleViews
}
func displayedCardViews(_ claude: LimitData, _ codex: LimitData, now: Date = Date()) -> [AccountView] {
    let frame = REMOTE_ACCOUNT_FRAME ?? captureAccountFrame(claude, codex, now: now)
    return remoteSortedPresentationViews(views: frame.visibleViews.map { remotePresentationView($0, sync: frame.sync, now: frame.now) }, language: appLang())
}
func remoteMissingSetupProduct(visible: [AccountView], all: [AccountView], polling: [String: Bool]) -> String? {
    guard visible.count == 1, let only = visible.first, only.isLocal, only.data.source == nil else { return nil }
    let missing = only.product == "claude" ? "codex" : "claude"
    guard polling[missing] == true,
          !all.contains(where: { $0.product == missing && $0.data.present }) else { return nil }
    return missing
}
/// Preserve the original two local slots, including the enabled product's setup card.
/// Remote accounts have their own grid and never gain a speculative setup placeholder.
func simpleCardViews(_ claude: LimitData, _ codex: LimitData) -> [AccountView] {
    let frame = REMOTE_ACCOUNT_FRAME ?? captureAccountFrame(claude, codex, now: remoteRenderNow())
    let views = displayedCardViews(claude, codex)
    guard frame.sync.phase != .on,
          let missing = remoteMissingSetupProduct(visible: views, all: frame.allViews,
              polling: ["claude": productEnabled("claude"), "codex": productEnabled("codex")]),
          let only = views.first else { return views }
    let placeholder = AccountView(product: missing, label: nil, historyKey: "l:missing", caption: missing == "claude" ? "Claude Code" : "Codex",
        data: LimitData(present: false), isLocal: true, tier: nil, usageDays: [:], machines: [], state: .fresh)
    return missing == "claude" ? [placeholder, only] : [only, placeholder]
}
func cardPresentation(_ view: AccountView, narrow: Bool, now: Date = Date(),
                      productAccountCount: Int? = nil) -> RemoteCardPresentation {
    let at = REMOTE_ACCOUNT_FRAME?.now ?? now
    let sync: ReaderSyncState
    if let frame = REMOTE_ACCOUNT_FRAME { sync = frame.sync }
    else {
        let isolated = CommandLine.arguments.contains { $0.contains("selftest") || $0.contains("preview") }
        let ui = isolated ? (SYNC_PREVIEW ?? SyncUIState()) : syncUIState()
        sync = ReaderSyncState(phase: ui.phase, warning: syncWarning(ui, now: at), lastReadOkAt: ui.lastSync)
    }
    let readerPhase = REMOTE_RENDER_ISOLATED ? REMOTE_READER_MANUAL_PHASE : remoteManualRefresh?.phase(now: at)
    let manualPhase = REMOTE_RENDER_ISOLATED ? REMOTE_MANUAL_PHASE
        : (view.product == "codex" && view.isLocal ? (c4ManualPhase(c4CodexManualPhase, startedAt: c4CodexManualStartedAt, now: at) ?? readerPhase ?? REMOTE_MANUAL_PHASE) : (readerPhase ?? REMOTE_MANUAL_PHASE))
    let productCount = productAccountCount ?? (REMOTE_ACCOUNT_FRAME?.visibleViews ?? []).filter {
        $0.product == view.product
    }.count
    return remotePresentationCard(view, sync: sync, language: appLang(), narrow: narrow, now: at,
        timeZone: remoteRenderTimeZone(), manual: manualPhase, productAccountCount: max(1, productCount),
        readerManual: readerPhase)
}
func drawRemoteSourceHeader(_ ctx: CGContext, header: RemoteSourceHeader, in rect: CGRect,
                            font: NSFont, prefix: String = "") {
    func measure(_ value: String) -> Double {
        Double(lineWidth(CTLineCreateWithAttributedString(ctAttr(value, font as CTFont, cg(gray(1, 0.5))))))
    }
    let prefixWidth = measure(prefix)
    let layout = remoteSourceHeaderLayout(header, availableWidth: max(0, Double(rect.width) - prefixWidth), measure: measure)
    ctx.saveGState(); defer { ctx.restoreGState() }
    ctx.textMatrix = .identity
    func drawText(_ value: String, x: Double) {
        ctx.textPosition = CGPoint(x: rect.minX + CGFloat(x), y: rect.midY - 3.5)
        CTLineDraw(CTLineCreateWithAttributedString(ctAttr(value, font as CTFont, cg(gray(1, 0.5)))), ctx)
    }
    drawText(prefix, x: 0)
    for (index, run) in layout.runs.enumerated() {
        let ink = remoteFreshnessInk(run.tone)
        let x = prefixWidth + run.x
        ctx.setFillColor(cg(ink))
        ctx.fillEllipse(in: CGRect(x: rect.minX + CGFloat(x), y: rect.midY - 3, width: 6, height: 6))
        drawText(run.name, x: x + run.dotWidth + run.nameGap)
        if index + 1 < layout.runs.count { drawText(", ", x: x + 9 + measure(run.name)) }
    }
    if layout.overflow > 0 { drawText(" +\(layout.overflow)", x: prefixWidth + layout.overflowX) }
}

/// Machine dot colour shared by the card header and the Auto footer legend.
func remoteFreshnessInk(_ tone: RemoteFreshnessTone) -> NSColor {
    switch tone {
    case .fresh: return ADV_MODEL[0]   // #33D9B3
    case .late: return ADV_WARN        // #FFA00A
    case .old: return ADV_CRIT         // #FF453B
    case .unknown: return gray(1, 0.35)
    }
}
func remoteToneColor(_ tone: String) -> NSColor {
    tone == "amber" ? NSColor(srgbRed: 1, green: 0.62, blue: 0.18, alpha: 1)
        : (tone == "ADV_LINK" ? ADV_LINK : gray(1, 0.5))
}
func remoteRefreshAvailable(_ claude: LimitData, _ codex: LimitData) -> Bool {
    let frame: RemoteAccountFrame = REMOTE_ACCOUNT_FRAME ?? captureAccountFrame(claude, codex, now: Date())
    if frame.sync.phase == .on { return true }
    return frame.visibleViews.contains { (card: AccountView) -> Bool in
        !card.isLocal || card.data.source != nil
    }
}
func hasQuotaCards(_ claude: LimitData, _ codex: LimitData) -> Bool {
    !displayedCardViews(claude, codex).isEmpty
}
func quotaFeedback(_ d: LimitData, now: Double = Date().timeIntervalSince1970, language: String? = nil) -> QuotaRefreshFeedback {
    let now = REMOTE_ACCOUNT_FRAME?.now.timeIntervalSince1970 ?? now
    return quotaRefreshFeedback(inFlight: d.refreshInFlight, serverUntil: d.serverRetryAt, localUntil: d.localRetryAt,
        failed: d.pollFailed || d.error != nil, authenticationRequired: d.auth != .ok,
        dataAt: d.asOf?.timeIntervalSince1970, nextAutomaticAt: d.nextPollAt?.timeIntervalSince1970,
        now: now, english: (language ?? appLang()) == "en", credentialIssue: d.credentialIssue, permissionPending: d.permissionRequestInFlight)
}
/// Shared by Simple's body and the quota footer, including their pre-AppKit tests.
struct SimpleCardStatus {
    let showsSnapshotWarning: Bool
    let feedback: QuotaRefreshFeedback
    var showsResetRows: Bool { !showsSnapshotWarning }
}
func simpleCardStatus(_ view: AccountView, now: Date, language: String? = nil) -> SimpleCardStatus {
    SimpleCardStatus(showsSnapshotWarning: remoteSimpleShowsSnapshotWarning(view, now: now),
        feedback: quotaFeedback(view.data, now: now.timeIntervalSince1970, language: language))
}
func quotaTimestamp(_ value: Double?) -> String {
    guard let value = value, value.isFinite, value >= 0, value < 253402300800 else { return "—" }
    let date = Date(timeIntervalSince1970: value)
    let f = DateFormatter(); f.timeZone = remoteRenderTimeZone(); f.dateFormat = remoteRenderCalendar().isDate(date, inSameDayAs: remoteRenderNow()) ? "HH:mm" : "dd.MM HH:mm"
    return f.string(from: date)
}
func quotaTooltip(_ d: LimitData, now: Double = Date().timeIntervalSince1970) -> String {
    let feedback = quotaFeedback(d, now: now)
    let next = d.refreshInFlight ? tr("после ответа", "after response") : quotaTimestamp(feedback.nextAutomaticAt)
    let issue: String
    switch d.credentialIssue {
    case .readInteractionRequired: issue = tr("Для чтения Связки ключей нужно разрешение. Разрешите доступ явным действием; фоновое обновление не запрашивает разрешений.", "Reading Keychain needs permission. Allow access explicitly; background refresh does not request permission.")
    case .writeUnavailable: issue = tr("Не удалось сохранить обновлённые данные входа в Связке ключей. Разблокируйте её и повторите обновление. Ошибка сохранения не означает, что вход истёк.", "Could not save renewed sign-in to Keychain. Unlock it and refresh again. A storage failure does not mean the sign-in expired.")
    default: issue = ""
    }
    return [feedback.status, feedback.actionTitle, issue,
        tr("Данные: ", "Data: ") + quotaTimestamp(feedback.dataAt),
        tr("Следующая автопопытка: ", "Next automatic attempt: ") + next].filter { !$0.isEmpty }.joined(separator: "\n")
}
func quotaCompactStatus(_ d: LimitData, now: Double) -> String {
    if d.refreshInFlight { return d.permissionRequestInFlight ? tr("Ждём разрешения…", "Awaiting permission…") : tr("Обновляем…", "Refreshing…") }
    if d.credentialIssue == .readInteractionRequired { return tr("Нужно разрешение", "Permission needed") }
    if d.credentialIssue == .writeUnavailable { return tr("Вход не сохранён", "Sign-in not saved") }
    if (d.serverRetryAt ?? 0) > now {
        return tr("Ожидание сервиса", "Service wait")
    }
    if let issue = d.credentialIssue, [QuotaCredentialIssue.readUnavailable, .readTimedOut, .cancelled].contains(issue) { return tr("Доступ не получен", "Access not granted") }
    if d.auth != .ok { return tr("Нет доступа", "Access issue") }
    if d.pollFailed || d.error != nil { return tr("Не удалось обновить", "Could not refresh") }
    if d.asOf == nil { return tr("Нет данных", "No data yet") }
    return d.apiFresh && now - (d.asOf?.timeIntervalSince1970 ?? 0) < 60
        ? tr("Проверено ", "Checked ") + quotaTimestamp(d.asOf?.timeIntervalSince1970)
        : tr("Данные ", "Data ") + quotaTimestamp(d.asOf?.timeIntervalSince1970)
}
func quotaCompactAction(_ feedback: QuotaRefreshFeedback, data: LimitData? = nil, now: Double = Date().timeIntervalSince1970) -> String {
    switch feedback.action {
    case .allowKeychain: return tr("Разрешить", "Allow")
    case .cancelKeychain: return tr("Отменить", "Cancel")
    case .restoreAccess: return tr("Восстановить доступ", "Restore access")
    case .retry: return tr("Повторить", "Retry")
    case .none:
        if let until = data?.serverRetryAt, until > now {
            return tr("Повтор через ", "Retry in ") + quotaCountdown(until: until, now: now, english: appLang() == "en")
        }
        return feedback.actionTitle
    }
}
func quotaActionID(_ feedback: QuotaRefreshFeedback, product: String) -> String? {
    switch feedback.action {
    case .allowKeychain: return "allowquota:" + product
    case .cancelKeychain: return "cancelquota:" + product
    case .retry: return "retryquota:" + product
    case .restoreAccess: return "restorequota:" + product
    case .none: return nil
    }
}
func remoteFittedSourceLine(_ view: AccountView, language: String, now: Date, timeZone: TimeZone,
                            narrow: Bool = true, availableWidth: Double, measure: (String) -> Double) -> String {
    let machine = view.data.source?.machineName ?? view.machines.first ?? "?"
    let limit: Int? = machine.count > 8 ? 8 : nil
    let full = remotePresentationSourceLine(view, language: language, narrow: narrow, now: now, timeZone: timeZone)
    let width = max(0, availableWidth)
    if !narrow {
        return remotePresentationSourceLine(view, language: language, narrow: narrow, now: now,
            timeZone: timeZone, machineLimit: limit)
    }
    if measure(full) <= width { return full }
    let compact = remotePresentationSourceLine(view, language: language, narrow: narrow, now: now,
        timeZone: timeZone, compact: true)
    let compactFits = measure(compact) <= width
    if compactFits && limit == nil { return compact }
    var shortest = compact
    for machineLimit in stride(from: 8, through: 0, by: -1) {
        let candidate = remotePresentationSourceLine(view, language: language, narrow: true, now: now,
            timeZone: timeZone, compact: true, machineLimit: machineLimit)
        shortest = candidate
        if measure(candidate) <= width { return candidate }
    }
    return remoteFittedLineEnd(shortest, availableWidth: width, measure: measure)
}
func quotaCardFooterText(_ view: AccountView, now: Date) -> String {
    let model = cardPresentation(view, narrow: false, now: now)
    if !view.isLocal || (view.data.source != nil && !model.statusLine.isEmpty) { return model.statusLine }
    return quotaCompactAction(simpleCardStatus(view, now: now).feedback, data: view.data, now: now.timeIntervalSince1970)
}
/// Both panel modes keep only the status/action row; provenance stays in header tooltip/AX.
func drawQuotaCardFooter(_ ctx: CGContext, card: CGRect, data: LimitData, product: String, advanced: Bool = false,
                         view: AccountView? = nil) -> [Hit] {
    let now = (REMOTE_ACCOUNT_FRAME?.now ?? Date()).timeIntervalSince1970
    let feedback = view.map { simpleCardStatus($0, now: Date(timeIntervalSince1970: now)).feedback }
        ?? quotaFeedback(data, now: now)
    let status = view.map { quotaCardFooterText($0, now: Date(timeIntervalSince1970: now)) }
        ?? quotaCompactAction(feedback, data: data, now: now)
    let footerHeight = remoteQuotaFooterHeight(advanced: advanced, statusLine: status)
    guard footerHeight > 0 else { return [] }
    let inset: CGFloat = advanced ? 11 : 14
    let footer = CGRect(x: card.minX + inset, y: card.minY, width: card.width - inset * 2, height: CGFloat(footerHeight))
    let error = !data.refreshInFlight && (data.auth != .ok || data.pollFailed || data.error != nil || (data.serverRetryAt ?? 0) > now)
    let ink = error ? NSColor(srgbRed: 1, green: 0.62, blue: 0.18, alpha: 1) : gray(1, 0.5)
    func line(_ value: String, rect: CGRect, weight: NSFont.Weight, color: NSColor, truncate: Bool = true) {
        let original = CTLineCreateWithAttributedString(ctAttr(value, ctFont(10, weight), cg(color)))
        let ellipsis = CTLineCreateWithAttributedString(ctAttr("…", ctFont(10, weight), cg(color)))
        let fitted = truncate ? (CTLineCreateTruncatedLine(original, Double(rect.width), .end, ellipsis) ?? original) : original
        ctx.textMatrix = .identity; ctx.textPosition = CGPoint(x: rect.minX, y: rect.midY - 3.5)
        CTLineDraw(fitted, ctx)
    }
    let model = view.map { cardPresentation($0, narrow: !advanced && card.width < 300, now: Date(timeIntervalSince1970: now)) }
    let tooltip = view?.isLocal == false ? (model?.tooltip ?? "")
        : [quotaTooltip(data, now: now), data.source != nil ? model?.tooltip ?? "" : ""].filter { !$0.isEmpty }.joined(separator: "\n")
    let duplicate = REMOTE_ACCOUNT_FRAME?.visibleViews.filter { $0.product == product }.count ?? 0
    let feedbackID = "quotafeedback:" + product + (duplicate > 1 ? ":" + (view?.historyKey ?? "") : "")
    var hits = [Hit(id: feedbackID, rect: footer, tooltip: tooltip)]
    if let view = view, let model = model, !view.isLocal || (view.data.source != nil && !model.statusLine.isEmpty) {
        if !model.statusLine.isEmpty {
            let rect = CGRect(x: footer.minX - 4, y: footer.minY, width: footer.width + 8, height: 24)
            let weight: NSFont.Weight = model.action == nil ? .regular : .medium
            let narrow = !advanced && card.width < 300
            let statusLine = remoteFittedStatusLine(view, presentation: model, language: appLang(), narrow: narrow,
                now: Date(timeIntervalSince1970: now), timeZone: remoteRenderTimeZone(),
                availableWidth: Double(footer.width)) { value in
                    Double(lineWidth(CTLineCreateWithAttributedString(ctAttr(value, ctFont(10, weight), cg(.white)))))
                }
            line(statusLine, rect: CGRect(x: footer.minX, y: footer.minY + 2, width: footer.width, height: 14),
                 weight: weight, color: remoteToneColor(model.statusTone), truncate: !narrow)
            if let action = model.action {
                let identity = duplicate > 1 ? ":" + view.historyKey : ""
                hits.append(Hit(id: action + ":" + product + identity, rect: rect, tooltip: tooltip))
            }
        }
        return hits
    }
    let title = quotaCompactAction(feedback, data: data, now: now)
    if !title.isEmpty {
        let width = min(footer.width, ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr(title, ctFont(10, .medium), cg(ADV_LINK))))) + 8)
        let rect = CGRect(x: footer.minX - 4, y: footer.minY, width: width, height: 24)
        let textRect = CGRect(x: footer.minX, y: footer.minY + 2, width: width - 8, height: 14)
        line(title, rect: textRect, weight: feedback.action == .none ? .regular : .medium,
             color: feedback.action == .none ? gray(1, 0.5) : ADV_LINK)
        if let id = quotaActionID(feedback, product: product) { hits.append(Hit(id: id, rect: rect, tooltip: quotaTooltip(data, now: now))) }
    }
    return hits
}
func drawPanel(_ ctx: CGContext, size: CGSize, claude: LimitData, codex: LimitData,
               interval: TimeInterval, updated: Date?, about: AboutState = AboutState(),
               autoIntervals: [String: TimeInterval] = [:], snapshotCopied: Bool = false) -> [Hit] {
    drawPanelBody(ctx, size: size, claude: claude, codex: codex, interval: interval, updated: updated,
                  about: about, autoIntervals: autoIntervals, snapshotCopied: snapshotCopied)
}
struct AdvancedDrawElement {
    var id: String
    var rect: CGRect // actual draw coordinates, bottom-left origin
    var text: String? = nil
    var fontSize: CGFloat? = nil
    var selected: Bool? = nil
}
func drawAdvanced(_ ctx: CGContext, size: CGSize, claude: LimitData, codex: LimitData,
                  interval: TimeInterval, updated: Date?, about: AboutState = AboutState(),
                  autoIntervals: [String: TimeInterval] = [:], snapshotCopied: Bool = false,
                  record: ((AdvancedDrawElement) -> Void)? = nil) -> [Hit] {
    drawAdvancedBody(ctx, size: size, claude: claude, codex: codex, interval: interval, updated: updated,
                     about: about, autoIntervals: autoIntervals, snapshotCopied: snapshotCopied, record: record)
}

/// The header button that copies a picture of the panel, the same in both views. A tick
/// replaces the camera for a moment after a copy.
private func drawSnapshotButton(_ ctx: CGContext, in rect: CGRect, copied: Bool) -> Hit {
    if copied {
        drawSF(ctx, "checkmark", in: rect.insetBy(dx: 4, dy: 4), COPIED_COLOR, weight: .semibold)
    } else {
        let textMid: NSColor = gray(1, 0.5)   // the gear's ink
        drawSF(ctx, "camera", in: rect.insetBy(dx: 3, dy: 3), textMid)
    }
    return Hit(id: "snapshot", rect: rect)
}

private func drawPanelBody(_ ctx: CGContext, size: CGSize, claude: LimitData, codex: LimitData,
               interval: TimeInterval, updated: Date?, about: AboutState, autoIntervals: [String: TimeInterval] = [:],
               snapshotCopied: Bool = false) -> [Hit] {
    let W = size.width, H = size.height
    var hits: [Hit] = []
    let cs = CGColorSpaceCreateDeviceRGB()

    let textHi = gray(1, 0.95), textMid = gray(1, 0.5), textLo = gray(1, 0.34)
    let blue = NSColor(srgbRed: 0.22, green: 0.55, blue: 1.0, alpha: 1)
    let purple = NSColor(srgbRed: 0.78, green: 0.42, blue: 0.98, alpha: 1)

    func rectTL(_ x: CGFloat, _ topY: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: x, y: H - topY - h, width: w, height: h)
    }
    func attr(_ s: String, _ sz: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        ctAttr(s, ctFont(sz, weight), cg(color))
    }
    func text(_ s: NSAttributedString, x: CGFloat, topY: CGFloat, align: Int = 0) {
        let line = CTLineCreateWithAttributedString(s)
        var asc: CGFloat = 0, desc: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
        var dx = x
        if align == 1 { dx = x - w / 2 } else if align == 2 { dx = x - w }
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: dx, y: H - topY - asc)
        CTLineDraw(line, ctx)
    }
    func roundFill(_ r: CGRect, _ rad: CGFloat, _ color: NSColor) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil))
        ctx.setFillColor(cg(color)); ctx.fillPath()
    }
    func roundStroke(_ r: CGRect, _ rad: CGFloat, _ color: NSColor, _ lw: CGFloat) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil))
        ctx.setStrokeColor(cg(color)); ctx.setLineWidth(lw); ctx.strokePath()
    }
    func metricColor(_ base: NSColor, _ v: Double?) -> NSColor {
        switch severity(v) {
        case 2: return NSColor(srgbRed: 1, green: 0.27, blue: 0.23, alpha: 1)
        case 1: return NSColor(srgbRed: 1, green: 0.62, blue: 0.04, alpha: 1)
        default: return base
        }
    }
    func gauge(cx: CGFloat, cyTop: CGFloat, r: CGFloat, th: CGFloat, pct: Double?, color: NSColor) {
        let c = CGPoint(x: cx, y: H - cyTop)
        let startA = CGFloat.pi * 1.25, sweep = CGFloat.pi * 1.5
        ctx.setLineWidth(th); ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.addArc(center: c, radius: r, startAngle: startA, endAngle: startA - sweep, clockwise: true)
        ctx.setStrokeColor(cg(gray(1, 0.08))); ctx.strokePath()
        if let v = pct, v > 0 {
            let p = CGFloat(min(100, max(0, v))) / 100
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 5, color: cg(color.withAlphaComponent(0.55)))
            ctx.beginPath()
            ctx.addArc(center: c, radius: r, startAngle: startA, endAngle: startA - sweep * p, clockwise: true)
            ctx.setStrokeColor(cg(color)); ctx.strokePath()
            ctx.restoreGState()
        }
    }
    func dot(_ x: CGFloat, centerTopY: CGFloat, _ color: NSColor) {
        ctx.setFillColor(cg(color))
        ctx.fillEllipse(in: CGRect(x: x, y: H - centerTopY - 3, width: 6, height: 6))
    }

    // background: gradient + warm glow + hairline border
    let bgPath = CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: W - 1, height: H - 1),
                        cornerWidth: 18, cornerHeight: 18, transform: nil)
    ctx.saveGState(); ctx.addPath(bgPath); ctx.clip()
    if let g = CGGradient(colorsSpace: cs, colors: [cg(gray(0.16, 1)), cg(gray(0.075, 1))] as CFArray, locations: [0, 1]) {
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: H), end: CGPoint(x: 0, y: 0), options: [])
    }
    if let glow = CGGradient(colorsSpace: cs,
            colors: [cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0.10)),
                     cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0))] as CFArray, locations: [0, 1]) {
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 54, y: H - 26), startRadius: 0,
                               endCenter: CGPoint(x: 54, y: H - 26), endRadius: 170, options: [])
    }
    ctx.restoreGState()
    ctx.addPath(bgPath); ctx.setStrokeColor(cg(gray(1, 0.08))); ctx.setLineWidth(1); ctx.strokePath()

    let pad: CGFloat = 16

    let cardViews = simpleCardViews(claude, codex)
    let layout = remoteSimplePanelLayout(views: cardViews, now: remoteRenderNow())
    let prods = cardViews.enumerated().map { i, view in
        (view.data, view.data.present ? cardPresentation(view, narrow: layout.cards[i].width < 300,
            productAccountCount: cardViews.filter { $0.product == view.product }.count).simpleTitle : view.caption,
         view.product + "_128.png", remoteCardActionURL(product: view.product), view.product)
    }

    // header — the app's OWN icon + subtitle of present products
    let subtitle = remoteSimplePanelSubtitle(prods.map { $0.1 }, paused: monitoringPaused(), language: appLang())
    if let img = loadCGImage(assetPath("appicon.png")) { ctx.draw(img, in: rectTL(pad, pad - 1, 30, 30)) }
    text(attr(tr("Лимиты", "Limits"), 15, .semibold, textHi), x: pad + 40, topY: pad - 1)
    text(fitAttr(subtitle, maxW: W - pad * 2 - 126) { attr($0, 11, .regular, textLo) }, x: pad + 40, topY: pad + 17)
    let refreshRect = rectTL(W - pad - 24, pad - 2, 24, 24)
    drawSF(ctx, "arrow.clockwise", in: refreshRect.insetBy(dx: 4, dy: 4), (monitoringPaused() && !remoteRefreshAvailable(claude, codex)) ? gray(1, 0.22) : textMid, weight: .semibold)
    hits.append(Hit(id: "refresh", rect: refreshRect))
    let gearRect = rectTL(W - pad - 24 - 26, pad - 2, 24, 24)
    drawSF(ctx, "gearshape", in: gearRect.insetBy(dx: 3, dy: 3), textMid)
    hits.append(Hit(id: "settings", rect: gearRect))
    let snapshotRect = rectTL(gearRect.minX - 26, pad - 2, 24, 24)
    hits.append(drawSnapshotButton(ctx, in: snapshotRect, copied: snapshotCopied))
    // badge: an update is available / downloading / ready → flag the gear
    if about.availVersion != nil || about.phase != .idle {
        let badge = CGRect(x: gearRect.maxX - 6, y: gearRect.maxY - 6, width: 7, height: 7)
        ctx.setFillColor(cg(gray(0.10, 1))); ctx.fillEllipse(in: badge.insetBy(dx: -1.5, dy: -1.5))   // dark halo for contrast
        ctx.setFillColor(cg(NSColor(srgbRed: 1, green: 0.62, blue: 0.18, alpha: 1))); ctx.fillEllipse(in: badge)
    }

    // cards
    let cardsTop: CGFloat = 58
    func drawCard(_ slot: CGRect, _ input: LimitData, name: String, icon: String, url: String, product: String, view: AccountView?) {
        var d = input
        if view?.state == .signedOut && view?.isLocal == false {
            d.session = nil; d.weekly = nil; d.scoped = nil; d.resetCredits = nil
            d.sessionReset = nil; d.weeklyReset = nil
        }
        let x = slot.minX, w = slot.width, cardsTop = slot.minY, cardH = slot.height
        let bodyTop = cardsTop + CGFloat(REMOTE_SIMPLE_HEADER_EXTRA)
        let r = rectTL(x, cardsTop, w, cardH)
        let remote = view?.isLocal == false
        let now = remoteRenderNow()
        if !d.present {
            roundFill(r, 14, gray(1, 0.02))
            ctx.saveGState(); ctx.setLineDash(phase: 0, lengths: [4, 3])
            roundStroke(r.insetBy(dx: 0.5, dy: 0.5), 14, gray(1, 0.14), 1)
            ctx.restoreGState()
            if let img = loadCGImage(assetPath(icon)) {
                ctx.saveGState(); ctx.setAlpha(0.45)
                ctx.draw(img, in: rectTL(x + 14, cardsTop + 13, 18, 18)); ctx.restoreGState()
            }
            text(attr(name, 12.5, .semibold, textMid), x: x + 39, topY: cardsTop + 15)
            text(attr(tr("Не настроен", "Not set up"), 12, .regular, textMid), x: x + w / 2, topY: bodyTop + 77, align: 1)
            text(attr(tr("Настройки ›", "Settings ›"), 11, .medium, ADV_LINK), x: x + w / 2, topY: bodyTop + 109, align: 1)
            hits.append(Hit(id: "settings", rect: r))
            return
        }
        roundFill(r, 14, gray(1, 0.04)); roundStroke(r, 14, gray(1, 0.06), 1)
        let canFix = view.map { limitCanFix(remote: $0) } ?? limitCanFix(product: product, auth: d.auth)
        let header = view.map { account in
            cardPresentation(account, narrow: w < 300,
                productAccountCount: cardViews.filter { $0.product == account.product }.count)
        }
        let cardHit = (remote ? header?.cardHit : nil) ?? (canFix ? "claudefix" : "open:\(url)")
        hits.append(Hit(id: cardHit, rect: r, tooltip: view?.caption))
        if let img = loadCGImage(assetPath(icon)) { ctx.draw(img, in: rectTL(x + 14, cardsTop + 13, 18, 18)) }
        func drawName(maxW: CGFloat) {
            let title = fitAttr(name, maxW: maxW) { (value: String) -> NSAttributedString in
                attr(value, 12.5, .semibold, gray(1, 0.9))
            }
            text(title, x: x + 39, topY: cardsTop + 15)
        }
        if let view = view, let sources = header?.sourceHeader {
            let headerRect = rectTL(x + 39, cardsTop + 15 + CGFloat(REMOTE_SIMPLE_HEADER_EXTRA), w - 64, 14)
            drawRemoteSourceHeader(ctx, header: sources, in: headerRect,
                font: NSFont.systemFont(ofSize: 10.5, weight: .regular, width: .condensed))
            hits.append(Hit(id: "sourceheader:" + product + ":" + view.historyKey, rect: rectTL(x + 14, cardsTop + 13, w - 28, 31), tooltip: sources.tooltip))
        }

        hits += drawQuotaCardFooter(ctx, card: r, data: d, product: product, view: view)
        let amber = NSColor(srgbRed: 1, green: 0.62, blue: 0.18, alpha: 1)

        // A sign-in problem replaces the gauges with an honest status + (when recoverable)
        // a "How to fix?" affordance. The whole card is already the tap target.
        func problemBody(_ title: String, _ subtitle: String?, showFix: Bool) {
            drawName(maxW: w - 64)
            let cxp = x + w / 2
            drawSF(ctx, "exclamationmark.triangle.fill", in: rectTL(cxp - 11, bodyTop + 46, 22, 22), amber)
            text(attr(title, 12.5, .semibold, gray(1, 0.92)), x: cxp, topY: bodyTop + 78, align: 1)
            if let s = subtitle { text(attr(s, 9.5, .regular, textLo), x: cxp, topY: bodyTop + 97, align: 1) }
            if showFix && quotaFeedback(d).action == .none {
                let label = tr("Как починить?", "How to fix?")
                let lw = ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr(label, ctFont(11, .semibold), cg(amber)))))
                let pw = lw + 26, ph: CGFloat = 24, pTop = bodyTop + 116
                let pr = rectTL(cxp - pw / 2, pTop, pw, ph)
                roundFill(pr, ph / 2, amber.withAlphaComponent(0.16))
                roundStroke(pr, ph / 2, amber.withAlphaComponent(0.5), 1)
                text(attr(label, 11, .semibold, amber), x: cxp, topY: pTop + 6, align: 1)
            }
        }
        switch remote ? AuthState.ok : d.auth {
        case .loggedOut:
            problemBody(tr("Вход не выполнен", "Not signed in"),
                        canFix ? tr("нужен вход Claude Code CLI", "sign in via Claude Code CLI") : nil, showFix: canFix)
            return
        case .keychainError:
            drawSF(ctx, "arrow.up.forward", in: rectTL(x + w - 21, cardsTop + 11, 11, 11), gray(1, 0.22), weight: .semibold)
            problemBody(d.credentialIssue == .writeUnavailable ? tr("Ошибка сохранения", "Save failed") : tr("Нет доступа", "Access issue"),
                        nil, showFix: false)
            return
        case .expired where d.session == nil && d.weekly == nil:
            problemBody(tr("Вход устарел", "Sign-in expired"),
                        d.asOf.map { tr("данные от ", "as of ") + fmtReset($0) }, showFix: canFix)
            return
        default: break
        }
        // Normal / stale-with-data card — the ring gauges.
        if d.auth == .ok {
            drawSF(ctx, "arrow.up.forward", in: rectTL(x + w - 21, cardsTop + 11, 11, 11), gray(1, 0.22), weight: .semibold)
        }
        let cx = x + w / 2, cyTop = bodyTop + 84
        // A frozen snapshot shouldn't masquerade as live: grey the ring + numbers and, below,
        // swap the reset times (which would otherwise show an impossible past moment) for a note.
        let stale = isStale(d, now)
        let sCol = metricIsStale(d, metric: "session", now: now) ? gray(1, 0.3) : metricColor(blue, d.session)
        let wCol = metricIsStale(d, metric: "weekly", now: now) ? gray(1, 0.3) : metricColor(purple, d.weekly)
        let showsSession = limitShowsSessionRow(product: product, data: input)
        let wTxt = d.weekly == nil ? "—" : numText(d.weekly) + "%"
        if showsSession {
            gauge(cx: cx, cyTop: cyTop, r: 38, th: 6, pct: d.weekly, color: wCol)
            gauge(cx: cx, cyTop: cyTop, r: 26, th: 6, pct: d.session, color: sCol)
            let sTxt = d.session == nil ? "—" : numText(d.session) + "%"
            text(attr(sTxt, 15, .semibold, sCol), x: cx, topY: cyTop - 18, align: 1)
            text(attr(wTxt, 15, .semibold, wCol), x: cx, topY: cyTop + 1, align: 1)
        } else {
            gauge(cx: cx, cyTop: cyTop, r: 34, th: 7, pct: d.weekly, color: wCol)
            text(attr(wTxt, 19, .semibold, wCol), x: cx, topY: cyTop - 10, align: 1)
        }
        // The ring's lower opening carries one supplementary metric: Codex's banked resets
        // (⟳N), or — for Claude — the per-model weekly limit's own percentage (✦NN%), the
        // number that actually runs out first when you lean on a single model.
        // `symbol` is optional: the model pill is text-only so it stays narrow enough to sit
        // inside the ring's lower opening without touching the arc, and it carries a tinted
        // fill so a red 100% reads as its own object rather than a second bare red number.
        func pill(_ symbol: String?, _ label: String, _ color: NSColor,
                  tinted: Bool = false, inHeader: Bool = false) -> CGFloat {
            let labelText = ctAttr(label, ctFont(10, .semibold), cg(color))
            let lw: CGFloat = ceil(lineWidth(CTLineCreateWithAttributedString(labelText)))
            let icoW: CGFloat = symbol == nil ? 0 : 9, midGap: CGFloat = symbol == nil ? 0 : 2.5
            let padL: CGFloat = symbol == nil ? 8 : 6, padR: CGFloat = symbol == nil ? 8 : 7, pillH: CGFloat = 16
            let pillW: CGFloat = padL + icoW + midGap + lw + padR
            let pillTop: CGFloat = inHeader ? cardsTop + 13 : cyTop + 22
            let pillX: CGFloat = inHeader ? x + w - 27 - pillW : cx - pillW / 2
            let pillR = rectTL(pillX, pillTop, pillW, pillH)
            roundFill(pillR, pillH / 2, tinted ? color.withAlphaComponent(0.16) : gray(1, 0.09))
            if tinted { roundStroke(pillR, pillH / 2, color.withAlphaComponent(0.42), 1) }
            if let sym = symbol {
                drawSF(ctx, sym, in: CGRect(x: pillR.minX + padL, y: pillR.midY - icoW / 2, width: icoW, height: icoW), color, weight: .semibold)
            }
            text(attr(label, 10, .semibold, color), x: pillR.minX + padL + icoW + midGap, topY: pillTop + (pillH - 10) / 2 - 0.5)
            return pillW
        }
        let scopedCol = metricIsStale(d, metric: "model", now: now) ? gray(1, 0.3) : (d.scoped.map { scopedColor($0.percent) } ?? SCOPED_COLOR)
        let showDetails: Bool = !stale || remote
        let credits: Int = d.resetCredits ?? 0
        let showCredits: Bool = showDetails && credits >= 1
        let isClaude: Bool = product == "claude"
        var nameWidth: CGFloat = w - 64
        if showCredits {
            let badgeWidth: CGFloat = pill("arrow.clockwise", "\(credits)", amber, inHeader: isClaude)
            if isClaude { nameWidth -= badgeWidth + 6 }
        }
        drawName(maxW: nameWidth)
        let ringFree: Bool = isClaude || !showCredits
        if showDetails, ringFree, let s = d.scoped {
            _ = pill(nil, numText(s.percent) + "%", scopedCol, tinted: true)
        }
        let l1 = bodyTop + 124, l2 = l1 + CGFloat(REMOTE_SIMPLE_RESET_ROW_HEIGHT)
        let weekTop = showsSession ? l2 : l1
        let status = view.map { simpleCardStatus($0, now: now) }
        if status?.showsSnapshotWarning ?? (!remote && (canFix || stale || limitPollFailed(d))) {
            // Keep the last good read distinct from the CLI's sign-in state.
            let copy = limitSimpleStaleCopy(d, product: product)
            let msg1 = copy.snapshot
            let icoW: CGFloat = 9, g: CGFloat = 4
            let tw = ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr(msg1, ctFont(9.5, .regular), cg(amber)))))
            let bx = cx - (icoW + g + tw) / 2
            drawSF(ctx, "exclamationmark.triangle.fill", in: rectTL(bx, l1 + 1, icoW, icoW), amber)
            text(attr(msg1, 9.5, .regular, amber), x: bx + icoW + g, topY: l1)
            if !limitPollFailed(d), !d.refreshInFlight, quotaFeedback(d).action == .none {
                text(attr(copy.action, 9.5, canFix ? .semibold : .regular, canFix ? blue : textLo), x: cx, topY: l2, align: 1)
            }
        } else {
            let lx = x + 16
            func resetRow(_ label: String, _ value: String, top: CGFloat, color: NSColor) {
                dot(lx, centerTopY: top + 5, color)
                let labelText = attr(label, 10.5, .regular, textMid)
                let valueText = attr(value, 10, .regular, textLo)
                let valueWidth = lineWidth(CTLineCreateWithAttributedString(valueText))
                let layout = remoteSimpleHeaderLayout(availableWidth: Double(x + w - 14 - (lx + 11)),
                    measuredLabelWidth: Double(lineWidth(CTLineCreateWithAttributedString(labelText))),
                    measuredValueWidth: Double(valueWidth))
                text(labelText, x: lx + 11, topY: top)
                // Scale only the value; both session and week keep the complete
                // measured label and a six-point gap, including two reset windows.
                guard valueWidth > 0, layout.valueWidth > 0 else { return }
                let scale = min(1, CGFloat(layout.valueWidth) / valueWidth)
                ctx.saveGState()
                let right = x + w - 14
                ctx.translateBy(x: right, y: 0); ctx.scaleBy(x: scale, y: 1); ctx.translateBy(x: -right, y: 0)
                text(valueText, x: right, topY: top, align: 2)
                ctx.restoreGState()
            }
            if showsSession {
                resetRow(tr("Сессия", "Session"), limitResetText(d.sessionReset, now: now), top: l1, color: sCol)
            }
            resetRow(tr("Неделя", "Week"), limitResetText(d.weeklyReset, now: now), top: weekTop, color: wCol)
            // Per-model weekly limit — named by the backend, so a future model needs no code change.
            if showsScopedRow(d, remote: remote), let s = d.scoped {
                let l3 = weekTop + SCOPED_ROW_H
                dot(lx, centerTopY: l3 + 5, scopedCol)
                text(attr(s.name, 10.5, .regular, textMid), x: lx + 11, topY: l3)
                text(attr(limitResetText(s.reset, now: now), 10, .regular, textLo), x: x + w - 14, topY: l3, align: 2)
            }
        }
    }

    if !prods.isEmpty {
        for (i, product) in prods.enumerated() {
            drawCard(layout.cards[i], product.0, name: product.1, icon: product.2, url: product.3,
                     product: product.4, view: cardViews[i])
        }
    } else {
        let empty = monitoringPaused() ? tr("Сбор статистики выключен", "Statistics collection is off")
            : tr("Выбранные подписки не найдены", "Selected subscriptions not found")
        text(attr(empty, 12, .regular, textMid), x: W / 2, topY: cardsTop + 62, align: 1)
        let r = rectTL(pad, cardsTop + 90, W - pad * 2, 26)
        text(attr(tr("Выбрать подписки в настройках ›", "Choose subscriptions in Settings ›"), 11, .medium, ADV_LINK), x: W / 2, topY: cardsTop + 95, align: 1)
        hits.append(Hit(id: "settings", rect: r))
        let hint = tr("Включите опрос или войдите в GitHub, чтобы видеть аккаунты с других компьютеров", "Turn on polling or sign in to GitHub to see accounts from other computers")
        let hintAttr = attr(hint, 10.5, .regular, textMid)
        let framesetter = CTFramesetterCreateWithAttributedString(hintAttr)
        CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0),
            CGPath(rect: rectTL(pad + 8, cardsTop + 124, W - pad * 2 - 16, 34), transform: nil), nil), ctx)
    }

    // footer
    let footTop = prods.isEmpty ? cardsTop + 152 + 14 : layout.intervalRect.minY
    hits += drawPollFooter(ctx, size: size, top: footTop, interval: interval, updated: updated, autoIntervals: autoIntervals, views: displayAccountViews(claude, codex, includeHidden: true))

    // credit line (authorship + version + clickable GitHub), like the reference app.
    // Anchored BELOW the interval row rather than at a fixed offset from the top: the cards
    // can grow (a per-model limit adds a row), and a hardcoded position would slide up into
    // the pills and strike through them.
    let divTopY = footTop + 24 + 8
    let divY = H - divTopY
    ctx.setStrokeColor(cg(gray(1, 0.06))); ctx.setLineWidth(1)
    ctx.beginPath(); ctx.move(to: CGPoint(x: pad, y: divY)); ctx.addLine(to: CGPoint(x: W - pad, y: divY)); ctx.strokePath()
    let creditPre = attr("Claude Codex Limits \(APP_VERSION) · by \(APP_AUTHOR) · ", 9.5, .regular, gray(1, 0.32))
    let creditLink = attr("GitHub", 9.5, .semibold, NSColor(srgbRed: 0.42, green: 0.62, blue: 0.96, alpha: 0.95))
    let preW = lineWidth(CTLineCreateWithAttributedString(creditPre))
    let linkW = lineWidth(CTLineCreateWithAttributedString(creditLink))
    let creditX = (W - preW - linkW) / 2
    let creditTop = divTopY + 9
    text(creditPre, x: creditX, topY: creditTop)
    text(creditLink, x: creditX + preW, topY: creditTop)
    hits.append(Hit(id: "open:\(REPO_URL)",
                    rect: CGRect(x: creditX + preW - 3, y: H - creditTop - 13, width: linkW + 6, height: 16)))

    return hits
}

// MARK: - Settings screen (same panel, same design language)

// MARK: - Advanced panel («Темп») — pace per window, history, money
//
// Geometry follows design/SPEC.md for direction A (all sizes in pt, top-left origin):
// header 40 · product cards (rows of 62 / 50 / 24) · collapsible "history & money" card
// (187 expanded, 35 collapsed) · footer 24. Height is derived from the same row model the
// draw pass uses, so the two can't disagree.

let ADV_W: CGFloat = 360
let ADV_CX: CGFloat = 15, ADV_CW: CGFloat = 330          // card x / width
let ADV_IX: CGFloat = 26, ADV_IW: CGFloat = 308          // card content x / width
let ADV_ROW_FULL: CGFloat = 62, ADV_ROW_SHORT: CGFloat = 50, ADV_ROW_CREDITS: CGFloat = 24
let ADV_NOTICE: CGFloat = 19, ADV_PLACEHOLDER: CGFloat = 40
let ADV_HIST_EMPTY_EXTRA: CGFloat = 44

let ADV_SESSION = NSColor(srgbRed: 0.22, green: 0.55, blue: 1.00, alpha: 1)      // #388CFF
let ADV_WEEK    = NSColor(srgbRed: 0.78, green: 0.42, blue: 0.98, alpha: 1)      // #C76BFA
let ADV_WARN    = NSColor(srgbRed: 1.00, green: 0.63, blue: 0.04, alpha: 1)      // #FFA00A
let ADV_CRIT    = NSColor(srgbRed: 1.00, green: 0.27, blue: 0.23, alpha: 1)      // #FF453B
let ADV_ACCENT  = NSColor(srgbRed: 1.00, green: 0.62, blue: 0.18, alpha: 1)      // #FF9E2E
let ADV_LINK    = NSColor(srgbRed: 0.42, green: 0.62, blue: 0.96, alpha: 1)      // #6B9EF5
let ADV_MODEL   = [NSColor(srgbRed: 0.20, green: 0.85, blue: 0.70, alpha: 1),    // #33D9B3
                   NSColor(srgbRed: 0.99, green: 0.47, blue: 0.38, alpha: 1),    // #FC7861
                   NSColor(srgbRed: 0.98, green: 0.22, blue: 0.56, alpha: 1)]    // #FA388F

func advHistExpanded() -> Bool { UserDefaults.standard.bool(forKey: "advHistExpanded") }
func advHistProduct(_ present: [String]) -> String {
    let p = UserDefaults.standard.string(forKey: "advHistProduct") ?? ""
    return present.contains(p) ? p : (present.first ?? "claude")
}

/// Window colour by usage (spec §7.1): the window's own hue, amber from 50%, red from 80%.
func advWindowColor(_ kind: Int, _ used: Double?) -> NSColor {
    let u = used ?? 0
    if kind == 2 { return u >= 80 ? ADV_MODEL[2] : u >= 50 ? ADV_MODEL[1] : ADV_MODEL[0] }
    if u >= 80 { return ADV_CRIT }
    if u >= 50 { return ADV_WARN }
    return kind == 0 ? ADV_SESSION : ADV_WEEK
}

/// Stacked-bar colour family for a model id (spec §4.1) — models in one family merge into
/// one segment so Fable 5 and Fable 5.1 read as "Fable".
func advModelFamily(_ id: String, product: String) -> (name: String, color: NSColor) {
    if product == "claude" {
        if id.hasPrefix("claude-fable") { return ("Fable", ADV_MODEL[0]) }
        if id.hasPrefix("claude-opus") { return ("Opus", ADV_WEEK) }
        if id == "other" { return (tr("прочие", "other"), ADV_SESSION) }
        return (modelDisplayName(id).split(separator: " ").first.map(String.init) ?? id, ADV_SESSION)
    }
    if codexFamilyVersion(id)?.family == "astra" { return ("Astra", ADV_MODEL[1]) }
    if id.contains("-sol") { return ("Sol", ADV_LINK) }
    return (tr("прочие", "other"), gray(1, 0.28))
}

/// How one limit row is drawn — resolved once from the pace so the height pass and the
/// draw pass see the same thing.
enum AdvRowKind { case full, inactive, stale, tooEarly, exhausted, credits }
struct AdvRow {
    let limit: PacedLimit?
    let kind: AdvRowKind
    let credits: Int?
    var height: CGFloat { CGFloat(remoteAdvancedRowHeight(kind)) }
}
/// Auth recovery belongs to the CLI whose confirmed sign-in state we can classify.
func limitCanFix(product: String, auth: AuthState) -> Bool {
    product == "claude" && (auth == .loggedOut || auth == .expired)
}

/// A paused snapshot alone says nothing about whether a CLI sign-in has expired.
func limitAuthBadge(_ auth: AuthState) -> String {
    switch auth {
    case .ok: return tr("данные устарели", "stale data")
    case .loggedOut: return tr("нет входа", "signed out")
    case .expired: return tr("вход истёк", "sign-in expired")
    case .keychainError: return tr("нет доступа", "read failed")
    }
}

func limitPausedNotice(asOf: Date?) -> String {
    guard let asOf = asOf, asOf.timeIntervalSince1970.isFinite, asOf <= remoteRenderNow() else { return tr("Нет свежих данных · темп не считаем", "No fresh data · pace paused") }
    return tr("Данные от ", "Data as of ") + advMomentLower(asOf) + tr(" · темп не считаем", " · pace paused")
}

func limitSimpleStaleCopy(_ d: LimitData, product: String) -> (snapshot: String, action: String) {
    let snapshot = d.asOf.map { tr("данные от ", "as of ") + fmtReset($0) } ?? tr("Нет свежих данных", "No fresh data")
    let action: String
    if limitCanFix(product: product, auth: d.auth) {
        action = tr("Вход устарел · Как починить?", "Sign-in expired · How to fix?")
    } else {
        action = limitPollFailed(d) ? limitRetryNotice(d, compact: true)
            : (d.asOf == nil ? tr("темп не считаем", "pace paused") : tr("обновите данные", "refresh data"))
    }
    return (snapshot, action)
}

func snapshotMoment(_ at: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.string(from: at)
}
func limitPollFailed(_ d: LimitData) -> Bool { d.pollFailed || d.error != nil }
func limitRetryNotice(_ d: LimitData, compact: Bool = false) -> String {
    let prefix = compact ? tr("Сбой · ", "Failed · ") : ""
    guard let at = d.nextPollAt else { return prefix + tr("повтор по расписанию", "scheduled retry") }
    guard at > remoteRenderNow() else { return prefix + tr("повтор ожидается", "retry due") }
    guard at.timeIntervalSince1970 < 253402300800 else { return prefix + tr("ожидание сервиса", "waiting for service") }
    let f = DateFormatter(); f.timeZone = remoteRenderTimeZone(); f.dateFormat = "HH:mm"
    return prefix + tr("повтор в ", "retry at ") + f.string(from: at)
}
func withPollStatus(_ data: LimitData, state: AutoPollState?, next: Date?) -> LimitData {
    var data = data
    data.pollFailed = state?.failed == true
    data.pollAttemptAt = state.flatMap { $0.lastAttempt.isFinite && $0.lastAttempt > 0
        ? Date(timeIntervalSince1970: $0.lastAttempt) : nil }
    data.nextPollAt = data.pollFailed ? next : nil
    return data
}
func limitSnapshotNotice(_ d: LimitData, now: Date = Date()) -> String {
    if d.source != nil {
        return remotePaceTimeValid(d, now: now) ? "" : tr("Нет свежих данных · темп не считаем", "No fresh data · pace paused")
    }
    guard d.auth == .ok, let at = d.asOf, at.timeIntervalSince1970.isFinite,
          at <= now, [(d.session, d.sessionReset, 5.0), (d.weekly, d.weeklyReset, 168.0),
                        (d.scoped?.percent, d.scoped?.reset, 168.0)].contains(where: {
              snapshotWindowPace(used: $0.0, reset: $0.1, windowH: $0.2, asOf: at) != nil
          })
    else { return limitPausedNotice(asOf: d.asOf) }
    return "" // The observation time remains in the compact card footer and its tooltip.
}
func limitDataBadge(_ d: LimitData) -> String {
    if d.credentialIssue == .writeUnavailable { return tr("не сохранено", "not saved") }
    if d.auth == .ok, limitPollFailed(d) { return tr("сбой обновления", "update failed") }
    return limitAuthBadge(d.auth)
}

struct AdvCard {
    let product: String, data: LimitData, name: String, icon: String, url: String
    let paused: Bool
    let rows: [AdvRow]
    var account: AccountView? = nil
    var noticeHeight: CGFloat {
        if let account = account { return ADV_NOTICE * CGFloat(remoteAdvancedNoticeLines(account, now: remoteRenderNow())) }
        return ADV_NOTICE * ((limitSnapshotNotice(data, now: remoteRenderNow()).isEmpty ? 0 : 1) + (limitCanFix(product: product, auth: data.auth) ? 1 : 0))
    }
    var footerHeight: CGFloat {
        let text = account.map { quotaCardFooterText($0, now: remoteRenderNow()) }
            ?? quotaCompactAction(quotaFeedback(data), data: data, now: remoteRenderNow().timeIntervalSince1970)
        return CGFloat(remoteQuotaFooterHeight(advanced: true, statusLine: text))
    }
    var height: CGFloat { CGFloat(remoteAdvancedCardHeight(rowHeights: rows.map { Double($0.height) },
        noticeHeight: Double(noticeHeight), footerHeight: Double(footerHeight))) }
}

func advCards(_ claude: LimitData, _ codex: LimitData) -> [AdvCard] {
    func card(_ view: AccountView) -> AdvCard {
        let d = view.data, product = view.product, now = REMOTE_ACCOUNT_FRAME?.now ?? Date()
        let paused = (view.isLocal && d.auth != .ok) || isStale(d, now)
        var limits = pacedLimits(d, product: product, acct: view.historyKey, now: now)
        if product == "codex" { limits.sort { a, _ in a.id == "weekly" } }        // Codex: week first
        var rows: [AdvRow] = limits.map { l in
            let shown = !view.isLocal && view.state == .signedOut
                ? PacedLimit(id: l.id, name: l.name, pace: nil, color: l.color, used: nil) : l
            return AdvRow(limit: shown, kind: remoteAdvancedRowKind(view, metric: l.id, now: now), credits: nil)
        }
        let showCredits: Bool = product == "codex" || d.resetCredits != nil
        if showCredits {
            rows.append(AdvRow(limit: nil, kind: .credits, credits: d.resetCredits ?? 0))
        }
        return AdvCard(product: product, data: d,
                       name: product == "claude" ? "Claude Code" : "Codex",
                       icon: product == "claude" ? "claude_128.png" : "codex_128.png",
                       url: product == "claude" ? "https://claude.ai/settings/usage" : "https://chatgpt.com/codex/cloud/settings/analytics#usage",
                       paused: paused, rows: rows, account: view)
    }
    return displayedCardViews(claude, codex).map { card($0) }
}

private func renderedSyncWarning() -> String? {
    // A captured nil is authoritative too: do not re-read state mid-frame.
    if let frame = REMOTE_ACCOUNT_FRAME { return frame.sync.warning }
    return syncWarning()
}

private let remoteHistoryEmptyMessageRU = "Истории пока нет — копим с сегодняшнего дня. Столбики появятся завтра, календарь заполнится за неделю. Темп выше уже работает: ему история не нужна."
private let remoteHistoryEmptyMessageEN = "No history yet — collecting from today. Bars appear tomorrow, the calendar fills over a week. Pace above already works: it needs no history."
private func remoteHistoryEmptyMessage() -> String { tr(remoteHistoryEmptyMessageRU, remoteHistoryEmptyMessageEN) }
private func measuredTextHeight(_ text: String, width: CGFloat, size: CGFloat) -> CGFloat {
    let fs = CTFramesetterCreateWithAttributedString(ctAttr(text, ctFont(size, .regular), cg(gray(1, 0.5))))
    return ceil(CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRange(location: 0, length: 0), nil,
        CGSize(width: width, height: .greatestFiniteMagnitude), nil).height)
}
private func historyEmptyHeight() -> CGFloat {
    max(ADV_HIST_EMPTY_EXTRA, measuredTextHeight(remoteHistoryEmptyMessage(), width: ADV_IW - 16, size: 10.5) + 16)
}
func historyPreviewIndex(_ views: [AccountView]) -> UsageIndex {
    var index = UsageIndex()
    for view in views { for (day, models) in view.usageDays {
        for (model, usage) in models { index.add(view.product, day, model, usage) }
    } }
    return index
}
func historySelectorLayout(_ subscriptions: [HistorySubscription], language: String? = nil, expanded: Bool? = nil) -> HistorySelectorLayout {
    let titles = subscriptions.map { $0.title }
    let widths = titles.map { ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr($0, ctFont(10.5, .semibold), cg(gray(1, 0.95)))))) }
    let heading = NSMutableAttributedString(attributedString: ctAttr(
        remoteHistoryHeading(language: language ?? appLang()).uppercased(), ctFont(9.5, .semibold), cg(gray(1, 0.5))))
    heading.addAttribute(NSAttributedString.Key(kCTKernAttributeName as String), value: 9.5 * 0.06,
                         range: NSRange(location: 0, length: heading.length))
    return remoteHistorySelectorLayout(titles: titles, measuredWidths: widths,
        headingWidth: ceil(lineWidth(CTLineCreateWithAttributedString(heading))), availableWidth: ADV_IW, expanded: expanded ?? advHistExpanded())
}
func selectedHistorySubscription(_ subscriptions: [HistorySubscription], product: String) -> HistorySubscription? {
    subscriptions.first { $0.product == product } ?? subscriptions.first
}
struct AdvancedSceneLayout {
    var cards: [AdvCard]
    var subscriptions: [HistorySubscription]
    var selected: HistorySubscription?
    var money: [RemoteMoneyRow]
    var notes: [String]
    var selector: HistorySelectorLayout
    var history: RemoteHistoryLayout
    var window: RemoteAdvancedLayout
    var emptyHeight: Double
    var expanded: Bool
}
func advancedSceneLayout(_ claude: LimitData, _ codex: LimitData) -> AdvancedSceneLayout {
    let cards = advCards(claude, codex)
    let frame = REMOTE_ACCOUNT_FRAME ?? captureAccountFrame(claude, codex, now: remoteRenderNow())
    let subscriptions = frame.subscriptions ?? historySubscriptions(views: frame.allViews,
        index: historyPreviewIndex(frame.allViews), now: frame.now, language: appLang())
    let selected = selectedHistorySubscription(subscriptions, product: advHistProduct(subscriptions.map { $0.product }))
    let expanded = advHistExpanded(), selector = historySelectorLayout(subscriptions)
    let money = historyMoneyRows(subscriptions), notes = historyMoneyNotes(money)
    let empty = expanded && !renderedHasHistory(selected) ? Double(historyEmptyHeight()) : 0
    let history = remoteHistoryLayout(rowCount: subscriptions.count, selectorExtra: Double(selector.extraHeight), noteLines: notes,
        expanded: expanded, warningHeight: renderedSyncWarning() == nil ? 0 : Double(ADV_NOTICE), emptyHeight: empty)
    let window = remoteAdvancedLayout(cardHeights: cards.map { Double($0.height) }, historyHeight: history.height,
        placeholderHeight: showMissingProduct(cards, allViews: frame.allViews) ? Double(ADV_PLACEHOLDER) : 0)
    return AdvancedSceneLayout(cards: cards, subscriptions: subscriptions, selected: selected, money: money, notes: notes,
        selector: selector, history: history, window: window, emptyHeight: empty, expanded: expanded)
}

func showMissingProduct(_ cards: [AdvCard], allViews: [AccountView]? = nil) -> Bool {
    let snapshot = readerLocalSnapshot.snapshot()
    let all = allViews ?? REMOTE_ACCOUNT_FRAME?.allViews
        ?? displayAccountViews(snapshot.local.0, snapshot.local.1, includeHidden: true)
    return remoteMissingSetupProduct(visible: cards.compactMap { $0.account }, all: all,
        polling: ["claude": productEnabled("claude"), "codex": productEnabled("codex")]) != nil
}

func advancedHeight(_ claude: LimitData, _ codex: LimitData) -> CGFloat {
    let scene = advancedSceneLayout(claude, codex)
    if scene.cards.isEmpty && scene.subscriptions.isEmpty { return panelMainHeight(LimitData(present: false), LimitData(present: false)) }
    return CGFloat(scene.window.height)
}
/// Main-panel height for whichever view is on.
func mainPanelHeight(_ claude: LimitData, _ codex: LimitData) -> CGFloat {
    advancedEnabled() ? advancedHeight(claude, codex) : panelMainHeight(claude, codex)
}

// Spec §6.4 — reset moment for the metrics line: "11:50" today, else "пн, 03:00".
func advResetShort(_ d: Date, now: Date = Date()) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: appLang() == "ru" ? "ru_RU" : "en_US")
    f.timeZone = remoteRenderTimeZone()
    if remoteRenderCalendar().isDate(d, inSameDayAs: now) { f.dateFormat = "HH:mm"; return f.string(from: d) }
    f.dateFormat = "EEE, HH:mm"
    let s = f.string(from: d).replacingOccurrences(of: ".", with: "")
    return appLang() == "ru" ? s.lowercased() : s
}
func advMomentLower(_ d: Date) -> String {
    let s = fmtMoment(d)
    return appLang() == "ru" ? s.prefix(1).lowercased() + s.dropFirst() : s
}
func advVerdict(_ row: AdvRow, asOf: Date?) -> String {
    if row.kind == .stale {
        let prefix = row.limit?.pace.map { $0.reset <= remoteRenderNow() } == true
            ? tr("Окно сброшено · снимок ", "Window reset · snapshot ") : tr("по данным на ", "as of ")
        return asOf.map { prefix + advMomentLower($0) } ?? limitPausedNotice(asOf: nil)
    }
    guard let p = row.limit?.pace else {
        return row.limit?.used != nil ? tr("Нет времени окна · темп не считаем", "Window timing unknown · pace paused")
            : tr("Окно не активно · откроется с первым запросом", "Window inactive · opens with the first request")
    }
    if let at = asOf, remoteRenderNow().timeIntervalSince(at) > SNAPSHOT_MAX_AGE {
        return p.projectedPct.map { tr("Прогноз на снимке: ", "Snapshot forecast: ") + fmtPct($0, decimals: 0) }
            ?? tr("На снимке мало данных для темпа", "Not enough pace data in snapshot")
    }
    switch row.kind {
    case .exhausted: return tr("Лимит исчерпан · сброс в ", "Limit reached · resets at ") + advMomentLower(p.reset)
    case .tooEarly: return tr("Мало данных для темпа · сброс в ", "Not enough data for pace · resets at ") + advMomentLower(p.reset)
    default: break
    }
    if let at = p.runsOutAt {
        let before = p.reset.timeIntervalSince(at) / 3600
        return tr("Кончится в ", "Runs out at ") + advMomentLower(at) + tr(", за ", ", ") + fmtSpan(before) + tr(" до сброса", " before reset")
    }
    if let proj = p.projectedPct {
        if proj.rounded() >= 85 { return tr("Хватит впритык (прогноз ", "Barely lasts (forecast ") + fmtPct(proj, decimals: 0) + ")" }
        return tr("Хватит до сброса (прогноз ", "Lasts until reset (forecast ") + fmtPct(proj, decimals: 0) + ")"
    }
    return tr("Хватит до сброса", "Lasts until reset")
}

@discardableResult
private func drawAdvancedBody(_ ctx: CGContext, size: CGSize, claude: LimitData, codex: LimitData,
                  interval: TimeInterval, updated: Date?, about: AboutState, autoIntervals: [String: TimeInterval] = [:],
                  snapshotCopied: Bool = false, record: ((AdvancedDrawElement) -> Void)? = nil) -> [Hit] {
    let scene = advancedSceneLayout(claude, codex)
    if scene.subscriptions.isEmpty && scene.cards.isEmpty {
        return drawPanelBody(ctx, size: size, claude: LimitData(present: false), codex: LimitData(present: false),
                         interval: interval, updated: updated, about: about, autoIntervals: autoIntervals,
                         snapshotCopied: snapshotCopied)
    }
    let W = size.width, H = size.height
    var hits: [Hit] = []
    let cs = CGColorSpaceCreateDeviceRGB()
    let textHi = gray(1, 0.95), textMid = gray(1, 0.5), textLo = gray(1, 0.34)

    func rectTL(_ x: CGFloat, _ topY: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: x, y: H - topY - h, width: w, height: h)
    }
    func attr(_ s: String, _ sz: CGFloat, _ weight: NSFont.Weight, _ color: NSColor, kern: CGFloat = 0) -> NSAttributedString {
        let a = NSMutableAttributedString(attributedString: ctAttr(s, ctFont(sz, weight), cg(color)))
        if kern != 0 { a.addAttribute(NSAttributedString.Key(kCTKernAttributeName as String), value: kern, range: NSRange(location: 0, length: a.length)) }
        return a
    }
    func caps(_ s: String, _ sz: CGFloat, _ color: NSColor) -> NSAttributedString { attr(s.uppercased(), sz, .semibold, color, kern: sz * 0.06) }
    func width(_ a: NSAttributedString) -> CGFloat { ceil(lineWidth(CTLineCreateWithAttributedString(a))) }
    /// Draw with the text's cap-top at `topY` (approximated by the ascender) — the same
    /// convention as the other screens.
    func text(_ s: NSAttributedString, x: CGFloat, topY: CGFloat, align: Int = 0) {
        let line = CTLineCreateWithAttributedString(s)
        var asc: CGFloat = 0, desc: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
        var dx = x
        if align == 1 { dx = x - w / 2 } else if align == 2 { dx = x - w }
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: dx, y: H - topY - asc)
        CTLineDraw(line, ctx)
    }
    /// Draw with the baseline at `baseY` — for chart labels the spec positions by baseline.
    func textB(_ s: NSAttributedString, x: CGFloat, baseY: CGFloat, align: Int = 0) {
        let line = CTLineCreateWithAttributedString(s)
        let w = lineWidth(line)
        var dx = x
        if align == 1 { dx = x - w / 2 } else if align == 2 { dx = x - w }
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: dx, y: H - baseY)
        CTLineDraw(line, ctx)
    }
    /// Vertically centre a single line in a box of height `h` whose top is `topY`.
    func textC(_ s: NSAttributedString, x: CGFloat, topY: CGFloat, h: CGFloat, align: Int = 0, recordID: String? = nil, selected: Bool? = nil) {
        let line = CTLineCreateWithAttributedString(s)
        var asc: CGFloat = 0, desc: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
        text(s, x: x, topY: topY + (h - asc - desc) / 2 + desc * 0.15, align: align)
        if let id = recordID {
            let font = s.length > 0 ? s.attribute(NSAttributedString.Key(kCTFontAttributeName as String), at: 0, effectiveRange: nil) : nil
            record?(AdvancedDrawElement(id: id,
                rect: rectTL(align == 2 ? x - w : align == 1 ? x - w / 2 : x, topY, w, h),
                text: s.string, fontSize: font.map { CTFontGetSize($0 as! CTFont) }, selected: selected))
        }
    }
    func roundFill(_ r: CGRect, _ rad: CGFloat, _ color: NSColor) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: min(rad, r.height / 2, r.width / 2), cornerHeight: min(rad, r.height / 2, r.width / 2), transform: nil))
        ctx.setFillColor(cg(color)); ctx.fillPath()
    }
    func roundStroke(_ r: CGRect, _ rad: CGFloat, _ color: NSColor, _ lw: CGFloat) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: min(rad, r.height / 2), cornerHeight: min(rad, r.height / 2), transform: nil))
        ctx.setStrokeColor(cg(color)); ctx.setLineWidth(lw); ctx.strokePath()
    }
    func hline(_ x0: CGFloat, _ x1: CGFloat, _ topY: CGFloat, _ color: NSColor) {
        ctx.setStrokeColor(cg(color)); ctx.setLineWidth(1)
        ctx.beginPath(); ctx.move(to: CGPoint(x: x0, y: H - topY - 0.5)); ctx.addLine(to: CGPoint(x: x1, y: H - topY - 0.5)); ctx.strokePath()
    }
    func dot(_ cx: CGFloat, _ cyTop: CGFloat, _ color: NSColor, r: CGFloat = 3) {
        ctx.setFillColor(cg(color)); ctx.fillEllipse(in: CGRect(x: cx - r, y: H - cyTop - r, width: 2 * r, height: 2 * r))
    }
    /// A rounded pill with a label; returns its rect.
    @discardableResult
    func pill(_ label: NSAttributedString, x: CGFloat, topY: CGFloat, h: CGFloat, padX: CGFloat, fill: NSColor, stroke: NSColor? = nil, rightAligned: Bool = false) -> CGRect {
        let w = width(label) + padX * 2
        let r = rectTL(rightAligned ? x - w : x, topY, w, h)
        roundFill(r, h / 2, fill)
        if let s = stroke { roundStroke(r.insetBy(dx: 0.5, dy: 0.5), h / 2, s, 1) }
        textC(label, x: r.midX, topY: topY, h: h, align: 1)
        return r
    }

    // ---- background (same as the simple panel) ----
    let bgPath = CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: W - 1, height: H - 1), cornerWidth: 18, cornerHeight: 18, transform: nil)
    ctx.saveGState(); ctx.addPath(bgPath); ctx.clip()
    if let g = CGGradient(colorsSpace: cs, colors: [cg(gray(0.16, 1)), cg(gray(0.075, 1))] as CFArray, locations: [0, 1]) {
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: H), end: CGPoint(x: 0, y: 0), options: [])
    }
    if let glow = CGGradient(colorsSpace: cs, colors: [cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0.10)), cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0))] as CFArray, locations: [0, 1]) {
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 30, y: H - 20), startRadius: 0, endCenter: CGPoint(x: 30, y: H - 20), endRadius: 170, options: [])
    }
    ctx.restoreGState()
    ctx.addPath(bgPath); ctx.setStrokeColor(cg(gray(1, 0.08))); ctx.setLineWidth(1); ctx.strokePath()

    // ---- header (y 13…53) ----
    if let img = loadCGImage(assetPath("appicon.png")) { ctx.draw(img, in: rectTL(15, 13, 40, 40)) }
    let title = attr(tr("Лимиты", "Limits"), 16, .semibold, textHi)
    textC(title, x: 65, topY: 15.5, h: 20)
    pill(caps("Advanced", 9, gray(1, 0.55)), x: 65 + width(title) + 7, topY: 15.5 + 2.5, h: 15, padX: 7, fill: gray(1, 0.09))
    // legend: ▍план сейчас · ▬ прогноз к сбросу
    do {
        var x: CGFloat = 65
        let ly: CGFloat = 37.5, lh: CGFloat = 13
        roundFill(rectTL(x + 2, ly + 1.5, 2, 10), 1, gray(1, 0.55)); x += 6 + 4
        let a = attr(tr("план сейчас", "plan now"), 10.5, .regular, textMid); textC(a, x: x, topY: ly, h: lh); x += width(a) + 4
        let d = attr("·", 10.5, .regular, textMid); textC(d, x: x + 2, topY: ly, h: lh); x += width(d) + 4 + 4
        roundFill(rectTL(x, ly + 4, 16, 5), 2.5, gray(1, 0.30)   /* neutral: the tail takes each row's own colour */); x += 16 + 4
        textC(attr(tr("прогноз к сбросу", "forecast to reset"), 10.5, .regular, textMid), x: x, topY: ly, h: lh)
    }
    let gearRect = rectTL(298, 21, 24, 24), refreshRect = rectTL(324, 21, 24, 24)
    drawSF(ctx, "gearshape", in: gearRect.insetBy(dx: 3, dy: 3), textMid)
    drawSF(ctx, "arrow.clockwise", in: refreshRect.insetBy(dx: 4, dy: 4), (monitoringPaused() && !remoteRefreshAvailable(claude, codex)) ? gray(1, 0.22) : textMid, weight: .semibold)
    hits.append(Hit(id: "settings", rect: gearRect))
    hits.append(Hit(id: "refresh", rect: refreshRect))
    let snapshotRect = rectTL(272, 21, 24, 24)
    hits.append(drawSnapshotButton(ctx, in: snapshotRect, copied: snapshotCopied))
    if about.availVersion != nil || about.phase != .idle {
        let badge = CGRect(x: gearRect.maxX - 5, y: gearRect.maxY - 5, width: 7, height: 7)
        ctx.setFillColor(cg(gray(0.10, 1))); ctx.fillEllipse(in: badge.insetBy(dx: -1.5, dy: -1.5))
        ctx.setFillColor(cg(ADV_ACCENT)); ctx.fillEllipse(in: badge)
    }

    // ---- product cards ----
    let cards = scene.cards
    var y: CGFloat = 58

    func drawRow(_ row: AdvRow, topY yr: CGFloat, dimmed: Bool, rowData: LimitData, remoteBody: Bool = false, remoteEmpty: Bool = false) {
        if row.kind == .credits {
            let n = row.credits ?? 0
            let on = n > 0 && !remoteEmpty
            dot(ADV_IX + 3, yr + 14.5, on ? ADV_ACCENT : gray(1, 0.22))
            textC(caps(tr("Сбросы в запасе", "Resets in reserve"), 9.5, on ? textMid : textLo), x: ADV_IX + 12, topY: yr + 6, h: 17)
            let num = attr(remoteEmpty ? "—" : "\(n)", 11, .semibold, on ? ADV_ACCENT : textLo)
            let pw = 6 + 11 + 4 + width(num) + 7
            let pr = rectTL(ADV_IX + ADV_IW - pw, yr + 6, pw, 17)
            roundFill(pr, 8.5, on ? ADV_ACCENT.withAlphaComponent(0.16) : gray(1, 0.09))
            if on { roundStroke(pr.insetBy(dx: 0.5, dy: 0.5), 8.5, ADV_ACCENT.withAlphaComponent(0.42), 1) }
            drawSF(ctx, "arrow.clockwise", in: CGRect(x: pr.minX + 6, y: pr.midY - 5.5, width: 11, height: 11), on ? ADV_ACCENT : textLo, weight: .semibold)
            textC(num, x: pr.minX + 6 + 11 + 4, topY: yr + 6, h: 17)
            return
        }
        guard let l = row.limit else { return }
        let pace = l.pace
        let live = row.kind == .full || row.kind == .exhausted || row.kind == .tooEarly || row.kind == .stale
        let col = dimmed && remoteBody ? gray(1, 0.3) : (live ? advWindowColor(l.color, pace?.used) : gray(1, 0.22))
        if dimmed && !remoteBody { ctx.saveGState(); ctx.setAlpha(0.42) }
        // L1: dot · label · percent
        dot(ADV_IX + 3, yr + 11, live ? col : gray(1, 0.22))
        textC(caps(l.name, 9.5, row.kind == .inactive ? textLo : textMid), x: ADV_IX + 12, topY: yr + 4, h: 14)
        if let used = pace?.used ?? l.used, used.isFinite {
            textC(attr(fmtPct(used, decimals: 0), 14, .semibold, col, kern: -0.14), x: ADV_IX + ADV_IW, topY: yr + 4, h: 14, align: 2)
        } else {
            textC(attr("—", 14, .semibold, textLo), x: ADV_IX + ADV_IW, topY: yr + 4, h: 14, align: 2)
        }
        // L2: colour follows the snapshot horizon, independently of the row's
        // compact state layout. A source/login warning does not dim fresh data.
        let semanticKind: AdvRowKind
        if remoteBody && row.kind == .stale && !dimmed, let pace = pace {
            semanticKind = pace.used >= 100 ? .exhausted
                : (pace.elapsedH < 10.0 / 60 || pace.used < 2 ? .tooEarly : .full)
        } else { semanticKind = row.kind }
        let verdictColor: NSColor, verdictWeight: NSFont.Weight
        if remoteBody && dimmed {
            verdictColor = gray(1, 0.3); verdictWeight = .regular
        } else {
            switch semanticKind {
            case .full:
                if let p = pace, p.runsOutAt != nil { verdictColor = ADV_CRIT; verdictWeight = .semibold }
                else if let p = pace, let pr = p.projectedPct, pr.rounded() >= 85 { verdictColor = ADV_WARN; verdictWeight = .semibold }
                else { verdictColor = textHi; verdictWeight = .semibold }
            case .exhausted: verdictColor = ADV_CRIT; verdictWeight = .semibold
            default: verdictColor = textMid; verdictWeight = .regular
            }
        }
        let verdict = remoteEmpty ? "" : rowData.source == nil ? advVerdict(row, asOf: rowData.asOf)
            : remoteAdvancedVerdict(row, data: rowData, now: remoteRenderNow(), language: appLang(), timeZone: remoteRenderTimeZone())
        var va = attr(verdict, 12.5, verdictWeight, verdictColor)
        if width(va) > ADV_IW {                                   // spec §3.2 truncation ladder
            var s = verdict.replacingOccurrences(of: tr(" до сброса", " before reset"), with: "")
            va = attr(s, 12.5, verdictWeight, verdictColor)
            while width(va) > ADV_IW, s.count > 8 { s = String(s.dropLast(2)) + "…"; va = attr(s, 12.5, verdictWeight, verdictColor) }
        }
        textC(va, x: ADV_IX, topY: yr + 19, h: 16)
        // bar
        let barTop = yr + 38
        roundFill(rectTL(ADV_IX, barTop, ADV_IW, 5), 2.5, gray(1, 0.08))
        if let p = pace, live {
            let usedW = CGFloat(min(100, max(0, p.used))) / 100 * ADV_IW
            if row.kind == .full || row.kind == .exhausted {
                if p.runsOutAt != nil, row.kind == .full {
                    roundFill(rectTL(ADV_IX, barTop, ADV_IW, 5), 2.5, ADV_CRIT.withAlphaComponent(0.22))
                } else if row.kind == .full, let pr = p.projectedPct, pr > p.used {
                    let ghostW = CGFloat(min(100, pr)) / 100 * ADV_IW
                    roundFill(rectTL(ADV_IX, barTop, ghostW, 5), 2.5, col.withAlphaComponent(0.30))   // same hue as the fill (Alex, 2026-09-27)
                }
            }
            if usedW >= 1 { roundFill(rectTL(ADV_IX, barTop, max(5, usedW), 5), 2.5, col) }
            if row.kind != .stale {
                let tx = ADV_IX + CGFloat(p.planPct) / 100 * ADV_IW - 1
                roundFill(rectTL(tx, barTop - 3, 2, 11), 1, gray(1, 0.55))
            }
        }
        // L3: metrics
        if row.kind == .full || row.kind == .exhausted || row.kind == .tooEarly, let p = pace {
            let m = NSMutableAttributedString()
            m.append(attr(tr("план ", "plan ") + fmtPct(p.planPct) + " · ", 10.5, .regular, textMid))
            m.append(attr(fmtSignedPts(p.deltaPts), 10.5, .regular, p.deltaPts >= 0 ? ADV_WARN : textMid))
            let rate = row.kind == .tooEarly ? "—" : fmtRate(p)
            m.append(attr(" · " + rate + " · " + tr("сброс ", "reset ") + advResetShort(p.reset, now: REMOTE_ACCOUNT_FRAME?.now ?? Date()), 10.5, .regular, textMid))
            textC(m, x: ADV_IX, topY: yr + 46, h: 12)
        }
        if dimmed && !remoteBody { ctx.restoreGState() }
    }

    for (index, c) in cards.enumerated() {
        let slot = scene.window.cards[index]
        y = slot.minY
        let ch = slot.height
        let card = rectTL(slot.minX, y, slot.width, ch)
        record?(AdvancedDrawElement(id: "card:\(index)", rect: card))
        roundFill(card, 14, gray(1, 0.04)); roundStroke(card.insetBy(dx: 0.5, dy: 0.5), 14, gray(1, 0.06), 1)
        let canFix = c.account.map { limitCanFix(remote: $0) } ?? limitCanFix(product: c.product, auth: c.data.auth)
        let presentation = c.account.map { account in
            cardPresentation(account, narrow: false, productAccountCount: cards.filter { $0.product == account.product }.count)
        }
        let remote = c.account?.isLocal == false
        // header
        let y0 = y + 9
        if let img = loadCGImage(assetPath(c.icon)) { ctx.draw(img, in: rectTL(ADV_IX, y0 + 1, 16, 16)) }
        let warningBadge = remote ? (presentation?.advancedBadge ?? "") : ((c.paused || limitPollFailed(c.data)) ? limitDataBadge(c.data) : "")
        let planLabel: String
        if let shown = presentation?.planBadge, !shown.isEmpty { planLabel = shown }
        else { planLabel = c.data.plan?.capitalized ?? "" }
        let planAttr = attr(planLabel, 9.5, .semibold, gray(1, 0.60), kern: 0.19)
        let planWidth = planLabel.isEmpty ? 0 : width(planAttr) + 14
        let rawTitle = presentation?.advancedTitle ?? c.name
        let machineSuffix = presentation?.machineSuffix ?? ""
        let sourceHeader = presentation?.sourceHeader
        func sourceMeasure(_ value: String) -> Double {
            Double(width(attr(value, 11, .regular, textMid)))
        }
        let minimumSourceWidth = sourceHeader.map { sourceMeasure("· ") + remoteSourceHeaderMinimumWidth($0, measure: sourceMeasure) } ?? 0
        let titleWidth = width(attr(rawTitle, 13, .semibold, textHi))
        let minimumTitleWidth = width(attr(String(rawTitle.prefix(8)), 13, .semibold, textHi))
        let availableWidth = CGFloat(remoteAdvancedHeaderRightBoundary(cardMaxX: Double(slot.maxX))) - ADV_IX - 23
        // A long status-machine badge yields after the suffix, before any part
        // of the product name (or the custom caption's first eight characters).
        let protectedTitle = rawTitle == c.name ? titleWidth : minimumTitleWidth
        let badgeGaps: CGFloat = 7 + (planWidth > 0 ? 5 : 0) + (machineSuffix.isEmpty ? 0 : 5)
        let badgeBudget = max(14, availableWidth - protectedTitle - planWidth - badgeGaps - CGFloat(minimumSourceWidth))
        let badgeWidth = warningBadge.isEmpty ? 0
            : min(badgeBudget, width(attr(warningBadge, 9.5, .semibold, textMid, kern: 0.19)) + 14)
        let allocation = remoteAdvancedHeaderWidths(availableWidth: Double(availableWidth),
            titleWidth: Double(titleWidth), badgeWidth: Double(badgeWidth),
            planWidth: Double(planWidth), machineWidth: Double(width(attr(machineSuffix, 11, .regular, textMid))),
            isCustomTitle: rawTitle != c.name, minimumTitleWidth: Double(minimumTitleWidth),
            minimumMachineWidth: minimumSourceWidth)
        let name = fitAttr(rawTitle, maxW: CGFloat(allocation.title)) { attr($0, 13, .semibold, textHi) }
        textC(name, x: ADV_IX + 23, topY: y0, h: 18)
        var px = ADV_IX + 23 + width(name) + 7
        if !warningBadge.isEmpty {
            let ink = remote ? remoteToneColor(presentation?.statusTone ?? "textMid") : ADV_WARN
            let r = pill(fitAttr(warningBadge, maxW: max(1, CGFloat(allocation.badge) - 14)) { attr($0, 9.5, .semibold, ink, kern: 0.19) },
                x: px, topY: y0 + 1, h: 16, padX: 7, fill: ink.withAlphaComponent(0.16), stroke: ink.withAlphaComponent(0.42))
            px = r.maxX + 5
        }
        if !planLabel.isEmpty {
            let r = pill(planAttr, x: px, topY: y0 + 1, h: 16, padX: 7, fill: gray(1, 0.09))
            px = r.maxX + 5
        }
        if let header = sourceHeader, allocation.machines > 0 {
            let headerRect = rectTL(px, y0 + 1, CGFloat(allocation.machines), 16)
            drawRemoteSourceHeader(ctx, header: header, in: headerRect, font: NSFont.systemFont(ofSize: 11), prefix: "· ")
        }
        if let account = c.account, let header = sourceHeader {
            hits.append(Hit(id: "sourceheader:" + c.product + ":" + account.historyKey,
                rect: rectTL(ADV_IX, y0, CGFloat(remoteAdvancedHeaderRightBoundary(cardMaxX: Double(slot.maxX))) - ADV_IX, 18),
                tooltip: header.tooltip))
        }
        let arrow = rectTL(322, y0 + 3, 12, 12)
        drawSF(ctx, "arrow.up.forward", in: arrow, gray(1, 0.34), weight: .semibold)
        let cardHit = (remote ? presentation?.cardHit : nil) ?? (canFix ? "claudefix" : "open:\(c.url)")
        hits.append(Hit(id: cardHit, rect: canFix || remote ? card : arrow.insetBy(dx: -8, dy: -8), tooltip: c.account?.caption))
        var ry = y + 29
        do {
            let notice = remote && c.account?.state == .signedOut ? "" : limitSnapshotNotice(c.data, now: REMOTE_ACCOUNT_FRAME?.now ?? Date())
            if !notice.isEmpty { textC(attr(notice, 10.5, .regular, ADV_WARN), x: ADV_IX, topY: ry, h: 14) }
            if canFix {
                let code = ctAttr("claude → /login", ctMono(10, .regular), cg(gray(1, 0.8)))
                let codeR = rectTL(ADV_IX, ry + ADV_NOTICE + 0.5, width(code) + 8, 14)
                roundFill(codeR, 4, gray(1, 0.08))
                textC(code, x: codeR.minX + 4, topY: ry + ADV_NOTICE, h: 14)
            }
            ry += c.noticeHeight
        }
        for (i, row) in c.rows.enumerated() {
            let metric = row.limit?.id == "scoped" ? "model" : (row.limit?.id ?? "weekly")
            let dim = remote ? metricIsStale(c.data, metric: metric, now: remoteRenderNow()) : (c.paused || row.kind == .stale)
            drawRow(row, topY: ry, dimmed: dim && row.kind != .credits, rowData: c.data, remoteBody: remote,
                    remoteEmpty: remote && c.account?.state == .signedOut)
            ry += row.height
            if i < c.rows.count - 1 { hline(ADV_IX, ADV_IX + ADV_IW, ry, gray(1, 0.06)); ry += 1 }
        }
        hits += drawQuotaCardFooter(ctx, card: card, data: c.data, product: c.product, advanced: true, view: c.account)
        y += ch + 5
    }
    if showMissingProduct(cards, allViews: displayAccountViews(claude, codex, includeHidden: true)) {
        // the other product isn't set up — a dashed invitation instead of an empty card
        let r = rectTL(ADV_CX, y, ADV_CW, ADV_PLACEHOLDER)
        ctx.saveGState(); ctx.setLineDash(phase: 0, lengths: [4, 3])
        roundStroke(r.insetBy(dx: 0.5, dy: 0.5), 14, gray(1, 0.14), 1)
        roundStroke(rectTL(ADV_IX, y + 12, 16, 16).insetBy(dx: 0.5, dy: 0.5), 4, gray(1, 0.28), 1)
        ctx.restoreGState()
        let missing = cards[0].product == "claude" ? "Codex" : "Claude Code"
        textC(attr(missing + tr(" не настроен", " not set up"), 13, .medium, textMid), x: ADV_IX + 23, topY: y, h: ADV_PLACEHOLDER)
        textC(attr(tr("Настройки ›", "Settings ›"), 13, .regular, ADV_LINK), x: ADV_IX + ADV_IW, topY: y, h: ADV_PLACEHOLDER, align: 2)
        hits.append(Hit(id: cards[0].product == "codex" ? "claudefix" : "settings", rect: r))
        y += ADV_PLACEHOLDER + 5
    }

    // ---- history & money ----
    let subscriptions = scene.subscriptions
    let selected = scene.selected
    let hp = selected?.product ?? "claude"
    let expanded = scene.expanded
    y = scene.window.history.minY
    let hh = CGFloat(scene.history.height)
    let hcard = rectTL(ADV_CX, y, ADV_CW, hh)
    record?(AdvancedDrawElement(id: "history", rect: hcard))
    roundFill(hcard, 14, gray(1, 0.04)); roundStroke(hcard.insetBy(dx: 0.5, dy: 0.5), 14, gray(1, 0.06), 1)
    let hy = y + 8                                  // border 1 + padding 7
    drawSF(ctx, expanded ? "chevron.down" : "chevron.right", in: rectTL(ADV_IX, hy + 4.5, 8, 9), textLo, weight: .semibold)
    let selector = scene.selector
    let selectorExtra = selector.extraHeight
    let baseHistCap = remoteHistoryHeading(language: appLang())
    textC(caps(baseHistCap, 9.5, textLo), x: ADV_IX + 14, topY: hy, h: 18, recordID: "history:heading")
    if let container = selector.container {
        let rect = rectTL(ADV_IX + container.minX, hy + container.minY, container.width, container.height)
        roundFill(rect, 9, gray(1, 0.07))
        record?(AdvancedDrawElement(id: "selector", rect: rect))
    }
    for (i, slot) in selector.rects.enumerated() {
        let subscription = subscriptions[i], title = selector.titles[i]
        let r = rectTL(ADV_IX + slot.minX, hy + slot.minY, slot.width, slot.height)
        let on = selected?.product == subscription.product
        if on { roundFill(r, 7, gray(1, 0.18)) }
        let weight: NSFont.Weight = on ? .semibold : .medium
        let fitted = remoteHistoryFittedTitle(title, width: Double(slot.width - 10)) {
            Double(width(attr($0, selector.fontSize, weight, textHi)))
        }
        textC(attr(fitted, selector.fontSize, weight, on ? textHi : textMid), x: r.midX, topY: hy + slot.minY, h: slot.height, align: 1, recordID: "segment:" + subscription.product, selected: on)
        hits.append(Hit(id: "histsubscription:" + subscription.product, rect: r, tooltip: title))
    }
    let toggleWidth = selector.ownRow || selector.rects.isEmpty ? ADV_CW : max(28, (selector.rects.first?.minX ?? 200) - 4)
    hits.append(Hit(id: "hist:toggle", rect: rectTL(ADV_CX, y, toggleWidth,
        selector.ownRow || renderedSyncWarning() != nil ? 26 : 35)))
    // Sync stalled / revoked: one orange line under the header, in both collapsed and expanded
    // states — the totals below silently miss the other computers otherwise. Tap → Settings.
    if let w = renderedSyncWarning() {
        let a = fitAttr(w, maxW: ADV_IW) { attr($0, 10.5, .regular, ADV_WARN) }
        textC(a, x: ADV_IX, topY: hy + 18 + selectorExtra + (selector.ownRow ? 4 : 0) + 1, h: ADV_NOTICE - 2)
        hits.append(Hit(id: "settings", rect: rectTL(ADV_IX, hy + 18 + selectorExtra + (selector.ownRow ? 4 : 0), ADV_IW, ADV_NOTICE)))
    }
    if expanded {
        let d = selected?.representative?.data ?? (hp == "claude" ? claude : codex)
        let ap = advancedProduct(d, product: hp, index: selected?.index ?? UsageIndex())
        let by = y + CGFloat(scene.history.bodyTop)                // body top
        // -- 7-day stacked bars (x 26…216) --
        let cx0 = ADV_IX, cy0 = by
        textC(caps(tr("7 дней · $ по API", "7 days · $ at API"), 8.5, textLo), x: cx0, topY: cy0, h: 12)
        do {
            let lg = attr(tr("окно недели", "week window"), 8.5, .regular, textMid)
            textC(lg, x: cx0 + 190, topY: cy0, h: 12, align: 2)
            roundFill(rectTL(cx0 + 190 - width(lg) - 4 - 10, cy0 + 5, 10, 2), 1, ADV_WEEK.withAlphaComponent(0.7))
        }
        let gx = cx0, gy = cy0 + 12                 // chart local origin
        hline(gx + 2, gx + 188, gy + 40, gray(1, 0.08))
        let maxUsd = ap.days7.map { $0.usd }.max() ?? 0
        let weekStart = d.weeklyReset.map { $0.addingTimeInterval(-168 * 3600) }
        var underlineFrom: CGFloat? = nil
        var families: [String: NSColor] = [:]; var familyOrder: [String] = []
        for (i, day) in ap.days7.enumerated() {
            let bx = gx + 6 + 26 * CGFloat(i)
            if day.usd > 0, maxUsd > 0 {
                let h = max(2, 28 * CGFloat(day.usd / maxUsd))
                // merge parts into colour families, biggest at the bottom
                var fam: [(String, NSColor, Double)] = []
                // A negative remainder balances the day but has no drawable area.
                for part in day.parts where part.usd > 0 {
                    let f = advModelFamily(part.model, product: hp)
                    if let j = fam.firstIndex(where: { $0.0 == f.name }) { fam[j].2 += part.usd } else { fam.append((f.name, f.color, part.usd)) }
                }
                fam.sort { $0.2 > $1.2 }
                var top = gy + 40
                ctx.saveGState()
                ctx.addPath(CGPath(roundedRect: rectTL(bx, gy + 40 - h, 18, h), cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)); ctx.clip()
                for f in fam {
                    let sh = max(0.6, h * CGFloat(f.2 / day.usd))
                    let rect = rectTL(bx, top - sh, 18, sh)
                    ctx.setFillColor(cg(f.1)); ctx.fill(rect)
                    record?(AdvancedDrawElement(id: "bar:\(hp):\(day.day):\(f.0)", rect: rect))
                    top -= sh
                    if families[f.0] == nil { families[f.0] = f.1; familyOrder.append(f.0) }
                }
                ctx.restoreGState()
                textB(attr(remoteMoneyDaily(day.usd, language: appLang()), 8.5, .semibold, gray(1, 0.7)), x: bx + 9, baseY: gy + 40 - h - 3, align: 1)
            } else {
                roundFill(rectTL(bx, gy + 38.5, 18, 1.5), 0.75, gray(1, 0.12))
            }
            let dayDate = dayKeyFormatter.date(from: day.day) ?? remoteRenderNow()
            let f = DateFormatter(); f.locale = Locale(identifier: appLang() == "ru" ? "ru_RU" : "en_US"); f.dateFormat = "EEE"
            let dn = f.string(from: dayDate).replacingOccurrences(of: ".", with: "")
            textB(attr(appLang() == "ru" ? dn.lowercased() : dn, 9, day.isToday ? .semibold : .regular, day.isToday ? ADV_ACCENT : textMid), x: bx + 9, baseY: gy + 50, align: 1)
            if let ws = weekStart, underlineFrom == nil, dayDate.addingTimeInterval(86400) > ws { underlineFrom = bx }
        }
        if let uf = underlineFrom { roundFill(rectTL(uf, gy + 53.5, gx + 6 + 26 * 6 + 18 - uf, 1.5), 0.75, ADV_WEEK.withAlphaComponent(0.55)) }
        // legend (fixed family order per product)
        do {
            let order = remoteModelLegend(product: hp, language: appLang())
            var lx = cx0
            for name in order {
                let color = families[name] ?? (hp == "claude" ? advModelFamily(name == "Fable" ? "claude-fable" : name == "Opus" ? "claude-opus" : "other", product: hp).color
                                                              : advModelFamily(name == "Astra" ? "gpt-6-astra" : name == "Sol" ? "gpt-6.1-sol" : "other", product: hp).color)
                let seen = families[name] != nil
                roundFill(rectTL(lx, cy0 + 71 + 2, 7, 7), 2, seen ? color : color.withAlphaComponent(0.25))
                let a = attr(name, 8.5, .regular, seen ? textMid : textLo)
                textC(a, x: lx + 11, topY: cy0 + 71, h: 11)
                lx += 11 + width(a) + 7
            }
        }
        // -- 35-day calendar (x 230…326) --
        let kx = ADV_IX + 204, ky = cy0
        let cal = Array(ap.calendar.suffix(35))
        let total35 = cal.reduce(0) { $0 + $1.usd }
        textC(caps(tr("35 дней · ", "35 days · ") + fmtUSD(total35), 8.5, textLo), x: kx, topY: ky, h: 12)
        let letters = appLang() == "ru" ? ["п", "в", "с", "ч", "п", "с", "в"] : ["M", "T", "W", "T", "F", "S", "S"]
        for (c, l) in letters.enumerated() { textB(attr(l, 7, .regular, textLo), x: kx + 9.5 * CGFloat(c) + 4, baseY: ky + 12 + 7, align: 1) }
        let levels: [Double] = hp == "claude" ? [10, 30, 60] : [5, 30, 100]
        let calCal = remoteRenderCalendar()
        var row = 0, col = 0
        if let first = cal.first, let fd = dayKeyFormatter.date(from: first.day) {
            let wd = calCal.component(.weekday, from: fd); col = wd == 1 ? 6 : wd - 2
        }
        var labelledRows = Set<Int>()
        for (i, dd) in cal.enumerated() {
            let cellX = kx + 9.5 * CGFloat(col), cellY = ky + 12 + 10 + 9.5 * CGFloat(row)
            let color: NSColor
            if dd.usd <= 0 { color = gray(1, 0.06) }
            else { let a: CGFloat = dd.usd <= levels[0] ? 0.28 : dd.usd <= levels[1] ? 0.50 : dd.usd <= levels[2] ? 0.75 : 1.0; color = ADV_ACCENT.withAlphaComponent(a) }
            roundFill(rectTL(cellX, cellY, 7.5, 7.5), 2, color)
            if dd.day == dayKey(remoteRenderNow()) { roundStroke(rectTL(cellX, cellY, 7.5, 7.5).insetBy(dx: 0.5, dy: 0.5), 2, gray(1, 0.7), 1) }
            if let dt = dayKeyFormatter.date(from: dd.day), (i == 0 || calCal.component(.day, from: dt) == 1), !labelledRows.contains(row) {
                labelledRows.insert(row)
                let mi = calCal.component(.month, from: dt) - 1
                let names = appLang() == "ru" ? ["янв", "фев", "мар", "апр", "мая", "июн", "июл", "авг", "сен", "окт", "ноя", "дек"]
                                              : ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
                textB(attr(names[mi], 7, .regular, textLo), x: kx + 71, baseY: cellY + 7)
            }
            col += 1; if col == 7 { col = 0; row += 1 }
        }
        // -- money table --
        var my = by + 82
        if scene.emptyHeight > 0 {
            // first day: no sampled history yet — say so instead of showing empty charts as data
            let noteHeight = CGFloat(scene.emptyHeight)
            let bx = rectTL(ADV_IX, my + 2, ADV_IW, noteHeight - 6)
            roundFill(bx, 8, gray(1, 0.04))
            let msg = remoteHistoryEmptyMessage()
            let para = NSMutableAttributedString(attributedString: attr(msg, 10.5, .regular, textMid))
            let ps = NSMutableParagraphStyle(); ps.lineSpacing = 1.5
            let fs = CTFramesetterCreateWithAttributedString(para)
            let path = CGPath(rect: bx.insetBy(dx: 8, dy: 5), transform: nil)
            ctx.saveGState(); ctx.textMatrix = .identity
            CTFrameDraw(CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), path, nil), ctx)
            ctx.restoreGState()
            my += noteHeight
        }
        my = y + CGFloat(scene.history.tableTop)
        hline(ADV_IX, ADV_IX + ADV_IW, my + 4, gray(1, 0.06))
        let columns = scene.history.columnRightEdges.map { CGFloat($0) }
        textC(caps(tr("по подписке", "subscription"), 8.5, textLo), x: columns[0], topY: my + 10, h: 11, align: 2)
        textC(caps(tr("по API было бы", "at API price"), 8.5, textLo), x: columns[1], topY: my + 10, h: 11, align: 2)
        textC(caps(remoteMoneyValueHeading(language: appLang()), 8.5, textLo), x: columns[2], topY: my + 10, h: 11, align: 2)
        for (i, row) in scene.money.enumerated() {
            let ry = y + CGFloat(scene.history.rowTops[i])
            let price = attr(row.monthly, 10.5, .regular, textHi)
            let pencilWidth: CGFloat = row.editable ? 13 : 0
            let labelWidth = max(0, columns[0] - width(price) - pencilWidth - 8 - ADV_IX)
            let title = remoteHistoryFittedTitle(row.title, width: Double(labelWidth)) { Double(width(attr($0, 10.5, .semibold, textHi))) }
            textC(attr(title, 10.5, .semibold, textHi), x: ADV_IX, topY: ry, h: 13, recordID: "moneytitle:" + row.product)
            textC(price, x: columns[0], topY: ry, h: 13, align: 2, recordID: "money:\(row.product):0")
            hits.append(Hit(id: "moneysubscription:" + row.product, rect: rectTL(ADV_IX, ry, ADV_IW, 13),
                tooltip: row.title + (row.monthly.isEmpty ? "" : " · " + row.monthly)))
            if row.editable {
                drawSF(ctx, "pencil", in: rectTL(columns[0] - width(price) - 13, ry + 1.5, 10, 10), ADV_LINK)
                hits.append(Hit(id: "settings", rect: rectTL(ADV_IX, ry - 1, columns[0] - ADV_IX, 15)))
            }
            textC(attr(row.apiDaily, 10.5, .regular, row.activeAmount == nil ? textLo : textHi), x: columns[1], topY: ry, h: 13, align: 2, recordID: "money:\(row.product):1")
            textC(attr(row.value, 10.5, .regular, textHi), x: columns[2], topY: ry, h: 13, align: 2, recordID: "money:\(row.product):2")
        }
        for (i, note) in scene.notes.enumerated() {
            textC(attr(note, 9.5, .regular, textLo), x: ADV_IX, topY: y + CGFloat(scene.history.notesTop) + CGFloat(i) * 12, h: 11, recordID: "note:\(i)")
        }
    }
    y += hh + 6

    // ---- footer ----
    let footTop = scene.window.footer.minY
    hits += drawPollFooter(ctx, size: size, top: footTop, interval: interval, updated: updated,
                           autoIntervals: autoIntervals, advanced: true, views: displayAccountViews(claude, codex, includeHidden: true))
    record?(AdvancedDrawElement(id: "footer", rect: rectTL(16, footTop, 328, 24)))
    // credit line: author · version · GitHub
    do {
        let divTop = footTop + 22 + 8
        ctx.setStrokeColor(cg(gray(1, 0.06))); ctx.setLineWidth(1)
        ctx.beginPath(); ctx.move(to: CGPoint(x: ADV_CX, y: H - divTop)); ctx.addLine(to: CGPoint(x: ADV_CX + ADV_CW, y: H - divTop)); ctx.strokePath()
        let pre = attr("Claude Codex Limits \(APP_VERSION) · by \(APP_AUTHOR) · ", 9.5, .regular, gray(1, 0.32))
        let link = attr("GitHub", 9.5, .semibold, ADV_LINK)
        let preW = width(pre), linkW = width(link)
        let cx = (W - preW - linkW) / 2, ct = divTop + 7
        textC(pre, x: cx, topY: ct, h: 12)
        textC(link, x: cx + preW, topY: ct, h: 12, recordID: "credit")
        hits.append(Hit(id: "open:\(REPO_URL)", rect: rectTL(cx + preW - 3, ct - 2, linkW + 6, 16)))
    }
    return hits
}

func drawSettings(_ ctx: CGContext, size: CGSize, about: AboutState, soundsPage: Bool = false, copied: String? = nil) -> [Hit] {
    let W = size.width, H = size.height
    var hits: [Hit] = []
    let cs = CGColorSpaceCreateDeviceRGB()
    let textHi = gray(1, 0.95), textMid = gray(1, 0.5), textLo = gray(1, 0.34)
    let orange = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.18, alpha: 1)
    let d = UserDefaults.standard
    let accountFrame = settingsAccountFrame()

    func rectTL(_ x: CGFloat, _ topY: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: x, y: H - topY - h, width: w, height: h)
    }
    func attr(_ s: String, _ sz: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        ctAttr(s, ctFont(sz, weight), cg(color))
    }
    func text(_ s: NSAttributedString, x: CGFloat, topY: CGFloat, align: Int = 0) {
        let line = CTLineCreateWithAttributedString(s)
        var asc: CGFloat = 0, desc: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
        var dx = x
        if align == 1 { dx = x - w / 2 } else if align == 2 { dx = x - w }
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: dx, y: H - topY - asc)
        CTLineDraw(line, ctx)
    }
    func roundFill(_ r: CGRect, _ rad: CGFloat, _ color: NSColor) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil))
        ctx.setFillColor(cg(color)); ctx.fillPath()
    }
    func roundStroke(_ r: CGRect, _ rad: CGFloat, _ color: NSColor, _ lw: CGFloat) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil))
        ctx.setStrokeColor(cg(color)); ctx.setLineWidth(lw); ctx.strokePath()
    }
    func hdiv(_ x0: CGFloat, _ x1: CGFloat, _ topY: CGFloat) {
        ctx.setStrokeColor(cg(gray(1, 0.06))); ctx.setLineWidth(1)
        ctx.beginPath(); ctx.move(to: CGPoint(x: x0, y: H - topY)); ctx.addLine(to: CGPoint(x: x1, y: H - topY)); ctx.strokePath()
    }
    func drawToggle(_ r: CGRect, _ on: Bool) {
        let rad = r.height / 2
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil))
        ctx.setFillColor(cg(on ? orange : gray(1, 0.18))); ctx.fillPath()
        let kd = r.height - 4
        let kx = on ? (r.maxX - 2 - kd) : (r.minX + 2)
        ctx.setFillColor(cg(.white)); ctx.fillEllipse(in: CGRect(x: kx, y: r.minY + 2, width: kd, height: kd))
    }

    // background — identical to the main panel
    let bgPath = CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: W - 1, height: H - 1), cornerWidth: 18, cornerHeight: 18, transform: nil)
    ctx.saveGState(); ctx.addPath(bgPath); ctx.clip()
    if let g = CGGradient(colorsSpace: cs, colors: [cg(gray(0.16, 1)), cg(gray(0.075, 1))] as CFArray, locations: [0, 1]) {
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: H), end: CGPoint(x: 0, y: 0), options: [])
    }
    if let glow = CGGradient(colorsSpace: cs, colors: [cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0.10)), cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0))] as CFArray, locations: [0, 1]) {
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 54, y: H - 26), startRadius: 0, endCenter: CGPoint(x: 54, y: H - 26), endRadius: 170, options: [])
    }
    ctx.restoreGState()
    ctx.addPath(bgPath); ctx.setStrokeColor(cg(gray(1, 0.08))); ctx.setLineWidth(1); ctx.strokePath()

    let pad: CGFloat = 16, cardX: CGFloat = 16, cardW = W - 32

    // header: back + title
    let backRect = rectTL(pad - 4, pad - 4, 28, 28)
    drawSF(ctx, "chevron.left", in: backRect.insetBy(dx: 7, dy: 6), textMid, weight: .semibold)
    hits.append(Hit(id: soundsPage ? "backsettings" : "back", rect: backRect))
    text(attr(soundsPage ? tr("Звуки", "Sounds") : tr("Настройки", "Settings"), 16, .semibold, textHi), x: pad + 24, topY: pad)
    if soundsPage {
    // section 2 — reset-sound master toggles
    let showSession: Bool = soundsShowSessionControls(frame: accountFrame)
    let layout = SoundsPageLayout(showSession: showSession)
    text(attr(tr("ВКЛЮЧИТЬ ЗВУК ПРИ СБРОСЕ", "PLAY A SOUND ON RESET"), 9.5, .semibold, textLo), x: pad + 2, topY: setCap1())
    let c1top: CGFloat = setC1Top(), rowH: CGFloat = SET_ROW_H, c1H = layout.togglesHeight
    roundFill(rectTL(cardX, c1top, cardW, c1H), 12, gray(1, 0.04)); roundStroke(rectTL(cardX, c1top, cardW, c1H), 12, gray(1, 0.06), 1)
    func toggleRow(_ rowTop: CGFloat, _ icon: String, _ label: String, _ key: String) {
        drawSF(ctx, icon, in: rectTL(cardX + 15, rowTop + (rowH - 16) / 2, 16, 16), textMid)
        text(attr(label, 13, .regular, textHi), x: cardX + 42, topY: rowTop + (rowH - 13) / 2 - 1)
        let tw: CGFloat = 34, th: CGFloat = 16
        let tRect = rectTL(cardX + cardW - 14 - tw, rowTop + (rowH - th) / 2, tw, th)
        drawToggle(tRect, d.bool(forKey: key))
        hits.append(Hit(id: "toggle:\(key)", rect: rectTL(cardX, rowTop, cardW, rowH)))
    }
    let weekTop: CGFloat = c1top + c1H - rowH
    if showSession {
        toggleRow(c1top, "clock", tr("5-часовой лимит (сессия)", "5-hour limit (session)"), "sound5h")
        hdiv(cardX + 42, cardX + cardW, weekTop)
    }
    toggleRow(weekTop, "calendar", tr("Недельный лимит", "Weekly limit"), "sound7d")

    // section 3 — per-event sound choice
    let cap2 = layout.resetCaption
    text(attr(tr("ЗВУК", "SOUND"), 9.5, .semibold, textLo), x: pad + 2, topY: cap2)
    let dot7cx = cardX + cardW - 22, dot5cx = cardX + cardW - 54
    let singlePlayCX: CGFloat = cardX + cardW - 52
    let playcx: CGFloat = showSession ? cardX + cardW - 86 : singlePlayCX
    if showSession {
        text(attr(tr("5ч", "5h"), 9.5, .regular, textLo), x: dot5cx, topY: cap2, align: 1)
        text(attr(tr("нед", "wk"), 9.5, .regular, textLo), x: dot7cx, topY: cap2, align: 1)
    }
    let c2top = layout.resetTop, sRowH: CGFloat = SET_SOUND_ROW_H, c2H = layout.resetHeight
    roundFill(rectTL(cardX, c2top, cardW, c2H), 12, gray(1, 0.04)); roundStroke(rectTL(cardX, c2top, cardW, c2H), 12, gray(1, 0.06), 1)
    func dot(_ cx: CGFloat, _ centerTop: CGFloat, _ on: Bool) {
        let r: CGFloat = 7, rect = CGRect(x: cx - r, y: H - centerTop - r, width: 2 * r, height: 2 * r)
        if on { ctx.setFillColor(cg(orange)); ctx.fillEllipse(in: rect) }
        else { ctx.setStrokeColor(cg(gray(1, 0.32))); ctx.setLineWidth(1.5); ctx.strokeEllipse(in: rect.insetBy(dx: 0.75, dy: 0.75)) }
    }
    let cur5 = sound5hId(), cur7 = sound7dId()
    for (i, s) in RESET_SOUNDS.enumerated() {
        let rt = c2top + CGFloat(i) * sRowH, cTop = rt + sRowH / 2
        drawSF(ctx, "music.note", in: rectTL(cardX + 15, rt + (sRowH - 14) / 2, 12, 14), textMid)
        text(attr(s.name, 13, .regular, textHi), x: cardX + 38, topY: rt + (sRowH - 13) / 2 - 1)
        drawSF(ctx, "play.fill", in: CGRect(x: playcx - 6, y: H - cTop - 6, width: 12, height: 12), textLo)
        hits.append(Hit(id: "preview:\(s.id)", rect: rectTL(cardX, rt, playcx + 8 - cardX, sRowH)))
        if showSession {
            let selected5: Bool = s.id == cur5
            dot(dot5cx, cTop, selected5)
            hits.append(Hit(id: "set5:\(s.id)", rect: CGRect(x: dot5cx - 13, y: H - cTop - 13, width: 26, height: 26)))
        }
        dot(dot7cx, cTop, s.id == cur7)
        hits.append(Hit(id: "set7:\(s.id)", rect: CGRect(x: dot7cx - 13, y: H - cTop - 13, width: 26, height: 26)))
        if i < RESET_SOUNDS.count - 1 { hdiv(cardX + 38, cardX + cardW, rt + sRowH) }
    }

    // section 4 — limit-reached sound (any 5h/weekly/per-model limit hit)
    let capC = layout.reachedCaption
    text(attr(tr("ПРИ ДОСТИЖЕНИИ ЛЮБОГО ЛИМИТА", "WHEN ANY LIMIT IS REACHED"), 9.5, .semibold, textLo), x: pad + 2, topY: capC)
    let c3top = layout.reachedTop, toggleH: CGFloat = SET_ROW_H, c3H = layout.reachedHeight
    roundFill(rectTL(cardX, c3top, cardW, c3H), 12, gray(1, 0.04)); roundStroke(rectTL(cardX, c3top, cardW, c3H), 12, gray(1, 0.06), 1)
    drawSF(ctx, "exclamationmark.triangle", in: rectTL(cardX + 15, c3top + (toggleH - 16) / 2, 16, 16), textMid)
    text(attr(tr("Звук при достижении лимита", "Sound when a limit is reached"), 13, .regular, textHi), x: cardX + 42, topY: c3top + (toggleH - 13) / 2 - 1)
    do {
        let tw: CGFloat = 34, th: CGFloat = 16
        drawToggle(rectTL(cardX + cardW - 14 - tw, c3top + (toggleH - th) / 2, tw, th), d.bool(forKey: "reachedOn"))
        hits.append(Hit(id: "toggle:reachedOn", rect: rectTL(cardX, c3top, cardW, toggleH)))
    }
    hdiv(cardX + 14, cardX + cardW, c3top + toggleH)
    let curR = reachedId(), rDotcx = dot7cx, rPlaycx = singlePlayCX
    for (i, s) in REACHED_SOUNDS.enumerated() {
        let rt = c3top + toggleH + CGFloat(i) * sRowH, cTop = rt + sRowH / 2
        drawSF(ctx, "music.note", in: rectTL(cardX + 15, rt + (sRowH - 14) / 2, 12, 14), textMid)
        text(attr(s.name, 13, .regular, textHi), x: cardX + 38, topY: rt + (sRowH - 13) / 2 - 1)
        drawSF(ctx, "play.fill", in: CGRect(x: rPlaycx - 6, y: H - cTop - 6, width: 12, height: 12), textLo)
        hits.append(Hit(id: "preview:\(s.id)", rect: rectTL(cardX, rt, rPlaycx + 8 - cardX, sRowH)))
        dot(rDotcx, cTop, s.id == curR)
        hits.append(Hit(id: "setR:\(s.id)", rect: CGRect(x: rDotcx - 13, y: H - cTop - 13, width: 26, height: 26)))
        if i < REACHED_SOUNDS.count - 1 { hdiv(cardX + 38, cardX + cardW, rt + sRowH) }
    }

        return hits
    }

    let settings = accountSettingsLayout(frame: accountFrame)
    let SET_TRAY_CAP = settings.trayCap, SET_TRAY_TOP = settings.trayTop, SET_TRAY_H = settings.trayHeight
    let SET_SUB_CAP = settings.subCap, SET_SUB_TOP = settings.subTop, SET_SUB_H = settings.subHeight
    let SET_SYNC_CAP = settings.syncCap, SET_SYNC_TOP = settings.syncTop

    // section 0 — general: interface language + launch at login
    text(attr(tr("ОБЩИЕ", "GENERAL"), 9.5, .semibold, textLo), x: pad + 2, topY: 50)
    let genTop: CGFloat = SET_GEN_TOP, genRowH: CGFloat = SET_ROW_H, genH = SET_GEN_H
    roundFill(rectTL(cardX, genTop, cardW, genH), 12, gray(1, 0.04)); roundStroke(rectTL(cardX, genTop, cardW, genH), 12, gray(1, 0.06), 1)
    // language row — globe + label + a compact EN | RU segmented control
    drawSF(ctx, "globe", in: rectTL(cardX + 15, genTop + (genRowH - 16) / 2, 16, 16), textMid)
    text(attr(tr("Язык", "Language"), 13, .regular, textHi), x: cardX + 42, topY: genTop + (genRowH - 13) / 2 - 1)
    do {
        let cur = appLang()
        let ctrlW: CGFloat = 66, segH: CGFloat = 24
        let trackX = cardX + cardW - 14 - ctrlW, trackTop = genTop + (genRowH - segH) / 2
        roundFill(rectTL(trackX, trackTop, ctrlW, segH), 7, gray(1, 0.08))
        let segW = (ctrlW - 9) / 2
        for (i, o) in [("en", "EN"), ("ru", "RU")].enumerated() {
            let sRect = rectTL(trackX + 3 + CGFloat(i) * (segW + 3), trackTop + 3, segW, segH - 6)
            let active = cur == o.0
            if active { roundFill(sRect, 5, gray(1, 0.18)) }
            text(attr(o.1, 11, active ? .semibold : .medium, active ? textHi : textMid), x: sRect.midX, topY: genTop + (genRowH - 11) / 2 - 0.5, align: 1)
            hits.append(Hit(id: "lang:\(o.0)", rect: sRect))
        }
    }
    hdiv(cardX + 42, cardX + cardW, genTop + genRowH)
    // panel-view row — the Simple | Advanced switch
    do {
        let rowTop = genTop + genRowH
        drawSF(ctx, "chart.bar.xaxis", in: rectTL(cardX + 15, rowTop + (genRowH - 16) / 2, 16, 16), textMid)
        text(attr(tr("Вид панели", "Panel view"), 13, .regular, textHi), x: cardX + 42, topY: rowTop + (genRowH - 13) / 2 - 1)
        let adv = advancedEnabled()
        let labels = [(false, tr("Простой", "Simple")), (true, tr("Расширенный", "Advanced"))]
        let f = ctFont(11, .medium)
        let widths = labels.map { ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr($0.1, f, cg(.white))))) + 16 }
        let segH: CGFloat = 24, ctrlW = widths.reduce(0, +) + 9
        let trackX = cardX + cardW - 14 - ctrlW, trackTop = rowTop + (genRowH - segH) / 2
        roundFill(rectTL(trackX, trackTop, ctrlW, segH), 7, gray(1, 0.08))
        var sx = trackX + 3
        for (i, o) in labels.enumerated() {
            let sRect = rectTL(sx, trackTop + 3, widths[i], segH - 6)
            let active = adv == o.0
            if active { roundFill(sRect, 5, gray(1, 0.18)) }
            text(attr(o.1, 11, active ? .semibold : .medium, active ? textHi : textMid), x: sRect.midX, topY: rowTop + (genRowH - 11) / 2 - 0.5, align: 1)
            hits.append(Hit(id: "view:\(o.0 ? "advanced" : "simple")", rect: sRect))
            sx += widths[i] + 3
        }
    }
    hdiv(cardX + 42, cardX + cardW, genTop + genRowH * 2)
    // launch-at-login row — sparkles + label + toggle
    drawSF(ctx, "sparkles", in: rectTL(cardX + 15, genTop + genRowH * 2 + (genRowH - 16) / 2, 16, 16), textMid)
    text(attr(tr("Запускать при входе", "Launch at login"), 13, .regular, textHi), x: cardX + 42, topY: genTop + genRowH * 2 + (genRowH - 13) / 2 - 1)
    do {
        let tw: CGFloat = 34, th: CGFloat = 16
        drawToggle(rectTL(cardX + cardW - 14 - tw, genTop + genRowH * 2 + (genRowH - th) / 2, tw, th), loginEnabled())
        hits.append(Hit(id: "togglelogin", rect: rectTL(cardX, genTop + genRowH * 2, cardW, genRowH)))
    }

    // Subscription selection is available in both panel modes.
    text(attr(settings.model.pollingTitle, 9.5, .semibold, textLo), x: pad + 2, topY: SET_PRODUCTS_CAP)
    roundFill(rectTL(cardX, SET_PRODUCTS_TOP, cardW, SET_PRODUCTS_H), 12, gray(1, 0.04))
    roundStroke(rectTL(cardX, SET_PRODUCTS_TOP, cardW, SET_PRODUCTS_H), 12, gray(1, 0.06), 1)
    for (i, item) in [("claude", "Claude Code"), ("codex", "Codex")].enumerated() {
        let x = cardX + CGFloat(i) * cardW / 2
        text(attr(item.1, 12, .regular, textHi), x: x + 14, topY: SET_PRODUCTS_TOP + 11)
        drawToggle(rectTL(x + cardW / 2 - 46, SET_PRODUCTS_TOP + 10, 34, 16), productEnabled(item.0))
        let tooltip = tr("Выключено: не читаем вход и журналы ", "Off: this computer does not read sign-in or logs for ") + item.1
            + tr(" на этом компьютере и не запрашиваем лимиты. Аккаунты с других компьютеров видны (блок «Аккаунты»).", " or request its limits. Accounts from other computers remain visible in Accounts.")
        hits.append(Hit(id: "monitor:" + item.0, rect: rectTL(x, SET_PRODUCTS_TOP, cardW / 2, SET_PRODUCTS_H), tooltip: tooltip))
    }

    if settings.model.showsV10 {
        let top = SET_PRODUCTS_TOP + SET_PRODUCTS_H
        let linkWidth = ceil(lineWidth(CTLineCreateWithAttributedString(attr(settings.model.v10Text, 10.5, .medium, ADV_LINK))))
        let linkSize = min(10.5, 10.5 * (cardW - 8) / max(1, linkWidth))
        let label = attr(settings.model.v10Text, linkSize, .medium, ADV_LINK)
        text(label, x: cardX + 4, topY: top + 4)
        hits.append(Hit(id: "accounts:github", rect: rectTL(cardX, top, cardW, 20), tooltip: settings.model.v10Text))
    }
    if settings.model.showsAccounts {
        text(attr(tr("АККАУНТЫ", "ACCOUNTS"), 9.5, .semibold, textLo), x: pad + 2, topY: settings.accountsCap)
        if settings.accountsHeight > 0 {
            roundFill(rectTL(cardX, settings.accountsTop, cardW, settings.accountsHeight), 12, gray(1, 0.04))
            roundStroke(rectTL(cardX, settings.accountsTop, cardW, settings.accountsHeight), 12, gray(1, 0.06), 1)
        }
        for (i, row) in settings.model.accounts.enumerated() {
            let top = settings.accountsTop + CGFloat(i) * SET_ROW_H
            let view = settings.views[i]
            if let icon = loadCGImage(assetPath(view.product + "_128.png")) { ctx.draw(icon, in: rectTL(cardX + 15, top + 10, 16, 16)) }
            text(fitAttr(row.title, maxW: 180) { attr($0, 12.5, .medium, row.visible ? textHi : textMid) }, x: cardX + 42, topY: top + 3)
            text(fitAttr(row.subtitle, maxW: 226) { attr($0, 10, .regular, textLo) }, x: cardX + 42, topY: top + 21)
            if row.editable {
                let edit = rectTL(cardX + cardW - 76, top + 1, 24, 24)
                drawSF(ctx, "pencil", in: edit.insetBy(dx: 6, dy: 6), textMid)
                hits.append(Hit(id: "edit:" + remoteAccountID(view), rect: edit, tooltip: row.title))
            }
            let toggle = rectTL(cardX + cardW - 48, top + 10, 34, 16)
            drawToggle(toggle, row.visible)
            hits.append(Hit(id: "accountvisible:" + remoteAccountID(view), rect: toggle.insetBy(dx: -4, dy: -8), tooltip: row.title))
            if i + 1 < settings.model.accounts.count { hdiv(cardX + 42, cardX + cardW, top + SET_ROW_H) }
        }
    }

    // section 1 — which percentages go into the menu-bar strip
    text(attr(tr("В СТРОКЕ МЕНЮ", "IN THE MENU BAR"), 9.5, .semibold, textLo), x: pad + 2, topY: SET_TRAY_CAP)
    roundFill(rectTL(cardX, SET_TRAY_TOP, cardW, SET_TRAY_H), 12, gray(1, 0.04))
    roundStroke(rectTL(cardX, SET_TRAY_TOP, cardW, SET_TRAY_H), 12, gray(1, 0.06), 1)
    do {
        let cur = Array(trayMetrics().prefix(2))
        // Both sides on one row, split by the same slash the strip itself draws, so the
        // control reads like its own result: «Fable / нед» → "100/86%" in the menu bar.
        func segGroup(_ x: CGFloat, _ w: CGFloat, _ slot: Int, _ options: [TrayMetric?]) {
            let segH: CGFloat = 24, trackTop = SET_TRAY_TOP + (44 - segH) / 2
            roundFill(rectTL(x, trackTop, w, segH), 7, gray(1, 0.08))
            let n = CGFloat(options.count), segW = (w - 6 - (n - 1) * 2) / n
            let picked: TrayMetric? = slot < cur.count ? cur[slot] : nil
            for (i, o) in options.enumerated() {
                let r = rectTL(x + 3 + CGFloat(i) * (segW + 2), trackTop + 3, segW, segH - 6)
                let active = picked == o
                if active { roundFill(r, 5, gray(1, 0.18)) }
                text(attr(trayMetricShort(o), 11, active ? .semibold : .medium, active ? textHi : textMid),
                     x: r.midX, topY: trackTop + 6.5, align: 1)
                hits.append(Hit(id: "trayslot:\(slot):\(o?.rawValue ?? "none")", rect: r))
            }
        }
        let lw: CGFloat = 124, rw: CGFloat = 152      // left side has 3 options, right also "—"
        segGroup(cardX + 14, lw, 0, [.session, .weekly, .model])
        text(attr("/", 13, .regular, textMid), x: cardX + 14 + lw + 10, topY: SET_TRAY_TOP + (44 - 13) / 2 - 1)
        segGroup(cardX + 14 + lw + 20, rw, 1, [nil, .session, .weekly, .model])
    }

    for (i, product) in settings.model.menuProducts.enumerated() {
        let top = SET_TRAY_TOP + 44 + CGFloat(i) * SET_ROW_H
        hdiv(cardX + 14, cardX + cardW, top)
        text(attr(product == "claude" ? "Claude" : "Codex", 12.5, .regular, textHi), x: cardX + 14, topY: top + 10)
        let visible = settings.views.filter { !remoteAccountIsHidden($0, hidden: hiddenAccounts()) }
        let chosen = menuAccount(product, views: visible, selected: menuAccountSelection())
        let title = chosen?.caption ?? tr("По умолчанию", "Default")
        let capsule = rectTL(cardX + cardW - 214, top + 6, 200, 24)
        roundFill(capsule, 7, gray(1, 0.08))
        text(fitAttr(title, maxW: 170) { attr($0, 11, .medium, textHi) }, x: capsule.minX + 9, topY: top + 12)
        drawSF(ctx, "chevron.down", in: CGRect(x: capsule.maxX - 17, y: capsule.midY - 4, width: 8, height: 8), textMid)
        hits.append(Hit(id: "menuaccount:" + product, rect: capsule, tooltip: title))
    }

    // section 1b — subscription prices (feed the Advanced view's money figures)
    if advancedEnabled(), SET_SUB_H > 0 {
        text(attr(tr("ПОДПИСКИ · ДЛЯ ОЦЕНКИ В ДЕНЬГАХ", "SUBSCRIPTIONS · FOR THE MONEY ESTIMATE"), 9.5, .semibold, textLo), x: pad + 2, topY: SET_SUB_CAP)
        roundFill(rectTL(cardX, SET_SUB_TOP, cardW, SET_SUB_H), 12, gray(1, 0.04))
        roundStroke(rectTL(cardX, SET_SUB_TOP, cardW, SET_SUB_H), 12, gray(1, 0.06), 1)
        let money = historyMoneyRows(settings.subscriptions)
        func subRow(_ i: Int, _ subscription: HistorySubscription, _ choices: [Double]) {
            let rowTop = SET_SUB_TOP + CGFloat(i) * SET_ROW_H
            let label = subscription.title, row = money[i]
            let available = !row.monthly.isEmpty
            let cur = resolvedHistorySubscriptionPrice(subscription, in: settings.subscriptions)
            text(fitAttr(label, maxW: 113) { attr($0, 11, .regular, textHi) }, x: cardX + 14, topY: rowTop + (SET_ROW_H - 13) / 2 - 1)
            let f = ctFont(11, .medium)
            let widths = choices.map { ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr("$\(Int($0))", f, cg(.white))))) + 14 }
            var x = cardX + cardW - 14 - widths.reduce(0, +) - CGFloat(choices.count - 1) * 4
            let pillH: CGFloat = 22, top = rowTop + (SET_ROW_H - pillH) / 2
            for (j, c) in choices.enumerated() {
                let r = rectTL(x, top, widths[j], pillH)
                let on = available && abs(cur.usd - c) < 0.5
                roundFill(r, 6, on ? (cur.estimated ? gray(1, 0.12) : gray(1, 0.18)) : gray(1, 0.06))
                if on, cur.estimated { roundStroke(r, 6, gray(1, 0.25), 1) }
                text(attr("$\(Int(c))", 11, on ? .semibold : .medium, on ? textHi : textMid), x: r.midX, topY: top + 5, align: 1)
                hits.append(Hit(id: "productsub:\(subscription.product):\(Int(c))", rect: r,
                    tooltip: label + (row.monthly.isEmpty ? "" : " · " + row.monthly) + subscriptionMigrationNote(subscription)))
                x += widths[j] + 4
            }
        }
        let priced = settings.subscriptions
        for (i, subscription) in priced.enumerated() {
            subRow(i, subscription, subscriptionPriceChoices(subscription.product))
            if i + 1 < priced.count { hdiv(cardX + 14, cardX + cardW, SET_SUB_TOP + CGFloat(i + 1) * SET_ROW_H) }
        }
    }

        // section 1c — cross-machine sync through GitHub
        if syncBlockShown() {
        let sy = syncUIState(), syTop = SET_SYNC_TOP, syH = remoteSyncCardHeight()
        text(attr(tr("ДРУГИЕ КОМПЬЮТЕРЫ · ЧЕРЕЗ GITHUB", "OTHER COMPUTERS · VIA GITHUB"), 9.5, .semibold, textLo), x: pad + 2, topY: SET_SYNC_CAP)
        roundFill(rectTL(cardX, syTop, cardW, syH), 12, gray(1, 0.04))
        roundStroke(rectTL(cardX, syTop, cardW, syH), 12, gray(1, 0.06), 1)
        func button(_ label: String, right: CGFloat, rowTop: CGFloat, id: String, primary: Bool, tint: NSColor? = nil) -> CGFloat {
            let a = attr(label, 11, .semibold, tint ?? (primary ? NSColor(srgbRed: 0.1, green: 0.07, blue: 0.03, alpha: 1) : textHi))
            let w = ceil(lineWidth(CTLineCreateWithAttributedString(a))) + 20, h: CGFloat = 22
            let r = rectTL(right - w, rowTop + (SET_ROW_H - h) / 2, w, h)
            roundFill(r, 6, primary ? orange : gray(1, 0.12))
            text(a, x: r.midX, topY: rowTop + (SET_ROW_H - h) / 2 + 5, align: 1)
            hits.append(Hit(id: id, rect: r)); return w
        }
        func link(_ label: String, right: CGFloat, topY: CGFloat, id: String) {
            let a = attr(label, 11, .medium, ADV_LINK)
            let w = ceil(lineWidth(CTLineCreateWithAttributedString(a)))
            text(a, x: right - w, topY: topY)
            hits.append(Hit(id: id, rect: rectTL(right - w - 4, topY - 4, w + 8, 20)))
        }
        func note(_ s: String, _ top: CGFloat, height: CGFloat = SET_SYNC_NOTE_H - 6) {
            let a = attr(s, 10.5, .regular, textMid)
            let fs = CTFramesetterCreateWithAttributedString(a)
            let r = rectTL(cardX + 14, top, cardW - 28, height)
            let fr = CTFramesetterCreateFrame(fs, CFRange(location: 0, length: 0), CGPath(rect: r, transform: nil), nil)
            ctx.textMatrix = .identity; CTFrameDraw(fr, ctx)
        }
        func errorNote(_ top: CGFloat) {
            let model = remoteSyncErrorPresentation(sy, width: cardW - 28)
            for (index, value) in model.lines.enumerated() {
                text(attr(value, 10.5, .regular, ADV_WARN), x: cardX + 14, topY: top + CGFloat(index) * 14)
            }
            if !model.text.isEmpty {
                hits.append(Hit(id: "syncerror:github", rect: rectTL(cardX + 14, top, cardW - 28, CGFloat(model.height)),
                    tooltip: model.accessibilityValue))
            }
        }
        let rowMid = syTop + (SET_ROW_H - 13) / 2 - 1
        switch sy.phase {
        case .off, .revoked:
            let revoked = sy.phase == .revoked
            drawSF(ctx, revoked ? "exclamationmark.triangle.fill" : "arrow.triangle.2.circlepath", in: rectTL(cardX + 15, syTop + (SET_ROW_H - 16) / 2, 16, 16), revoked ? ADV_WARN : textMid)
            let title = revoked ? tr("Нужно проверить вход в GitHub", "GitHub sign-in needs attention") : tr("Сводить расход", "Combine usage")
            text(attr(title, 13, .regular, textHi), x: cardX + 42, topY: rowMid)
            let controlsTop = syTop + SET_ROW_H
            let loginW = button(revoked ? tr("Войти заново", "Sign in again") : tr("Войти через GitHub", "Sign in with GitHub"),
                right: cardX + cardW - 12, rowTop: controlsTop, id: "sync:login", primary: true)
            if sy.canSignOut {
                link(tr("Выйти", "Sign out"), right: cardX + cardW - 12 - loginW - 14,
                     topY: controlsTop + (SET_ROW_H - 13) / 2, id: "sync:logout")
            }
            let noteTop = controlsTop + SET_ROW_H
            let noteH = measuredTextHeight(disconnectedSyncNote(sy), width: cardW - 28, size: 10.5) + 8
            note(disconnectedSyncNote(sy), noteTop, height: noteH)
            if revoked && sy.settingsErrorText != nil { errorNote(noteTop + noteH) }
            if sy.canSignOut {
                note(syncSignOutHint(), syTop + syH - (sy.canRetryKeychain ? SET_ROW_H : 0) - SET_SYNC_SIGNOUT_HINT_H,
                     height: SET_SYNC_SIGNOUT_HINT_H)
            }

        case .awaitingCode:
            text(attr(tr("Введите код на github.com/login/device", "Enter the code at github.com/login/device"), 12, .regular, textHi), x: cardX + 14, topY: rowMid + 1)
            let codeTop = syTop + SET_ROW_H - 2
            text(ctAttr(sy.userCode ?? "····-····", (NSFont.monospacedSystemFont(ofSize: 22, weight: .semibold) as CTFont), cg(textHi)), x: cardX + 14, topY: codeTop + 8)
            var right = cardX + cardW - 12
            right -= button(tr("Открыть", "Open"), right: right, rowTop: codeTop + 4, id: "sync:open", primary: true) + 6
            // Copy flips to a teal «Скопировано» for a moment (copyToClipboard clears it) — both buttons
            // put the code on the clipboard, so either one lights it up.
            let justCopied = copied != nil && copied == sy.userCode
            _ = button(justCopied ? tr("Скопировано", "Copied!") : tr("Скопировать", "Copy"), right: right, rowTop: codeTop + 4, id: "sync:copy", primary: false,
                       tint: justCopied ? ADV_MODEL[0] : nil)
            hdiv(cardX + 14, cardX + cardW - 14, codeTop + 44)
            text(attr(tr("Ждём подтверждения в браузере…", "Waiting for approval in the browser…"), 10.5, .regular, textMid), x: cardX + 14, topY: codeTop + 51)
            link(tr("Отмена", "Cancel"), right: cardX + cardW - 14, topY: codeTop + 51, id: "sync:cancel")
        case .on:
            let authHealthy = sy.authState == nil || sy.authState == "healthy"
            drawSF(ctx, authHealthy ? "checkmark.circle.fill" : "arrow.clockwise.circle", in: rectTL(cardX + 15, syTop + (SET_ROW_H - 16) / 2, 16, 16), authHealthy ? NSColor(srgbRed: 0.2, green: 0.85, blue: 0.7, alpha: 1) : ADV_WARN)
            let who = NSMutableAttributedString(attributedString: attr("GitHub · ", 13, .regular, textMid))
            who.append(attr(sy.login ?? "—", 13, .semibold, textHi))
            text(who, x: cardX + 42, topY: rowMid)
            link(tr("Выйти", "Sign out"), right: cardX + cardW - 14, topY: rowMid + 1, id: "sync:logout")
            for (i, m) in sy.machines.enumerated() {
                let rt = syTop + SET_ROW_H + CGFloat(i) * SET_SYNC_MROW_H
                hdiv(cardX + 42, cardX + cardW, rt)
                let isMac = m.os.lowercased().hasPrefix("mac")
                drawSF(ctx, isMac ? "laptopcomputer" : "desktopcomputer", in: rectTL(cardX + 14, rt + (SET_SYNC_MROW_H - 16) / 2, 19, 16), textMid)
                let stale = m.updated.map { remoteRenderNow().timeIntervalSince($0) > 86400 } ?? false
                let when = m.isSelf ? tr("этот компьютер", "this computer")
                    : m.updated.map { tr("данные от ", "data from ") + fmtMoment($0).lowercased() } ?? tr("ещё не присылал", "no data yet")
                let whenA = attr(when, 10.5, .regular, stale ? ADV_WARN : textMid)
                text(whenA, x: cardX + cardW - 14, topY: rt + (SET_SYNC_MROW_H - 10.5) / 2 - 1, align: 2)
                // Name (+ OS when it fits) must stop short of the right-hand status.
                let room = cardW - 14 - 42 - ceil(lineWidth(CTLineCreateWithAttributedString(whenA))) - 12
                func wd(_ a: NSAttributedString) -> CGFloat { ceil(lineWidth(CTLineCreateWithAttributedString(a))) }
                var name = m.name
                var nm = NSMutableAttributedString(attributedString: attr(name, 12, .medium, textHi))
                let withOS = NSMutableAttributedString(attributedString: nm); withOS.append(attr("  " + m.os, 10.5, .regular, textLo))
                if wd(withOS) <= room { nm = withOS }
                else {
                    while wd(nm) > room, name.count > 3 {
                        name.removeLast(); nm = NSMutableAttributedString(attributedString: attr(name.trimmingCharacters(in: .whitespaces) + "…", 12, .medium, textHi))
                    }
                }
                text(nm, x: cardX + 42, topY: rt + (SET_SYNC_MROW_H - 12) / 2 - 1)
            }
            // When sync last actually worked, and why it didn't since (docs/sync-protocol.md → Errors).
            let st = syTop + SET_ROW_H + CGFloat(max(1, sy.machines.count)) * SET_SYNC_MROW_H
            hdiv(cardX + 14, cardX + cardW - 14, st)
            let upl = sy.lastUploadAt.map { fmtMoment($0) } ?? "—", rd = sy.lastSync.map { fmtMoment($0) } ?? "—"
            text(fitAttr(tr("Последняя отправка: \(upl) · чтение: \(rd)", "Last upload: \(upl) · read: \(rd)"), maxW: cardW - 28) { attr($0, 10.5, .regular, textMid) },
                 x: cardX + 14, topY: st + (SET_SYNC_STATUS_H - 10.5) / 2)
            if sy.settingsErrorText != nil { errorNote(st + SET_SYNC_STATUS_H - 4 + (SET_SYNC_STATUS_H - 10.5) / 2 - 2) }
            note(syncSignOutHint(), syTop + syH - (sy.canRetryKeychain ? SET_ROW_H : 0) - SET_SYNC_SIGNOUT_HINT_H, height: SET_SYNC_SIGNOUT_HINT_H)
        }
        if sy.canRetryKeychain {
            _ = button(tr("Повторить доступ к Связке ключей", "Retry Keychain access"),
                right: cardX + cardW - 12, rowTop: syTop + syH - SET_ROW_H,
                id: "sync:keychain-retry", primary: false)
        }
        }

    // sounds group — one summary row; the three cards below only when unfolded
    do {
        let top = settings.soundsTop
        roundFill(rectTL(cardX, top, cardW, SET_ROW_H), 12, gray(1, 0.04)); roundStroke(rectTL(cardX, top, cardW, SET_ROW_H), 12, gray(1, 0.06), 1)
        drawSF(ctx, "speaker.wave.2", in: rectTL(cardX + 14, top + (SET_ROW_H - 16) / 2, 18, 16), textMid)
        text(attr(tr("Звуки", "Sounds"), 13, .regular, textHi), x: cardX + 42, topY: top + (SET_ROW_H - 13) / 2 - 1)
        drawSF(ctx, "chevron.right", in: rectTL(cardX + cardW - 14 - 7, top + (SET_ROW_H - 11) / 2, 7, 11), textMid, weight: .semibold)
        let summary = soundsSummary(frame: accountFrame)
        text(attr(summary, 11, .regular, textMid), x: cardX + cardW - 14 - 7 - 10, topY: top + (SET_ROW_H - 11) / 2 - 1, align: 2)
        hits.append(Hit(id: "sounds:open", rect: rectTL(cardX, top, cardW, SET_ROW_H)))
    }
    // section 5 — about / check for updates
    let capD = settings.aboutCap
    text(attr(tr("О ПРИЛОЖЕНИИ", "ABOUT"), 9.5, .semibold, textLo), x: pad + 2, topY: capD)
    let c4top = capD + 16, c4H: CGFloat = 44
    roundFill(rectTL(cardX, c4top, cardW, c4H), 12, gray(1, 0.04)); roundStroke(rectTL(cardX, c4top, cardW, c4H), 12, gray(1, 0.06), 1)
    drawSF(ctx, "info.circle", in: rectTL(cardX + 15, c4top + (44 - 16) / 2, 16, 16), textMid)
    text(attr(tr("Версия", "Version") + " \(about.version)", 13, .regular, textHi), x: cardX + 42, topY: c4top + (44 - 13) / 2 - 1)
    func pill(_ label: String, _ id: String, _ accent: Bool) {
        let f = ctFont(11.5, .medium)
        let lw = ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr(label, f, cg(.white)))))
        let w = lw + 24, h: CGFloat = 26
        let r = rectTL(cardX + cardW - 14 - w, c4top + (44 - h) / 2, w, h)
        roundFill(r, 8, accent ? orange : gray(1, 0.14))
        text(attr(label, 11.5, .medium, accent ? gray(0.10, 1) : textHi), x: r.midX, topY: c4top + 16, align: 1)
        hits.append(Hit(id: id, rect: r))
    }
    // a pill whose right edge sits at `rightX`; returns its width (for chaining two pills)
    func pillR(_ rightX: CGFloat, _ label: String, _ id: String, _ accent: Bool) -> CGFloat {
        let f = ctFont(11.5, .medium)
        let lw = ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr(label, f, cg(.white)))))
        let w = lw + 22, h: CGFloat = 26
        let r = rectTL(rightX - w, c4top + (44 - h) / 2, w, h)
        roundFill(r, 8, accent ? orange : gray(1, 0.14))
        text(attr(label, 11.5, .medium, accent ? gray(0.10, 1) : textHi), x: r.midX, topY: c4top + 16, align: 1)
        hits.append(Hit(id: id, rect: r))
        return w
    }
    switch about.phase {
    case .downloading:
        // progress bar where the action pill normally sits
        let bw: CGFloat = 150, bh: CGFloat = 7
        let track = rectTL(cardX + cardW - 14 - bw, c4top + (44 - bh) / 2, bw, bh)
        roundFill(track, bh / 2, gray(1, 0.16))
        let fw = max(bh, bw * CGFloat(max(0, min(1, about.progress))))
        roundFill(CGRect(x: track.minX, y: track.minY, width: fw, height: bh), bh / 2, orange)
    case .ready:
        pill(tr("Установить и перезапустить", "Install & Relaunch"), "install", true)
    case .idle:
        if about.checking {
            text(attr(tr("Проверка…", "Checking…"), 12, .regular, textMid), x: cardX + cardW - 16, topY: c4top + 15, align: 2)
        } else if about.availVersion != nil {
            let wDl = pillR(cardX + cardW - 14, tr("Скачать", "Download"), "update", true)
            _ = pillR(cardX + cardW - 14 - wDl - 8, tr("Что нового", "What's new"), "whatsnew", false)
        } else {
            pill(tr("Проверить обновление", "Check for updates"), "checkupdate", false)
        }
    }
    // status line below the card (only when there is something to say)
    let lineY = c4top + c4H + 7
    if about.phase == .ready {
        text(attr(tr("Готово — нажмите «Установить и перезапустить»", "Ready — tap «Install & Relaunch»"), 11.5, .regular, orange), x: cardX + 4, topY: lineY)
    } else if about.phase == .downloading {
        text(attr(tr("Загрузка…", "Downloading…") + " \(Int(about.progress * 100))%", 11.5, .regular, textMid), x: cardX + 4, topY: lineY)
    } else if let av = about.availVersion {
        text(attr(tr("Доступна версия \(av) — нажмите «Скачать»", "Version \(av) available — tap «Download»"), 11.5, .regular, orange), x: cardX + 4, topY: lineY)
    } else if about.msg != .none {
        let m: String
        switch about.msg {
        case .upToDate:       m = tr("Установлена последняя версия (\(about.version))", "You're on the latest version (\(about.version))")
        case .checkFailed:    m = tr("Не удалось проверить обновление", "Couldn't check for updates")
        case .downloadFailed: m = tr("Ошибка загрузки", "Download failed")
        case .none:           m = ""
        }
        text(attr(m, 11.5, .regular, textLo), x: cardX + 4, topY: lineY)
    }

    return hits
}

// MARK: - "What's new" screen (accumulated release notes + update action)

func drawWhatsNew(_ ctx: CGContext, size: CGSize, notes: [ReleaseNote], loading: Bool,
                  error: String, scroll: CGFloat, contentH: CGFloat, viewportH: CGFloat,
                  about: AboutState) -> [Hit] {
    let W = size.width, H = size.height
    var hits: [Hit] = []
    let cs = CGColorSpaceCreateDeviceRGB()
    let textHi = gray(1, 0.95), textMid = gray(1, 0.5), textLo = gray(1, 0.34)
    let orange = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.18, alpha: 1)

    func rectTL(_ x: CGFloat, _ topY: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: x, y: H - topY - h, width: w, height: h)
    }
    func attr(_ s: String, _ sz: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        ctAttr(s, ctFont(sz, weight), cg(color))
    }
    func text(_ s: NSAttributedString, x: CGFloat, topY: CGFloat, align: Int = 0) {
        let line = CTLineCreateWithAttributedString(s)
        var asc: CGFloat = 0, desc: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
        var dx = x
        if align == 1 { dx = x - w / 2 } else if align == 2 { dx = x - w }
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: dx, y: H - topY - asc)
        CTLineDraw(line, ctx)
    }
    func roundFill(_ r: CGRect, _ rad: CGFloat, _ color: NSColor) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil))
        ctx.setFillColor(cg(color)); ctx.fillPath()
    }
    func hdiv(_ x0: CGFloat, _ x1: CGFloat, _ topY: CGFloat) {
        ctx.setStrokeColor(cg(gray(1, 0.06))); ctx.setLineWidth(1)
        ctx.beginPath(); ctx.move(to: CGPoint(x: x0, y: H - topY)); ctx.addLine(to: CGPoint(x: x1, y: H - topY)); ctx.strokePath()
    }

    // background — identical to the panel/settings
    let bgPath = CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: W - 1, height: H - 1), cornerWidth: 18, cornerHeight: 18, transform: nil)
    ctx.saveGState(); ctx.addPath(bgPath); ctx.clip()
    if let g = CGGradient(colorsSpace: cs, colors: [cg(gray(0.16, 1)), cg(gray(0.075, 1))] as CFArray, locations: [0, 1]) {
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: H), end: CGPoint(x: 0, y: 0), options: [])
    }
    if let glow = CGGradient(colorsSpace: cs, colors: [cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0.10)), cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0))] as CFArray, locations: [0, 1]) {
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 54, y: H - 26), startRadius: 0, endCenter: CGPoint(x: 54, y: H - 26), endRadius: 170, options: [])
    }
    ctx.restoreGState()
    ctx.addPath(bgPath); ctx.setStrokeColor(cg(gray(1, 0.08))); ctx.setLineWidth(1); ctx.strokePath()

    let pad: CGFloat = 16
    // header: back + title (+ count)
    let backRect = rectTL(pad - 4, pad - 4, 28, 28)
    drawSF(ctx, "chevron.left", in: backRect.insetBy(dx: 7, dy: 6), textMid, weight: .semibold)
    hits.append(Hit(id: "backsettings", rect: backRect))
    text(attr(tr("Что нового", "What's new"), 16, .semibold, textHi), x: pad + 24, topY: pad)
    if !notes.isEmpty {
        let n = notes.count
        let sub = appLang() == "en"
            ? (n == 1 ? "1 version" : "\(n) versions")
            : (n == 1 ? "1 версия" : (n < 5 ? "\(n) версии" : "\(n) версий"))
        text(attr(sub, 11, .regular, textLo), x: W - pad, topY: pad + 3, align: 2)
    }

    // scrollable notes viewport
    let vp = CGRect(x: WN_PAD, y: WN_FOOTER, width: W - WN_PAD * 2 - 8, height: max(0, H - WN_HEADER - WN_FOOTER))
    if loading {
        text(attr(tr("Загрузка заметок…", "Loading notes…"), 12.5, .regular, textMid), x: W / 2, topY: WN_HEADER + 22, align: 1)
    } else if notes.isEmpty {
        _ = error   // (kept for signature symmetry; the message is localized live below)
        text(attr(tr("Пока нет заметок о новых версиях", "No notes for newer versions yet"), 12.5, .regular, textMid), x: W / 2, topY: WN_HEADER + 22, align: 1)
    } else {
        let maxScroll = max(0, contentH - vp.height)
        let sc = max(0, min(scroll, maxScroll))             // defensive clamp
        let a = notesAttributedString(notes)
        ctx.saveGState(); ctx.clip(to: vp)
        let fs = CTFramesetterCreateWithAttributedString(a)
        let pathRect = CGRect(x: vp.minX, y: (vp.maxY + sc) - contentH, width: WN_CONTENT_W, height: contentH)
        let frame = CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), CGPath(rect: pathRect, transform: nil), nil)
        ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
        if maxScroll > 0 {                                  // scrollbar thumb
            let thumbH = max(28, vp.height * vp.height / contentH)
            let frac = sc / maxScroll
            let thumbTop = vp.maxY - frac * (vp.height - thumbH)
            roundFill(CGRect(x: W - WN_PAD + 2, y: thumbTop - thumbH, width: 3, height: thumbH), 1.5, gray(1, 0.20))
        }
    }

    // footer: divider + phase-based action
    hdiv(WN_PAD, W - WN_PAD, H - WN_FOOTER + 8)
    let pillH: CGFloat = 28
    let pillTopY = (H - WN_FOOTER + 8) + (WN_FOOTER - 8 - pillH) / 2
    func footPill(_ rightX: CGFloat, _ label: String, _ id: String, _ accent: Bool) {
        let f = ctFont(12, .medium)
        let lw = ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr(label, f, cg(.white)))))
        let w = lw + 26
        let r = rectTL(rightX - w, pillTopY, w, pillH)
        roundFill(r, 8, accent ? orange : gray(1, 0.14))
        text(attr(label, 12, .medium, accent ? gray(0.10, 1) : textHi), x: r.midX, topY: pillTopY + 7, align: 1)
        hits.append(Hit(id: id, rect: r))
    }
    switch about.phase {
    case .downloading:
        let bw: CGFloat = 180, bh: CGFloat = 8
        let track = rectTL(W - WN_PAD - bw, pillTopY + (pillH - bh) / 2, bw, bh)
        roundFill(track, bh / 2, gray(1, 0.16))
        let fw = max(bh, bw * CGFloat(min(1, max(0, about.progress))))
        roundFill(CGRect(x: track.minX, y: track.minY, width: fw, height: bh), bh / 2, orange)
        text(attr(tr("Загрузка…", "Downloading…") + " \(Int(about.progress * 100))%", 11.5, .regular, textMid), x: WN_PAD, topY: pillTopY + 8)
    case .ready:
        footPill(W - WN_PAD, tr("Установить и перезапустить", "Install & Relaunch"), "install", true)
        text(attr(tr("Готово", "Ready"), 11.5, .regular, orange), x: WN_PAD, topY: pillTopY + 8)
    case .idle:
        footPill(W - WN_PAD, about.availVersion.map { tr("Обновить до", "Update to") + " \($0)" } ?? tr("Скачать", "Download"), "update", true)
    }

    return hits
}

// MARK: - "Connect Claude Code" walkthrough

let CFIX_PAD: CGFloat = 18
let CFIX_HEADER: CGFloat = 50          // back + title band
let CFIX_FOOTER: CGFloat = 54          // divider + refresh row
let CFIX_BOX_PADX: CGFloat = 11
let CFIX_BOX_PADTOP: CGFloat = 9
let CFIX_BOX_PADBOT: CGFloat = 9
let CFIX_BOX_GAP: CGFloat = 7           // mono command → copy label
let CFIX_LABEL_H: CGFloat = 15          // copy-label row

/// Every wrapped block height + the panel total, computed once and shared by the height
/// pass (`claudeFixHeight`) and the draw pass (`drawClaudeFix`) so they can never drift.
struct CFixMetrics { let introH, s1H, box1H, s2H, box2H, s3H, noteH, s4H, total: CGFloat }
func claudeFixMetrics(_ c: ClaudeFixCopy) -> CFixMetrics {
    let contentW = PANEL_W - CFIX_PAD * 2
    let monoW = contentW - CFIX_BOX_PADX * 2
    let white = cg(gray(1, 0.9))
    func wtitle(_ s: String) -> CGFloat { wrappedHeight(ctAttr(s, ctFont(12, .medium), white), width: contentW) }
    func wbody(_ s: String, _ sz: CGFloat) -> CGFloat { wrappedHeight(ctAttr(s, ctFont(sz, .regular), white), width: contentW) }
    func box(_ cmd: String) -> CGFloat {
        CFIX_BOX_PADTOP + wrappedHeight(ctAttr(cmd, ctMono(11, .regular), white), width: monoW)
            + CFIX_BOX_GAP + CFIX_LABEL_H + CFIX_BOX_PADBOT
    }
    let introH = wbody(c.intro, 11.5)
    let s1H = wtitle(c.s1), box1H = box(c.cmd1)
    let s2H = wtitle(c.s2), box2H = box(c.cmd2)
    let s3H = wtitle(c.s3)
    let noteH = wbody(c.note, 11)
    let s4H = wtitle(c.s4)
    var y = CFIX_HEADER + 6
    y += introH + 14
    y += s1H + 8 + box1H + 16
    y += s2H + 8 + box2H + 16
    y += s3H + 14
    y += noteH + 12
    y += s4H + 10
    return CFixMetrics(introH: introH, s1H: s1H, box1H: box1H, s2H: s2H, box2H: box2H,
                       s3H: s3H, noteH: noteH, s4H: s4H, total: y + (c.showsRefresh ? CFIX_FOOTER : 0))
}
func claudeFixHeight(_ copy: ClaudeFixCopy) -> CGFloat { claudeFixMetrics(copy).total }

@discardableResult
func drawClaudeFix(_ ctx: CGContext, size: CGSize, copiedCmd: String?, copy c: ClaudeFixCopy) -> [Hit] {
    let W = size.width, H = size.height
    var hits: [Hit] = []
    let cs = CGColorSpaceCreateDeviceRGB()
    let textHi = gray(1, 0.95), textMid = gray(1, 0.5), textLo = gray(1, 0.4)
    let blue = NSColor(srgbRed: 0.34, green: 0.62, blue: 1.0, alpha: 1)
    let orange = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.18, alpha: 1)
    let mono = gray(1, 0.9)
    let m = claudeFixMetrics(c)
    let contentW = PANEL_W - CFIX_PAD * 2
    let monoW = contentW - CFIX_BOX_PADX * 2

    func rectTL(_ x: CGFloat, _ topY: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: x, y: H - topY - h, width: w, height: h)
    }
    func attr(_ s: String, _ sz: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        ctAttr(s, ctFont(sz, weight), cg(color))
    }
    func text(_ s: NSAttributedString, x: CGFloat, topY: CGFloat, align: Int = 0) {
        let line = CTLineCreateWithAttributedString(s)
        var asc: CGFloat = 0, desc: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
        var dx = x
        if align == 1 { dx = x - w / 2 } else if align == 2 { dx = x - w }
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: dx, y: H - topY - asc)
        CTLineDraw(line, ctx)
    }
    func wrapped(_ a: NSAttributedString, x: CGFloat, topY: CGFloat, width: CGFloat, height: CGFloat) {
        let fs = CTFramesetterCreateWithAttributedString(a)
        let path = CGPath(rect: CGRect(x: x, y: H - topY - height, width: width, height: height), transform: nil)
        let frame = CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), path, nil)
        ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)
    }
    func roundFill(_ r: CGRect, _ rad: CGFloat, _ color: NSColor) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil))
        ctx.setFillColor(cg(color)); ctx.fillPath()
    }
    func roundStroke(_ r: CGRect, _ rad: CGFloat, _ color: NSColor, _ lw: CGFloat) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil))
        ctx.setStrokeColor(cg(color)); ctx.setLineWidth(lw); ctx.strokePath()
    }
    func hdiv(_ x0: CGFloat, _ x1: CGFloat, _ topY: CGFloat) {
        ctx.setStrokeColor(cg(gray(1, 0.06))); ctx.setLineWidth(1)
        ctx.beginPath(); ctx.move(to: CGPoint(x: x0, y: H - topY)); ctx.addLine(to: CGPoint(x: x1, y: H - topY)); ctx.strokePath()
    }

    // background — identical to the other panels
    let bgPath = CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: W - 1, height: H - 1), cornerWidth: 18, cornerHeight: 18, transform: nil)
    ctx.saveGState(); ctx.addPath(bgPath); ctx.clip()
    if let g = CGGradient(colorsSpace: cs, colors: [cg(gray(0.16, 1)), cg(gray(0.075, 1))] as CFArray, locations: [0, 1]) {
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: H), end: CGPoint(x: 0, y: 0), options: [])
    }
    if let glow = CGGradient(colorsSpace: cs, colors: [cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0.10)), cg(NSColor(srgbRed: 1, green: 0.5, blue: 0.2, alpha: 0))] as CFArray, locations: [0, 1]) {
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 54, y: H - 26), startRadius: 0, endCenter: CGPoint(x: 54, y: H - 26), endRadius: 170, options: [])
    }
    ctx.restoreGState()
    ctx.addPath(bgPath); ctx.setStrokeColor(cg(gray(1, 0.08))); ctx.setLineWidth(1); ctx.strokePath()

    // header: back + title
    let backRect = rectTL(CFIX_PAD - 4, CFIX_PAD - 6, 28, 28)
    drawSF(ctx, "chevron.left", in: backRect.insetBy(dx: 7, dy: 6), textMid, weight: .semibold)
    hits.append(Hit(id: "back", rect: backRect))
    text(attr(c.title, 16, .semibold, textHi), x: CFIX_PAD + 24, topY: CFIX_PAD - 2)

    // a command box: mono command (wrapping) + a "copy" label; the whole box copies on tap
    func cmdBox(_ topY: CGFloat, _ boxH: CGFloat, _ cmd: String) {
        let r = rectTL(CFIX_PAD, topY, contentW, boxH)
        roundFill(r, 8, gray(1, 0.05)); roundStroke(r, 8, gray(1, 0.09), 1)
        let monoA = ctAttr(cmd, ctMono(11, .regular), cg(mono))
        let monoH = boxH - CFIX_BOX_PADTOP - CFIX_BOX_GAP - CFIX_LABEL_H - CFIX_BOX_PADBOT
        wrapped(monoA, x: CFIX_PAD + CFIX_BOX_PADX, topY: topY + CFIX_BOX_PADTOP, width: monoW, height: monoH)
        // copy label, bottom-right
        let copied = (copiedCmd == cmd)
        let label = copied ? c.copied : c.copy
        let accent = copied ? COPIED_COLOR : blue
        let lblFont = ctFont(11, .medium)
        let lw = ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr(label, lblFont, cg(accent)))))
        let icoW: CGFloat = 11, g: CGFloat = 5
        let labelTop = topY + boxH - CFIX_BOX_PADBOT - CFIX_LABEL_H
        let rightX = CFIX_PAD + contentW - CFIX_BOX_PADX
        let icoX = rightX - lw - g - icoW
        drawSF(ctx, copied ? "checkmark" : "doc.on.doc",
               in: rectTL(icoX, labelTop + 1.5, icoW, icoW), accent, weight: .semibold)
        text(attr(label, 11, .medium, accent), x: rightX, topY: labelTop, align: 2)
        hits.append(Hit(id: "copy:\(cmd)", rect: r))
    }

    // body — top-down cursor
    var y = CFIX_HEADER + 6
    wrapped(attr(c.intro, 11.5, .regular, textMid), x: CFIX_PAD, topY: y, width: contentW, height: m.introH); y += m.introH + 14
    wrapped(attr(c.s1, 12, .medium, textHi), x: CFIX_PAD, topY: y, width: contentW, height: m.s1H); y += m.s1H + 8
    cmdBox(y, m.box1H, c.cmd1); y += m.box1H + 16
    wrapped(attr(c.s2, 12, .medium, textHi), x: CFIX_PAD, topY: y, width: contentW, height: m.s2H); y += m.s2H + 8
    cmdBox(y, m.box2H, c.cmd2); y += m.box2H + 16
    wrapped(attr(c.s3, 12, .medium, textHi), x: CFIX_PAD, topY: y, width: contentW, height: m.s3H); y += m.s3H + 14
    wrapped(attr(c.note, 11, .regular, textLo), x: CFIX_PAD, topY: y, width: contentW, height: m.noteH); y += m.noteH + 12
    wrapped(attr(c.s4, 12, .medium, textHi), x: CFIX_PAD, topY: y, width: contentW, height: m.s4H)

    guard c.showsRefresh else { return hits }
    // footer: divider + Refresh
    hdiv(CFIX_PAD, W - CFIX_PAD, H - CFIX_FOOTER + 8)
    let pillH: CGFloat = 30
    let pillTopY = (H - CFIX_FOOTER + 8) + (CFIX_FOOTER - 8 - pillH) / 2
    let label = tr("Обновить", "Refresh")
    let lw = ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr(label, ctFont(12.5, .semibold), cg(.white)))))
    let icoW: CGFloat = 12, g: CGFloat = 6, pw = lw + icoW + g + 30
    let pr = rectTL(W - CFIX_PAD - pw, pillTopY, pw, pillH)
    roundFill(pr, 9, orange)
    drawSF(ctx, "arrow.clockwise", in: rectTL(W - CFIX_PAD - pw + 15, pillTopY + (pillH - icoW) / 2, icoW, icoW), gray(0.1, 1), weight: .bold)
    text(attr(label, 12.5, .semibold, gray(0.1, 1)), x: W - CFIX_PAD - pw + 15 + icoW + g, topY: pillTopY + (pillH - 15) / 2)
    hits.append(Hit(id: "fixrefresh", rect: pr))

    return hits
}

// MARK: - Panel snapshot

let PANEL_SNAPSHOT_SCALE: CGFloat = 2   // pixels per point, i.e. 144 dpi

/// Draw the whole main panel, in the current view, on a transparent sRGB bitmap. This is a redraw,
/// not a screen capture: a panel that scrolls on a small screen comes out complete, and macOS
/// has no Screen Recording permission to ask for.
func renderPanelSnapshot(claude: LimitData, codex: LimitData, interval: TimeInterval, updated: Date?,
                         about: AboutState, autoIntervals: [String: TimeInterval],
                         frame: RemoteAccountFrame) -> CGImage? {
    // The height and the drawing must read the same accounts and clock.
    let previousFrame: RemoteAccountFrame? = REMOTE_ACCOUNT_FRAME
    REMOTE_ACCOUNT_FRAME = frame
    defer { REMOTE_ACCOUNT_FRAME = previousFrame }

    let scale: CGFloat = PANEL_SNAPSHOT_SCALE
    let height: CGFloat = mainPanelHeight(claude, codex)
    guard height.isFinite, height > 0 else { return nil }
    let size = CGSize(width: PANEL_W, height: height)
    let pixelWidth: Int = Int(ceil(size.width * scale))
    let pixelHeight: Int = Int(ceil(size.height * scale))
    let alphaInfo: UInt32 = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                              bytesPerRow: 0, space: space, bitmapInfo: alphaInfo) else { return nil }
    // The origin is at the bottom, so the rounded-up part of a fractional height goes below the panel.
    let spare: CGFloat = CGFloat(pixelHeight) - size.height * scale
    ctx.translateBy(x: 0, y: spare)
    ctx.scaleBy(x: scale, y: scale)
    if advancedEnabled() {
        _ = drawAdvanced(ctx, size: size, claude: claude, codex: codex, interval: interval,
                         updated: updated, about: about, autoIntervals: autoIntervals)
    } else {
        _ = drawPanel(ctx, size: size, claude: claude, codex: codex, interval: interval,
                      updated: updated, about: about, autoIntervals: autoIntervals)
    }
    return ctx.makeImage()
}

/// Replace the pasteboard contents with one picture, offered as PNG and TIFF. `size` is in points:
/// it sets the resolution, so a 2x picture is pasted at the panel's own size.
func writePanelSnapshot(_ image: CGImage, size: NSSize, to pasteboard: NSPasteboard) -> Bool {
    guard size.width > 0, size.height > 0 else { return false }
    let bitmap = NSBitmapImageRep(cgImage: image)
    bitmap.size = size
    guard let png = bitmap.representation(using: .png, properties: [:]),
          let tiff = bitmap.tiffRepresentation else { return false }
    let item = NSPasteboardItem()
    let hasPNG: Bool = item.setData(png, forType: .png)
    let hasTIFF: Bool = item.setData(tiff, forType: .tiff)
    guard hasPNG, hasTIFF else { return false }
    // Clear only now: a failure above leaves the previous contents in place.
    pasteboard.clearContents()
    return pasteboard.writeObjects([item])
}

// MARK: - Panel view + window

private final class QuotaActionButton: NSButton {
    private var hovering = false
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { performClick(nil) }
        else { super.keyDown(with: event) }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        if hovering || isHighlighted {
            gray(1, isHighlighted ? 0.14 : 0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}

final class LimitsPanelView: NSView, NSTextFieldDelegate {
    var claude = LimitData(); var codex = LimitData()
    var interval: TimeInterval = POLL_DEFAULT
    var autoIntervals: [String: TimeInterval] = [:]
    var updated: Date?
    var hits: [Hit] = []
    private var registeredToolTipRects: [CGRect] = []
    var onInterval: ((TimeInterval) -> Void)?
    var onRefresh: (() -> Void)?
    var onRefreshProduct: ((String) -> Void)?
    var onClaudePermission: ((Bool) -> Void)?
    var onAccountsDisplayed: (([AccountView], Date) -> Void)?
    private var quotaButtons: [NSButton] = []
    var mainScroll: CGFloat = 0
    private var mainScroller: NSScroller?
    // Hand off one measurement to AppKit's next draw, which may be deferred.
    private var pendingSettingsFrame: RemoteAccountFrame?
    fileprivate var captionEditor: NSTextField?
    fileprivate var captionCounter: NSTextField?
    fileprivate var captionError: NSTextField?
    fileprivate var captionReset: NSButton?
    private var editingCaptionKey: String?
    private var editingCaptionOriginal: String?
    fileprivate var captionDraft = ""
    var onQuit: (() -> Void)?
    var onOpenURL: ((String) -> Void)?
    var onPreview: ((String) -> Void)?
    var about = AboutState()
    var onCheckUpdate: (() -> Void)?
    var onUpdate: ((String) -> Void)?
    var onInstall: (() -> Void)?
    var onWhatsNew: (() -> Void)?
    var onTrayChanged: (() -> Void)?     // the menu-bar picker changed → redraw the strip now
    var onAutoSummary: (() -> String)?
    var onProductsChanged: (() -> Void)?
    var onViewChanged: (() -> Void)?     // Simple ↔ Advanced switched
    var mode: PanelMode = .main {
        didSet { if mode != .main { clearSnapshotCopied() } }
    }
    // Walkthroughs: which command was just copied (transient tick)
    var copiedCmd: String?
    var copiedTimer: Timer?
    // Main screen: the panel picture was just copied (transient tick)
    private(set) var snapshotCopied = false
    private var snapshotTimer: Timer?
    var snapshotPasteboard: NSPasteboard = .general   // self-tests click the button with their own
    // "What's new" screen state
    var notes: [ReleaseNote] = []
    var notesLoading = false
    var notesError = ""
    var scroll: CGFloat = 0
    var notesContentH: CGFloat = 0
    var notesViewportH: CGFloat = 0
    override var isFlipped: Bool { false }

    func setMode(_ m: PanelMode) {
        finishCaptionEdit(.escape)
        mode = m
        mainScroll = 0
        resizeToContent()
    }

    private func showGitHubSettings() {
        setMode(.settings)
        let layout = liveSettingsLayout()
        let height = settingsTotalHeight(about, aboutCap: layout.aboutCap)
        let excess = scrollExcess(height)
        mainScroll = min(excess, max(0, layout.syncCap - 14))
        needsDisplay = true
    }

    private func showRemoteSignIn(_ hitID: String) {
        guard mode == .main else { return }
        // The history key can itself contain a colon (for example l:legacy).
        let parts = hitID.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let view = displayAccountViews(claude, codex).first(where: { $0.product == parts[1] && $0.historyKey == parts[2] }),
              !view.isLocal, view.state == .signInRequired else { return }
        let source = view.data.source
        let copy = remoteSignInStrings(product: view.product, machine: remoteStatusMachine(view),
                                       status: source?.status, expiredReason: source?.expiredReason)
        setMode(.remoteSignIn(copy))
    }

    fileprivate func screenClampedContentHeight(_ height: CGFloat) -> CGFloat {
        guard let screen = window?.screen ?? NSScreen.main else { return height }
        return min(height, screen.visibleFrame.height - 24)
    }

    private func liveSettingsLayout() -> AccountSettingsLayout {
        let frame = pendingSettingsFrame ?? captureAccountFrame(claude, codex, now: Date())
        return accountSettingsLayout(frame: frame)
    }

    fileprivate func prepareSettingsHeight() -> CGFloat {
        let frame = captureAccountFrame(claude, codex, now: Date())
        pendingSettingsFrame = frame
        let isSounds: Bool = mode == .sounds
        if isSounds { return soundsPageHeight(frame: frame) }
        return settingsTotalHeight(about, aboutCap: accountSettingsLayout(frame: frame).aboutCap)
    }

    /// Resize the panel (anchored at its top edge) to fit the current mode/state.
    func resizeToContent(settingsHeight: CGFloat? = nil) {
        let usesSettingsFrame: Bool = mode.usesSettingsFrame
        if !usesSettingsFrame { pendingSettingsFrame = nil }
        var targetH: CGFloat
        if usesSettingsFrame {
            targetH = settingsHeight ?? prepareSettingsHeight()
        } else if mode == .whatsnew {
            notesContentH = (notesLoading || notes.isEmpty) ? 0 : notesContentHeight(notesAttributedString(notes), width: WN_CONTENT_W)
            let bodyH = (notesLoading || notes.isEmpty) ? 64 : notesContentH
            let screenMax = (window?.screen?.visibleFrame.height ?? 800) - 40
            let maxH = min(screenMax, 540)
            targetH = min(maxH, WN_HEADER + WN_FOOTER + bodyH)
            notesViewportH = targetH - WN_HEADER - WN_FOOTER
        } else if mode == .claudeFix {
            let screenMax = (window?.screen?.visibleFrame.height ?? 800) - 40
            targetH = min(screenMax, claudeFixHeight(claudeFixStrings(expired: claude.auth == .expired)))
        } else if case .remoteSignIn(let copy) = mode {
            let screenMax = (window?.screen?.visibleFrame.height ?? 800) - 40
            targetH = min(screenMax, claudeFixHeight(copy))
        } else {
            targetH = mainPanelHeight(claude, codex)
        }
        if mode == .main || mode == .settings {
            targetH = screenClampedContentHeight(targetH)
        }
        if let win = window {
            let f = win.frame
            var ny = f.maxY - targetH
            if let scr = win.screen { ny = max(scr.visibleFrame.minY + 8, ny) }
            win.setFrame(NSRect(x: f.minX, y: ny, width: PANEL_W, height: targetH), display: true)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let previousFrame = REMOTE_ACCOUNT_FRAME
        let frame: RemoteAccountFrame?
        let usesSettingsFrame: Bool = mode.usesSettingsFrame
        if usesSettingsFrame {
            frame = pendingSettingsFrame ?? captureAccountFrame(claude, codex, now: Date())
        } else {
            frame = mode == .main ? captureAccountFrame(claude, codex, now: Date()) : nil
        }
        pendingSettingsFrame = nil
        REMOTE_ACCOUNT_FRAME = frame
        defer { REMOTE_ACCOUNT_FRAME = previousFrame }
        if usesSettingsFrame {
            let contentHeight = mode == .settings ? settingsTotalHeight(about) : bounds.height
            let excess = scrollExcess(contentHeight)
            mainScroll = min(excess, max(0, mainScroll))
            let offset = bounds.height - contentHeight + mainScroll
            ctx.saveGState(); ctx.clip(to: bounds); ctx.translateBy(x: 0, y: offset)
            hits = drawSettings(ctx, size: CGSize(width: bounds.width, height: contentHeight), about: about,
                                soundsPage: mode == .sounds, copied: copiedCmd)
            ctx.restoreGState()
            hits = hits.map { Hit(id: $0.id, rect: $0.rect.offsetBy(dx: 0, dy: offset), tooltip: $0.tooltip) }
            updateContentScroller(contentHeight)
            updateCaptionEditorFrame()
        } else if mode == .whatsnew {
            hits = drawWhatsNew(ctx, size: bounds.size, notes: notes, loading: notesLoading,
                                error: notesError, scroll: scroll, contentH: notesContentH,
                                viewportH: notesViewportH, about: about)
        } else if mode == .claudeFix {
            hits = drawClaudeFix(ctx, size: bounds.size, copiedCmd: copiedCmd,
                                 copy: claudeFixStrings(expired: claude.auth == .expired))
        } else if let contentHeight = scrollableContentHeight() {
            let excess = max(0, contentHeight - bounds.height)
            mainScroll = min(excess, max(0, mainScroll))
            let offset = bounds.height - contentHeight + mainScroll
            ctx.saveGState(); ctx.clip(to: bounds); ctx.translateBy(x: 0, y: offset)
            let size = CGSize(width: bounds.width, height: contentHeight)
            if case .remoteSignIn(let copy) = mode {
                hits = drawClaudeFix(ctx, size: size, copiedCmd: copiedCmd, copy: copy)
            } else {
                hits = advancedEnabled()
                    ? drawAdvanced(ctx, size: size, claude: claude, codex: codex, interval: interval, updated: updated, about: about,
                                   autoIntervals: autoIntervals, snapshotCopied: snapshotCopied)
                    : drawPanel(ctx, size: size, claude: claude, codex: codex, interval: interval, updated: updated, about: about,
                                autoIntervals: autoIntervals, snapshotCopied: snapshotCopied)
            }
            ctx.restoreGState()
            hits = hits.map { Hit(id: $0.id, rect: $0.rect.offsetBy(dx: 0, dy: offset), tooltip: $0.tooltip) }
            updateContentScroller(contentHeight)
        }
        if mode == .sounds || mode == .whatsnew || mode == .claudeFix { mainScroller?.isHidden = true }

        let actionHits = mode == .main ? hits.filter { isQuotaAction($0.id) || $0.id.hasPrefix("iv") } : []
        for button in quotaButtons where !actionHits.contains(where: { $0.id == button.identifier?.rawValue }) {
            button.removeFromSuperview()
        }
        quotaButtons.removeAll { $0.superview == nil }
        for hit in actionHits {
            let existing = quotaButtons.first { $0.identifier?.rawValue == hit.id }
            let button = existing ?? QuotaActionButton(frame: hit.rect)
            let visibleRect = hit.rect.intersection(bounds)
            button.frame = visibleRect.isNull ? .zero : visibleRect
            button.isHidden = button.frame.isEmpty; button.identifier = NSUserInterfaceItemIdentifier(hit.id)
            button.title = ""; button.isBordered = false; button.target = self; button.action = #selector(quotaButtonClicked(_:))
            let name = hit.id.hasSuffix("claude") ? "Claude Code" : "Codex"
            let isSnapshot: Bool = hit.id == "snapshot"
            let title: String
            if isSnapshot {
                title = snapshotCopied ? tr("Скопировано", "Copied") : tr("Скопировать снимок панели", "Copy panel snapshot")
            } else {
                title = hit.id == "refresh" ? tr("Обновить сейчас", "Refresh now")
                    : (hit.id.hasPrefix("retryquota:") ? tr("Повторить", "Retry") : tr("Восстановить доступ", "Restore access")) + " · " + name
            }
            let pollInterval = hit.id.hasPrefix("iv") ? Double(hit.id.dropFirst(2)) : nil
            let accessibleTitle = hit.id.hasPrefix("syncsettings:") ? tr("Настройки GitHub", "GitHub settings") : pollInterval.map { pollAccessibleTitle($0) }
                ?? (hit.id == "allowquota:claude" ? tr("Разрешить доступ к Связке ключей · Claude Code", "Allow Keychain access · Claude Code")
                : hit.id == "cancelquota:claude" ? tr("Отменить запрос разрешения · Claude Code", "Cancel permission request · Claude Code") : title
                )
            button.setAccessibilityLabel(accessibleTitle)
            button.setAccessibilityHelp(hit.tooltip ?? accessibleTitle)
            let oneLineTip: Bool = hit.id == "refresh" || isSnapshot
            var buttonTip: String? = oneLineTip ? accessibleTitle : accessibleTitle + "\n" + (hit.tooltip ?? "")
            if let sec = pollInterval {
                buttonTip = hit.tooltip
                button.setAccessibilityValue((pollSelected(sec, manual: interval, autoIntervals: autoIntervals, views: displayAccountViews(claude, codex, includeHidden: true))
                    ? tr("Выбрано · ", "Selected · ") : "") + (hit.tooltip ?? accessibleTitle))
            }
            button.focusRingType = .default; button.setAccessibilityRole(.button)
            button.isEnabled = hit.id != "refresh" || !monitoringPaused() || remoteRefreshAvailable(claude, codex)
            if hit.id == "refresh" && !button.isEnabled {
                buttonTip = accessibleTitle + "\n" + tr("Выберите подписки в настройках", "Choose subscriptions in Settings")
            }
            // Assign only on change: the one-second Auto repaint must not restart the hover delay.
            if button.toolTip != buttonTip { button.toolTip = buttonTip }
            if hit.id == "refresh" { button.keyEquivalent = "r"; button.keyEquivalentModifierMask = .command }
            if existing == nil { addSubview(button); quotaButtons.append(button) }
        }
        let orderedButtons = actionHits.compactMap { hit in quotaButtons.first { $0.identifier?.rawValue == hit.id && $0.isEnabled && !$0.isHidden } }
        for (index, button) in orderedButtons.enumerated() {
            button.nextKeyView = index + 1 < orderedButtons.count ? orderedButtons[index + 1] : nil
        }
        if mode == .main {
            var accessibleChildren: [Any] = subviews.filter { !$0.isHidden }
            for hit in hits where hit.id.hasPrefix("quotafeedback:") || hit.id.hasPrefix("sourceheader:")
                || hit.id.hasPrefix("histsubscription:") || hit.id.hasPrefix("moneysubscription:") {
                let visible = hit.rect.intersection(bounds)
                guard !visible.isNull && !visible.isEmpty else { continue }
                let screenRect = window.map { $0.convertToScreen(convert(visible, to: nil)) } ?? visible
                let element = NSAccessibilityElement()
                element.setAccessibilityRole(.staticText); element.setAccessibilityFrame(screenRect)
                let parts = hit.id.split(separator: ":", maxSplits: 2).map(String.init)
                let product = parts.count > 1 ? parts[1] : "claude"
                let account = displayedCardViews(claude, codex).first {
                    $0.product == product && (parts.count < 3 || $0.historyKey == parts[2])
                }
                element.setAccessibilityLabel((hit.id.hasPrefix("sourceheader:") || hit.id.hasPrefix("histsubscription:") || hit.id.hasPrefix("moneysubscription:")) ? (hit.tooltip ?? "")
                    : (account?.caption ?? (product == "claude" ? "Claude Code" : "Codex")))
                element.setAccessibilityParent(self)
                element.setAccessibilityValue(hit.tooltip ?? "")
                accessibleChildren.append(element)
            }
            setAccessibilityChildren(accessibleChildren)
        } else if mode == .settings {
            var accessibleChildren: [Any] = subviews.filter { !$0.isHidden }
            for hit in hits where hit.id.hasPrefix("syncerror:") {
                let visible = hit.rect.intersection(bounds)
                guard !visible.isNull && !visible.isEmpty else { continue }
                let screenRect = window.map { $0.convertToScreen(convert(visible, to: nil)) } ?? visible
                let element = NSAccessibilityElement()
                element.setAccessibilityRole(.staticText); element.setAccessibilityFrame(screenRect)
                let connecting: Bool = syncUIState().authReason == "renewing"
                let label: String = connecting ? tr("Подключение к GitHub", "GitHub connection")
                                               : tr("Ошибка GitHub", "GitHub error")
                element.setAccessibilityLabel(label)
                element.setAccessibilityParent(self); element.setAccessibilityValue(hit.tooltip ?? "")
                accessibleChildren.append(element)
            }
            setAccessibilityChildren(accessibleChildren)
        } else { setAccessibilityChildren(nil) }
        // Text is read from `hits` at hover time (stringForToolTip). Re-register rects only
        // when they change: the one-second Auto repaint would otherwise restart the hover delay.
        let toolTipRects = hits.compactMap { h -> CGRect? in
            guard h.tooltip != nil else { return nil }
            let rect = h.rect.intersection(bounds)
            return rect.isNull || rect.isEmpty ? nil : rect
        }
        if toolTipRects != registeredToolTipRects {
            removeAllToolTips()
            for rect in toolTipRects { addToolTip(rect, owner: self, userData: nil) }
            registeredToolTipRects = toolTipRects
        }
        // The same immutable views/clock were consumed by cards, footers and AX.
        // An ordinary show()/needsDisplay redraw therefore logs time-only state changes too.
        if mode == .main, let frame = frame { onAccountsDisplayed?(frame.visibleViews, frame.now) }
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                       userData data: UnsafeMutableRawPointer?) -> String {
        if let tooltip = panelTooltip(at: point, hits: hits) { return tooltip }
        return onAutoSummary?() ?? tr("Авто: 15 мин → 30 мин → 1 ч → 4 ч", "Auto: 15 min → 30 min → 1 h → 4 h")
    }

    @objc private func quotaButtonClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if id == "refresh" { onRefresh?() }
        else if id == "snapshot" { copyPanelSnapshot(to: snapshotPasteboard) }
        else if id.hasPrefix("syncsettings:") { showGitHubSettings() }
        else if id == "allowquota:claude" { onClaudePermission?(true) }
        else if id == "cancelquota:claude" { onClaudePermission?(false) }
        else if id.hasPrefix("retryquota:") { onRefreshProduct?(String(id.dropFirst(11))) }
        else if id.hasPrefix("restorequota:") { restoreQuotaAccess(String(id.dropFirst(13))) }
        else if id.hasPrefix("iv"), let sec = Double(id.dropFirst(2)) { onInterval?(sec) }
    }
    private func restoreQuotaAccess(_ product: String) {
        // This is an explicit help action, never an automatic sign-in or permission prompt.
        if product == "claude", claude.auth != .keychainError { setMode(.claudeFix); return }
        let alert = NSAlert()
        alert.messageText = tr("Восстановить доступ", "Restore access") + " · " + (product == "claude" ? "Claude Code" : "Codex")
        if product == "claude", claude.credentialIssue == .writeUnavailable {
            alert.informativeText = tr(
                "Связка ключей не сохранила обновлённые данные входа. Разблокируйте её и нажмите «Обновить сейчас», чтобы повторить сохранение. Если это не помогает, новый вход через claude login — дополнительный способ восстановления. Ошибка сохранения сама по себе не означает, что вход истёк; автоматический повторный вход не запускается.",
                "Keychain could not save the renewed sign-in. Unlock it and click Refresh now to retry saving. If that does not help, a new sign-in with claude login is an optional recovery step. A storage failure alone does not mean the sign-in expired; no automatic sign-in is started.")
        } else {
            alert.informativeText = product == "claude"
                ? tr("Откройте Claude Code в Терминале и проверьте вход. При необходимости выполните claude login. Затем вернитесь и нажмите «Обновить сейчас». Фоновое обновление не запрашивает разрешений Связки ключей.",
                     "Open Claude Code in Terminal and check your sign-in. If needed, run claude login. Then return and click Refresh now. Background refresh does not request Keychain permissions.")
                : tr("Откройте Codex в Терминале и выполните codex login. После входа вернитесь и нажмите «Обновить сейчас».",
                     "Open Codex in Terminal and run codex login. After signing in, return and click Refresh now.")
        }
        alert.addButton(withTitle: tr("Понятно", "OK")); alert.runModal()
    }

    private func scrollableContentHeight() -> CGFloat? {
        switch mode {
        case .settings: return settingsTotalHeight(about, aboutCap: liveSettingsLayout().aboutCap)
        case .main: return mainPanelHeight(claude, codex)
        case .remoteSignIn(let copy): return claudeFixHeight(copy)
        default: return nil
        }
    }
    private func scrollExcess(_ contentHeight: CGFloat) -> CGFloat {
        // A pending resize or a fractional frame difference is not screen overflow.
        if mode == .settings, contentHeight <= screenClampedContentHeight(contentHeight) { return 0 }
        return max(0, contentHeight - bounds.height)
    }
    private func updateContentScroller(_ contentHeight: CGFloat) {
        let excess = scrollExcess(contentHeight)
        guard excess > 0 else { mainScroller?.isHidden = true; return }
        let scroller = mainScroller ?? NSScroller(frame: .zero)
        if mainScroller == nil {
            scroller.scrollerStyle = .overlay; scroller.target = self; scroller.action = #selector(mainScrolled(_:))
            addSubview(scroller); mainScroller = scroller
        }
        scroller.frame = NSRect(x: bounds.width - 12, y: 4, width: 12, height: bounds.height - 8)
        scroller.knobProportion = bounds.height / contentHeight
        scroller.doubleValue = Double(mainScroll / excess); scroller.isHidden = false
    }
    @objc private func mainScrolled(_ sender: NSScroller) {
        guard let contentHeight = scrollableContentHeight() else { return }
        let excess = scrollExcess(contentHeight)
        mainScroll = CGFloat(sender.doubleValue) * excess; needsDisplay = true
    }
    override func scrollWheel(with event: NSEvent) {
        if let contentHeight = scrollableContentHeight() {
            let excess = scrollExcess(contentHeight)
            mainScroll = min(excess, max(0, mainScroll - event.scrollingDeltaY)); needsDisplay = true
            return
        }
        guard mode == .whatsnew else { super.scrollWheel(with: event); return }
        let maxScroll = max(0, notesContentH - notesViewportH)
        scroll = min(maxScroll, max(0, scroll - event.scrollingDeltaY))
        needsDisplay = true
    }

    private func accountForSettings(_ key: String) -> AccountView? {
        let views = displayAccountViews(claude, codex, includeHidden: true)
        if let view = views.first(where: { remoteAccountID($0) == key }) { return view }
        let legacy = views.filter { $0.historyKey == key }
        return legacy.count == 1 ? legacy[0] : nil
    }
    private func updateCaptionEditorFrame() {
        guard let key = editingCaptionKey, let editor = captionEditor,
              let hit = hits.first(where: { $0.id == "edit:" + key }) else { return }
        let rowTop = hit.rect.maxY + 1
        editor.frame = CGRect(x: 56, y: rowTop - 22, width: 165, height: 21)
        captionCounter?.frame = CGRect(x: 222, y: rowTop - 18, width: 42, height: 14)
        captionReset?.frame = CGRect(x: 224, y: rowTop - 35, width: 60, height: 15)
        captionError?.frame = CGRect(x: 56, y: rowTop - 35, width: 165, height: 14)
        let visible = editor.frame.intersects(bounds)
        editor.isHidden = !visible; captionCounter?.isHidden = !visible; captionReset?.isHidden = !visible
        captionError?.isHidden = !visible || captionError?.stringValue.isEmpty != false
    }
    fileprivate func beginCaptionEdit(_ key: String) {
        guard let panel = window as? LimitsPanelWindow else {
            assertionFailure("Caption editing requires LimitsPanelWindow")
            return
        }
        if editingCaptionKey == key, let editor = captionEditor {
            panel.beginKeyboardInput(editor)
            return
        }
        finishCaptionEdit(.escape)
        guard let view = accountForSettings(key), view.label != nil else { return }
        editingCaptionKey = key
        editingCaptionOriginal = view.caption == remoteDefaultCaption(view) ? nil : view.caption
        let seed = remoteCaptionEditorSeed(view.caption.isEmpty ? remoteDefaultCaption(view) : view.caption)
        captionDraft = seed.text
        let editor = NSTextField(frame: .zero)
        editor.font = NSFont.systemFont(ofSize: 12.5)
        editor.stringValue = captionDraft; editor.delegate = self
        editor.isEditable = true; editor.isSelectable = true
        editor.placeholderString = remoteDefaultCaption(view)
        editor.usesSingleLineMode = true
        editor.focusRingType = .default
        editor.toolTip = tr("Подпись видна на всех ваших компьютерах", "The label is shown on all your computers")
        editor.setAccessibilityLabel(tr("Подпись аккаунта", "Account label"))
        let counter = NSTextField(labelWithString: "\(seed.count)/32")
        counter.font = NSFont.systemFont(ofSize: 10); counter.textColor = .secondaryLabelColor
        let reset = NSButton(title: tr("Сбросить", "Reset"), target: self, action: #selector(resetCaption(_:)))
        reset.isBordered = false; reset.font = NSFont.systemFont(ofSize: 10)
        reset.contentTintColor = ADV_LINK
        let error = NSTextField(labelWithString: "")
        error.font = NSFont.systemFont(ofSize: 9); error.textColor = .systemRed
        error.usesSingleLineMode = true
        error.drawsBackground = true; error.backgroundColor = .windowBackgroundColor
        addSubview(editor); addSubview(counter); addSubview(reset); addSubview(error)
        captionEditor = editor; captionCounter = counter; captionReset = reset
        captionError = error
        updateCaptionEditorFrame()
        panel.beginKeyboardInput(editor)
        editor.selectText(nil)
        editor.currentEditor()?.selectedRange = seed.selection
    }
    fileprivate func dismissCaptionEditorIfOutside(_ point: CGPoint) {
        guard let key = editingCaptionKey else { return }
        let controls: [NSView?] = [captionEditor, captionCounter, captionError, captionReset]
        if controls.contains(where: { $0.map { !$0.isHidden && $0.frame.contains(point) } ?? false }) { return }
        if hits.contains(where: { $0.id == "edit:" + key && $0.rect.contains(point) }) { return }
        finishCaptionEdit(.escape)
    }
    func controlTextDidChange(_ notification: Notification) {
        guard let editor = notification.object as? NSTextField, editor === captionEditor else { return }
        let raw = editor.stringValue
        let input = remoteCaptionValidatedInput(raw, english: appLang() == "en")
        captionError?.stringValue = input.error ?? ""
        captionError?.toolTip = input.error
        captionError?.isHidden = input.error == nil
        if input.error != nil {
            editor.stringValue = captionDraft
        } else {
            captionDraft = input.value; editor.stringValue = captionDraft
        }
        captionCounter?.stringValue = "\(captionDraft.unicodeScalars.count)/32"
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === captionEditor else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) { finishCaptionEdit(.enter); return true }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { finishCaptionEdit(.escape); return true }
        return false
    }
    @objc private func resetCaption(_ sender: NSButton) { finishCaptionEdit(.reset) }
    fileprivate func finishCaptionEdit(_ command: RemoteCaptionCommand, keepPanelVisible: Bool = true) {
        guard let key = editingCaptionKey else { return }
        if command == .enter, captionError?.stringValue.isEmpty == false { return }
        let view = accountForSettings(key)
        let result = remoteCaptionEdit(original: editingCaptionOriginal, draft: captionEditor?.stringValue ?? captionDraft, command: command)
        if result.committed, let label = view?.label {
            let captions = localAccountCaptions()
            let now = Date()
            let isolated = CommandLine.arguments.contains { $0.contains("selftest") || $0.contains("preview") }
            let remote = isolated ? [:] : (GitHubSync.shared.remoteSnapshot().captions ?? [:])
            let previous = remoteCaptionMerge(local: captions, remote: remote, now: now)[label]?.setAt ?? .distantPast
            // Millisecond wire precision; a rapid second edit/reset still wins.
            let at = Date(timeIntervalSince1970: max(ceil(now.timeIntervalSince1970 * 1000) / 1000,
                previous.timeIntervalSince1970 + 0.001))
            if let record = remoteCaptionRecord(result.value ?? "", at: at) {
                // Change only this label. A clock correction or wire size cap
                // must not delete unrelated locally stored preferences.
                var stored = UserDefaults.standard.object(forKey: "localAccountCaptions") as? [String: Any] ?? [:]
                stored[label] = remoteCaptionWire([label: record], now: at)[label]
                UserDefaults.standard.set(stored, forKey: "localAccountCaptions")
            }
        }
        editingCaptionKey = nil
        captionEditor?.delegate = nil
        if let panel = window as? LimitsPanelWindow { panel.endKeyboardInput(keepVisible: keepPanelVisible) }
        else { assertionFailure("Caption editor lost its LimitsPanelWindow host") }
        captionEditor?.removeFromSuperview(); captionEditor = nil
        captionCounter?.removeFromSuperview(); captionCounter = nil
        captionError?.removeFromSuperview(); captionError = nil
        captionReset?.removeFromSuperview(); captionReset = nil
        if result.committed { onTrayChanged?(); resizeToContent() }
        needsDisplay = true
    }
    private func chooseMenuAccount(_ product: String, at point: CGPoint) {
        let views = displayAccountViews(claude, codex).filter { $0.product == product }
        let stored = menuAccountSelection()[product]
        let selected = stored.flatMap { label in views.contains(where: { $0.label == label }) ? label : nil }
        let menu = NSMenu()
        let fallback = NSMenuItem(title: tr("По умолчанию", "Default"), action: #selector(menuAccountPicked(_:)), keyEquivalent: "")
        fallback.target = self; fallback.representedObject = [product, ""]
        fallback.state = selected == nil ? .on : .off; menu.addItem(fallback)
        for view in views {
            guard let label = view.label else { continue }
            let item = NSMenuItem(title: view.caption, action: #selector(menuAccountPicked(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = [product, label]
            item.state = selected == label ? .on : .off; menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: point, in: self)
    }
    @objc private func menuAccountPicked(_ sender: NSMenuItem) {
        guard let parts = sender.representedObject as? [String], parts.count == 2 else { return }
        var selected = menuAccountSelection()
        selected[parts[0]] = parts[1].isEmpty ? nil : parts[1]
        UserDefaults.standard.set(selected, forKey: "menuAccount")
        onTrayChanged?(); needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dismissCaptionEditorIfOutside(p)
        if let h = panelHit(at: p, hits: hits) {
            if h.id == "refresh" && monitoringPaused() && !remoteRefreshAvailable(claude, codex) { return }
            switch h.id {
            case "refresh": onRefresh?()
            case "snapshot": copyPanelSnapshot(to: snapshotPasteboard)
            case "allowquota:claude": onClaudePermission?(true)
            case "cancelquota:claude": onClaudePermission?(false)
            case "quit": onQuit?()
            case "settings": setMode(.settings)
            case "syncsettings:claude", "syncsettings:codex": showGitHubSettings()
            case "back": setMode(.main)
            case "backsettings": setMode(.settings)
            case "whatsnew": onWhatsNew?()
            case "checkupdate": onCheckUpdate?()
            case "update": if let u = about.availURL { onUpdate?(u) }
            case "install": onInstall?()
            case "togglelogin": setLoginEnabled(!loginEnabled()); needsDisplay = true
            case "claudefix": setMode(.claudeFix)
            case "fixrefresh": onRefresh?(); setMode(.main)
            default:
                if h.id.hasPrefix("remotesignin:") {
                    showRemoteSignIn(h.id)
                } else if h.id.hasPrefix("syncsettings:") {
                    showGitHubSettings()
                } else if h.id.hasPrefix("edit:") {
                    beginCaptionEdit(String(h.id.dropFirst(5)))
                } else if h.id.hasPrefix("accountvisible:") {
                    finishCaptionEdit(.escape)
                    let key = String(h.id.dropFirst(15))
                    guard let view = accountForSettings(key) else { return }
                    let identity = view.label ?? remoteAccountID(view)
                    var hidden = hiddenAccounts()
                    let wasHidden = remoteAccountIsHidden(view, hidden: hidden)
                    if view.label == nil, hidden.remove(view.historyKey) != nil {
                        // Split an old shared local-cache key before toggling one product.
                        for account in displayAccountViews(claude, codex, includeHidden: true)
                            where account.label == nil && account.historyKey == view.historyKey {
                            hidden.insert(remoteAccountID(account))
                        }
                    }
                    if wasHidden { hidden.remove(identity) } else { hidden.insert(identity) }
                    UserDefaults.standard.set(hidden.sorted(), forKey: "hiddenAccounts")
                    onTrayChanged?(); resizeToContent()
                } else if h.id.hasPrefix("menuaccount:") {
                    chooseMenuAccount(String(h.id.dropFirst(12)), at: CGPoint(x: h.rect.minX, y: h.rect.minY))
                } else if h.id == "accounts:github" {
                    showGitHubSettings()
                } else if h.id.hasPrefix("histsubscription:") {
                    UserDefaults.standard.set(String(h.id.dropFirst(17)), forKey: "advHistProduct")
                    resizeToContent()
                } else if h.id.hasPrefix("productsub:") {
                    let parts = h.id.dropFirst(11).split(separator: ":")
                    if parts.count == 2, let price = Double(parts[1]) {
                        setProductSubscriptionPrice(String(parts[0]), usd: price)
                        resizeToContent()
                    }
                } else if h.id.hasPrefix("retryquota:") {
                    onRefreshProduct?(String(h.id.dropFirst(11)))
                } else if h.id.hasPrefix("restorequota:") {
                    restoreQuotaAccess(String(h.id.dropFirst(13)))
                } else if h.id.hasPrefix("copy:") {
                    copyToClipboard(String(h.id.dropFirst(5)))
                } else if h.id.hasPrefix("lang:") {
                    UserDefaults.standard.set(String(h.id.dropFirst(5)), forKey: "lang")
                    resizeToContent()        // relayout + redraw in the chosen language
                } else if h.id.hasPrefix("monitor:") {
                    let product = String(h.id.dropFirst(8))
                    UserDefaults.standard.set(!productEnabled(product), forKey: "monitor_" + product)
                    onProductsChanged?()
                    resizeToContent()
                } else if h.id.hasPrefix("toggle:") {
                    let key = String(h.id.dropFirst(7))
                    let d = UserDefaults.standard; d.set(!d.bool(forKey: key), forKey: key)
                    needsDisplay = true
                } else if h.id == "sync:login" {
                    GitHubSync.shared.startLogin()
                } else if h.id == "sync:keychain-retry" {
                    GitHubSync.shared.retryKeychainAccess()
                } else if h.id == "sync:cancel" {
                    GitHubSync.shared.cancelLogin()
                } else if h.id == "sync:logout" {
                    GitHubSync.shared.logout()
                } else if h.id == "sync:copy" || h.id == "sync:open" {
                    // The device page asks for the code — put it on the clipboard either way.
                    if let code = GitHubSync.shared.ui.userCode { copyToClipboard(code) }
                    if h.id == "sync:open", let u = URL(string: GitHubSync.shared.verifyURL) { NSWorkspace.shared.open(u) }
                } else if h.id == "sounds:open" {
                    setMode(.sounds)
                } else if h.id == "hist:toggle" {
                    UserDefaults.standard.set(!advHistExpanded(), forKey: "advHistExpanded")
                    resizeToContent()
                } else if h.id.hasPrefix("hist:") {
                    UserDefaults.standard.set(String(h.id.dropFirst(5)), forKey: "advHistProduct")
                    resizeToContent()
                } else if h.id.hasPrefix("sub:") {
                    let parts = h.id.dropFirst(4).split(separator: ":")
                    if parts.count == 2, let v = Double(parts[1]) {
                        UserDefaults.standard.set(v, forKey: parts[0] == "claude" ? "subClaude" : "subCodex")
                        needsDisplay = true
                    }
                } else if h.id.hasPrefix("view:") {
                    UserDefaults.standard.set(h.id == "view:advanced", forKey: "advanced")
                    onViewChanged?()
                    resizeToContent()
                } else if h.id.hasPrefix("trayslot:") {
                    let parts = h.id.dropFirst(9).split(separator: ":")
                    if parts.count == 2, let slot = Int(parts[0]) {
                        trayApplySlot(slot, TrayMetric(rawValue: String(parts[1])))
                        onTrayChanged?()         // the menu bar reflects the tap immediately
                        needsDisplay = true
                    }
                } else if h.id.hasPrefix("preview:") {
                    onPreview?(String(h.id.dropFirst(8)))
                } else if h.id.hasPrefix("set5:") {
                    let id = String(h.id.dropFirst(5))
                    UserDefaults.standard.set(id, forKey: "sound5hChoice")
                    onPreview?(id); needsDisplay = true
                } else if h.id.hasPrefix("set7:") {
                    let id = String(h.id.dropFirst(5))
                    UserDefaults.standard.set(id, forKey: "sound7dChoice")
                    onPreview?(id); needsDisplay = true
                } else if h.id.hasPrefix("setR:") {
                    let id = String(h.id.dropFirst(5))
                    UserDefaults.standard.set(id, forKey: "reachedChoice")
                    onPreview?(id); needsDisplay = true
                } else if h.id.hasPrefix("iv"), let v = Double(h.id.dropFirst(2)) {
                    onInterval?(v)
                } else if h.id.hasPrefix("open:") {
                    onOpenURL?(String(h.id.dropFirst(5)))
                }
            }
            return
        }
    }

    /// Put a shell command on the clipboard and flash a "Copied" tick on its box.
    func copyToClipboard(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        copiedCmd = s
        needsDisplay = true
        copiedTimer?.invalidate()
        copiedTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: false) { [weak self] _ in
            self?.copiedCmd = nil
            self?.needsDisplay = true
        }
    }

    /// Put a picture of the whole main panel on the clipboard and raise `snapshotCopied` for a moment.
    func copyPanelSnapshot(to pasteboard: NSPasteboard) {
        guard mode == .main else { return }
        let frame: RemoteAccountFrame = captureAccountFrame(claude, codex, now: Date())
        let image: CGImage? = renderPanelSnapshot(claude: claude, codex: codex, interval: interval, updated: updated,
                                                  about: about, autoIntervals: autoIntervals, frame: frame)
        var copied: Bool = false
        if let image = image {
            // From the pixels, not the panel height: exactly 144 dpi even when the height was rounded up.
            let width: CGFloat = CGFloat(image.width) / PANEL_SNAPSHOT_SCALE
            let height: CGFloat = CGFloat(image.height) / PANEL_SNAPSHOT_SCALE
            copied = writePanelSnapshot(image, size: NSSize(width: width, height: height), to: pasteboard)
        }
        clearSnapshotCopied()   // a repeated click restarts the tick; a failed one ends it
        guard copied else { NSSound.beep(); return }
        snapshotCopied = true
        needsDisplay = true
        let timer = Timer(timeInterval: 1.6, repeats: false) { [weak self] (_: Timer) -> Void in
            self?.clearSnapshotCopied()
        }
        // .common: holding another button or the scroller must not keep the tick up.
        RunLoop.main.add(timer, forMode: .common)
        snapshotTimer = timer
    }

    func clearSnapshotCopied() {
        snapshotTimer?.invalidate()
        snapshotTimer = nil
        guard snapshotCopied else { return }
        snapshotCopied = false
        needsDisplay = true
    }
}

/// The popup keeps its nonactivating/menu behavior except during explicit input.
final class LimitsPanelWindow: NSPanel {
    private(set) var keyboardInputEnabled = false
    private var previousApplication: NSRunningApplication?
    private var focusGeneration = 0
    private(set) var keyboardFocusOrderingFallbacks = 0
    override var canBecomeKey: Bool { keyboardInputEnabled }
    override var canBecomeMain: Bool { false }

    static func requestApplicationActivation() {
        if #available(macOS 14.0, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
    }
    func beginKeyboardInput(_ editor: NSView) {
        if !keyboardInputEnabled {
            let previous = NSWorkspace.shared.frontmostApplication
            if let previous = previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApplication = previous
            } else if previousApplication?.isTerminated == true {
                previousApplication = nil
            }
        }
        focusGeneration += 1
        keyboardInputEnabled = true
        Self.requestApplicationActivation()
        makeKey()
        makeFirstResponder(editor)
    }
    func endKeyboardInput(keepVisible: Bool = true) {
        guard keyboardInputEnabled || isKeyWindow else { return }
        makeFirstResponder(nil)
        keyboardInputEnabled = false
        focusGeneration += 1
        let generation = focusGeneration
        // A new edit in the same click cancels this transfer and keeps the
        // previous app, rather than bouncing focus between two account pencils.
        DispatchQueue.main.async { [weak self] in
            self?.restoreApplicationFocus(generation: generation, keepVisible: keepVisible)
        }
    }
    private func restoreApplicationFocus(generation: Int, keepVisible: Bool) {
        guard focusGeneration == generation, !keyboardInputEnabled else { return }
        let previous = previousApplication
        previousApplication = nil
        // Do not steal focus back if the user has already clicked another app.
        if NSApp.isActive {
            if let previous = previous, !previous.isTerminated {
                let accepted: Bool
                if #available(macOS 14.0, *) {
                    NSApp.yieldActivation(to: previous)
                    accepted = previous.activate(from: NSRunningApplication.current, options: [])
                } else {
                    accepted = previous.activate(options: [.activateIgnoringOtherApps])
                }
                if !accepted { NSApp.deactivate() }
            } else { NSApp.deactivate() }
        }
        // Activation is asynchronous. Usually it releases key status without
        // ordering. Only a still-key nonactivating panel needs the public API
        // fallback; resignKey() is a system hook, never a direct call.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self, self.focusGeneration == generation,
                  !self.keyboardInputEnabled, self.isKeyWindow else { return }
            let restore = keepVisible && self.isVisible
            self.keyboardFocusOrderingFallbacks += 1
            self.orderOut(nil)
            if restore { self.orderFrontRegardless() }
        }
    }
}

final class PanelController {
    let panel: LimitsPanelWindow
    let view: LimitsPanelView
    var monitor: Any?
    var localMonitor: Any?
    private(set) var localPointerEventCount = 0
    private weak var anchorWindow: NSWindow?
    var onInterval: ((TimeInterval) -> Void)? { didSet { view.onInterval = onInterval } }
    var onRefresh: (() -> Void)? { didSet { view.onRefresh = onRefresh } }
    var onQuit: (() -> Void)? { didSet { view.onQuit = onQuit } }
    var onOpenURL: ((String) -> Void)? { didSet { view.onOpenURL = onOpenURL } }

    init() {
        let frame = NSRect(x: 0, y: 0, width: PANEL_W, height: PANEL_H)
        view = LimitsPanelView(frame: frame)
        view.wantsLayer = true
        panel = LimitsPanelWindow(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        // The popup never activates this accessory app, and AppKit shows no tooltips
        // in an inactive app's windows by default (owner, 3.4.1: no tooltip on «А»).
        panel.allowsToolTipsWhenApplicationIsInactive = true
        // isFloatingPanel assigns the floating level. Apply our custom popup
        // level after that setter, in the shared production/test constructor.
        panel.level = .popUpMenu
        panel.contentView = view
    }

    var isVisible: Bool { panel.isVisible }

    func update(claude: LimitData, codex: LimitData, interval: TimeInterval, updated: Date?) {
        view.claude = claude; view.codex = codex; view.interval = interval; view.updated = updated
        if panel.isVisible { refreshContentLayout() }
    }

    func refreshContentLayout() {
        // Reset deadlines can change the layout between successful quota responses.
        let isMain: Bool = view.mode == .main
        let usesSettingsFrame: Bool = view.mode.usesSettingsFrame
        let canResize: Bool = isMain || usesSettingsFrame
        guard panel.isVisible, canResize else {
            view.needsDisplay = true
            return
        }
        let settingsHeight: CGFloat? = usesSettingsFrame ? view.prepareSettingsHeight() : nil
        let height = settingsHeight ?? mainPanelHeight(view.claude, view.codex)
        let isSounds: Bool = view.mode == .sounds
        let target: CGFloat = isSounds ? height : view.screenClampedContentHeight(height)
        let needsResize: Bool = abs(panel.frame.height - target) > 0.5
        if needsResize {
            view.resizeToContent(settingsHeight: settingsHeight)
        } else {
            view.needsDisplay = true
        }
    }

    func show(below button: NSStatusBarButton) {
        view.setMode(.main)   // discard an unfinished settings edit when reopening
        view.mainScroll = 0
        let mainH = min(mainPanelHeight(view.claude, view.codex),
                        ((button.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 10000) - 24)
        var origin = NSPoint(x: 200, y: 200)
        if let win = button.window {
            let bf = button.frame
            let pt = win.convertPoint(toScreen: NSPoint(x: bf.midX, y: bf.minY))
            origin = NSPoint(x: pt.x - PANEL_W / 2, y: pt.y - mainH - 6)
            if let scr = win.screen ?? NSScreen.main {
                let v = scr.visibleFrame
                origin.x = max(v.minX + 8, min(origin.x, v.maxX - PANEL_W - 8))
                origin.y = max(v.minY + 8, origin.y)
            }
        }
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: PANEL_W, height: mainH)), display: false)
        view.needsDisplay = true
        panel.orderFrontRegardless()
        installDismissMonitors(anchorWindow: button.window)
    }

    fileprivate func installDismissMonitors(anchorWindow: NSWindow?) {
        if let m = monitor { NSEvent.removeMonitor(m) }
        if let m = localMonitor { NSEvent.removeMonitor(m) }
        self.anchorWindow = anchorWindow
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hide()
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.localPointerEventCount += 1
            return self?.handleLocalPointerDown(event) ?? event
        }
    }

    fileprivate func handleLocalPointerDown(_ event: NSEvent) -> NSEvent {
        guard panel.isVisible else { return event }
        if event.window === panel {
            view.dismissCaptionEditorIfOutside(view.convert(event.locationInWindow, from: nil))
        } else if let anchor = anchorWindow, event.window === anchor {
            // The status-item action owns its toggle. Hiding on mouseDown here
            // would make the later action reopen the just-hidden popup.
        } else { hide() }
        return event
    }

    func hide() {
        view.finishCaptionEdit(.escape, keepPanelVisible: false)
        panel.endKeyboardInput(keepVisible: false)
        panel.orderOut(nil)
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        anchorWindow = nil
        view.mode = .main; view.scroll = 0   // forget any sub-screen: next open starts on the main screen
        view.clearSnapshotCopied()           // a quick reopen must not show the old tick
    }
}

// MARK: - Reset sounds

private func dispatchAppKitSelfTestClick(_ down: NSEvent, release: NSEvent) {
    // Queue the release first: native controls may track the mouse synchronously.
    NSApp.postEvent(release, atStart: false)
    NSApp.sendEvent(down)
    // Clear the queued release if the recipient returned without tracking.
    while let queued = NSApp.nextEvent(matching: .leftMouseUp, until: Date.distantPast,
                                       inMode: .default, dequeue: true) {
        NSApp.sendEvent(queued)
        if queued.windowNumber == release.windowNumber && queued.eventNumber == release.eventNumber { break }
    }
}

// C5-12: real WindowServer/field-editor checks, intentionally after AppKit.
// MemorySelfTestDefaults and a synthetic frame keep this off credentials/network.
func runCaptionEditorAppKitSelfTests(report: ((Bool, String) -> Void)? = nil) -> Int {
    let watchdog = AppKitSelfTestWatchdog.shared
    watchdog.begin("C5-12 setup/presentation policy")
    var failures = 0, checks = 0
    func check(_ ok: Bool, _ message: String) {
        checks += 1
        if !ok { failures += 1 }
        if let report = report { report(ok, message) }
        else { print("\(ok ? "OK" : "FAIL") \(message)") }
    }
    defer { print("\(failures == 0 ? "OK" : "FAIL") C5-12 native focus: \(checks) checks, \(failures) failures") }
    guard UserDefaults.standard is MemorySelfTestDefaults else {
        check(false, "C5-12 memory-only preferences installed"); return failures
    }
    let defaults = UserDefaults.standard
    let savedArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedCaptions = defaults.object(forKey: "localAccountCaptions")
    let savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW, savedSync = SYNC_PREVIEW
    let policy = NSApp.activationPolicy()
    var arguments = savedArguments
    arguments["lang"] = "en"; arguments["advanced"] = false
    arguments["hiddenAccounts"] = [String]()
    arguments.removeValue(forKey: "localAccountCaptions")
    defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    defaults.set([String: Any](), forKey: "localAccountCaptions")
    _ = NSApp.setActivationPolicy(.accessory)
    let legacy = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    legacy.isReleasedWhenClosed = false
    print("C5-12 legacy NSPanel canBecomeKey=\(legacy.canBecomeKey); activation/key request is tested on the new popup")
    legacy.level = .popUpMenu
    let legacyPopupLevel = legacy.level.rawValue
    legacy.isFloatingPanel = true
    print("C5-12 legacy setter order: popup level=\(legacyPopupLevel), after isFloatingPanel=true level=\(legacy.level.rawValue)")
    legacy.close()
    let controller = PanelController()
    controller.panel.isReleasedWhenClosed = false
    defer {
        watchdog.begin("C5-12 cleanup")
        controller.hide()
        let end = Date().addingTimeInterval(1)
        while NSApp.isActive && Date() < end {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        controller.panel.close()
        _ = NSApp.setActivationPolicy(policy)
        defaults.set(savedCaptions, forKey: "localAccountCaptions")
        defaults.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews; SYNC_PREVIEW = savedSync
    }
    let now = Date(), label = "c512000000000000"
    let account = AccountView(product: "codex", label: label, historyKey: label, caption: "Team",
        data: LimitData(session: 20, weekly: 40, asOf: now), isLocal: false, tier: nil,
        usageDays: [:], machines: ["vps"], state: .fresh)
    let frame = RemoteAccountFrame(now: now, sync: ReaderSyncState(phase: .on, lastReadOkAt: now),
        allViews: [account], visibleViews: [account], displayedViews: [account])
    // NSView.draw captures a NEW frame; the bitmap-only scoped frame alone is
    // insufficient. Keep the same account/sync in the real view's capture seam.
    REMOTE_ACCOUNT_VIEWS_PREVIEW = [account]
    SYNC_PREVIEW = SyncUIState(phase: .on, lastSync: now)
    var activationAvailable = false
    func waitFor(_ ready: () -> Bool) {
        let end = Date().addingTimeInterval(1)
        while !ready() && Date() < end {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }
    func sendKey(_ characters: String, code: UInt16, ignoring: String? = nil,
                 modifiers: NSEvent.ModifierFlags = [], phase: String) {
        watchdog.begin("C5-12 key: " + phase)
        if activationAvailable {
            check(NSApp.isActive, "C5-12 key event starts in active app (\(phase), actual=\(NSApp.isActive))")
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: controller.panel.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: ignoring ?? characters,
                isARepeat: false, keyCode: code) else {
                check(false, "C5-12 native key event allocation (\(phase))"); continue
            }
            // In an inactive CLI process NSApplication has no keyWindow to
            // route to. Still test real window/responder dispatch every time.
            if activationAvailable { NSApp.sendEvent(event) }
            else { controller.panel.sendEvent(event) }
        }
    }
    var clickNumber = 0
    func sendClick(_ point: CGPoint, in target: NSWindow, phase: String) {
        watchdog.begin("C5-12 click: " + phase)
        let before = controller.localPointerEventCount
        clickNumber += 1
        let number = clickNumber, timestamp = ProcessInfo.processInfo.systemUptime
        guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point,
            modifierFlags: [], timestamp: timestamp, windowNumber: target.windowNumber,
            context: nil, eventNumber: number, clickCount: 1, pressure: 1),
              let release = NSEvent.mouseEvent(with: .leftMouseUp, location: point,
            modifierFlags: [], timestamp: timestamp + 0.01, windowNumber: target.windowNumber,
            context: nil, eventNumber: number, clickCount: 1, pressure: 0) else {
            check(false, "C5-12 native mouse event allocation (\(phase))"); return
        }
        dispatchAppKitSelfTestClick(event, release: release)
        check(controller.localPointerEventCount > before,
              "C5-12 NSApp.sendEvent traverses installed local monitor (\(phase), before=\(before), after=\(controller.localPointerEventCount))")
    }
    withRemoteRenderScene(frame: frame, timeZone: TimeZone(secondsFromGMT: 0)!, manual: .idle) {
        let view = controller.view, panel = controller.panel
        let initializedLevel = panel.level.rawValue
        let initializedHides = panel.hidesOnDeactivate
        let initializedMask = panel.styleMask.rawValue
        view.setMode(.settings)
        panel.orderFrontRegardless(); view.displayIfNeeded()
        controller.installDismissMonitors(anchorWindow: nil)
        check(controller.localMonitor != nil && controller.monitor != nil,
              "C5-12 local/global monitors registered")
        check(!panel.isReleasedWhenClosed, "C5-12 test controller retains its closed panel")
        check(!panel.canBecomeKey && !panel.isKeyWindow && !panel.canBecomeMain,
              "C5-12 ordinary borderless popup remains non-key/non-main")
        check(panel.level == .popUpMenu,
              "C5-12 popup level retained (initialized=\(initializedLevel), actual=\(panel.level.rawValue), expected=\(NSWindow.Level.popUpMenu.rawValue))")
        check(!panel.hidesOnDeactivate,
              "C5-12 popup hidesOnDeactivate retained (initialized=\(initializedHides), actual=\(panel.hidesOnDeactivate), expected=false)")
        check(panel.styleMask.contains(.nonactivatingPanel),
              "C5-12 popup nonactivatingPanel retained (initializedMask=\(initializedMask), actualMask=\(panel.styleMask.rawValue), actual=\(panel.styleMask.contains(.nonactivatingPanel)), expected=true)")
        check(panel.allowsToolTipsWhenApplicationIsInactive,
              "Tooltips: nonactivating popup shows tooltips while the accessory app stays inactive («А», legend, cards)")
        let key = remoteAccountID(account)
        check(view.hits.contains { $0.id == "edit:" + key }, "C5-12 actual Settings pencil exists")
        var previousApplication: NSRunningApplication?
        func waitForExit(_ phase: String) {
            watchdog.begin("C5-12 exit: " + phase)
            waitFor { !panel.isKeyWindow && (!activationAvailable || !NSApp.isActive) }
            if activationAvailable {
                check(!NSApp.isActive, "C5-12 app deactivated after edit (\(phase), actual=\(NSApp.isActive))")
            }
            if activationAvailable, let previous = previousApplication, !previous.isTerminated {
                waitFor { NSWorkspace.shared.frontmostApplication?.processIdentifier == previous.processIdentifier }
                check(NSWorkspace.shared.frontmostApplication?.processIdentifier == previous.processIdentifier,
                      "C5-12 focus returned to previous app (\(phase))")
            }
            print("C5-12 key-ordering fallbacks after \(phase): \(panel.keyboardFocusOrderingFallbacks)")
        }
        func start(_ phase: String, currentCaption: String = "Team") -> NSTextField? {
            watchdog.begin("C5-12 begin edit: " + phase)
            view.finishCaptionEdit(.escape)
            waitFor { !panel.isKeyWindow }
            NSApp.deactivate()
            waitFor { !NSApp.isActive }
            let beforeProbe = NSWorkspace.shared.frontmostApplication
            // Probe independently of beginCaptionEdit: only environment-limited
            // activation assertions may be skipped, never editor behavior.
            LimitsPanelWindow.requestApplicationActivation()
            waitFor { NSApp.isActive }
            activationAvailable = NSApp.isActive
            if !activationAvailable {
                print("SKIP C5-12 activation-dependent checks: environment does not grant activation to a CLI-launched process")
            }
            NSApp.deactivate()
            waitFor { !NSApp.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if activationAvailable { check(!NSApp.isActive, "C5-12 inactive activation baseline (\(phase))") }
            let front = NSWorkspace.shared.frontmostApplication
            let previous = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? beforeProbe : front
            previousApplication = previous?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : previous
            // Match the view's fresh capture, including a caption saved/reset by
            // a previous phase; a frozen bitmap frame would keep stale Team.
            REMOTE_ACCOUNT_FRAME = captureAccountFrame(view.claude, view.codex, now: Date())
            view.needsDisplay = true; view.displayIfNeeded()
            view.beginCaptionEdit(key)
            waitFor { view.captionEditor?.currentEditor() != nil && (!activationAvailable || (NSApp.isActive && panel.isKeyWindow)) }
            if activationAvailable {
                check(NSApp.isActive, "C5-12 app activated by edit (\(phase), actual=\(NSApp.isActive))")
                check(panel.isKeyWindow, "C5-12 editing panel is key (\(phase), actualKey=\(panel.isKeyWindow))")
            }
            guard let editor = view.captionEditor else {
                check(false, "C5-12 native caption field created (\(phase))")
                return nil
            }
            check(editor.isEditable && editor.isSelectable && panel.canBecomeKey,
                  "C5-12 editable/selectable field created and key eligibility enabled (\(phase))")
            let seed = remoteCaptionEditorSeed(currentCaption)
            check(editor.stringValue == seed.text && view.captionDraft == seed.text
                  && view.captionCounter?.stringValue == "\(seed.count)/32",
                  "C5-12 current L and counter populated immediately (\(phase))")
            if let field = editor.currentEditor() {
                check(panel.firstResponder === editor || panel.firstResponder === field,
                      "C5-12 native editor is first responder (\(phase))")
                check(field.selectedRange == seed.selection, "C5-12 full current L selected (\(phase))")
            } else if activationAvailable {
                check(false, "C5-12 native field editor acquired (\(phase))")
            } else {
                print("SKIP C5-12 field-editor selection/firstResponder: inactive AppKit did not provide a field editor (\(phase))")
            }
            check(!editor.frame.isEmpty && view.bounds.intersects(editor.frame)
                  && view.hits.contains { $0.id == "edit:" + key },
                  "C5-12 real Settings draw positions editor at pencil (\(phase), frame=\(editor.frame))")
            return editor
        }
        if let editor = start("input/Esc") {
            sendKey("\u{F703}", code: 124, modifiers: [.function, .numericPad], phase: "Right arrow edits current L")
            sendKey("X", code: 7, ignoring: "x", modifiers: .shift, phase: "input X")
            waitFor { view.captionDraft == "TeamX" }
            check(editor.stringValue == "TeamX" && view.captionDraft == "TeamX"
                  && view.captionCounter?.stringValue == "5/32",
                  "C5-12 dispatched X key changes actual draft and counter")
            if let counter = view.captionCounter {
                check(!counter.frame.isEmpty && view.bounds.contains(counter.frame)
                      && view.captionReset.map { !counter.frame.intersects($0.frame) } == true,
                      "C5-12 counter has real non-overlapping hit geometry (frame=\(counter.frame))")
                sendClick(view.convert(CGPoint(x: counter.frame.midX, y: counter.frame.midY), to: nil), in: panel, phase: "counter")
                check(view.captionEditor === editor && view.captionDraft == "TeamX", "C5-12 counter click preserves editor and draft")
            } else { check(false, "C5-12 counter exists") }
            sendKey("@", code: 19, ignoring: "2", modifiers: .shift, phase: "invalid input/error")
            waitFor { view.captionError?.isHidden == false }
            if let error = view.captionError, !error.isHidden {
                check(!error.frame.isEmpty && view.bounds.contains(error.frame), "C5-12 validation error has visible geometry")
                sendClick(view.convert(CGPoint(x: error.frame.midX, y: error.frame.midY), to: nil), in: panel, phase: "error line")
                check(view.captionEditor === editor && view.captionDraft == "TeamX", "C5-12 error click preserves editor and draft")
            } else { check(false, "C5-12 validation error is visible") }
            if let pencil = view.hits.first(where: { $0.id == "edit:" + key }) {
                sendClick(view.convert(CGPoint(x: pencil.rect.midX, y: pencil.rect.midY), to: nil), in: panel, phase: "same pencil")
                check(view.captionEditor === editor && view.captionDraft == "TeamX", "C5-12 same-account pencil preserves editor and draft")
            } else { check(false, "C5-12 pencil remains available") }
            sendKey("\u{1B}", code: 53, phase: "Escape")
            waitForExit("Escape")
            check(!panel.isKeyWindow && !panel.canBecomeKey && view.captionEditor == nil && editor.superview == nil
                  && view.captionCounter == nil && panel.isVisible,
                  "C5-12 Esc removes editor and key eligibility while keeping the popup open")
        }
        check(localAccountCaptions().isEmpty, "C5-12 Esc does not save the draft")
        // A default L must be actual selected text, not merely placeholder ink.
        var defaultAccount = account
        defaultAccount.caption = remoteDefaultCaption(defaultAccount)
        let defaultFrame = RemoteAccountFrame(now: now, sync: frame.sync,
            allViews: [defaultAccount], visibleViews: [defaultAccount], displayedViews: [defaultAccount])
        REMOTE_ACCOUNT_VIEWS_PREVIEW = [defaultAccount]
        withRemoteRenderScene(frame: defaultFrame, timeZone: TimeZone(secondsFromGMT: 0)!, manual: .idle) {
            if let editor = start("default L/replace selection", currentCaption: defaultAccount.caption) {
                sendKey("X", code: 7, ignoring: "x", modifiers: .shift, phase: "replace selected default L")
                waitFor { view.captionDraft == "X" }
                check(editor.stringValue == "X" && view.captionDraft == "X" && view.captionCounter?.stringValue == "1/32",
                      "C5-12 typing replaces selected default L and updates counter")
                sendKey("\u{1B}", code: 53, phase: "Escape default L")
                waitForExit("Escape default L")
            }
        }
        REMOTE_ACCOUNT_VIEWS_PREVIEW = [account]
        check(localAccountCaptions().isEmpty, "C5-12 default-label Esc does not save the replacement")
        if let _ = start("Enter") {
            sendKey("\r", code: 36, phase: "Return")
            waitForExit("Return")
            check(!panel.isKeyWindow && !panel.canBecomeKey && view.captionEditor == nil
                  && localAccountCaptions()[label]?.text == "Team", "C5-12 Enter saves and releases key focus")
        }
        if let _ = start("Reset") {
            watchdog.begin("C5-12 Reset action")
            view.captionReset?.performClick(nil)
            waitForExit("Reset")
            check(!panel.isKeyWindow && !panel.canBecomeKey && view.captionEditor == nil
                  && localAccountCaptions()[label]?.text == "", "C5-12 Reset saves tombstone and releases key focus")
        }
        if let _ = start("outside field", currentCaption: remoteDefaultCaption(account)) {
            sendClick(NSPoint(x: 4, y: 4), in: panel, phase: "outside field")
            waitForExit("outside field")
            check(view.captionEditor == nil && !panel.isKeyWindow && panel.isVisible,
                  "C5-12 dispatched outside-field click cancels without hiding popup")
        }
        if let _ = start("outside window/status anchor", currentCaption: remoteDefaultCaption(account)) {
            let anchor = NSWindow(contentRect: NSRect(x: 10, y: 10, width: 20, height: 20),
                styleMask: .borderless, backing: .buffered, defer: false)
            anchor.isReleasedWhenClosed = false
            anchor.orderBack(nil)
            defer { anchor.orderOut(nil); anchor.close() }
            controller.installDismissMonitors(anchorWindow: anchor)
            check(controller.localMonitor != nil && controller.monitor != nil, "C5-12 anchor monitors registered")
            sendClick(.zero, in: anchor, phase: "status anchor")
            check(panel.isVisible && view.captionEditor != nil,
                  "C5-12 status-item window defers dismissal to its toggle, preventing reopen")
            controller.installDismissMonitors(anchorWindow: nil)
            check(controller.localMonitor != nil && controller.monitor != nil, "C5-12 outside monitors registered")
            sendClick(.zero, in: anchor, phase: "outside own window")
            waitForExit("outside own window")
            check(!panel.isVisible && !panel.isKeyWindow && !panel.canBecomeKey && view.captionEditor == nil
                  && controller.monitor == nil && controller.localMonitor == nil,
                  "C5-12 dispatched outside-window hide cancels edit and removes global/local monitors")
        }
    }
    return failures
}

private func runRemoteSignInAppKitSelfTests(check: (Bool, String) -> Void) {
    guard let defaults = UserDefaults.standard as? MemorySelfTestDefaults else {
        check(false, "Remote sign-in AppKit requires memory-only preferences"); return
    }
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW, savedSync = SYNC_PREVIEW
    let policy = NSApp.activationPolicy()
    let language = "en"
    var preferences = saved
    preferences["lang"] = language; preferences["advanced"] = false
    preferences["hiddenAccounts"] = [String]()
    defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
    _ = NSApp.setActivationPolicy(.accessory)
    defer {
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews; SYNC_PREVIEW = savedSync
        _ = NSApp.setActivationPolicy(policy)
    }

    let now = Date()
    let zone = TimeZone(secondsFromGMT: 0)!
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    SYNC_PREVIEW = SyncUIState(phase: .on, lastSync: now)
    let source = RemoteSource(machineId: "fixture-machine", machineName: "snapshot-host",
        status: "expired", lastSeenAt: now, statusMachineName: "vps;\n$(fixture)-0123456789",
        expiredReason: "cli_refresh_pending")
    let claude = AccountView(product: "claude", label: nil, historyKey: "fixture:foreign", caption: "Fixture",
        data: LimitData(source: source), isLocal: false, tier: nil, usageDays: [:],
        machines: ["snapshot-host"], state: .signInRequired)
    var codex = claude
    codex.product = "codex"
    codex.data.source?.statusMachineName = "vps"
    var otherClaude = claude
    otherClaude.historyKey = "fixture:other"
    otherClaude.data.source?.statusMachineName = "other-host"
    var local = claude
    local.isLocal = true
    var offline = claude
    offline.state = .offline
    offline.data.source?.lastSeenAt = now.addingTimeInterval(-3600)
    var expiredLogin = claude
    expiredLogin.data.source?.statusMachineName = "vps"
    expiredLogin.data.source?.expiredReason = "signin_required"
    var signedOut = expiredLogin
    signedOut.data.source?.status = "signed_out"
    signedOut.data.source?.expiredReason = nil

    let claudeID = "remotesignin:claude:fixture:foreign"
    let claudeRenewal = k344ExpectedRemoteCopy(.claudeRenewal, language: language, machine: "vps;$(fixture)-0")
    let codexRenewal = k344ExpectedRemoteCopy(.codexRenewal, language: language)
    let claudeLoginCopy = k344ExpectedRemoteCopy(.claudeLogin, language: language)
    enum ClickTarget {
        case footer(id: String, firstCommand: String, secondCommand: String)
        case staleHit(String)
    }
    let claudeLogin = ClickTarget.footer(id: "quotafeedback:claude",
        firstCommand: "claude auth login", secondCommand: "claude auth status")
    let cases: [(name: String, target: ClickTarget, views: [AccountView], mode: PanelMode)] = [
        ("01 Claude expired / cli_refresh_pending (sanitized status machine)",
         .footer(id: "quotafeedback:claude:fixture:foreign", firstCommand: "claude", secondCommand: "claude auth login"),
         [codex, otherClaude, claude], .remoteSignIn(claudeRenewal)),
        ("02 Codex expired / cli_refresh_pending",
         .footer(id: "quotafeedback:codex", firstCommand: "codex", secondCommand: "codex login --device-auth"),
         [claude, codex], .remoteSignIn(codexRenewal)),
        ("03 missing history key", .staleHit(claudeID), [otherClaude], .main),
        ("04 missing product", .staleHit(claudeID), [codex], .main),
        ("05 now-local account", .staleHit(claudeID), [local], .main),
        ("06 now-offline account", .staleHit(claudeID), [offline], .main),
        ("07 Claude expired / signin_required", claudeLogin, [expiredLogin], .remoteSignIn(claudeLoginCopy)),
        ("08 Claude signed_out", claudeLogin, [signedOut], .remoteSignIn(claudeLoginCopy))
    ]
    let controller = PanelController()
    let window = controller.panel, view = controller.view
    window.isReleasedWhenClosed = false
    defer { window.close() }
    view.claude = LimitData(present: false); view.codex = LimitData(present: false)
    var opened: [String] = []
    view.onOpenURL = { opened.append($0) }
    for (index, test) in cases.enumerated() {
        let label = "Remote sign-in AppKit " + test.name
        AppKitSelfTestWatchdog.shared.begin(label)
        let frame = RemoteAccountFrame(now: now, sync: sync, allViews: test.views,
            visibleViews: test.views, displayedViews: test.views)
        withRemoteRenderScene(frame: frame, timeZone: zone, manual: .idle) {
            // draw captures a new frame via the preview seam. Keep the scoped
            // frame too, so mouseDown reads these fixtures including raw status data.
            REMOTE_ACCOUNT_VIEWS_PREVIEW = test.views
            opened.removeAll()
            let rect: CGRect
            switch test.target {
            case .footer(let id, _, _):
                view.setMode(.main)
                window.orderFrontRegardless()
                view.displayIfNeeded()
                guard let footer = view.hits.first(where: { $0.id == id }) else {
                    check(false, label + " rendered footer exists"); return
                }
                rect = footer.rect
                let center = CGPoint(x: rect.midX, y: rect.midY)
                let receiver = view.hitTest(view.convert(center, to: view.superview))
                check(view.bounds.contains(center) && receiver === view, label + " native footer hit targets the panel view")
            case .staleHit(let id):
                // Simulate a click on the old card hit after the live frame changed.
                view.mode = .main
                rect = CGRect(x: 16, y: 16, width: 158, height: 80)
                view.hits = [Hit(id: id, rect: rect)]
            }
            let point = view.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
            let timestamp = ProcessInfo.processInfo.systemUptime
            guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point,
                modifierFlags: [], timestamp: timestamp, windowNumber: window.windowNumber,
                context: nil, eventNumber: index + 1, clickCount: 1, pressure: 1),
                  let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point,
                modifierFlags: [], timestamp: timestamp + 0.01, windowNumber: window.windowNumber,
                context: nil, eventNumber: index + 1, clickCount: 1, pressure: 0) else {
                check(false, label + " (mouse event allocation)"); return
            }
            switch test.target {
            case .footer(_, let firstCommand, let secondCommand):
                dispatchAppKitSelfTestClick(down, release: up)
                check(view.mode == test.mode && opened.isEmpty, label + " window click opens the expected mode with no URL")
                view.needsDisplay = true
                view.displayIfNeeded()
                check(k344HasWalkthroughHits(view.hits, firstCommand: firstCommand, secondCommand: secondCommand),
                      label + " rendered walkthrough has back and ordered copy hits")
            case .staleHit:
                view.mouseDown(with: down)
                view.mouseUp(with: up)
                check(view.mode == test.mode && opened.isEmpty, label + " stale click stays on main with no URL")
            }
        }
    }
}

// C5-14: inspect the actual Settings draw's error text and recovery hit together.
// No PNG count change, callbacks, credentials, processes or real preferences.
func runGitHubKeychainRetryAppKitSelfTests(check: (Bool, String) -> Void) {
    guard let defaults = UserDefaults.standard as? MemorySelfTestDefaults else {
        check(false, "C5-14 memory-only preferences installed"); return
    }
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain), savedSync = SYNC_PREVIEW
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain); SYNC_PREVIEW = savedSync }
    // This lifecycle check creates only fixture windows and invokes no auth adapter.
    let foreground = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 80, height: 60),
        styleMask: [.borderless], backing: .buffered, defer: false)
    let ordinary = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 80, height: 60),
        styleMask: [.borderless], backing: .buffered, defer: false)
    let hidden = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 80, height: 60),
        styleMask: [.borderless], backing: .buffered, defer: false)
    for panel in [foreground, ordinary, hidden] { panel.isReleasedWhenClosed = false }
    defer { for panel in [foreground, ordinary, hidden] { panel.close() } }
    foreground.level = .popUpMenu; ordinary.level = .normal; hidden.level = .popUpMenu
    foreground.orderFront(nil); ordinary.orderFront(nil)
    let suspension = GitHubKeychainPanelSuspension(windows: [foreground, ordinary, hidden])
    check(foreground.isVisible && foreground.level == .normal && ordinary.level == .normal
          && !hidden.isVisible && hidden.level == .popUpMenu,
          "K341-panel interactive read lowers visible popup panel while preserving other windows")
    suspension.restore(); suspension.restore()
    check(foreground.isVisible && foreground.level == .popUpMenu && ordinary.isVisible
          && ordinary.level == .normal && !hidden.isVisible && hidden.level == .popUpMenu,
          "K341-panel success, failure and cancel restoration is idempotent and preserves visibility")
    let now = Date(timeIntervalSince1970: 1793448000)
    for language in ["ru", "en"] {
        for advanced in [false, true] {
            var arguments = saved; arguments["lang"] = language; arguments["advanced"] = advanced
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            for issue in ["locked", "unreachable", "timeout", "permission_required", "none"] {
                for restored in [false, true] {
                    for awaiting in [false, true] {
                          AppKitSelfTestWatchdog.shared.begin("C5-14 Settings \(issue) \(language) advanced=\(advanced) restored=\(restored) awaiting=\(awaiting)")
                          var state = SyncUIState(phase: awaiting ? .awaitingCode : .on, authState: restored ? "healthy" : "temporarilyUnavailable",
                              authReason: restored || issue == "none" ? nil : issue, login: "fixture-account")
                          // The live case must rely on authReason alone: a
                          // persisted message would hide a broken reason lookup.
                          state.lastError = issue == "none" ? "HTTP 500" : (restored ? githubAuthMessage(issue, language: language == "en" ? "ru" : "en") : nil)
                          state.lastErrorAt = state.lastError == nil ? nil : now
                          state.keychainRetryAvailable = issue == "none"
                          if !restored && issue != "none" {
                              check(state.error == nil && state.lastError == nil && state.authReason == issue,
                                    "C5-14 reason-only fixture has no persisted error fallback")
                          }
                          SYNC_PREVIEW = state
                          let frame = RemoteAccountFrame(now: now, sync: ReaderSyncState(phase: .on, lastReadOkAt: now),
                              allViews: [], visibleViews: [], displayedViews: [])
                          withRemoteRenderScene(frame: frame, timeZone: TimeZone(secondsFromGMT: 0)!, manual: .idle) {
                              let height = settingsTotalHeight(AboutState())
                              guard let ctx = bitmapContext(Int(PANEL_W * 2), Int(height * 2)) else {
                                  check(false, "C5-14 bitmap allocation"); return
                              }
                              ctx.scaleBy(x: 2, y: 2)
                              let hits = drawSettings(ctx, size: CGSize(width: PANEL_W, height: height), about: AboutState())
                              let errors = hits.filter { $0.id == "syncerror:github" }
                              let retries = hits.filter { $0.id == "sync:keychain-retry" }
                              let permission = language == "en"
                                  ? "Keychain needs permission. Click Retry Keychain access, then choose “Always Allow” in the “security” prompt"
                                  : "Связке ключей нужно разрешение. Нажмите «Повторить доступ к Связке ключей» и в окне «security» нажмите «Разрешать всегда»"
                              let expected = issue == "none" ? "HTTP 500"
                                  : (["locked", "timeout", "permission_required"].contains(issue) ? permission : githubAuthMessage(issue, language: language))
                              check(awaiting ? errors.isEmpty : (errors.count == 1 && errors[0].tooltip?.contains(expected) == true),
                                    "C5-14 actual drawn error/AX text uses current-language Keychain state")
                              check(retries.count == (awaiting || issue == "none" ? 0 : 1),
                                    "C5-14 actual retry hit exists exactly when the drawn error requests it")
                              check((errors + retries).allSatisfy { $0.rect.minY >= 0 && $0.rect.maxY <= height },
                                    "C5-14 shared height model keeps error and recovery action in bounds")
                              if let error = errors.first, let retry = retries.first {
                                  check(!error.rect.intersects(retry.rect), "C5-14 wrapped error does not cover recovery action")
                              }
                          }
                    }
                }
            }
        }
    }
}

struct ResetSound { let id: String; let ru: String; let en: String; let file: String
    var name: String { tr(ru, en) } }
let RESET_SOUNDS: [ResetSound] = [
    ResetSound(id: "rise",      ru: "Восход",   en: "Sunrise",   file: "snd-rise"),
    ResetSound(id: "drop",      ru: "Капля",    en: "Droplet",   file: "snd-drop"),
    ResetSound(id: "celebrate", ru: "Праздник", en: "Celebrate", file: "snd-celebrate"),
    ResetSound(id: "coin",      ru: "Монетка",  en: "Coin",      file: "snd-coin"),
    ResetSound(id: "victory",   ru: "Победа",   en: "Victory",   file: "snd-victory"),
    ResetSound(id: "chime",     ru: "Перезвон", en: "Chime",     file: "snd-chime"),
    ResetSound(id: "hop",       ru: "Прыжок",   en: "Hop",       file: "snd-hop"),
]
let REACHED_SOUNDS: [ResetSound] = [
    ResetSound(id: "outage",  ru: "Отбой",    en: "Lights out", file: "snd-outage"),
    ResetSound(id: "sunset",  ru: "Закат",    en: "Sunset",     file: "snd-sunset"),
    ResetSound(id: "fadeout", ru: "Угасание", en: "Fade out",   file: "snd-fadeout"),
]
func validSound(_ v: String?, _ pool: [ResetSound], _ fallback: String) -> String {
    let id = v ?? fallback
    return pool.contains { $0.id == id } ? id : fallback
}
func sound5hId() -> String { validSound(UserDefaults.standard.string(forKey: "sound5hChoice"), RESET_SOUNDS, "rise") }
func sound7dId() -> String { validSound(UserDefaults.standard.string(forKey: "sound7dChoice"), RESET_SOUNDS, "celebrate") }
func reachedId() -> String { validSound(UserDefaults.standard.string(forKey: "reachedChoice"), REACHED_SOUNDS, "outage") }
func settingsTotalHeight(_ about: AboutState, aboutCap: CGFloat? = nil) -> CGFloat {
    // An explicit caption position lets offline layout tests avoid the real preferences.
    let c4top = (aboutCap ?? setAboutCap()) + SET_CAP_H
    let needsLine = about.availVersion != nil || about.msg != .none || about.phase != .idle
    return c4top + 44 + (needsLine ? 22 : 0) + 16
}
func soundURL(_ file: String) -> URL? {
    if let u = Bundle.main.url(forResource: file, withExtension: "wav") { return u }
    let p = DATA_DIR + "/assets/\(file).wav"
    return FileManager.default.fileExists(atPath: p) ? URL(fileURLWithPath: p) : nil
}

// MARK: - Update check / self-update

enum UpdatePhase { case idle, downloading, ready }
enum AboutMsg { case none, upToDate, checkFailed, downloadFailed }   // stored as a kind, localized at draw time

struct AboutState {
    var version: String = APP_VERSION
    var checking = false
    var msg: AboutMsg = .none        // result of a manual check / a failed download
    var availVersion: String?
    var availURL: String?
    var phase: UpdatePhase = .idle   // idle → downloading → ready (downloaded, awaiting install)
    var progress: Double = 0         // 0…1 while downloading
    var dmgPath: String?             // local path of the downloaded .dmg when ready
}

func versionGreater(_ a: String, _ b: String) -> Bool {
    let pa = a.split(separator: ".").map { Int($0) ?? 0 }
    let pb = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0 ..< max(pa.count, pb.count) {
        let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
        if x != y { return x > y }
    }
    return false
}

/// Latest GitHub release as (version, dmgURL), or nil on failure.
func latestRelease() -> (version: String, dmgURL: String)? {
    let resp = http("https://api.github.com/repos/ArrivaRUS/claude-codex-limits/releases/latest",
                    method: "GET",
                    headers: ["User-Agent": "ClaudeCodexLimits", "Accept": "application/vnd.github+json"],
                    body: nil)
    guard resp.status == 200, let d = resp.data,
          let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let tag = j["tag_name"] as? String else { return nil }
    let ver = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    var dmg: String?
    if let assets = j["assets"] as? [[String: Any]] {
        for a in assets where (a["name"] as? String)?.hasSuffix(".dmg") == true {
            dmg = a["browser_download_url"] as? String; break
        }
    }
    guard let u = dmg else { return nil }
    return (ver, u)
}

// MARK: - Release notes ("What's new")

let WN_HEADER: CGFloat = 52                                  // back + title band
let WN_FOOTER: CGFloat = 60                                  // divider + action row
let WN_PAD: CGFloat = 18
let WN_CONTENT_W: CGFloat = PANEL_W - WN_PAD * 2 - 10        // text column (leaves a scrollbar gutter)

struct ReleaseNote { let version: String; let date: String; let body: String }

/// Every published release newer than `current`, newest first, with its notes —
/// so a user who skipped several versions sees the whole accumulated changelog.
func releaseNotesSince(_ current: String) -> [ReleaseNote] {
    let resp = http("https://api.github.com/repos/ArrivaRUS/claude-codex-limits/releases?per_page=30",
                    method: "GET",
                    headers: ["User-Agent": "ClaudeCodexLimits", "Accept": "application/vnd.github+json"],
                    body: nil)
    guard resp.status == 200, let d = resp.data,
          let arr = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] else { return [] }
    var out: [ReleaseNote] = []
    for r in arr {
        guard let tag = r["tag_name"] as? String else { continue }
        if (r["draft"] as? Bool) == true || (r["prerelease"] as? Bool) == true { continue }
        let ver = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard versionGreater(ver, current) else { continue }
        let body = (r["body"] as? String) ?? ""
        let date = String((r["published_at"] as? String)?.prefix(10) ?? "")
        out.append(ReleaseNote(version: ver, date: date, body: body))
    }
    out.sort { versionGreater($0.version, $1.version) }
    return out
}

/// A release body may carry both languages, delimited by `<!--RU-->` / `<!--EN-->`.
/// Returns the section for `lang`; falls back to the whole body if it isn't marked.
func localizedBody(_ body: String, _ lang: String) -> String {
    guard let en = body.range(of: "<!--EN-->") else { return body }   // single-language release
    let enPart = String(body[en.upperBound...])
    var ruPart = String(body[..<en.lowerBound])
    if let ru = ruPart.range(of: "<!--RU-->") { ruPart = String(ruPart[ru.upperBound...]) }
    return (lang == "en" ? enPart : ruPart).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Light markdown tidy for display (strip headings/bold/code, normalize bullets, collapse blanks).
func tidyNotes(_ s: String) -> String {
    var lines: [String] = []
    for raw in s.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n") {
        var l = raw.trimmingCharacters(in: .whitespaces)
        while l.hasPrefix("#") { l.removeFirst() }
        l = l.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("- ") || l.hasPrefix("* ") { l = "•  " + l.dropFirst(2) }
        l = l.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        lines.append(l)
    }
    var res: [String] = []
    for l in lines { if l.isEmpty && (res.last?.isEmpty ?? true) { continue }; res.append(l) }
    return res.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

func notesAttributedString(_ notes: [ReleaseNote]) -> NSAttributedString {
    let accent = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.18, alpha: 1)
    let bodyColor = NSColor(white: 1, alpha: 0.66)
    let m = NSMutableAttributedString()
    for (i, n) in notes.enumerated() {
        if i > 0 { m.append(ctAttr("\n\n", ctFont(7, .regular), cg(.white))) }
        let head = tr("Версия", "Version") + " \(n.version)" + (n.date.isEmpty ? "" : "    \(n.date)") + "\n"
        m.append(ctAttr(head, ctFont(13.5, .semibold), cg(accent)))
        let t = tidyNotes(localizedBody(n.body, appLang()))
        m.append(ctAttr(t.isEmpty ? "—" : t, ctFont(12, .regular), cg(bodyColor)))
    }
    return m
}

/// Lay-out height of the notes column at the given width.
func notesContentHeight(_ attr: NSAttributedString, width: CGFloat) -> CGFloat {
    guard attr.length > 0 else { return 0 }
    let fs = CTFramesetterCreateWithAttributedString(attr)
    let sz = CTFramesetterSuggestFrameSizeWithConstraints(
        fs, CFRangeMake(0, attr.length), nil,
        CGSize(width: width, height: .greatestFiniteMagnitude), nil)
    return ceil(sz.height) + 6
}

/// Downloads a file with progress callbacks. Keep a strong reference until `onDone` fires.
final class UpdateDownloader: NSObject, URLSessionDownloadDelegate {
    var onProgress: ((Double) -> Void)?
    var onDone: ((URL?) -> Void)?
    private var session: URLSession?

    func start(_ url: URL) {
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        var req = URLRequest(url: url)
        req.setValue("ClaudeCodexLimits", forHTTPHeaderField: "User-Agent")
        session?.downloadTask(with: req).resume()
    }
    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite total: Int64) {
        guard total > 0 else { return }
        let p = Double(written) / Double(total)
        DispatchQueue.main.async { self.onProgress?(p) }
    }
    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // `location` is deleted when this returns — move it to a stable path now.
        let dest = URL(fileURLWithPath: NSTemporaryDirectory() + "ccl-update.dmg")
        try? FileManager.default.removeItem(at: dest)
        let ok = (try? FileManager.default.moveItem(at: location, to: dest)) != nil
        let result: URL? = ok ? dest : nil
        DispatchQueue.main.async { self.onDone?(result) }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil { DispatchQueue.main.async { self.onDone?(nil) } }
        s.finishTasksAndInvalidate()
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var timer: Timer?
    var interval: TimeInterval = storedPollInterval()
    var last: (LimitData, LimitData)?
    var panelCtrl: PanelController!
    var resetSound: NSSound?
    var soundBaseline = false
    var quotaStates: [String: QuotaRefreshState] = [:]
    var claudeReadPermit: QuotaKeychainReadPermit?
    var fetchingLimits: Bool { quotaStates.values.contains { $0.flight != nil } }
    var refreshDisplayTimer: Timer?
    var autoStates = loadAutoPollStates()
    private var remoteAutoActivity = RemoteAutoActivity()
    private var c4NextCoordinationRead: Double = 0
    private var c4LastManualRead: Double?
    private var c4MirroredLocalId = UserDefaults.standard.string(forKey: "c4AutoPollAccountId")
    private var c4ActiveController: C4TickController? // accessed only on c4PollQueue
    var activityTimer: Timer?
    var availableUpdate: (version: String, url: String)?   // set by auto/manual checks
    var updateTimer: Timer?
    var downloader: UpdateDownloader?
    /// KVO on the status-item button's effectiveAppearance: the menu bar can flip
    /// dark↔light with no system-theme change (dark wallpaper / Space switch), and
    /// that's exactly when the tray numbers would otherwise render in the wrong color.
    var trayAppearanceObs: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ note: Notification) {
        if !CommandLine.arguments.contains(where: { $0.contains("selftest") || $0.contains("preview") }) {
            appendAppStartLog()
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "…"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        panelCtrl = PanelController()
        publishAutoIntervals()
        panelCtrl.onInterval = { [weak self] sec in self?.setInterval(sec) }
        panelCtrl.onRefresh = { [weak self] in self?.doRefresh(live: true) }
        if !CommandLine.arguments.contains(where: { $0.contains("selftest") || $0.contains("preview") }) {
            panelCtrl.view.onAccountsDisplayed = { views, now in
                appendDisplayedReaderCardStates(views, now: now)
            }
        }
        panelCtrl.view.onRefreshProduct = { [weak self] product in self?.doRefresh(live: true, only: product) }
        panelCtrl.view.onClaudePermission = { [weak self] allow in
            guard let self = self else { return }
            if allow { self.doRefresh(live: true, only: "claude", permissionRequested: true) }
            else { self.claudeReadPermit?.cancel(); self.publishAutoIntervals() }
        }
        panelCtrl.onQuit = { NSApp.terminate(nil) }
        panelCtrl.onOpenURL = { [weak self] url in
            if let u = URL(string: url) { NSWorkspace.shared.open(u) }
            self?.panelCtrl.hide()
        }
        panelCtrl.view.onPreview = { [weak self] id in self?.playSound(id) }
        panelCtrl.view.onCheckUpdate = { [weak self] in self?.checkForUpdate() }
        panelCtrl.view.onUpdate = { [weak self] url in self?.startDownload(url) }
        panelCtrl.view.onInstall = { [weak self] in self?.installAndRelaunch() }
        panelCtrl.view.onWhatsNew = { [weak self] in self?.showWhatsNew() }
        panelCtrl.view.onViewChanged = { [weak self] in
            // Switching to Advanced needs the local-log index; scan right away.
            // Sync too: the timer skips cycles while Advanced is off, so the gist may be stale.
            if advancedEnabled() {
                UsageLogs.shared.scanAsync { changed in
                    if changed { self?.panelCtrl.view.needsDisplay = true }
                    GitHubSync.shared.syncNow()
                }
            }
        }
        panelCtrl.view.onAutoSummary = { [weak self] in self?.autoSummary() ?? "" }
        panelCtrl.view.onProductsChanged = { [weak self] in
            guard let self = self else { return }
            self.synchronizeQuotaSelection()
            self.soundBaseline = false
            let c = selectedLimits(self.last?.0 ?? LimitData(present: false), product: "claude")
            let x = selectedLimits(self.last?.1 ?? LimitData(present: false), product: "codex")
            self.last = (c, x)
            self.applyTrayImage(c, x)
            self.panelCtrl.update(claude: c, codex: x, interval: self.interval, updated: self.panelCtrl.view.updated)
            self.doRefresh(live: true, scheduled: true)
            if advancedEnabled() {
                UsageLogs.shared.scanAsync { _ in
                    self.panelCtrl.view.needsDisplay = true
                    GitHubSync.shared.syncNow(force: true)
                }
            }
        }
        panelCtrl.view.onTrayChanged = { [weak self] in
            guard let self = self, let l = self.last else { return }
            self.applyTrayImage(l.0, l.1)
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(workspaceDidWake), name: NSWorkspace.didWakeNotification, object: nil)

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(themeChanged),
            name: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil)

        // The menu bar's look can change WITHOUT a system-theme notification (e.g. the
        // wallpaper behind the bar goes dark, or you switch to a Space with a dark one),
        // so also watch the button's own appearance and repaint the tray when it flips.
        trayAppearanceObs = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            if let (c, x) = self?.last { self?.applyTrayImage(c, x) }
        }

        UsageHistory.shared.load()
        UsageLogs.shared.load()
        if let cache = loadQuotaCache() {
            let local = readerLocalSnapshot.restore(cache: cache)
            render(local.0, local.1)
        }
        remoteManualRefresh = RemoteManualRefreshController(clock: { Date() }, read: { completion in
            GitHubSync.shared.readNow(completion: completion)
        }, onChange: { [weak self] in self?.panelCtrl.view.needsDisplay = true })
        GitHubSync.shared.onRead = { cache, at in
            let snapshot = readerLocalSnapshot.snapshot()
            let ui = GitHubSync.shared.ui
            readerDidSync(cache, at: at, local: snapshot.local, localIds: snapshot.ids, hidden: hiddenAccounts(),
                          sync: ReaderSyncState(phase: ui.phase, warning: syncWarning(ui, now: at), lastReadOkAt: ui.lastSync),
                          history: .shared, pollLog: POLL_LOG_PATH)
        }
        GitHubSync.shared.onActivityRead = { [weak self] cache, _ in
            DispatchQueue.main.async { self?.observeRemoteAutoActivity(cache, at: Date()) }
        }
        GitHubSync.shared.onChange = { [weak self] () -> Void in
            GitHubSync.shared.recheckKeychainRetry()
            guard let self = self, let controller = self.panelCtrl else { return }
            if let last = self.last { self.applyTrayImage(last.0, last.1) }
            controller.refreshContentLayout()
        }
        GitHubSync.shared.load()
        GitHubSync.shared.syncNow()
        if advancedEnabled() {
            UsageLogs.shared.scanAsync { [weak self] changed in
                if changed { self?.panelCtrl.view.needsDisplay = true }
                GitHubSync.shared.syncNow()
            }
        }
        startTimer()
        startLogsTimer()
        startActivityTimer()
        let displayTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if let last = self.last { self.applyTrayImage(last.0, last.1) }
            if self.panelCtrl.isVisible {
                self.publishAutoIntervals()
                self.panelCtrl.refreshContentLayout()
            }
        }
        RunLoop.main.add(displayTimer, forMode: .common); refreshDisplayTimer = displayTimer
        doRefresh(live: true, scheduled: true)
        startUpdateChecks()     // background update check shortly after launch + every 6h
    }

    func applicationWillTerminate(_ note: Notification) {
        claudeReadPermit?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        trayAppearanceObs?.invalidate()
        trayAppearanceObs = nil
    }

    @objc func workspaceDidWake() {
        // Dispatch deadlines may lag sleep; the owner's remaining time includes it.
        GitHubSync.shared.recheckKeychainRetry(afterWake: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
            self?.scanActivity(); self?.doRefresh(live: true, scheduled: true)
            GitHubSync.shared.syncNow()
        }
    }

    var logsTimer: Timer?
    func startLogsTimer() {
        logsTimer?.invalidate()
        let t = Timer(timeInterval: SYNC_INTERVAL, repeats: true) { [weak self] _ in
            GitHubSync.shared.syncNow()
            guard advancedEnabled() else { return }
            UsageLogs.shared.scanAsync { changed in
                if changed { self?.panelCtrl.view.needsDisplay = true }
                GitHubSync.shared.syncNow()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        logsTimer = t
    }

    func quotaState(_ product: String) -> QuotaRefreshState {
        quotaStates[product] ?? QuotaRefreshState(lastAttempt: autoStates[product]?.lastAttempt ?? 0,
                                                serverUntil: autoStates[product]?.serverRetryAt)
    }
    func synchronizeQuotaSelection() {
        for product in ["claude", "codex"] {
            var state = quotaState(product)
            let enabled = productEnabled(product)
            if enabled != state.enabled {
                if product == "claude" { claudeReadPermit?.cancel() }
                state.setEnabled(enabled)
                // Re-enable must not wait for a schedule belonging to an invalidated selection.
                if product != "codex" { autoStates[product]?.lastAttempt = 0 }
            }
            quotaStates[product] = state
        }
    }
    func scheduledAt(_ product: String) -> Double {
        let state = autoStates[product] ?? AutoPollState()
        let own = state.lastAttempt == 0 ? 0 : state.lastAttempt + (autoPollEnabled() ? state.interval : interval)
        return product == "codex" && GitHubSync.shared.ui.phase == .on ? max(own, c4NextCoordinationRead) : own
    }
    func startTimer() {
        timer?.invalidate()
        let now = Date().timeIntervalSince1970
        let delays = ["claude", "codex"].filter { productEnabled($0) }.compactMap { product -> Double? in
            let state = quotaState(product)
            guard state.flight == nil else { return nil }
            return max(0.05, min(60, state.nextAttempt(schedule: scheduledAt(product)) - now))
        }
        // Both modes use per-provider deadlines; a slow provider never delays the other.
        let t = Timer(timeInterval: delays.min() ?? 60, repeats: false) { [weak self] _ in
            self?.doRefresh(live: true, scheduled: true)
        }
        RunLoop.main.add(t, forMode: .common); timer = t
        publishAutoIntervals()
    }

    @objc func themeChanged() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            if let (c, x) = self?.last { self?.render(c, x) }
        }
    }

    private func observeRemoteAutoActivity(_ cache: SyncRemoteCache, at: Date) {
        guard autoPollEnabled(), GitHubSync.shared.ui.phase == .on else { return }
        let current = GitHubSync.shared.remoteSnapshot()
        guard current.authEpoch == cache.authEpoch, current.authUserID == cache.authUserID,
              current.labelKey == cache.labelKey else { return }
        let snapshot = readerLocalSnapshot.snapshot()
        remoteAutoActivity.retainIdentities(remoteAutoLocalLabels(cache, localIds: snapshot.ids))
        let candidates = remoteAutoCandidates(cache, localIds: snapshot.ids, now: at, freshRead: true)
        var changed = false
        for (product, candidate) in candidates where productEnabled(product) {
            var state = autoStates[product] ?? AutoPollState()
            let own = product == "claude" ? snapshot.local.0 : snapshot.local.1
            if remoteAutoActivity.observe(product: product, label: candidate.label, data: candidate.data,
                state: &state, now: at.timeIntervalSince1970, baseline: own) { changed = true }
            autoStates[product] = state
        }
        if changed { saveAutoStates() }
    }
    func publishAutoIntervals() {
        if autoPollEnabled() { remoteAutoActivity.apply(to: &autoStates, now: Date().timeIntervalSince1970) }
        if let (claude, codex) = last {
            last = (limitsWithPollStatus(claude, product: "claude"), limitsWithPollStatus(codex, product: "codex"))
        }
        guard let panelCtrl = panelCtrl else { return }
        panelCtrl.view.autoIntervals = autoStates.mapValues { $0.interval }
        panelCtrl.view.claude = limitsWithPollStatus(panelCtrl.view.claude, product: "claude")
        panelCtrl.view.codex = limitsWithPollStatus(panelCtrl.view.codex, product: "codex")
        panelCtrl.view.needsDisplay = true
    }

    func saveAutoStates() {
        publishAutoIntervals()
        startTimer()
        if let data = try? JSONEncoder().encode(autoStates) { UserDefaults.standard.set(data, forKey: "autoPollState") }
    }

    func autoSummary() -> String {
        var lines = [tr("Авто: 15 мин → 30 мин → 1 ч → 4 ч. Частота зависит от расхода.",
                        "Auto: 15 min → 30 min → 1 h → 4 h, depending on usage.")]
        if autoPollEnabled() {
            for (p, name) in [("claude", "Claude Code"), ("codex", "Codex")] where productEnabled(p) {
                let state = autoStates[p] ?? AutoPollState()
                lines.append(name + ": " + fmtSpan(state.interval / 3600)
                             + (state.failed ? tr(" · пауза после ошибки", " · backing off after an error") : ""))
            }
            if let updated = panelCtrl?.view.updated {
                lines.append(tr("обновлено ", "updated ") + clockText(updated))
            }
        }
        return lines.joined(separator: "\n")
    }

    func scanActivity() {
        guard autoPollEnabled(), productEnabled("claude") || productEnabled("codex") else { return }
        UsageLogs.shared.scanAsync { [weak self] _ in
            guard let self = self, autoPollEnabled() else { return }
            let activity = UsageLogs.shared.snapshot().activity ?? [:]
            for p in ["claude", "codex"] where productEnabled(p) {
                var state = self.autoStates[p] ?? AutoPollState()
                state.localActivity(activity[p] ?? [], now: Date().timeIntervalSince1970)
                self.autoStates[p] = state
            }
            self.saveAutoStates()
            self.doRefresh(live: true, scheduled: true)
            self.panelCtrl.view.needsDisplay = true
        }
    }

    func startActivityTimer() {
        let t = Timer(timeInterval: 120, repeats: true) { [weak self] _ in self?.scanActivity() }
        RunLoop.main.add(t, forMode: .common); activityTimer = t
        scanActivity()
    }

    /// Explicit intent bypasses only the local polling schedule; server wait and singleflight win.
    func doRefresh(live: Bool, scheduled: Bool = false, only: String? = nil, permissionRequested: Bool = false) {
        synchronizeQuotaSelection()
        if permissionRequested {
            guard !scheduled, only == "claude", last?.0.credentialIssue == .readInteractionRequired else { return }
        }
        let now = Date().timeIntervalSince1970
        let manual: Bool = !scheduled && !permissionRequested
        let refreshAll: Bool = manual && only == nil
        var handledByCodex: Bool = false
        var manualProducts = Set(["claude", "codex"])
        if manual {
            let local = last ?? (LimitData(present: false), LimitData(present: false))
            let views = displayedCardViews(local.0, local.1, now: Date(timeIntervalSince1970: now))
            manualProducts = remoteManualProviderProducts(views: views, localIds: readerLocalSnapshot.snapshot().ids,
                enabled: Set(["claude", "codex"].filter { productEnabled($0) }))
            if GitHubSync.shared.ui.phase != .on && productEnabled("codex") {
                // Cached foreign cards cannot hide a still-local CLI login while GitHub is off.
                manualProducts.insert("codex")
            }
            if let product = only {
                let viaCodex: Bool = product == "codex" && manualProducts.contains("codex")
                let remote: Bool = views.contains { (card: AccountView) -> Bool in
                    card.product == product && !card.isLocal
                }
                if !viaCodex, remote { remoteManualRefresh?.request() }
            }
        }
        for product in ["claude", "codex"] where (only == nil || only == product) && (scheduled || manualProducts.contains(product)) {
            if product == "codex" {
                handledByCodex = startCodexPublisher(live: live, scheduled: scheduled, now: now, refreshAll: refreshAll)
                continue
            }
            var refresh = quotaState(product)
            let admission = refresh.admit(scheduled ? .scheduled : .manual, now: now, scheduledAt: scheduledAt(product))
            quotaStates[product] = refresh
            guard case .start = admission, let ticket = refresh.flight else { continue }
            let permit = permissionRequested && product == "claude" ? QuotaKeychainReadPermit(now: ProcessInfo.processInfo.systemUptime) : nil
            if product == "claude" { claudeReadPermit = permit }
            var poll = autoStates[product] ?? AutoPollState(); poll.begin(now); autoStates[product] = poll
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let identityProducts: Set<String> = [product]
                let beforeIds = readLocalAccountIds(products: identityProducts)
                let response = product == "claude" ? fetchClaude(readPermit: permit) : fetchCodex(live: live)
                let afterIds = readLocalAccountIds(products: identityProducts)
                // A login switch during the request makes the new reading unlabelled.
                let readingIds = beforeIds[product] == afterIds[product] ? afterIds : [:]
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if let permit = permit, self.claudeReadPermit === permit { permit.cancel(); self.claudeReadPermit = nil }
                    var state = self.quotaState(product)
                    let accepted = state.complete(ticket, retryAfter: response.serverRetryAt)
                    self.quotaStates[product] = state
                    self.autoStates[product]?.serverRetryAt = state.serverUntil
                    guard accepted, productEnabled(product) else {
                        self.saveAutoStates()
                        // Re-enabled selection can now proceed, subject to its local/server gates.
                        self.doRefresh(live: true, scheduled: true, only: product)
                        return
                    }
                    let previous = self.last ?? (LimitData(present: false), LimitData(present: false))
                    let old = product == "claude" ? previous.0 : previous.1
                    // Shared cache is serialized on main, after selection validation, never in workers.
                    let selected = cacheQuotaCompletion(product, response: response, previous: old,
                        previousId: readerLocalSnapshot.snapshot().ids[product], readingId: readingIds[product])
                    let claude = product == "claude" ? selected.data : previous.0
                    let codex = product == "codex" ? selected.data : previous.1
                    let completed = selected.data
                    var poll = self.autoStates[product] ?? AutoPollState()
                    poll.observe(completed, now: Date().timeIntervalSince1970)
                    poll.serverRetryAt = response.serverRetryAt
                    self.autoStates[product] = poll
                    self.saveAutoStates()
                    self.render(claude, codex, sampleProducts: [product],
                                readingIds: selected.id.map { [product: $0] } ?? [:])
                }
            }
        }
        if refreshAll, !handledByCodex { GitHubSync.shared.refreshNow(reader: remoteManualRefresh) }
        // Every path publishes visible state, including duplicate click, countdown and no products.
        if last == nil { render(LimitData(), LimitData()) }
        saveAutoStates()
        if !scheduled { panelCtrl.view.needsDisplay = true }
    }

    private func startCodexPublisher(live: Bool, scheduled: Bool, now: Double, refreshAll: Bool) -> Bool {
        guard live, productEnabled("codex") else { return false }
        let coordinating: Bool = GitHubSync.shared.ui.phase == .on
        if coordinating, !scheduled, let previous = c4LastManualRead, now - previous < 30 {
            c4CodexManualPhase = .cooldown(Int(ceil(30 - (now - previous)))); return false
        }
        var refresh = quotaState("codex")
        let currentId = scheduled ? readLocalAccountIds(products: ["codex"])["codex"] : nil
        if scheduled {
            let switched: Bool = currentId.map { (id: String) -> Bool in
                c4MirroredLocalId != nil && c4MirroredLocalId != id
            } ?? false
            if coordinating, now < c4NextCoordinationRead { return false }
            if !switched, now < scheduledAt("codex") { return false }
        }
        let admission = refresh.admitCoordination(now: now)
        guard case .start = admission, let ticket = refresh.flight else { return false }
        let sharedRefresh: Bool = coordinating && refreshAll && GitHubSync.shared.reserveRefresh()
        let finishRead: ((Bool) -> Void)? = sharedRefresh ? remoteManualRefresh?.trackRefresh() : nil
        quotaStates["codex"] = refresh
        if !scheduled { c4LastManualRead = now; c4CodexManualStartedAt = Date(timeIntervalSince1970: now); c4CodexManualPhase = .reading }
        // A B2 skip leaves the attempt untouched. A separate reader cadence stops
        // an already-due Auto state from rescheduling a GET every 50 milliseconds.
        c4NextCoordinationRead = coordinating ? now + 600 : 0
        let fixedInterval = interval, automatic = autoPollEnabled()
        let mirror = autoStates["codex"] ?? AutoPollState(), mirrorId = c4MirroredLocalId
        c4PollQueue.async { [weak self] () -> Void in
            guard let self = self else {
                if sharedRefresh { GitHubSync.shared.finishRefresh(completion: finishRead) }
                return
            }
            let ids = readLocalAccountIds(products: ["codex"])
            guard let localId = ids["codex"] else {
                _ = appendPollLog([["ev": "poll_skipped", "ts": Date().timeIntervalSince1970, "product": "codex", "reason": "no_login"]])
                DispatchQueue.main.async { () -> Void in
                    var state = self.quotaState("codex"); _ = state.complete(ticket, retryAfter: nil); self.quotaStates["codex"] = state
                    if !scheduled {
                        c4CodexManualPhase = .idle
                        if sharedRefresh { GitHubSync.shared.finishRefresh(completion: finishRead) }
                        else if !refreshAll { remoteManualRefresh?.request() }
                    }
                    self.saveAutoStates()
                }
                return
            }
            let initial = mirrorId == nil || mirrorId == localId ? mirror : AutoPollState()
            var state = c4ProductionStore.state(localId, initial: initial)
            if automatic && mirrorId == localId { state.poll.interval = mirror.interval }
            if !automatic { state.poll.interval = normalizedPollInterval(fixedInterval) }
            let passId = UUID()
            // Only the first coordinated read carries the click. C4's own stale
            // session recovery remains an ordinary background read.
            var firstRead: Bool = !scheduled
            var wrote: Bool = false
            func readForCoordination(_ callback: @escaping (SyncOutcome) -> Void) {
                let manual: Bool = firstRead && sharedRefresh
                // An ordinary Codex read can still update the cards. No button
                // reservation or extra GET is needed for this deferred-write read.
                let ordinaryRead: ((Bool) -> Void)?
                if firstRead, !sharedRefresh {
                    ordinaryRead = DispatchQueue.main.sync { () -> ((Bool) -> Void)? in
                        remoteManualRefresh?.trackRefresh()
                    }
                } else { ordinaryRead = nil }
                firstRead = false
                GitHubSync.shared.syncNow(mode: .full, deferWrite: true, passId: passId,
                                          manualRefresh: manual) { (outcome: SyncOutcome) -> Void in
                    ordinaryRead?(outcome.readable)
                    c4PollQueue.async { () -> Void in callback(outcome) }
                }
            }
            func writeForCoordination(_ callback: @escaping (SyncOutcome) -> Void) {
                wrote = true
                GitHubSync.shared.syncNow(mode: .writeOnly, passId: passId) { (outcome: SyncOutcome) -> Void in
                    c4PollQueue.async { () -> Void in callback(outcome) }
                }
            }
            let dependencies = C4TickDependencies(clock: { () -> Date in Date() },
                read: readForCoordination, writeOnly: writeForCoordination, save: { [weak self] (value: C4TickState) -> Bool in
                guard let self = self, c4ProductionStore.save(value, id: localId) else { return false }
                DispatchQueue.main.sync {
                    self.autoStates["codex"] = value.poll
                    self.c4MirroredLocalId = localId; UserDefaults.standard.set(localId, forKey: "c4AutoPollAccountId")
                    var refresh = self.quotaState("codex"); refresh.serverUntil = value.poll.serverRetryAt; self.quotaStates["codex"] = refresh
                    self.saveAutoStates()
                }
                return true
            }, fetch: { fetchCodex(live: true) }, emit: { event in
                _ = appendPollLog([event])
            }, armTimeout: { seconds, action in
                c4PollQueue.asyncAfter(deadline: .now() + seconds, execute: action)
            }, apply: { [weak self] result in
                guard let self = self else { return }
                DispatchQueue.main.sync {
                    guard productEnabled("codex"), self.quotaState("codex").flight == ticket,
                          self.quotaState("codex").generation == ticket.generation else { return }
                    let previous = self.last ?? (LimitData(present: false), LimitData(present: false))
                    if result.apiFresh {
                        c4CodexManualPhase = nil
                        if let plan = result.plan { UserDefaults.standard.set(plan, forKey: "codexPlan") }
                    }
                    let selected = cacheQuotaCompletion("codex", response: result, previous: previous.1,
                        previousId: readerLocalSnapshot.snapshot().ids["codex"], readingId: localId)
                    self.render(previous.0, selected.data, sampleProducts: ["codex"], readingIds: selected.id.map { ["codex": $0] } ?? [:])
                }
            }, retryableWriteFailure: { ["stale", "busy"].contains(GitHubSync.shared.writeFailure ?? "") },
               currentLocalId: { productEnabled("codex") ? readLocalAccountIds(products: ["codex"])["codex"] : nil },
               onDecision: { [weak self] decision, allowedAt in
                guard !scheduled, let self = self else { return }
                DispatchQueue.main.async {
                    let current = self.last ?? (LimitData(present: false), LimitData(present: false))
                    let views = displayedCardViews(current.0, current.1, now: Date())
                    let products = remoteManualProviderProducts(views: views, localIds: ["codex": localId], enabled: ["codex"], decisions: ["codex": decision])
                    c4CodexManualPhase = products.contains("codex") ? .checked(Date()) : allowedAt.map(RemoteManualPhase.pollAllowed) ?? .idle
                    self.panelCtrl.view.needsDisplay = true
                }
            }, fixedInterval: automatic ? nil : fixedInterval,
               syncPhase: { () -> SyncPhase in
                   if refreshAll, !coordinating { return .off }
                   return GitHubSync.shared.ui.phase
               })
            let controller = C4TickController(state: state, myId: GitHubSync.shared.machineId, localId: localId, dependencies: dependencies)
            self.c4ActiveController = controller
            // Keep the controller alive through its asynchronous phases and timeout.
            controller.tick(manual: !scheduled) { [weak self] () -> Void in
                if sharedRefresh {
                    GitHubSync.shared.finishRefresh(unwrittenPass: wrote ? nil : passId, completion: finishRead)
                }
                guard let self = self else { return }
                let poll: AutoPollState = controller.state.poll
                self.c4ActiveController = nil
                DispatchQueue.main.async { () -> Void in
                    var refresh = self.quotaState("codex")
                    _ = refresh.complete(ticket, retryAfter: poll.serverRetryAt); self.quotaStates["codex"] = refresh
                    self.c4NextCoordinationRead = GitHubSync.shared.ui.phase == .on ? Date().timeIntervalSince1970 + 600 : 0
                    if !scheduled, case .reading? = c4CodexManualPhase { c4CodexManualPhase = .failed }
                    self.saveAutoStates()
                    if let last = self.last { self.render(last.0, last.1) }
                }
            }
        }
        return true
    }

    @objc func refreshNow() { doRefresh(live: true) }   // user-initiated → live Codex

    func isDark() -> Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// Theme for the MENU-BAR strip specifically. The status-item button inherits the
    /// menu bar's *actual* appearance, which can be dark even under a Light system theme
    /// (a dark wallpaper turns the bar dark via vibrancy). Reading the button's own
    /// effectiveAppearance — not NSApp's — is what keeps the tray numbers legible.
    func isTrayDark() -> Bool {
        guard let a = statusItem?.button?.effectiveAppearance else { return isDark() }
        return a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    func limitsWithPollStatus(_ data: LimitData, product: String) -> LimitData {
        let state = quotaState(product)
        let next = state.nextAttempt(schedule: scheduledAt(product))
        var result = withPollStatus(data, state: autoStates[product], next: Date(timeIntervalSince1970: next))
        result.nextPollAt = Date(timeIntervalSince1970: next)
        result.serverRetryAt = state.serverUntil
        result.refreshInFlight = state.flight != nil
        result.permissionRequestInFlight = product == "claude" && claudeReadPermit != nil && claudeReadPermit?.isCancelled == false
        result.localRetryAt = state.localUntil
        return result
    }

    func render(_ claude: LimitData, _ codex: LimitData, sampleProducts: Set<String> = [],
                readingIds: [String: String] = [:]) {
        let claude = limitsWithPollStatus(selectedLimits(claude, product: "claude"), product: "claude")
        let codex = limitsWithPollStatus(selectedLimits(codex, product: "codex"), product: "codex")
        last = (claude, codex)
        if !sampleProducts.isEmpty {
            let previousIds = readerLocalSnapshot.snapshot().ids
            remoteAutoActivity.invalidate(products: Set(sampleProducts.filter { previousIds[$0] != readingIds[$0] }))
        }
        readerLocalSnapshot.update(local: (claude, codex), ids: readingIds, identityProducts: sampleProducts)
        let frame = applyTrayImage(claude, codex)
        if sampleProducts.contains("claude") { UsageHistory.shared.record(claude, product: "claude", acct: localHistoryKey("claude")) }
        if sampleProducts.contains("codex") { UsageHistory.shared.record(codex, product: "codex", acct: localHistoryKey("codex")) }
        let updated = [claude.asOf, codex.asOf].compactMap { $0 }.max()
        panelCtrl.update(claude: claude, codex: codex, interval: interval, updated: updated)
        if !sampleProducts.isEmpty { checkAlarms(claude, codex, views: frame.allViews) }
    }

    /// (Re)build just the menu-bar image — used by render() and by the update badge refresh.
    @discardableResult
    func applyTrayImage(_ claude: LimitData, _ codex: LimitData) -> RemoteAccountFrame {
        let frame = captureAccountFrame(claude, codex, now: Date())
        migrateProductSubscriptionPrices(frame.subscriptions ?? [])
        let previousFrame = REMOTE_ACCOUNT_FRAME
        REMOTE_ACCOUNT_FRAME = frame
        defer { REMOTE_ACCOUNT_FRAME = previousFrame }
        let menu = remoteMenuPresentation(views: frame.visibleViews, selected: menuAccountSelection(),
            language: appLang(), dark: isTrayDark(), now: frame.now, timeZone: .current, metrics: trayMetrics().map { $0.rawValue })
        statusItem.button?.toolTip = menu.tooltip
        if let cgImg = renderStrip([], dark: menu.dark, s: 2, badge: availableUpdate != nil), let btn = statusItem.button {
            let img = NSImage(cgImage: cgImg, size: NSSize(width: CGFloat(cgImg.width) / 2,
                                                           height: CGFloat(cgImg.height) / 2))
            img.isTemplate = false
            btn.image = img
            btn.title = ""
        }
        return frame
    }

    // MARK: Reset sounds

    func playSound(_ id: String) {
        guard let s = (RESET_SOUNDS + REACHED_SOUNDS).first(where: { $0.id == id }),
              let u = soundURL(s.file), let snd = NSSound(contentsOf: u, byReference: true) else { return }
        resetSound = snd
        snd.play()
    }

    /// Fires chimes on window rollover (reset) and a sad sound when a limit is first reached.
    func checkAlarms(_ claude: LimitData, _ codex: LimitData, views: [AccountView]) {
        let d = UserDefaults.standard
        func sessionReading(_ local: LimitData, product: String) -> (used: Double?, reset: Date?) {
            // The selected snapshot can supersede the local session with a weekly-only peer reading.
            let selected = views.first { $0.isLocal && $0.product == product }?.data ?? local
            guard selected.hasSessionWindow else { return (nil, nil) }
            return (local.session, local.sessionReset)
        }
        let claudeSession = sessionReading(claude, product: "claude")
        let codexSession = sessionReading(codex, product: "codex")
        // A reset is the moment a window rolls over — NOT merely "usage is 0". We require all of:
        //   • resets_at jumped forward (a new window boundary appeared),
        //   • we had actually used something in the old window (oldUsed > 0),
        //   • usage did not climb (newUsed <= oldUsed) — it drops to ~0 at a real reset.
        // So sitting at a constant level (including 0% while idle) never chimes, a slowly
        // creeping resets_at can't false-fire, and a genuine rollover chimes exactly once.
        var resetWins: [(rkey: String, ukey: String, date: Date?, used: Double?, is5h: Bool)] = [
            ("rst_c5", "use_c5", claudeSession.reset, claudeSession.used, true),
            ("rst_x5", "use_x5", codexSession.reset,  codexSession.used,  true),
            ("rst_c7", "use_c7", claude.weeklyReset,  claude.weekly,  false),
            ("rst_x7", "use_x7", codex.weeklyReset,   codex.weekly,   false),
        ]
        // A per-model weekly limit (e.g. Fable) is a weekly window too, so its rollover —
        // the moment that model becomes usable again — chimes with the weekly sound.
        // Keyed by model name so each model tracks its own window independently.
        if let s = claude.scoped {
            let k = s.name.lowercased()
            resetWins.append(("rst_cs_" + k, "use_cs_" + k, s.reset, s.percent, false))
        }
        var fired5 = false, fired7 = false
        for w in resetWins {
            guard let date = w.date else { continue }
            let newR = date.timeIntervalSince1970
            let oldR = d.double(forKey: w.rkey)
            let rolled = oldR > 0 && newR > oldR + 60
            if let newU = w.used {
                let oldU = d.double(forKey: w.ukey)          // 0 if never stored yet
                if soundBaseline, rolled, oldU > 0, newU <= oldU + 0.5 {
                    if w.is5h { fired5 = true } else { fired7 = true }
                }
                d.set(newU, forKey: w.ukey)
            }
            d.set(newR, forKey: w.rkey)
        }
        // A limit is "reached" when usage rounds to 100% (≥ 99.5, matching the shown %).
        // This is tracked via PERSISTED state (rch_*), so the alert survives app restarts
        // and fires once per crossing — including when the very first reading after launch
        // is already at the limit (e.g. it was hit while the app was closed). It never
        // re-alerts a state already recorded as reached. Crucially it does NOT depend on the
        // in-memory `soundBaseline`, so a restart can't silently swallow the alert.
        var reachWins: [(key: String, used: Double?)] = [
            ("rch_c5", claudeSession.used), ("rch_x5", codexSession.used),
            ("rch_c7", claude.weekly), ("rch_x7", codex.weekly),
        ]
        // ...including a per-model weekly limit, which is the one you actually hit first
        // when you lean on a single model — so running out of Fable chimes like any other.
        if let s = claude.scoped { reachWins.append(("rch_cs_" + s.name.lowercased(), s.percent)) }
        var firedReached = false
        for w in reachWins {
            // No reading (failed fetch) must not erase the recorded state — otherwise the
            // next successful reading would re-announce a limit that was already reached.
            guard let used = w.used else { continue }
            let nowR = used >= 99.5
            let wasR = d.bool(forKey: w.key)
            if nowR, !wasR { firedReached = true }
            d.set(nowR, forKey: w.key)
        }
        let firstReading = !soundBaseline
        soundBaseline = true
        if !firstReading {                                   // reset chimes need the in-memory baseline
            if fired5, d.bool(forKey: "sound5h") { playSound(sound5hId()) }
            else if fired7, d.bool(forKey: "sound7d") { playSound(sound7dId()) }
        }
        if firedReached, d.bool(forKey: "reachedOn") { playSound(reachedId()) }
    }

    // MARK: Updates

    @objc func checkForUpdate() {
        let v = panelCtrl.view
        // a manual check resets any prior download state
        v.about.checking = true; v.about.msg = .none; v.about.availVersion = nil; v.about.availURL = nil
        v.about.phase = .idle; v.about.dmgPath = nil; v.about.progress = 0
        v.resizeToContent()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = latestRelease()
            DispatchQueue.main.async {
                guard let self = self else { return }
                let v = self.panelCtrl.view
                v.about.checking = false
                if let (ver, url) = r {
                    if versionGreater(ver, APP_VERSION) {
                        v.about.availVersion = ver; v.about.availURL = url; v.about.msg = .none
                        self.availableUpdate = (ver, url)
                    } else {
                        v.about.msg = .upToDate
                        self.availableUpdate = nil
                    }
                } else {
                    v.about.msg = .checkFailed
                }
                self.refreshTray()
                v.resizeToContent()
            }
        }
    }

    /// Open the "What's new" screen, lazily loading the accumulated release notes.
    func showWhatsNew() {
        let v = panelCtrl.view
        v.scroll = 0
        if v.notes.isEmpty { v.notesLoading = true; v.notesError = "" }
        v.setMode(.whatsnew)
        v.needsDisplay = true
        if v.notes.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let ns = releaseNotesSince(APP_VERSION)
                DispatchQueue.main.async {
                    guard let v = self?.panelCtrl.view else { return }
                    v.notes = ns; v.notesLoading = false
                    v.resizeToContent(); v.needsDisplay = true
                }
            }
        }
    }

    /// Re-render the tray so the "update available" badge appears/clears promptly.
    func refreshTray() { if let (c, x) = last { applyTrayImage(c, x) } }

    /// Background update checking: once shortly after launch, then every 6 hours.
    func startUpdateChecks() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.autoCheck() }
        let t = Timer(timeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.autoCheck() }
        RunLoop.main.add(t, forMode: .common)
        updateTimer = t
    }

    /// Silent check; if a newer release exists, surface the tray badge + settings prompt.
    func autoCheck() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let r = latestRelease(), versionGreater(r.version, APP_VERSION) else { return }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.availableUpdate = (r.version, r.dmgURL)
                let v = self.panelCtrl.view
                if v.about.phase == .idle {        // don't disturb an in-progress download
                    v.about.availVersion = r.version; v.about.availURL = r.dmgURL
                    if v.mode == .settings { v.resizeToContent() }
                }
                self.refreshTray()
                if self.panelCtrl.isVisible { v.needsDisplay = true }
            }
        }
    }

    /// Step 1 — download the release .dmg with a live progress bar (does not install yet).
    func startDownload(_ urlStr: String) {
        guard let url = URL(string: urlStr) else { return }
        let v = panelCtrl.view
        v.about.phase = .downloading; v.about.progress = 0
        v.about.msg = .none; v.about.availVersion = nil
        v.resizeToContent(); v.needsDisplay = true
        let dl = UpdateDownloader()
        dl.onProgress = { [weak self] p in
            guard let self = self else { return }
            let v = self.panelCtrl.view
            v.about.progress = p
            if self.panelCtrl.isVisible { v.needsDisplay = true }
        }
        dl.onDone = { [weak self] fileURL in
            guard let self = self else { return }
            let v = self.panelCtrl.view
            var sizeOK = false
            if let f = fileURL, let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
               let sz = attrs[.size] as? Int, sz > 100_000 { sizeOK = true }
            if sizeOK, let f = fileURL {
                v.about.phase = .ready; v.about.dmgPath = f.path; v.about.progress = 1
                v.about.msg = .none
            } else {
                v.about.phase = .idle; v.about.msg = .downloadFailed
                if let u = self.availableUpdate { v.about.availVersion = u.version; v.about.availURL = u.url }
            }
            v.resizeToContent(); if self.panelCtrl.isVisible { v.needsDisplay = true }
            self.downloader = nil
        }
        downloader = dl
        dl.start(url)
    }

    /// Step 2 — swap the bundle from the downloaded .dmg via a detached helper, then relaunch.
    func installAndRelaunch() {
        let v = panelCtrl.view
        guard let dmg = v.about.dmgPath else { return }
        v.needsDisplay = true
        let appPath = Bundle.main.bundlePath
        let sp = NSTemporaryDirectory() + "ccl-update.sh"
        let script = """
        #!/bin/bash
        sleep 1.5
        DMG="\(dmg)"
        APP="\(appPath)"
        MP=$(/usr/bin/hdiutil attach "$DMG" -nobrowse -noverify 2>/dev/null | grep '/Volumes/' | sed -n 's/.*\\(\\/Volumes\\/.*\\)/\\1/p' | tail -1)
        SRC="$MP/Claude Codex Limits.app"
        if [ -n "$MP" ] && [ -d "$SRC" ]; then
          /bin/rm -rf "$APP"
          /bin/cp -R "$SRC" "$APP"
          /usr/bin/xattr -dr com.apple.quarantine "$APP" 2>/dev/null
          /usr/bin/hdiutil detach "$MP" >/dev/null 2>&1
          /usr/bin/open "$APP"
        fi
        /bin/rm -f "$DMG" "\(sp)"
        """
        try? script.write(toFile: sp, atomically: true, encoding: .utf8)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/bash"); p.arguments = [sp]
        try? p.run()
        NSApp.terminate(nil)
    }

    func setInterval(_ sec: TimeInterval) {
        UserDefaults.standard.set(sec == 0, forKey: "autoPoll")
        if sec != 0 {
            interval = normalizedPollInterval(sec)
            UserDefaults.standard.set(interval, forKey: "interval")
        }
        startTimer()
        panelCtrl.view.interval = interval
        publishAutoIntervals()
        if sec == 0 { scanActivity(); doRefresh(live: true, scheduled: true) }
        if let (c, x) = last { panelCtrl.update(claude: c, codex: x, interval: interval, updated: panelCtrl.view.updated) }
    }

    @objc func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp { showContextMenu(); return }
        guard let btn = statusItem.button else { return }
        if panelCtrl.isVisible { panelCtrl.hide() }
        else {
            if let (c, x) = last { panelCtrl.update(claude: c, codex: x, interval: interval, updated: panelCtrl.view.updated) }
            panelCtrl.show(below: btn)
            doRefresh(live: true, scheduled: true)   // Opening a panel is never explicit manual intent.
        }
    }

    func showContextMenu() {
        let m = NSMenu()
        let r = m.addItem(withTitle: tr("Обновить", "Refresh"), action: #selector(refreshNow), keyEquivalent: ""); r.target = self
        m.addItem(.separator())
        let li = m.addItem(withTitle: tr("Запускать при входе", "Launch at login"), action: #selector(toggleLogin), keyEquivalent: "")
        li.target = self; li.state = loginEnabled() ? .on : .off
        m.addItem(.separator())
        let q = m.addItem(withTitle: tr("Выйти", "Quit"), action: #selector(quit), keyEquivalent: "q"); q.target = self
        if let btn = statusItem.button {
            m.popUp(positioning: nil, at: NSPoint(x: 0, y: btn.bounds.height + 4), in: btn)
        }
    }

    @objc func toggleLogin() { setLoginEnabled(!loginEnabled()) }
    @objc func quit() { NSApp.terminate(nil) }
}

// MARK: - Single instance (flock) + launch

if CommandLine.arguments.contains("--preview") {
    var c = fetchClaude(); var x = fetchCodex(live: false); applyCache(&c, &x)
    let cP = (c, "claude_128.png"), xP = (x, "codex_128.png")
    writePreview([cP, xP], dark: true,  to: "/tmp/limits_preview_dark.png")
    writePreview([cP, xP], dark: false, to: "/tmp/limits_preview_light.png")
    writePreview([cP], dark: true, to: "/tmp/limits_preview_claude.png")   // single-product look
    writePreview([xP], dark: true, to: "/tmp/limits_preview_codex.png")
    // Synthetic tray demo for the v2.7 review: Codex has only a weekly reading (4%) → "4%"
    // on its own; Claude is not signed in → faint icon, no number.
    var cOut = LimitData(); cOut.present = true; cOut.auth = .loggedOut
    var xWeekly = LimitData(); xWeekly.present = true; xWeekly.weekly = 4   // weekly only, no session
    let demo = [(cOut, "claude_128.png"), (xWeekly, "codex_128.png")]
    writePreview(demo, dark: true,  to: "/tmp/limits_preview_demo_dark.png")
    writePreview(demo, dark: false, to: "/tmp/limits_preview_demo_light.png")
    print("preview written"); exit(0)
}

if CommandLine.arguments.contains("--panel-preview") {
    var c = fetchClaude(); var x = fetchCodex(live: false); applyCache(&c, &x)
    let s: CGFloat = 2
    func renderPanel(_ cl: LimitData, _ cx: LimitData, _ path: String) {
        let ph = panelMainHeight(cl, cx)
        guard let ctx = bitmapContext(Int(PANEL_W * s), Int(ph * s)) else { return }
        ctx.scaleBy(x: s, y: s)
        _ = drawPanel(ctx, size: CGSize(width: PANEL_W, height: ph),
                      claude: cl, codex: cx, interval: POLL_DEFAULT, updated: Date(), about: AboutState())
        guard let img = ctx.makeImage() else { return }
        let data = NSMutableData()
        if let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, img, nil)
            if CGImageDestinationFinalize(dest) { try? (data as Data).write(to: URL(fileURLWithPath: path)) }
        }
    }
    func savePNG(_ img: CGImage, _ path: String) {
        let data = NSMutableData()
        if let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, img, nil)
            if CGImageDestinationFinalize(dest) { try? (data as Data).write(to: URL(fileURLWithPath: path)) }
        }
    }
    var xAbsent = x; xAbsent.present = false
    var cAbsent = c; cAbsent.present = false
    renderPanel(c, x, "/tmp/panel_preview.png")
    renderPanel(c, xAbsent, "/tmp/panel_claude_only.png")
    renderPanel(cAbsent, x, "/tmp/panel_codex_only.png")
    // v2.7: the main panel with Claude "not signed in" (the tap-to-fix card)…
    var cOut = LimitData(); cOut.present = true; cOut.auth = .loggedOut
    renderPanel(cOut, x, "/tmp/panel_claude_loggedout.png")
    // …and the expanded "Connect Claude Code" walkthrough itself.
    let fixCopy = claudeFixStrings()
    let fixH = claudeFixHeight(fixCopy)
    if let ctx = bitmapContext(Int(PANEL_W * s), Int(fixH * s)) {
        ctx.scaleBy(x: s, y: s)
        _ = drawClaudeFix(ctx, size: CGSize(width: PANEL_W, height: fixH), copiedCmd: nil, copy: fixCopy)
        if let img = ctx.makeImage() { savePNG(img, "/tmp/panel_claude_fix.png") }
    }
    // and the same walkthrough with the install command showing its "copied" tick
    if let ctx = bitmapContext(Int(PANEL_W * s), Int(fixH * s)) {
        ctx.scaleBy(x: s, y: s)
        _ = drawClaudeFix(ctx, size: CGSize(width: PANEL_W, height: fixH), copiedCmd: CLAUDE_INSTALL_CMD, copy: fixCopy)
        if let img = ctx.makeImage() { savePNG(img, "/tmp/panel_claude_fix_copied.png") }
    }
    print("panel preview written"); exit(0)
}

if CommandLine.arguments.contains("--settings-preview") {
    let d = UserDefaults.standard
    let s5 = d.bool(forKey: "sound5h"); d.set(true, forKey: "sound5h")   // show one toggle on
    let about = AboutState()
    let s: CGFloat = 2, sh = settingsTotalHeight(about)
    if let ctx = bitmapContext(Int(PANEL_W * s), Int(sh * s)) {
        ctx.scaleBy(x: s, y: s)
        _ = drawSettings(ctx, size: CGSize(width: PANEL_W, height: sh), about: about)
        if let img = ctx.makeImage() {
            let data = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, img, nil)
                if CGImageDestinationFinalize(dest) { try? (data as Data).write(to: URL(fileURLWithPath: "/tmp/settings_preview.png")) }
            }
        }
    }
    d.set(s5, forKey: "sound5h")
    print("settings preview written"); exit(0)
}


/// Selftest stand-ins: no network, no Keychain. Everything the sync touches is injected.
struct OfflineSyncKeychain: SyncKeychain {
    func read() -> SyncKeychainRead { .missing }
    func write(_ token: String) -> SyncKeychainStatus { .failure(-1) }
    func delete() -> SyncKeychainStatus { .failure(-1) }
}
/// Reference storage lets a protocol value and the selftest observe the same in-memory token.
struct MemorySyncKeychain: SyncKeychain {
    private final class Storage {
        var token: String?
        init(_ token: String?) { self.token = token }
    }
    private let storage: Storage
    init(token: String?) { storage = Storage(token) }
    func read() -> SyncKeychainRead { storage.token.map { .token($0) } ?? .missing }
    func write(_ token: String) -> SyncKeychainStatus { storage.token = token; return .success }
    func delete() -> SyncKeychainStatus { storage.token = nil; return .success }
}
let OFFLINE_SYNC_HTTP: SyncHTTP = { _, _, _, _, _ in (0, nil, "selftest: network disabled", [:]) }

/// Selftest only: a scripted GitHub that records every request (never touches the network).
final class SelfTestHTTP {
    struct Call { let url: String; let method: String; let headers: [String: String]; var body: Data? = nil }
    private let lock = NSLock()
    private var _calls: [Call] = []
    var handler: (Call) -> SyncHTTPResult
    init(_ handler: @escaping (Call) -> SyncHTTPResult) { self.handler = handler }
    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
    func reset() { lock.lock(); _calls = []; lock.unlock() }
    var transport: SyncHTTP {
        return { url, method, headers, body, _ in
            let c = Call(url: url, method: method, headers: headers, body: body)
            self.lock.lock(); self._calls.append(c); self.lock.unlock()
            return self.handler(c)
        }
    }
}
/// Selftest only: an in-memory Keychain whose next reads can be scripted (e.g. `.timedOut`).
final class SelfTestKeychainStore {
    var token: String?
    var reads: [SyncKeychainRead] = []
    var readCount = 0, writes = 0, deletes = 0
    var deleteStatus: SyncKeychainStatus = .success
    init(_ token: String?) { self.token = token }
}
struct ScriptedSyncKeychain: SyncKeychain {
    let store: SelfTestKeychainStore
    func read() -> SyncKeychainRead {
        store.readCount += 1
        if !store.reads.isEmpty { return store.reads.removeFirst() }
        return store.token.map { .token($0) } ?? .missing
    }
    func write(_ token: String) -> SyncKeychainStatus { store.writes += 1; store.token = token; return .success }
    func delete() -> SyncKeychainStatus {
        store.deletes += 1
        if store.deleteStatus == .success || store.deleteStatus == .missing { store.token = nil }
        return store.deleteStatus
    }
}
extension GitHubSync {
    /// Selftest seam: the private URL gate of `gh` and the in-memory HTTP backoff.
    func selfTestGHStatus(_ path: String, token: String) -> Int { gh(path, token: token).status }
    var selfTestBackoffUntil: Date { backoffUntil }
    // Tests deliver captured timer callbacks on their original serial executor.
    var selfTestRefreshQueue: DispatchQueue { q }
    // Read on the sync queue, after the previously submitted button/login work.
    var selfTestRefreshSnapshot: (ui: SyncUIState, retry: (at: Double, work: DispatchWorkItem)?) {
        q.sync { () -> (ui: SyncUIState, retry: (at: Double, work: DispatchWorkItem)?) in
            (ui, authRetry)
        }
    }
    func selfTestWaitForQueue() -> Bool {
        let done = DispatchSemaphore(value: 0)
        q.async { done.signal() }
        return done.wait(timeout: .now() + 5) == .success
    }
}

// Selftest-only adapter: override every preferences operation reached by the
// actual AppKit draw/callback fixtures. No domain can fall through to disk.
import ObjectiveC
final class MemorySelfTestDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    private var registered: [String: Any] = [:]
    private var arguments: [String: Any] = [:]
    init() { super.init(suiteName: "ccl-memory-only-" + UUID().uuidString)! }
    func clear() { values = [:]; registered = [:]; arguments = [:] }
    override func object(forKey key: String) -> Any? { arguments[key] ?? values[key] ?? registered[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Int, forKey key: String) { values[key] = value }
    override func set(_ value: Double, forKey key: String) { values[key] = value }
    override func set(_ value: Float, forKey key: String) { values[key] = value }
    override func set(_ value: URL?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    override func url(forKey key: String) -> URL? { object(forKey: key) as? URL }
    override func register(defaults: [String: Any]) { registered.merge(defaults) { _, new in new } }
    override func dictionaryRepresentation() -> [String: Any] {
        registered.merging(values) { _, new in new }.merging(arguments) { _, new in new }
    }
    override func volatileDomain(forName name: String) -> [String: Any] {
        precondition(name == UserDefaults.argumentDomain, "selftest requested a real defaults domain")
        return arguments
    }
    override func setVolatileDomain(_ domain: [String: Any], forName name: String) {
        precondition(name == UserDefaults.argumentDomain, "selftest requested a real defaults domain")
        arguments = domain
    }
    override func persistentDomain(forName name: String) -> [String: Any]? {
        // AppKit queries the global domain while creating NSApplication. This
        // fixture has no persistent domains: every name resolves to RAM-only
        // emptiness, without super/CFPreferences or any disk fallback.
        return [:]
    }
    override func removePersistentDomain(forName name: String) {
        preconditionFailure("selftest persistent defaults mutation forbidden")
    }
    override func synchronize() -> Bool { true }
}
func installMemorySelfTestDefaults() -> MemorySelfTestDefaults {
    precondition(CommandLine.arguments.contains("--sync-selftest") || CommandLine.arguments.contains("--subscriptions-selftest"))
    let memory = MemorySelfTestDefaults()
    guard let getter = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults")) else {
        preconditionFailure("selftest cannot isolate UserDefaults.standard")
    }
    let replacement: @convention(block) (AnyObject) -> UserDefaults = { _ in memory }
    method_setImplementation(getter, imp_implementationWithBlock(replacement))
    precondition(UserDefaults.standard === memory, "standard preferences escaped the memory adapter")
    return memory
}

// Offline regression tests and fixture previews: no real credentials, logs, or settings writes.
if CommandLine.arguments.contains("--subscriptions-selftest") {
    let defaults = installMemorySelfTestDefaults()
    var prefs: [String: Any] = ["advanced": true, "advHistExpanded": false, "lang": "ru",
                               "monitor_claude": true, "monitor_codex": true, "autoPoll": false,
                               "interval": 1800, "autoPollState": try! JSONEncoder().encode([String: AutoPollState]())]
    func select(_ claude: Bool, _ codex: Bool) {
        prefs["monitor_claude"] = claude; prefs["monitor_codex"] = codex
        defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    }
    var appKitTailStarted = false, appKitOK = 0, appKitFailures = 0
    func check(_ ok: Bool, _ message: String) {
        print("\(ok ? "OK" : "FAIL") " + message)
        if appKitTailStarted {
            if ok { appKitOK += 1 } else { appKitFailures += 1 }
        } else if !ok { exit(1) } // Foundation setup still has dependent fixture unwraps.
    }
    func appKitBitmap(_ width: CGFloat, _ height: CGFloat, _ label: String) -> CGContext? {
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              let context = bitmapContext(Int(width), Int(height)) else {
            check(false, label + " bitmap allocation"); return nil
        }
        return context
    }
    // C6 m7: exercise creation and migration without touching the real home.
    do {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccl-data-permissions-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        for existing in [false, true] {
            let path = root.appendingPathComponent(existing ? "existing" : "new").path
            if existing {
                try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            }
            try ensurePrivateDataDirectory(path)
            let attributes = try fm.attributesOfItem(atPath: path)
            let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
            check(mode == 0o700, "C6 m7: \(existing ? "existing 0755" : "new") data directory becomes 0700")
        }
    } catch {
        check(false, "C6 m7: temporary data directory permissions: " + error.localizedDescription)
    }
    func reading(_ value: Double, _ at: Double, reset: Double = 1000000) -> LimitData {
        var d = LimitData(session: value, sessionReset: Date(timeIntervalSince1970: reset), asOf: Date(timeIntervalSince1970: at))
        d.apiFresh = true; return d
    }
    func observe(_ state: inout AutoPollState, _ value: Double, _ at: Double, reset: Double = 1000000) {
        state.begin(at); state.observe(reading(value, at, reset: reset), now: at)
    }
    var labelCases = 0
    for (lang, labels) in [("ru", ["15м", "30м", "1ч", "4ч"]), ("en", ["15m", "30m", "1h", "4h"])] {
        let enabled = ["claude": true, "codex": true]
        for (i, ci) in AUTO_STEPS.enumerated() {
            for (j, xi) in AUTO_STEPS.enumerated() {
                let expected = ci == xi ? [labels[i]] : ["Claude " + labels[i], "Codex " + labels[j]]
                check(autoPollLabelParts(auto: true, enabled: enabled, intervals: ["claude": ci, "codex": xi], lang: lang) == expected,
                      "Auto label \(lang): Claude=\(Int(ci)), Codex=\(Int(xi))")
                labelCases += 1
            }
            for product in ["claude", "codex"] {
                check(autoPollLabelParts(auto: true, enabled: [product: true], intervals: [product: ci], lang: lang) == [labels[i]],
                      "Auto label \(lang): \(product)-only \(Int(ci))")
                labelCases += 1
            }
        }
        check(autoPollLabelParts(auto: true, enabled: [:], intervals: [:], lang: lang) == [lang == "en" ? "no subscriptions" : "нет подписок"],
              "Auto label \(lang): both subscriptions off")
        check(autoPollLabelParts(auto: false, enabled: enabled, intervals: ["claude": 900, "codex": 14400], lang: lang).isEmpty,
              "Auto label \(lang): manual hides snapshot")
        check(autoPollLabelParts(auto: true, enabled: enabled, intervals: [:], lang: lang) == [labels[1]],
              "Auto label \(lang): missing states use 30 minutes")
        labelCases += 3
    }
    check(labelCases == 54, "54 independent RU/EN label fixtures")
    var auto = AutoPollState()
    observe(&auto, 10, 100000)
    check(auto.interval == 1800, "Auto first reading establishes a baseline at 30 minutes")
    observe(&auto, 12, 101800)
    check(auto.interval == 900, "Auto: ≥1 percentage point per 15 minutes switches to 15 minutes")
    observe(&auto, 12, 102700)
    check(auto.interval == 1800, "Auto first quiet window: 30 minutes")
    observe(&auto, 12.5, 104500)
    check(auto.interval == 3600, "Auto continued low usage: 1 hour")
    observe(&auto, 12.5, 108100)
    check(auto.interval == 14400, "Auto quiet for another hour: 4 hours")
    observe(&auto, 12.5, 122500)
    check(auto.interval == 14400, "Auto does not exceed 4 hours")
    var asleep = auto
    check(!asleep.localActivity([122501, 122501, 122501], now: 122600), "duplicate local events cannot wake Auto")
    check(!asleep.localActivity([120000, 120010, 120020], now: 122600), "old log history cannot wake Auto")
    check(asleep.localActivity([122510, 122520, 122530], now: 122600), "fresh local token events wake Auto")
    check(!asleep.due(123399) && asleep.due(123400), "local activity still respects the 15-minute floor")
    check(!auto.due(123400) && asleep.due(123400), "Claude and Codex schedules are independent")
    var restored = try! JSONDecoder().decode(AutoPollState.self, from: JSONEncoder().encode(auto))
    check(restored.due(123399, manual: true) && !restored.due(123500),
          "manual bypasses automatic schedule; admission cooldown is tested in the pure quota seam")
    observe(&auto, 30, 136900)
    check(auto.interval == 900, "active consumption restores 15-minute polling")
    observe(&auto, 2, 137800, reset: 1100000)
    check(auto.interval == 900, "limit reset establishes a new baseline without false activity")
    func observeBoth(_ state: inout AutoPollState, _ session: Double, _ weekly: Double, _ at: Double) {
        var d = reading(session, at)
        d.weekly = weekly; d.weeklyReset = Date(timeIntervalSince1970: 2000000)
        state.begin(at); state.observe(d, now: at)
    }
    var remoteWork = AutoPollState(); remoteWork.interval = 14400
    observe(&remoteWork, 40, 100000, reset: 103600)
    observe(&remoteWork, 5, 114400, reset: 121600)
    check(remoteWork.interval == 900, "Auto: a new window used since the expired one wakes a 4-hour schedule")
    var emptyWindow = AutoPollState(); emptyWindow.interval = 14400
    observe(&emptyWindow, 40, 100000, reset: 103600)
    observe(&emptyWindow, 0, 114400, reset: 121600)
    check(emptyWindow.interval == 14400, "Auto: an unused new window does not wake the schedule")
    var movedReset = AutoPollState(); movedReset.interval = 14400
    observe(&movedReset, 40, 100000, reset: 200000)
    observe(&movedReset, 45, 114400, reset: 200600)
    check(movedReset.interval == 14400, "Auto: a moved reset with the old window still open is not activity")
    var slowWeekly = AutoPollState(); slowWeekly.interval = 14400
    observeBoth(&slowWeekly, 10, 40, 100000)
    observeBoth(&slowWeekly, 10, 40.5, 114400)
    check(slowWeekly.interval == 3600, "Auto: slow weekly growth caps the schedule at 1 hour")
    var quietHour = AutoPollState(); quietHour.interval = 3600
    observeBoth(&quietHour, 10, 40, 100000)
    observeBoth(&quietHour, 10, 40, 103600)
    check(quietHour.interval == 14400, "Auto: no growth at 1 hour still sleeps for 4 hours")
    var cached = reading(50, 138700); cached.apiFresh = false
    auto.begin(138700); auto.observe(cached, now: 138730)
    check(auto.failed && auto.interval == 1800, "cached/rollout fallback backs off instead of posing as fresh API data")
    check(!auto.localActivity([138740, 138750, 138760], now: 138800) && auto.due(139630, manual: true),
          "manual bypasses error backoff; local activity does not")
    check(!restored.due(120000) && restored.due(120900, manual: true), "clock rollback preserves schedule while explicit intent bypasses it")
    check(POLL_CHOICES.map { $0.sec } == [900, 1800, 3600, 14400], "refresh choices: 15 minutes, 30 minutes, 1 hour, 4 hours")
    check([0.0, 60, 300, -1, 1200, .infinity, .nan].allSatisfy { normalizedPollInterval($0) == 1800 },
          "legacy and invalid intervals migrate to 30 minutes")
    check([900.0, 1800, 3600, 14400].allSatisfy { normalizedPollInterval($0) == $0 }, "valid intervals survive restart")
    prefs["interval"] = 14400
    select(true, true)
    check(storedPollInterval() == 14400 && defaults.double(forKey: "interval") == 14400,
          "saved four-hour manual interval remains valid without migration")
    prefs["interval"] = 1800
    select(true, true)
    let isolated = MemorySelfTestDefaults()
    check(productEnabled("claude", defaults: isolated) && productEnabled("codex", defaults: isolated),
          "missing preferences keep both products enabled")
    let root = NSTemporaryDirectory() + "ccl-subscriptions-" + UUID().uuidString
    isolatedSelfTestAssets = root + "/assets"
    let fm = FileManager.default
    let cp = root + "/.claude/projects/test/session.jsonl"
    let xp = root + "/.codex/sessions/test/rollout-test.jsonl"
    for path in [cp, xp] { try! fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true) }
    let stamp = ISO8601DateFormatter().string(from: Date())
    let cl = "{\"timestamp\":\"\(stamp)\",\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"model\":\"claude-opus-4-6\",\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}}\n"
    let cx = "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"input_tokens\":50,\"output_tokens\":10}}}}\n"
    try! cl.write(toFile: cp, atomically: true, encoding: .utf8)
    try! cx.write(toFile: xp, atomically: true, encoding: .utf8)
    var ix = UsageIndex()
    select(false, true)
    check(UsageLogs.scan(&ix, home: root) && ix.files[cp] == nil && ix.files[xp] != nil && ix.days["claude"] == nil,
          "Codex-only scan never indexes Claude logs")
    select(true, true)
    check(UsageLogs.scan(&ix, home: root) && ix.files[cp] != nil && ix.days["claude"] != nil,
          "re-enabling Claude resumes indexing")
    let oldOffset = ix.files[cp]!.size
    try! (cl + cl.replacingOccurrences(of: "m1", with: "m2")).write(toFile: cp, atomically: true, encoding: .utf8)
    select(false, true)
    check(!UsageLogs.scan(&ix, home: root) && ix.files[cp]!.size == oldOffset && ix.days["claude"] != nil,
          "disabled logs stop advancing; existing history is retained")
    select(true, false)
    check(UsageLogs.scan(&ix, home: root) && ix.files[cp]!.size > oldOffset,
          "re-enabled logs catch up from the retained offset")
    let c = LimitData(session: 25, weekly: 40, sessionReset: Date().addingTimeInterval(7200), weeklyReset: Date().addingTimeInterval(86400), asOf: Date())
    let x = LimitData(session: 15, weekly: 30, sessionReset: Date().addingTimeInterval(7200), weeklyReset: Date().addingTimeInterval(86400), asOf: Date())
    UsageLogs.shared.useForPreview(ix)
    let sync = GitHubSync(transport: OFFLINE_SYNC_HTTP, keychain: OfflineSyncKeychain(), defaults: defaults,
                          remotePath: root + "/remote.json", machineId: "subscription-test")
    select(true, true)
    var remote = (try! JSONSerialization.jsonObject(with: Data(sync.selfTestFile().utf8))) as! [String: Any]
    var machine = remote["machine"] as! [String: Any]
    machine["id"] = "another-machine"; remote["machine"] = machine
    let remoteFile = String(decoding: try! JSONSerialization.data(withJSONObject: remote), as: UTF8.self)
    sync.setRemoteForPreview(GitHubSync.merge(["machine-another-machine.json": remoteFile], excluding: sync.machineId))
    select(false, true)
    let payload = (try! JSONSerialization.jsonObject(with: Data(sync.selfTestFile().utf8))) as! [String: Any]
    let days = payload["days"] as! [String: Any]
    check(days["claude"] == nil && days["codex"] != nil, "sync upload excludes disabled subscription")
    // C2-01 (U2): «remote history cannot restore disabled subscription» is retired — remote usage of a visible account
    // survives a disabled local poll. Rewritten in Sources/RemoteLimitsC2SelfTests.swift (c2C201, registered below).
    check(!selectedLimits(c, product: "claude").present && advCards(c, x).map { $0.product } == ["codex"],
          "cached readings cannot restore disabled cards")
    check(!showMissingProduct(advCards(c, x)), "disabled Claude has no setup invitation")
    check(!fetchClaude().present, "disabled Claude returns before reading Keychain or API")
    select(true, false)
    check(!fetchCodex(live: true).present, "disabled Codex returns before reading credentials, logs or API")
    select(false, false)
    check(!UsageLogs.scan(&ix, home: root) && monitoringPaused() && advCards(c, x).isEmpty,
          "both subscriptions can be disabled")
    select(true, true)
    let enabledHeight = advancedHeight(c, x)
    select(false, true)
    check(advancedHeight(c, x) < enabledHeight, "single-subscription panel shrinks")
    SYNC_PREVIEW = SyncUIState()
    // MANUAL-REFRESH freeze2: synthetic bitmap fixtures, no runtime refresh paths.
    // All inputs below are RAM-only, SYNC_PREVIEW is set and history remains collapsed.
    // Date() affects display text only: no clock value can reach network/credentials/log scans.
    // Do not invoke callbacks, doRefresh, fetch*, NSWorkspace, or recovery alerts here.
    var manualImages = 0, manualChecks = 0
    func manualCheck(_ condition: Bool, _ label: String) {
        manualChecks += 1; check(condition, "Manual refresh UI: " + label)
    }
    // Pure policy/selection assertions. Closures count calls; they never launch a helper.
    do {
        var launches = 0, nativeCalls = 0, policies: [Bool] = []
        let permit = QuotaKeychainReadPermit(now: 1000)
        manualCheck(permit.admit(now: 1001, launch: { launches += 1 }), "explicit read permit admits once")
        manualCheck(!permit.admit(now: 1002, launch: { launches += 1 }) && launches == 1, "permit cannot be reused by another operation")
        let cancelled = QuotaKeychainReadPermit(now: 1000); cancelled.cancel()
        manualCheck(!cancelled.admit(now: 1001, launch: { launches += 1 }), "cancel before launch prevents RPC")
        let expired = QuotaKeychainReadPermit(now: 1000)
        manualCheck(!expired.admit(now: 1015, launch: { launches += 1 }), "permit expires at bounded deadline")
        permit.cancel(); manualCheck(permit.isCancelled, "in-flight adapter can observe cancellation")
        for (operation, mode, allowed) in [("read", "quiet", true), ("read", "interactive", true),
                                           ("update", "quiet", true), ("update", "interactive", false)] {
            let request = ClaudeQuotaHelperRequest.parse(["synthetic-helper", "--claude-quota-keychain-helper", operation, mode])
            manualCheck((request != nil) == allowed, "strict helper policy \(operation)/\(mode)")
            if let request = request {
                policies = []; nativeCalls = 0
                let result = quotaHelperInteraction(request, setAllowed: { policies.append($0); return true }, operation: { nativeCalls += 1; return 0 })
                manualCheck(result == 0 && policies == (mode == "interactive" ? [false, true] : [false]) && nativeCalls == 1,
                            "UI policy applied before injected operation")
                nativeCalls = 0
                manualCheck(quotaHelperInteraction(request, setAllowed: { _ in false }, operation: { nativeCalls += 1; return 0 }) == 70
                            && nativeCalls == 0, "UI-policy failure prohibits RPC")
            }
        }
        let noDate = LimitData(session: 0, weekly: 47)
        let failed = LimitData(error: "synthetic offline", auth: .expired)
        let selected = quotaSelectSnapshot(failed, previous: noDate)
        manualCheck(selected.session == 0 && selected.weekly == 47 && selected.asOf == nil
                    && selected.auth == .expired && selected.error == failed.error && !selected.apiFresh,
                    "production selector retains nil-date values including zero, current auth and failure")
        let newer = LimitData(session: 31, weekly: 47, asOf: Date(timeIntervalSince1970: 1000), error: "synthetic offline")
        manualCheck(quotaSelectSnapshot(newer, previous: noDate).asOf == newer.asOf,
                    "known observation wins over unknown date without fabricating timestamps")
        for issue in [QuotaCredentialIssue.readUnavailable, .readTimedOut, .invalidCredentials, .writeUnavailable, .cancelled] {
            let feedback = quotaRefreshFeedback(inFlight: false, serverUntil: nil, localUntil: 0, failed: true,
                authenticationRequired: true, dataAt: nil, nextAutomaticAt: nil, now: 1000, english: true, credentialIssue: issue)
            manualCheck(feedback.action != .allowKeychain, "only interaction-required exposes permission action: \(issue)")
        }
        // 3.4.1 (owner 2026-11-02): the local 30-second guard shows no countdown and
        // withholds Retry; server and Keychain waits keep their informative timers.
        for english in [false, true] {
            for failed in [false, true] {
                let guarded = quotaRefreshFeedback(inFlight: false, serverUntil: nil, localUntil: 1030, failed: failed,
                    authenticationRequired: false, dataAt: 900, nextAutomaticAt: nil, now: 1000, english: english)
                manualCheck(guarded.action == .none && guarded.actionTitle.isEmpty
                            && !guarded.status.contains("Повтор через") && !guarded.status.contains("Retry in"),
                            "3.4.1 local guard has no countdown (failed=\(failed), en=\(english))")
                let elapsed = quotaRefreshFeedback(inFlight: false, serverUntil: nil, localUntil: 1030, failed: failed,
                    authenticationRequired: false, dataAt: 900, nextAutomaticAt: nil, now: 1030, english: english)
                manualCheck(elapsed.action == (failed ? .retry : .none),
                            "3.4.1 Retry returns exactly when the local guard ends (failed=\(failed), en=\(english))")
            }
            let server = quotaRefreshFeedback(inFlight: false, serverUntil: 1600, localUntil: 1030, failed: true,
                authenticationRequired: false, dataAt: 900, nextAutomaticAt: nil, now: 1000, english: english)
            manualCheck(server.status == (english ? "Service allows retry in 10 min" : "Сервис разрешит повтор через 10 мин"),
                        "3.4.1 server wait keeps its countdown (en=\(english))")
            let keychain = quotaRefreshFeedback(inFlight: false, serverUntil: nil, localUntil: 1030, failed: true,
                authenticationRequired: false, dataAt: 900, nextAutomaticAt: nil, now: 1000, english: english,
                credentialIssue: .readInteractionRequired)
            manualCheck(keychain.status == (english ? "Keychain permission needed · retry in 30 s" : "Нужно разрешение · повтор через 30 с"),
                        "3.4.1 Keychain permission wait keeps its countdown (en=\(english))")
        }
    }
    // REMOTE-LIMITS C2 (Sources/RemoteLimitsC2SelfTests.swift): settings, money, history, reader_card_state. Runs before the
    // first AppKit use (NSApplication.shared below aborts in the remote-hands sandbox without WindowServer). Needs no AppKit.
    let remoteLimitsC2Failures = runRemoteLimitsC2SelfTests(defaults: defaults, select: select)
    select(false, true)   // the state the checks above left (single-subscription panel)
    check(remoteLimitsC2Failures == 0, "C2 remote-limits selftests (C2-01…C2-09)")
    check(runRemoteLimitsC3SelfTests() == 0, "C3 remote-limits model selftests (part A)")
    check(runRemoteLimitsC3BSelfTests() == 0, "C3 remote-limits model selftests (part B)")
    for lang in ["ru", "en"] {
        let en: Bool = lang == "en"
        let retry: String = en ? "No reply from GitHub. Retrying; or click Refresh." : "GitHub не ответил. Повторяем, можно нажать «Обновить»."
        let connecting: String = en ? "Connecting to GitHub…" : "Подключаемся к GitHub…"
        let expired: String = en ? "GitHub sign-in has expired. Sign in again." : "Вход в GitHub устарел. Войдите заново."
        let cases: [(String, String)] = [("response_unknown", retry), ("network_unavailable", retry),
            ("backoff", retry), ("renewing", connecting), ("lost_result", expired)]
        for (reason, expected) in cases {
            let message: String = githubAuthMessage(reason, language: lang)
            check(message == expected, "K349-43 exact GitHub copy " + lang + " " + reason)
        }
    }
    k349NoticeWidths(check)
    let k344Render = runRemoteLimitsC5SelfTests(check: check)
    runGitHubKeychain341OwnerSelfTests(check: check)
    runGitHubKeychain341AdapterSelfTests(check: check)
    let manualPreferences = prefs
    // Finish AppKit's one-time registration before measuring draw side effects.
    // The memory-only defaults adapter is already installed; no app delegate,
    // launch callback, event loop, refresh or recovery action is invoked here.
    let watchdog = AppKitSelfTestWatchdog.shared
    watchdog.begin("AppKit initialization / C3-10 preview directory")
    appKitTailStarted = true
    _ = NSApplication.shared
    _ = ctFont(11, .regular); _ = ctMono(11, .regular)
    let previewDir: URL
    do { previewDir = try c3PreviewDirectory() }
    catch {
        check(false, "C3-10 preview directory: " + error.localizedDescription)
        print("AppKit tail: \(appKitOK) OK / \(appKitFailures) FAIL")
        exit(1) // No output directory: dependent preview/manifest checks cannot run.
    }
    var previewFiles: [String] = []
    func save(_ context: CGContext, _ path: String) {
        let name = URL(fileURLWithPath: path).lastPathComponent
        let target = previewDir.appendingPathComponent(name)
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil) else {
            check(false, "preview allocation " + name); return
        }
        CGImageDestinationAddImage(destination, image, nil)
        let saved = CGImageDestinationFinalize(destination)
        check(saved, "preview " + target.path)
        if saved { previewFiles.append(name) }
    }
    check(runRemoteLimitsC3BPreviews(previewDir: previewDir, files: &previewFiles, check: check) == 209,
          "C3-10 209 C3-B preview scenes")
    check(runRemoteLimitsC5AppKitTests(previewDir: previewDir, files: &previewFiles, check: check) == 4,
          "C5-25/26 actual render checks and four mockup previews")
    k349PanelRefresh(check)
    k344Render(check)
    runRemoteSignInAppKitSelfTests(check: check)
    watchdog.begin("Manual refresh UI setup")
    let manualEncoder = JSONEncoder(); manualEncoder.outputFormatting = [.sortedKeys]
    let manualIndexBefore = try! manualEncoder.encode(UsageLogs.shared.snapshot())
    for lang in ["ru", "en"] {
        for advanced in [false, true] {
            for fixture in ["inflight-partial", "same-values-one-codex", "network-fallback",
                            "local-30s-one-claude", "server-wait-auth", "restore-one-codex",
                            "allow-keychain-one-claude", "cancel-keychain-one-claude", "write-denied-one-claude",
                            "idle-two", "missing-one", "missing-both", "off"] {
                watchdog.begin("Manual refresh UI \(fixture) \(lang) advanced=\(advanced)")
                prefs["lang"] = lang; prefs["advanced"] = advanced
                prefs["advHistExpanded"] = false
                prefs["interval"] = 1800
                // Cover both fixed and Auto without calling either schedule or a timer.
                prefs["autoPoll"] = fixture == "inflight-partial" || fixture == "server-wait-auth"
                let claudeOn = fixture != "off" && !fixture.hasSuffix("one-codex")
                let codexOn = fixture != "off" && !fixture.hasSuffix("one-claude")
                select(claudeOn, codexOn)
                let now = Date().timeIntervalSince1970
                var snapshot = LimitData(session: 31, weekly: 47,
                    sessionReset: Date(timeIntervalSince1970: now + 7200),
                    weeklyReset: Date(timeIntervalSince1970: now + 86400),
                    asOf: Date(timeIntervalSince1970: now - 1800))
                snapshot.nextPollAt = Date(timeIntervalSince1970: now + 1800)
                var success = snapshot
                success.asOf = Date(timeIntervalSince1970: now); success.apiFresh = true
                var cl = success, cx = success
                var expectedActions: Set<String> = []
                switch fixture {
                case "missing-one":
                    cl = LimitData(present: false)
                case "missing-both":
                    cl = LimitData(present: false); cx = LimitData(present: false)
                case "idle-two":
                    cl = snapshot; cx = snapshot
                case "inflight-partial":
                    cl = snapshot; cl.refreshInFlight = true
                case "same-values-one-codex":
                    // Same percentages, new successful observation: still a fresh response.
                    cx = quotaFallback(success, previous: snapshot)
                    manualCheck(cx.apiFresh && cx.asOf == success.asOf && cx.session == snapshot.session
                                && cx.weekly == snapshot.weekly && !cx.fromCache, "unchanged answer remains fresh")
                case "network-fallback", "local-30s-one-claude":
                    cl = quotaFallback(LimitData(error: "synthetic offline response"), previous: snapshot)
                    cl.nextPollAt = Date(timeIntervalSince1970: now + 3600)
                    if fixture == "local-30s-one-claude" { cl.localRetryAt = now + 30 }
                    else { expectedActions.insert("retryquota:claude") }
                    manualCheck(cl.asOf == snapshot.asOf && cl.session == snapshot.session
                                && cl.weekly == snapshot.weekly && cl.auth == .ok && !cl.apiFresh && cl.fromCache,
                                "network fallback preserves snapshot and auth")
                case "server-wait-auth":
                    let failure = LimitData(error: "synthetic HTTP 401", serverRetryAt: now + 600, auth: .expired)
                    cl = quotaFallback(failure, previous: snapshot)
                    cl.nextPollAt = Date(timeIntervalSince1970: now + 600)
                    expectedActions.insert("restorequota:claude")
                    manualCheck(cl.asOf == snapshot.asOf && cl.auth == .expired && cl.serverRetryAt == now + 600,
                                "server deadline is independent of confirmed auth failure")
                case "restore-one-codex":
                    cx = quotaFallback(LimitData(error: "synthetic HTTP 401", auth: .expired), previous: snapshot)
                    expectedActions.insert("restorequota:codex")
                case "allow-keychain-one-claude":
                    cl = quotaSelectSnapshot(LimitData(error: "synthetic interaction-required", credentialIssue: .readInteractionRequired, auth: .keychainError), previous: snapshot)
                    expectedActions.insert("allowquota:claude")
                case "cancel-keychain-one-claude":
                    cl = snapshot; cl.refreshInFlight = true; cl.permissionRequestInFlight = true
                    expectedActions.insert("cancelquota:claude")
                case "write-denied-one-claude":
                    cl = quotaSelectSnapshot(LimitData(error: "synthetic quiet update denied", credentialIssue: .writeUnavailable, auth: .keychainError), previous: snapshot)
                    expectedActions.insert("restorequota:claude")
                default: break
                }
                cl = selectedLimits(cl, product: "claude"); cx = selectedLimits(cx, product: "codex")
                let label = "\(fixture) \(lang) \(advanced ? "advanced" : "simple")"
                let dataBefore = [String(reflecting: cl), String(reflecting: cx)]
                let preferencesBefore = defaults.dictionaryRepresentation() as NSDictionary
                manualCheck(defaults.double(forKey: "interval") == 1800,
                            label + " fixture interval initialized before draw")
                for (enabled, data) in [(claudeOn, cl), (codexOn, cx)] where enabled {
                    let feedback = quotaFeedback(data, now: now)
                    manualCheck(feedback.dataAt == data.asOf?.timeIntervalSince1970
                                && feedback.nextAutomaticAt == data.nextPollAt?.timeIntervalSince1970,
                                label + " separate data/automatic timestamps")
                    let tooltip = quotaTooltip(data, now: now)
                    manualCheck(tooltip.contains(tr("Данные: ", "Data: ") + quotaTimestamp(feedback.dataAt))
                        && tooltip.contains(tr("Следующая автопопытка: ", "Next automatic attempt: ")),
                        label + " distinct timestamps in tooltip")
                    for value in [feedback.dataAt, feedback.nextAutomaticAt] {
                        let timestamp = quotaTimestamp(value)
                        manualCheck(timestamp.filter { $0 == ":" }.count <= 1, label + " timestamps have no seconds")
                    }
                    if data.credentialIssue == .writeUnavailable || data.credentialIssue == .readInteractionRequired {
                        manualCheck(tooltip.contains(feedback.status) && tooltip.count > feedback.status.count + 60,
                                    label + " full read/write explanation retained in tooltip")
                    }
                }
                if fixture == "local-30s-one-claude" {
                    let feedback = quotaFeedback(cl, now: now)
                    // 3.4.1: the local guard withholds Retry for 30 s without showing a countdown.
                    manualCheck(feedback.action == .none && feedback.actionTitle.isEmpty
                                && quotaCompactAction(feedback, data: cl, now: now).isEmpty
                                && cl.serverRetryAt == nil, label + " local 30-second guard shows no countdown")
                }
                if fixture == "server-wait-auth" {
                    let feedback = quotaFeedback(cl, now: now)
                    manualCheck(feedback.status == (lang == "ru" ? "Сервис разрешит повтор через 10 мин" : "Service allows retry in 10 min")
                                && feedback.action == .restoreAccess, label + " server wait retains restore action")
                }
                let height = mainPanelHeight(cl, cx)
                guard let image = appKitBitmap(PANEL_W * 2, height * 2, label) else { continue }
                image.scaleBy(x: 2, y: 2)
                let size = CGSize(width: PANEL_W, height: height)
                let hits = advanced
                    ? drawAdvanced(image, size: size, claude: cl, codex: cx, interval: 1800, updated: success.asOf, about: AboutState())
                    : drawPanel(image, size: size, claude: cl, codex: cx, interval: 1800, updated: success.asOf, about: AboutState())
                let quotaActions = hits.filter { $0.id.hasPrefix("retryquota:") || $0.id.hasPrefix("restorequota:") || $0.id.hasPrefix("allowquota:") || $0.id.hasPrefix("cancelquota:") }
                let actualActions = Set(quotaActions.map { $0.id })
                // A suspended drawing process can cross a display deadline; either side of
                // that boundary is valid. This never admits runtime work or skips isolation.
                if fixture == "local-30s-one-claude", Date().timeIntervalSince1970 >= cl.localRetryAt {
                    manualCheck(actualActions.isSubset(of: ["retryquota:claude"]), label + " elapsed local guard permits only this provider")
                } else {
                    manualCheck(actualActions == expectedActions, label + " exact provider actions")
                }
                let refreshHits = hits.filter { $0.id == "refresh" }
                let usesAdvanced = advanced && !advCards(cl, cx).isEmpty
                let expectedRefresh = CGRect(x: usesAdvanced ? 324 : 320, y: height - (usesAdvanced ? 45 : 38), width: 24, height: 24)
                manualCheck(refreshHits.count == 1 && refreshHits[0].rect == expectedRefresh,
                            label + " one 24x24 refresh in original header")
                guard let refresh = refreshHits.first, let gear = hits.first(where: { $0.id == "settings" }) else {
                    manualCheck(false, label + " header controls exist for dependent geometry checks"); continue
                }
                manualCheck(gear.rect.width == 24 && gear.rect.height == 24 && gear.rect.maxX < refresh.rect.minX,
                            label + " refresh right of settings without overlap")
                manualCheck(hits.allSatisfy { $0.rect.minX.isFinite && $0.rect.minY.isFinite
                    && $0.rect.minX >= 0 && $0.rect.maxX <= PANEL_W && $0.rect.minY >= 0 && $0.rect.maxY <= height },
                            label + " hit rectangles fit canvas")
                let presentProducts = [("claude", cl), ("codex", cx)].filter { productEnabled($0.0) && $0.1.present }
                var cardRects: [String: CGRect] = [:]
                if usesAdvanced {
                    var top: CGFloat = 58
                    for card in advCards(cl, cx) {
                        let baseline = 38 + card.rows.reduce(CGFloat(0)) { $0 + $1.height }
                            + CGFloat(max(0, card.rows.count - 1)) + card.noticeHeight
                        manualCheck(card.height == baseline + card.footerHeight,
                                    label + " Advanced card adds only the shared status/action footer")
                        cardRects[card.product] = CGRect(x: 15, y: height - top - card.height, width: 330, height: card.height)
                        top += card.height + 5
                    }
                } else {
                    let views = simpleCardViews(cl, cx)
                    let at = remoteRenderNow()
                    let layout = remoteSimplePanelLayout(views: views, now: at)
                    let heights = remoteSimplePanelHeights(views: views, now: at)
                    manualCheck(height == CGFloat(layout.windowHeight)
                                && height == CGFloat(heights.windowBaselineHeight + heights.headerExtra + heights.footerHeight),
                                label + " Simple baseline plus shared action footer and reserved second header line")
                    for (view, slot) in zip(views, layout.cards) {
                        // Layout slots use top-left coordinates; hits use AppKit's bottom-left.
                        let expectedCard = CGRect(x: slot.minX, y: height - slot.maxY, width: slot.width, height: slot.height)
                        cardRects[view.product] = expectedCard
                        let cardHitID = !view.data.present ? "settings"
                            : view.product == "claude" && (view.data.auth == .loggedOut || view.data.auth == .expired)
                            ? "claudefix" : view.product == "claude" ? "open:https://claude.ai/settings/usage"
                            : "open:https://chatgpt.com/codex/cloud/settings/analytics#usage"
                        manualCheck(hits.filter { $0.id == cardHitID && $0.rect != gear.rect }.map { $0.rect } == [expectedCard],
                                    label + " Simple whole-card or missing setup hit includes the reserved header line")
                    }
                }
                let footerHits = hits.filter { $0.id.hasPrefix("quotafeedback:") }
                let expectedFeedback = usesAdvanced ? advCards(cl, cx).filter { $0.footerHeight > 0 }.count : presentProducts.count
                manualCheck(footerHits.count == expectedFeedback, label + " feedback only in cards with a visible style-specific footer")
                for footer in footerHits {
                    let product = String(footer.id.dropFirst(14))
                    manualCheck(cardRects[product]?.contains(footer.rect) == true
                                && footer.rect.height == (usesAdvanced ? advCards(cl, cx).first { $0.product == product }?.footerHeight : CGFloat(remoteQuotaFooterHeight(advanced: false))),
                                label + " style-specific footer contained by own card")
                }
                for action in quotaActions {
                    let product = action.id.hasSuffix("claude") ? "claude" : "codex"
                    manualCheck(cardRects[product]?.contains(action.rect) == true && action.rect.height == 24,
                                label + " inline action inside its provider card")
                    let data = product == "claude" ? cl : cx
                    let caption = quotaCompactAction(quotaFeedback(data, now: now), data: data, now: now)
                    let captionWidth = ceil(lineWidth(CTLineCreateWithAttributedString(ctAttr(caption, ctFont(10, .medium), cg(ADV_LINK)))))
                    manualCheck(captionWidth <= action.rect.width - 8,
                                label + " full visible action caption fits without truncation")
                    manualCheck(action.tooltip?.contains(quotaFeedback(data, now: now).status) == true,
                                label + " action retains full status tooltip")
                    let center = CGPoint(x: action.rect.midX, y: action.rect.midY)
                    manualCheck(panelHit(at: center, hits: hits)?.id == action.id,
                                label + " inline action wins over whole-card hit")
                    manualCheck(!quotaActions.contains { $0.id != action.id && $0.rect.intersects(action.rect) },
                                label + " provider actions do not overlap")
                }
                manualCheck(!hits.contains { $0.id != "refresh" && !$0.id.hasPrefix("quotafeedback:") && $0.rect.intersects(refresh.rect) },
                            label + " header refresh clears other controls")
                manualCheck(!hits.contains { !claudeOn && ($0.id.hasSuffix(":claude") || $0.id == "claudefix")
                    || !codexOn && $0.id.hasSuffix(":codex") }, label + " disabled provider has no quota action")
                manualCheck(dataBefore[0] == String(reflecting: cl), label + " draw preserves Claude data")
                manualCheck(dataBefore[1] == String(reflecting: cx), label + " draw preserves Codex data")
                // Bridge both sides alike, including Data/NSNumber. Report keys only;
                // every key (including unexpected registrations) remains checked.
                let preferencesAfter = defaults.dictionaryRepresentation() as NSDictionary
                let beforeKeys = Set(preferencesBefore.allKeys.compactMap { $0 as? String })
                let afterKeys = Set(preferencesAfter.allKeys.compactMap { $0 as? String })
                manualCheck(beforeKeys == afterKeys, label + " draw preserves preference keys; changed: "
                            + beforeKeys.symmetricDifference(afterKeys).sorted().joined(separator: ","))
                for key in beforeKeys.union(afterKeys).sorted() {
                    let before = preferencesBefore.object(forKey: key) as? NSObject
                    let after = preferencesAfter.object(forKey: key) as? NSObject
                    manualCheck(before != nil && after != nil && before!.isEqual(after!),
                                label + " draw preserves preference: " + key)
                }
                save(image, "ccl-manual-refresh-\(fixture)-\(lang)-\(advanced ? "advanced" : "simple").png")
                manualImages += 1
            }
        }
    }
    manualCheck(manualImages == 52, "36 targeted plus 16 idle/missing/off RU/EN Simple/Advanced PNG fixtures")
    manualCheck(manualIndexBefore == (try! manualEncoder.encode(UsageLogs.shared.snapshot())), "draw preserves in-memory usage index")
    prefs = manualPreferences; select(prefs["monitor_claude"] as? Bool ?? true, prefs["monitor_codex"] as? Bool ?? true)
    print("Manual refresh UI fixtures: \(manualChecks) checks, \(manualImages) PNG")
    for lang in ["ru", "en"] {
        prefs["lang"] = lang
        for advanced in [false, true] {
            watchdog.begin("Subscription Settings \(lang) advanced=\(advanced)")
            prefs["advanced"] = advanced; select(false, true)
            let h = settingsTotalHeight(AboutState())
            guard let ctx = appKitBitmap(PANEL_W * 2, h * 2, "Subscription Settings \(lang)") else { continue }
            ctx.scaleBy(x: 2, y: 2)
            let hits = drawSettings(ctx, size: CGSize(width: PANEL_W, height: h), about: AboutState())
            let toggles = hits.filter { $0.id.hasPrefix("monitor:") }
            check(toggles.count == 2 && !toggles[0].rect.intersects(toggles[1].rect)
                  && hits.allSatisfy { $0.rect.minY >= 0 && $0.rect.maxY <= h },
                  "\(lang) advanced=\(advanced): both toggles and all controls fit")
            save(ctx, "ccl-subscriptions-settings-\(lang)-\(advanced).png")
            for bothOff in [false, true] {
                watchdog.begin("Subscription panel \(lang) advanced=\(advanced) paused=\(bothOff)")
                prefs["autoPoll"] = true
                select(false, !bothOff)
                let cl = selectedLimits(c, product: "claude"), cx = selectedLimits(x, product: "codex")
                let ph = mainPanelHeight(cl, cx)
                guard let pc = appKitBitmap(PANEL_W * 2, ph * 2, "Subscription panel \(lang)") else { continue }
                pc.scaleBy(x: 2, y: 2)
                let phits = advanced
                    ? drawAdvanced(pc, size: CGSize(width: PANEL_W, height: ph), claude: cl, codex: cx, interval: POLL_DEFAULT, updated: nil, about: AboutState())
                    : drawPanel(pc, size: CGSize(width: PANEL_W, height: ph), claude: cl, codex: cx, interval: POLL_DEFAULT, updated: nil, about: AboutState())
                check(phits.filter { $0.id.hasPrefix("iv") }.map { $0.id } == ["iv900", "iv1800", "iv3600", "iv14400", "iv0"],
                      "\(lang) advanced=\(advanced): all fixed intervals and Auto are clickable")
                check(phits.contains { $0.id == "settings" } && !phits.contains { $0.id == "claudefix" || $0.id.contains("claude.ai") },
                      "\(lang) advanced=\(advanced) paused=\(bothOff): Settings reachable; no Claude links")
                save(pc, "ccl-subscriptions-panel-\(lang)-\(advanced)-paused-\(bothOff).png")
            }
        }
    }
    // AppDelegate init reads only synthetic volatile interval/state. Never launch it,
    // call saveAutoStates (persistent defaults), scanActivity (real logs), or start timers.
    watchdog.begin("Auto restored AppDelegate/panel state")
    var startupClaude = AutoPollState(), startupCodex = AutoPollState()
    let runtimeNow = Date().timeIntervalSince1970
    startupClaude.interval = 14400; startupClaude.lastAttempt = runtimeNow - 400
    startupCodex.interval = 900; startupCodex.lastAttempt = runtimeNow - 400
    prefs["interval"] = 1800
    prefs["autoPollState"] = try! JSONEncoder().encode(["claude": startupClaude, "codex": startupCodex])
    prefs["autoPoll"] = true; prefs["lang"] = "ru"; select(true, true)
    let delegate = AppDelegate()
    _ = NSApplication.shared  // AppKit-only fixture panel; applicationDidFinishLaunching is never called.
    delegate.panelCtrl = PanelController()
    check(!delegate.panelCtrl.panel.canBecomeKey && !delegate.panelCtrl.panel.isKeyWindow,
          "ordinary popup startup does not acquire keyboard focus")
    delegate.publishAutoIntervals()
    check(delegate.panelCtrl.view.autoIntervals == ["claude": 14400, "codex": 900]
          && delegate.panelCtrl.view.needsDisplay && delegate.interval == 1800,
          "startup restored states publish a repaint independently of manual interval")
    if let oldCodex = delegate.autoStates["codex"], var activeClaude = delegate.autoStates["claude"] {
        delegate.panelCtrl.view.needsDisplay = false
        check(activeClaude.localActivity([runtimeNow - 300, runtimeNow - 200, runtimeNow - 100], now: runtimeNow),
              "local fixture activity changes sleeping Claude")
        delegate.autoStates["claude"] = activeClaude
        delegate.publishAutoIntervals()
        if var dueClaude = delegate.autoStates["claude"], var dueCodex = delegate.autoStates["codex"] {
            check(!dueClaude.due(runtimeNow) && !dueCodex.due(runtimeNow),
                  "synthetic local activity remains not-due at the fixed fixture clock")
        } else { check(false, "published Auto states exist for due checks") }
        check(delegate.panelCtrl.view.autoIntervals == ["claude": 900, "codex": 900]
              && delegate.panelCtrl.view.needsDisplay && !delegate.fetchingLimits
              && delegate.autoStates["codex"]?.interval == oldCodex.interval,
              "local activity publishes a repaint without invoking any refresh path")
        // Swift not-due wiring is reviewed statically only: doRefresh uses the real clock
        // and could fetch after a long pause/clock jump. The observe->save and scanActivity
        // callbacks use persistent defaults/real logs. Linux tests mock the real runtime paths.
        if var failedClaude = delegate.autoStates["claude"] {
            failedClaude.begin(runtimeNow)
            var badReading = reading(50, runtimeNow); badReading.apiFresh = false
            failedClaude.observe(badReading, now: runtimeNow)
            delegate.autoStates["claude"] = failedClaude
            delegate.publishAutoIntervals()
            check(delegate.panelCtrl.view.autoIntervals == ["claude": 1800, "codex": 900],
                  "observed backoff publishes its own interval while Codex stays unchanged")
        } else { check(false, "published Claude state exists for backoff checks") }
    } else { check(false, "startup Auto states exist for activity/backoff fixtures") }
    let fixtureUpdated = Date(timeIntervalSince1970: 100000)
    watchdog.begin("Auto footer/model checks")
    var autoImages = 0
    for lang in ["ru", "en"] {
        prefs["lang"] = lang; select(true, true)
        let prefix = lang == "en" ? "updated " : "обновлено "
        let error = lang == "en" ? "backing off after an error" : "пауза после ошибки"
        delegate.panelCtrl.view.updated = fixtureUpdated
        let summary = delegate.autoSummary()
        check(summary.contains(prefix + clockText(fixtureUpdated))
              && summary.components(separatedBy: "\n").contains { $0.hasPrefix("Claude Code:") && $0.contains(error) }
              && !summary.components(separatedBy: "\n").contains { $0.hasPrefix("Codex:") && $0.contains(error) },
              "\(lang) tooltip keeps timestamp and product-specific error")
        delegate.panelCtrl.view.updated = nil
        check(!delegate.autoSummary().contains(prefix), "\(lang) tooltip omits missing timestamp")
        select(false, true)
        check(!delegate.autoSummary().contains("Claude Code:"), "\(lang) tooltip filters disabled subscription")
        select(true, true)
        for advanced in [false, true] {
            watchdog.begin("Auto footer/tooltip \(lang) advanced=\(advanced)")
            func footer(_ updated: Date?, intervals: [String: TimeInterval] = ["claude": 900, "codex": 14400], manual: TimeInterval = 3600) -> (Data, [Hit])? {
                let preferencesBefore = defaults.dictionaryRepresentation() as NSDictionary
                guard let ctx = appKitBitmap(360, 40, "Auto footer \(lang)") else { return nil }
                ctx.clear(CGRect(x: 0, y: 0, width: 360, height: 40))
                let hits = drawPollFooter(ctx, size: CGSize(width: 360, height: 40), top: 8,
                                          interval: manual, updated: updated,
                                          autoIntervals: intervals, advanced: advanced)
                check(preferencesBefore.isEqual(defaults.dictionaryRepresentation() as NSDictionary),
                      "\(lang) advanced=\(advanced): footer repaint preserves Auto and saved interval")
                guard let bytes = ctx.data else { check(false, "Auto footer pixel storage exists"); return nil }
                return (Data(bytes: bytes, count: ctx.bytesPerRow * ctx.height), hits)
            }
            guard let (withTime, hits) = footer(fixtureUpdated), let (withoutTime, _) = footer(nil) else { continue }
            check(withTime == withoutTime, "\(lang) advanced=\(advanced): actual Auto footer has no timestamp ink")
            for (id, x, w) in [("iv900", 16.0, 40.0), ("iv1800", 56, 40), ("iv3600", 96, 40), ("iv14400", 136, 40), ("iv0", 176, 40), ("quit", 320, 24)] {
                check(hits.contains { $0.id == id && $0.rect == CGRect(x: x, y: 8, width: w, height: 24) },
                      "\(lang) advanced=\(advanced): \(id) footer hit geometry")
            }
            if let auto = hits.first(where: { $0.id == "iv0" }), let power = hits.first(where: { $0.id == "quit" }) {
                check(!auto.rect.intersects(power.rect), "\(lang) advanced=\(advanced): Auto and power never overlap")
            } else { check(false, "Auto/power hits exist for overlap checks") }
            prefs["autoPoll"] = false; select(true, true)
            guard let (manualTime, _) = footer(fixtureUpdated), let (manualNoTime, _) = footer(nil) else { continue }
            check(manualTime == manualNoTime && pollSelected(3600, manual: 3600) && !pollSelected(0, manual: 3600),
                  "\(lang) advanced=\(advanced): manual footer keeps selected interval without a global timestamp")
            guard let (fourHour, _) = footer(nil, manual: 14400) else { continue }
            check(fourHour != manualNoTime && pollSelected(14400, manual: 14400)
                  && !pollSelected(0, manual: 14400) && !pollSelected(3600, manual: 14400),
                  "\(lang) advanced=\(advanced): fixed four-hour slot is highlighted alone")
            check(!delegate.autoSummary().contains(prefix), "\(lang) manual tooltip retains prior timestamp behavior")
            prefs["autoPoll"] = true; select(true, true)
            check(pollSegments().filter { pollSelected($0.sec, manual: 1800, autoIntervals: [:]) }.map { $0.sec } == [0],
                  "\(lang) advanced=\(advanced): absent Auto state never invents an effective interval")
            let autoFixtures: [(String, TimeInterval, TimeInterval, Bool, Bool, Bool, [TimeInterval])] = [
                ("different", 900.0, 14400.0, true, true, true, [0.0, 900, 14400]),
                ("different-swapped", 14400, 900, true, true, true, [0, 900, 14400]),
                ("different-middle", 1800, 3600, true, true, true, [0, 1800, 3600]),
                ("different-middle-swapped", 3600, 1800, true, true, true, [0, 1800, 3600]),
                ("equal", 1800, 1800, true, true, true, [0, 1800]),
                ("equal-15", 900, 900, true, true, true, [0, 900]),
                ("backoff", 3600, 900, true, true, true, [0, 900, 3600]),
                ("paused", 900, 14400, false, false, true, [0]),
                ("paused-fixed", 900, 14400, false, false, false, []),
                ("single-claude-15", 900, 1800, true, false, true, [0, 900]),
                ("single-claude-30", 1800, 1800, true, false, true, [0, 1800]),
                ("single-claude-60", 3600, 1800, true, false, true, [0, 3600]),
                ("single-claude-240", 14400, 1800, true, false, true, [0, 14400]),
                ("single-codex-15", 1800, 900, false, true, true, [0, 900]),
                ("single-codex-30", 1800, 1800, false, true, true, [0, 1800]),
                ("single-codex-60", 1800, 3600, false, true, true, [0, 3600]),
                ("single-codex-240", 1800, 14400, false, true, true, [0, 14400]),
                ("manual-15", 900, 14400, true, true, false, [900]),
                ("manual-30", 900, 14400, true, true, false, [1800]),
                ("manual-60", 900, 14400, true, true, false, [3600]),
                ("manual-240", 900, 14400, true, true, false, [14400]),
                ("long", 1800, 900, true, true, true, [0, 900, 1800])
            ]
            for (fixture, ci, xi, claudeOn, codexOn, autoOn, expectedSelected) in autoFixtures {
                watchdog.begin("Auto UI \(fixture) \(lang) advanced=\(advanced)")
                prefs["advanced"] = advanced; prefs["autoPoll"] = autoOn; select(claudeOn, codexOn)
                let manual: TimeInterval = !autoOn && !expectedSelected.isEmpty ? expectedSelected[0] : 3600
                let snapshot = ["claude": ci, "codex": xi]
                check(Set(pollSegments().filter { pollSelected($0.sec, manual: manual, autoIntervals: snapshot) }.map { $0.sec }) == Set(expectedSelected),
                      "\(lang) advanced=\(advanced) \(fixture): exact Auto plus effective or fixed selection")
                let cl = selectedLimits(c, product: "claude"), cx = selectedLimits(x, product: "codex")
                let height = mainPanelHeight(cl, cx)
                func panelImage(_ intervals: [String: TimeInterval]) -> (CGContext, [Hit])? {
                    guard let ctx = appKitBitmap(720, height * 2, "Auto panel \(fixture) \(lang)") else { return nil }
                    ctx.scaleBy(x: 2, y: 2)
                    let size = CGSize(width: PANEL_W, height: height)
                    let hits = advanced
                        ? drawAdvanced(ctx, size: size, claude: cl, codex: cx, interval: manual,
                                       updated: fixtureUpdated, about: AboutState(), autoIntervals: intervals)
                        : drawPanel(ctx, size: size, claude: cl, codex: cx, interval: manual,
                                    updated: fixtureUpdated, about: AboutState(), autoIntervals: intervals)
                    return (ctx, hits)
                }
                guard let (image, panelHits) = panelImage(["claude": ci, "codex": xi]),
                      let auto = panelHits.first(where: { $0.id == "iv0" }),
                      let power = panelHits.first(where: { $0.id == "quit" }) else {
                    check(false, "Auto/power panel controls exist for \(fixture) \(lang)"); continue
                }
                let autoTooltip = auto.tooltip ?? ""
                if !claudeOn && !codexOn {
                    check(panelHits.filter { $0.id.hasPrefix("iv") }.allSatisfy {
                        $0.tooltip == (lang == "ru" ? "Нет включённых подписок" : "No subscriptions enabled")
                    }, "\(lang) advanced=\(advanced) \(fixture): all interval tooltips explain Off")
                } else if autoOn {
                    for (name, enabled, value) in [("Claude Code", claudeOn, ci), ("Codex", codexOn, xi)] {
                        check(autoTooltip.contains(name + " → " + pollAccessibleTitle(value)) == enabled,
                              "\(lang) advanced=\(advanced) \(fixture): Auto tooltip maps only enabled \(name)")
                        for segment in POLL_CHOICES {
                            guard let hit = panelHits.first(where: { $0.id == "iv\(Int(segment.sec))" }) else {
                                check(false, "Auto panel fixed segment \(Int(segment.sec)) exists"); continue
                            }
                            let tooltip = hit.tooltip ?? ""
                            check(tooltip.contains(name) == (enabled && segment.sec == value),
                                  "\(lang) advanced=\(advanced) \(fixture): \(name) appears only on its effective segment")
                        }
                    }
                }
                // Full cards include live countdown/pace calculations. Compare the actual
                // shared footer in isolation; keep the full-panel image for visual QA.
                guard let (bytes, _) = footer(fixtureUpdated, intervals: snapshot, manual: manual) else { continue }
                let nextFixtureInterval: [TimeInterval: TimeInterval] = [900: 1800, 1800: 3600, 3600: 14400, 14400: 900]
                guard let (changedBytes, _) = footer(fixtureUpdated, intervals: ["claude": nextFixtureInterval[ci]!,
                                                                               "codex": nextFixtureInterval[xi]!], manual: manual) else { continue }
                check(autoOn && (claudeOn || codexOn) ? bytes != changedBytes : bytes == changedBytes,
                      "\(lang) advanced=\(advanced) \(fixture): shared footer consumes only enabled Auto snapshot")
                let autoHit = auto.rect, powerHit = power.rect
                check(autoHit.minX == 176 && autoHit.width == 40 && powerHit.minX == 320
                      && !autoHit.intersects(powerHit) && autoHit.minY >= 0 && autoHit.maxY <= height,
                      "\(lang) advanced=\(advanced) \(fixture): full-panel footer bounds and fallback")
                save(image, "ccl-auto-ui-\(fixture)-\(lang)-advanced-\(advanced).png")
                autoImages += 1
            }
            prefs["autoPoll"] = true; select(true, true)
        }
    }
    check(autoImages == 88, "88 RU/EN Simple/Advanced Auto, Fixed and Off actual bitmap fixtures")
    // Auto legend, variant B (design/mockups/auto-poll-footer-2026-11-03): the actual
    // drawPollFooter with explicit views; geometry from the same autoLegendLayout it draws.
    watchdog.begin("Auto legend B")
    do {
        let savedPrefs = prefs
        defer { prefs = savedPrefs; defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain) }
        let legendNow = Date(timeIntervalSince1970: 1_791_820_800), legendZone = TimeZone(secondsFromGMT: 0)!   // 12.10 16:00
        func legendView(_ product: String, machine: String? = nil, age: TimeInterval = 600, interval: Int = 900) -> AccountView {
            var source: RemoteSource? = nil
            if let machine = machine {
                var published = RemoteSource(machineId: "legend-" + machine, machineName: machine)
                published.asOf = legendNow.addingTimeInterval(-age); published.lastSeenAt = legendNow
                published.interval = interval; published.mode = "auto"; published.status = "ok"
                source = published
            }
            let data = LimitData(session: 20, weekly: 40, asOf: legendNow.addingTimeInterval(-age), source: source)
            return AccountView(product: product, label: nil, historyKey: "legend-" + product + "-" + (machine ?? "local"),
                               caption: product, data: data, isLocal: machine == nil, tier: nil, usageDays: [:],
                               machines: [machine ?? "mac"], state: .fresh)
        }
        func legendFooter(_ views: [AccountView], _ intervals: [String: TimeInterval], png: String? = nil)
            -> (ctx: CGContext, hits: [Hit], lines: [AutoLegendLine])? {
            let frame = RemoteAccountFrame(now: legendNow, sync: ReaderSyncState(phase: .on, lastReadOkAt: legendNow),
                                           allViews: views, visibleViews: views, displayedViews: views)
            return withRemoteRenderScene(frame: frame, timeZone: legendZone, manual: .idle) { () -> (ctx: CGContext, hits: [Hit], lines: [AutoLegendLine])? in
                guard let ctx = appKitBitmap(720, 80, "Auto legend footer") else { return nil }
                ctx.scaleBy(x: 2, y: 2)
                ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.08, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 360, height: 40))
                let hits = drawPollFooter(ctx, size: CGSize(width: 360, height: 40), top: 8, interval: 1800, updated: nil,
                                          autoIntervals: intervals, advanced: advancedEnabled(), views: views)
                let model = remoteAutoFooter(views: views, enabled: Set(["claude", "codex"].filter { productEnabled($0) }),
                                             intervals: intervals, language: appLang(), now: legendNow, timeZone: legendZone)
                if let png = png { save(ctx, png) }
                return (ctx: ctx, hits: hits, lines: autoLegendLayout(model.legend, top: 8))
            }
        }
        // Any ink inside 218.5–317.5 × 8.5–31.5 pt (premultiplied RGBA, 2x).
        func zoneHasInk(_ ctx: CGContext) -> Bool {
            guard let base = ctx.data else { return false }
            let bytes = base.assumingMemoryBound(to: UInt8.self), row = ctx.bytesPerRow
            let ref = bytes + 17 * row + 437 * 4
            for y in 17..<63 {
                for x in 437..<635 {
                    let p = bytes + y * row + x * 4
                    if p[0] != ref[0] || p[1] != ref[1] || p[2] != ref[2] || p[3] != ref[3] { return true }
                }
            }
            return false
        }
        // (6)/(7): nothing past x 318, ≥5 pt between product name and value/source,
        // product name and value never shortened.
        func legendFits(_ lines: [AutoLegendLine], _ label: String) {
            for line in lines {
                let left: CGFloat = line.machine != nil ? line.dotRect.minX : line.valueRect.minX
                let inside = line.nameRect.minX >= 217.99 && line.valueRect.maxX <= 318.01
                let nameGap = left - line.nameRect.maxX >= 4.99
                let sourceGap = line.machine == nil || line.machineRect.maxX + 3.99 <= line.valueRect.minX
                check(inside && nameGap && sourceGap, label + " \(line.row.product): inside 218–318, name gap ≥5")
                check(line.name.string == line.row.name && line.value.string == line.row.value,
                      label + " \(line.row.product): product name and value are not shortened")
            }
        }
        for lang in ["ru", "en"] {
            let en = lang == "en"
            for advanced in [true, false] {
                let suffix = "\(lang)-\(advanced ? "advanced" : "simple")"
                prefs["lang"] = lang; prefs["advanced"] = advanced; prefs["autoPoll"] = true; select(false, true)
                let vps = legendView("claude", machine: "vps"), codexLocal = legendView("codex")
                let owner = [vps, codexLocal], ownerIntervals: [String: TimeInterval] = ["codex": 14400]
                // (1) Owner's case: two lines, only 4h lit.
                for claudeOn in [false, true] {
                    select(claudeOn, true)
                    let lit = pollSegments().map { $0.sec }.filter { pollSelected($0, manual: 1800, autoIntervals: ownerIntervals, views: owner) }
                    check(Set(lit) == Set<TimeInterval>([0, 14400]),
                          "Legend-1 \(suffix) claudeMonitor=\(claudeOn): only Auto and this Mac's 4h are lit")
                }
                select(false, true)
                guard let ownerDraw = legendFooter(owner, ownerIntervals, png: advanced ? "ccl-auto-legend-1-owner-\(lang).png" : nil) else {
                    check(false, "Legend-1 \(suffix) bitmap"); continue
                }
                let ownerLines = ownerDraw.lines
                let ownerValues: [String] = en ? ["15m", "4h"] : ["15м", "4ч"]
                check(ownerLines.count == 2 && ownerLines.first?.machine?.string == "vps" && ownerLines.last?.machine == nil
                      && ownerLines.map { $0.row.value } == ownerValues,
                      "Legend-1 \(suffix): Claude ●vps 15m, Codex 4h")
                check(ownerLines.count == 2 && abs(ownerLines[0].top - 8.5) < 0.01 && abs(ownerLines[1].top - 20) < 0.01,
                      "Legend-1 \(suffix): two lines at F+0.5 and F+12")
                let legendHit = ownerDraw.hits.first(where: { $0.id == "autolegend" })
                let autoTip = ownerDraw.hits.first(where: { $0.id == "iv0" })?.tooltip ?? ""
                let legendCopy = remoteAutoFooter(views: owner, enabled: ["codex"], intervals: ownerIntervals,
                                                  language: lang, now: legendNow, timeZone: legendZone).legendTooltip
                check(legendHit?.rect == CGRect(x: 218, y: 8, width: 100, height: 24) && legendHit?.tooltip == legendCopy,
                      "Legend \(suffix): tooltip zone 218–318 × 24 carries the legend copy")
                let overLegend = panelTooltip(at: CGPoint(x: 268, y: 20), hits: ownerDraw.hits)
                let overAuto = panelTooltip(at: CGPoint(x: 196, y: 20), hits: ownerDraw.hits)
                check(overLegend == legendCopy && overAuto == autoTip && !autoTip.isEmpty,
                      "Legend \(suffix): hover over legend and «А» resolves to their own non-empty tooltips")
                check(zoneHasInk(ownerDraw.ctx), "Legend-1 \(suffix): legend ink drawn in its zone")
                legendFits(ownerLines, "Legend-1 \(suffix)")
                // (2) Both own, same 30 min.
                select(true, true)
                if let same = legendFooter([legendView("claude"), codexLocal], ["claude": 1800, "codex": 1800],
                                           png: advanced ? "ccl-auto-legend-2-same-\(lang).png" : nil) {
                    let thirty = en ? "30m" : "30м"
                    check(same.lines.count == 2 && same.lines.allSatisfy { $0.machine == nil && $0.row.value == thirty },
                          "Legend-2 \(suffix): Claude 30m / Codex 30m")
                    legendFits(same.lines, "Legend-2 \(suffix)")
                } else { check(false, "Legend-2 \(suffix) bitmap") }
                // (3) Only Claude, one centred line.
                select(true, false)
                if let solo = legendFooter([legendView("claude")], ["claude": 900], png: advanced ? "ccl-auto-legend-3-solo-\(lang).png" : nil) {
                    check(solo.lines.count == 1 && abs((solo.lines.first?.top ?? 0) - 14.25) < 0.01,
                          "Legend-3 \(suffix): one line centred at F+6.25")
                    legendFits(solo.lines, "Legend-3 \(suffix)")
                } else { check(false, "Legend-3 \(suffix) bitmap") }
                // (4) Manual: no legend, no hit, no ink.
                select(false, true); prefs["autoPoll"] = false; select(false, true)
                if let manual = legendFooter(owner, ownerIntervals) {
                    check(!manual.hits.contains(where: { $0.id == "autolegend" }) && !zoneHasInk(manual.ctx),
                          "Legend-4 \(suffix): manual mode has no legend")
                } else { check(false, "Legend-4 \(suffix) bitmap") }
                prefs["autoPoll"] = true; select(false, true)
                // (5) Stale: time instead of the interval; (6) long machine names, also with a date.
                let cases: [(String, AccountView, String?)] = [
                    ("5-late", legendView("claude", machine: "vps", age: 3 * 3600), "13:00"),
                    ("5-old", legendView("claude", machine: "vps", age: 30 * 3600), "11.10"),
                    ("6-long", legendView("claude", machine: "macbook-pro-alexander"), nil),
                    ("6-long-old", legendView("claude", machine: "macbook-pro-alexander", age: 30 * 3600), "11.10")]
                for (name, remote, stamp) in cases {
                    guard let drawn = legendFooter([remote, codexLocal], ownerIntervals,
                                                   png: advanced ? "ccl-auto-legend-\(name)-\(lang).png" : nil),
                          let first = drawn.lines.first else { check(false, "Legend-\(name) \(suffix) bitmap"); continue }
                    if let stamp = stamp {
                        check(first.row.valueIsTime && first.value.string == stamp && first.row.tone != .fresh,
                              "Legend-\(name) \(suffix): data time \(stamp) replaces the interval")
                    }
                    if name.hasPrefix("6") {
                        let shown = first.machine?.string ?? ""
                        let tip = drawn.hits.first(where: { $0.id == "autolegend" })?.tooltip ?? ""
                        let shortened = shown != "macbook-pro-alexander" && shown.hasSuffix("…")
                        let fullNameKept = first.row.machine == "macbook-pro-alexander" && tip.contains("macbook-pro-alexander")
                        check(shortened && fullNameKept,
                              "Legend-\(name) \(suffix): only the machine name is shortened; full name in tooltip")
                    }
                    legendFits(drawn.lines, "Legend-\(name) \(suffix)")
                }
            }
        }
    }
    // Auth-copy regressions (tester): synthetic LimitData and pure bitmap draw only.
    // Never call AppDelegate refresh/scan/timers or infer I/O safety from not-due.
    watchdog.begin("Auth hints setup / recovery guards")
    let authNow = Date()
    var authChecks = 0, authImages = 0
    func authCheck(_ ok: Bool, _ message: String) {
        authChecks += 1; check(ok, "Auth hints: " + message)
    }
    func authReading(_ fixture: String) -> LimitData {
        var d = LimitData(session: 31, weekly: 47, sessionReset: authNow.addingTimeInterval(7200),
                          weeklyReset: authNow.addingTimeInterval(86400), asOf: authNow.addingTimeInterval(-60))
        switch fixture {
        case "age":
            d.asOf = authNow.addingTimeInterval(-14401)
            d.sessionReset = authNow.addingTimeInterval(1800) // valid at observation; stale solely by age
        case "network": d.asOf = authNow.addingTimeInterval(-1800); d.error = "offline fixture"
        case "reset":
            d.asOf = authNow.addingTimeInterval(-7200)
            d.sessionReset = authNow.addingTimeInterval(-3600)
            d.weeklyReset = authNow.addingTimeInterval(-3600) // both observed windows have ended
        case "weekly-only", "historical", "session-reset", "poll-failed":
            d.asOf = authNow.addingTimeInterval(fixture == "historical" ? -14401 : -7200)
            d.session = nil; d.sessionReset = nil
            d.weekly = 41; d.weeklyReset = d.asOf!.addingTimeInterval(84 * 3600)
            if fixture == "session-reset" {
                d.session = 100; d.sessionReset = authNow.addingTimeInterval(-3600)
            }
            if fixture == "poll-failed" {
                d.pollFailed = true; d.nextPollAt = authNow.addingTimeInterval(900)
                // No error string: a fallback snapshot still carries the failed poll fact.
            }
        case "no-asof": d.asOf = nil
        case "empty": d.session = nil; d.weekly = nil; d.asOf = nil
        case "expired": d.auth = .expired; d.asOf = authNow.addingTimeInterval(-7200)
        case "logout": d.auth = .loggedOut; d.asOf = authNow.addingTimeInterval(-7200)
        case "read-error": d.auth = .keychainError; d.asOf = authNow.addingTimeInterval(-7200)
        case "read-error-empty": d.auth = .keychainError; d.session = nil; d.weekly = nil; d.asOf = nil
        default: break
        }
        return d
    }
    // Fixed observation/time inputs: age and reset are independent of live failure/auth.
    var boundary = authReading("age")
    boundary.asOf = authNow.addingTimeInterval(-14400)
    authCheck(!isStale(boundary, authNow), "exactly four hours remains fresh")
    authCheck(isStale(authReading("age"), authNow), "four hours plus one second is stale")
    var oneReset = authReading("reset")
    oneReset.weeklyReset = authNow.addingTimeInterval(86400)
    authCheck(metricIsStale(oneReset, metric: "session", now: authNow)
              && !metricIsStale(oneReset, metric: "weekly", now: authNow) && !isStale(oneReset, authNow),
              "ended session does not pause valid weekly window")
    authCheck(isStale(authReading("reset"), authNow), "both ended windows pause the card")
    let historical = authReading("age")
    authCheck(snapshotWindowPace(used: historical.weekly, reset: historical.weeklyReset,
                                windowH: 168, asOf: historical.asOf) != nil,
              "age-stale valid observation still supports timestamped historical pace")
    let codexTarget = "open:https://chatgpt.com/codex/cloud/settings/analytics#usage"
    let claudeTarget = "open:https://claude.ai/settings/usage"
    for lang in ["ru", "en"] {
        prefs["lang"] = lang; select(true, true)
        let authStates: [AuthState] = [.ok, .loggedOut, .expired, .keychainError]
        let badges = lang == "ru" ? ["данные устарели", "нет входа", "вход истёк", "нет доступа"]
                                  : ["stale data", "signed out", "sign-in expired", "read failed"]
        for (i, auth) in authStates.enumerated() {
            authCheck(limitAuthBadge(auth) == badges[i], "\(lang) classified badge \(i)")
            for product in ["claude", "codex"] {
                authCheck(limitCanFix(product: product, auth: auth) ==
                          (product == "claude" && (auth == .loggedOut || auth == .expired)),
                          "\(lang) \(product) recovery guard \(i)")
            }
        }
        let missingNotice = lang == "ru" ? "Нет свежих данных · темп не считаем" : "No fresh data · pace paused"
        authCheck(limitPausedNotice(asOf: nil) == missingNotice, "\(lang) missing timestamp is explicit")
        let missingRow = AdvRow(limit: nil, kind: .stale, credits: nil)
        authCheck(advVerdict(missingRow, asOf: nil) == missingNotice, "\(lang) stale row never invents Date()")
        for advanced in [false, true] {
            for both in [false, true] {
                let fixtures = [("codex", "age"), ("codex", "network"), ("codex", "reset"),
                                ("codex", "no-asof"), ("codex", "empty"), ("claude", "expired"),
                                ("claude", "logout"), ("claude", "read-error"), ("claude", "age"),
                                ("claude", "read-error-empty"), ("codex", "both-expired"), ("codex", "both-logout"),
                                ("codex", "weekly-only"), ("codex", "historical"),
                                ("codex", "session-reset"), ("codex", "poll-failed")]
                for (product, fixture) in fixtures {
                    watchdog.begin("Auth hints \(product) \(fixture) \(lang) advanced=\(advanced) both=\(both)")
                    let combined = fixture.hasPrefix("both-")
                    if combined && !both { continue }
                    prefs["advanced"] = advanced; prefs["autoPoll"] = false
                    select(both || product == "claude", both || product == "codex")
                    let sample = authReading(combined ? "age" : fixture)
                    let companion = authReading(combined ? String(fixture.dropFirst(5)) : "fresh")
                    let cl = selectedLimits(product == "claude" ? sample : companion, product: "claude")
                    let cx = selectedLimits(product == "codex" ? sample : authReading("fresh"), product: "codex")
                    let cachedBeforeDraw = [String(reflecting: cl), String(reflecting: cx)]
                    let cards = advCards(cl, cx)
                    guard let card = cards.first(where: { $0.product == product }) else {
                        authCheck(false, "\(lang) \(product)/\(fixture): quota card exists"); continue
                    }
                    let recover = product == "claude" && (fixture == "expired" || fixture == "logout")
                    let label = "\(lang) advanced=\(advanced) both=\(both) \(product)/\(fixture)"
                    let failedFresh = fixture == "network" || fixture == "poll-failed"
                    let snapshotFresh = failedFresh || fixture == "weekly-only" || fixture == "session-reset"
                    let expectedNoticeHeight: CGFloat = recover ? 38 : ["no-asof", "empty", "read-error", "read-error-empty"].contains(fixture) ? 19 : 0
                    authCheck(card.paused == !snapshotFresh && card.noticeHeight == expectedNoticeHeight,
                              label + " only necessary missing/auth notices retain their height")
                    if failedFresh {
                        authCheck(card.rows.filter { $0.limit != nil }.allSatisfy {
                            $0.kind == ($0.limit?.used == nil ? .inactive : .full)
                        }, label + " fresh failed fetch retains full reported windows and an inactive empty session")
                    }
                    if ["weekly-only", "historical", "session-reset", "poll-failed"].contains(fixture) {
                        guard let weeklyRow = card.rows.first(where: { $0.limit?.id == "weekly" }) else {
                            authCheck(false, label + " weekly row exists for forecast checks"); continue
                        }
                        let pace = weeklyRow.limit?.pace
                        authCheck(weeklyRow.kind == .full && pace?.used == 41 && pace?.planPct == 50
                                  && pace?.projectedPct == 82 && pace?.elapsedH == 84,
                                  label + " 41% at half-week projects 82% from asOf, independent of current age")
                        authCheck(limitSnapshotNotice(sample).isEmpty
                                  && quotaTooltip(sample).contains((lang == "ru" ? "Данные: " : "Data: ") + quotaTimestamp(sample.asOf?.timeIntervalSince1970)),
                                  label + " historical/current forecast keeps observation time in tooltip without a verbose notice")
                        if fixture == "session-reset" {
                            authCheck(card.rows.first { $0.limit?.id == "session" }?.kind == .stale
                                      && metricIsStale(sample, metric: "session", now: authNow)
                                      && !metricIsStale(sample, metric: "weekly", now: authNow),
                                      label + " 100% ended session is muted without muting the week")
                        } else {
                            // 3.4.1: Claude keeps an empty session row; Codex without a session value has none.
                            let emptySession = card.rows.contains(where: { $0.limit?.id == "session" && $0.limit?.used == nil })
                            let anySession = card.rows.contains(where: { $0.limit?.id == "session" })
                            authCheck((product == "codex" ? !anySession : emptySession) && sample.session == nil,
                                      label + " empty session (Claude row, Codex none) never blocks weekly forecast")
                        }
                    }
                    let nextClock = DateFormatter(); nextClock.dateFormat = "HH:mm"
                    let failedAction = fixture == "poll-failed"
                        ? (lang == "ru" ? "Сбой · повтор в " : "Failed · retry at ") + nextClock.string(from: sample.nextPollAt!)
                        : (lang == "ru" ? "Сбой · повтор по расписанию" : "Failed · scheduled retry")
                    if fixture == "poll-failed" {
                        authCheck(sample.error == nil && sample.pollFailed && sample.auth == .ok
                                  && limitRetryNotice(sample) == (lang == "ru" ? "повтор в " : "retry at ")
                                      + nextClock.string(from: sample.nextPollAt!),
                                  label + " failed state without invented reason includes next attempt")
                    }
                    let copy = limitSimpleStaleCopy(sample, product: product)
                    let expectedAction = recover ? (lang == "ru" ? "Вход устарел · Как починить?" : "Sign-in expired · How to fix?")
                        : (failedFresh ? failedAction
                           : (sample.asOf == nil ? (lang == "ru" ? "темп не считаем" : "pace paused")
                                                : (lang == "ru" ? "обновите данные" : "refresh data")))
                    authCheck(copy.action == expectedAction, label + " recovery versus refresh copy")
                    if sample.asOf == nil {
                        authCheck(copy.snapshot == (lang == "ru" ? "Нет свежих данных" : "No fresh data")
                                  && limitPausedNotice(asOf: sample.asOf) == missingNotice,
                                  label + " nil date stays nil")
                    }
                    if sample.session == nil && sample.weekly == nil {
                        authCheck(pctText(sample.session) == "—" && pctText(sample.weekly) == "—",
                                  label + " missing percentages are dashes, never invented 0%")
                    }
                    if product == "codex" {
                        authCheck(sample.auth == .ok && isStale(sample, authNow) == !snapshotFresh
                                  && (snapshotFresh && !failedFresh || limitDataBadge(sample) == (failedFresh
                                      ? (lang == "ru" ? "сбой обновления" : "update failed")
                                      : (lang == "ru" ? "данные устарели" : "stale data"))),
                                  label + " Codex freshness/failure never invents expired auth")
                    }
                    let height = mainPanelHeight(cl, cx)
                    guard let image = appKitBitmap(720, height * 2, label) else { continue }
                    image.scaleBy(x: 2, y: 2)
                    let size = CGSize(width: PANEL_W, height: height)
                    let hits = advanced
                        ? drawAdvanced(image, size: size, claude: cl, codex: cx, interval: 1800, updated: nil, about: AboutState())
                        : drawPanel(image, size: size, claude: cl, codex: cx, interval: 1800, updated: nil, about: AboutState())
                    guard let afterDraw = advCards(cl, cx).first(where: { $0.product == product }) else {
                        authCheck(false, label + " quota card remains after draw"); continue
                    }
                    authCheck([String(reflecting: cl), String(reflecting: cx)] == cachedBeforeDraw
                              && afterDraw.data.session == sample.session && afterDraw.data.weekly == sample.weekly
                              && afterDraw.data.asOf == sample.asOf && afterDraw.data.auth == sample.auth,
                              label + " cached model values retained after actual draw")
                    authCheck(hits.contains { $0.id == "claudefix" } == (recover || combined),
                              label + " actual draw recovery target")
                    if product == "codex" || both {
                        authCheck(hits.contains { $0.id == codexTarget }, label + " actual Codex URL retained")
                    }
                    if product == "claude" && !recover || product == "codex" && both && !combined {
                        authCheck(hits.contains { $0.id == claudeTarget }, label + " ordinary Claude URL retained")
                    }
                    if combined {
                        guard let fix = hits.first(where: { $0.id == "claudefix" }),
                              let codex = hits.first(where: { $0.id == codexTarget }),
                              let claudeCard = cards.first(where: { $0.product == "claude" }),
                              let codexCard = cards.first(where: { $0.product == "codex" }) else {
                            authCheck(false, label + " recovery controls and both cards exist"); continue
                        }
                        let fixRect = fix.rect, codexRect = codex.rect
                        if advanced {
                            // Cards start at y=58 in the unified panel, without the former 38pt wrapper.
                            let claudeBounds = CGRect(x: 15, y: height - 58 - claudeCard.height,
                                                      width: 330, height: claudeCard.height)
                            let codexBounds = CGRect(x: 15, y: claudeBounds.minY - 5 - codexCard.height,
                                                     width: 330, height: codexCard.height)
                            authCheck(fixRect == claudeBounds && codexBounds.contains(codexRect)
                                      && !fixRect.intersects(codexBounds) && claudeCard.noticeHeight == 38,
                                      label + " recovery hit belongs only to Claude card")
                        } else {
                            authCheck(fixRect.maxX <= PANEL_W / 2 && codexRect.minX >= PANEL_W / 2,
                                      label + " recovery hit belongs only to Claude card")
                        }
                        authCheck(limitSimpleStaleCopy(companion, product: "claude").action ==
                                  (lang == "ru" ? "Вход устарел · Как починить?" : "Sign-in expired · How to fix?"),
                                  label + " both paused cards keep separate product copy")
                    }
                    authCheck(hits.allSatisfy { $0.rect.minY >= 0 && $0.rect.maxY <= height },
                              label + " actual hit bounds")
                    // Keep full panels as PNG for QA; do not compare time-dependent card bitmaps.
                    save(image, "ccl-auth-hints-\(product)-\(fixture)-\(lang)-advanced-\(advanced)-both-\(both).png")
                    authImages += 1
                }
            }
        }
        select(true, true)
        authCheck(advCards(authReading("fresh"), authReading("fresh")).allSatisfy {
            !$0.paused && $0.noticeHeight == 0 && limitSnapshotNotice($0.data).isEmpty
        }, "\(lang) fresh cards have no verbose snapshot notice or empty notice row")
    }
    authCheck(authImages == 120, "120 RU/EN Simple/Advanced actual bitmap fixtures, including 32 FRESH-4H panels")
    print("Auth hint fixtures: \(authChecks) checks, \(authImages) PNG")
    // Actual Settings/main auth draw matrix. History remains collapsed because
    // expanded draw uses the production shared sync; the explicit merge regression
    // above covers synthetic history through its injected GitHubSync instance.
    watchdog.begin("GitHub Settings/main setup")
    var githubImages = 0
    let cachedIndexEncoder = JSONEncoder(); cachedIndexEncoder.outputFormatting = [.sortedKeys]
    for lang in ["ru", "en"] {
        let en = lang == "en"
        prefs["lang"] = lang; prefs["advHistExpanded"] = false
        let cases: [(String, SyncUIState, String?)] = [
            ("healthy", SyncUIState(phase: .on, authState: "healthy", login: "fixture-account"), nil),
            ("legacy-healthy", SyncUIState(phase: .on, login: "fixture-legacy"), nil),
            ("renewing", SyncUIState(phase: .on, authState: "renewing", authReason: "renewing", keychainItemLeft: true, login: "fixture-account"),
             en ? "Connecting to GitHub…" : "Подключаемся к GitHub…"),
            ("storage-locked", SyncUIState(phase: .on, authState: "temporarilyUnavailable", authReason: "locked", keychainItemLeft: true, login: "fixture-account"),
             en ? "Keychain needs permission. Click Retry Keychain access, then choose “Always Allow” in the “security” prompt" : "Связке ключей нужно разрешение. Нажмите «Повторить доступ к Связке ключей» и в окне «security» нажмите «Разрешать всегда»"),
            ("identity-pending", SyncUIState(phase: .on, authState: "temporarilyUnavailable", authReason: "identity_unavailable", keychainItemLeft: true, login: "fixture-account"),
             en ? "Sign-in is saved; waiting for GitHub verification." : "Вход сохранён; ждём проверки GitHub."),
            ("cleanup-pending", SyncUIState(phase: .off, authState: "signedOut", authReason: "cleanup_pending", keychainItemLeft: true),
             en ? "Signed out here; secure-storage cleanup is pending. Retrying automatically." : "Вход на этом компьютере отключён; очистка хранилища ещё не завершена. Повторим автоматически."),
            ("terminal", SyncUIState(phase: .revoked, authState: "actionRequired", authReason: "lost_result", keychainItemLeft: true, login: "fixture-account"),
             en ? "GitHub sign-in has expired. Sign in again." : "Вход в GitHub устарел. Войдите заново.")
        ]
        for (name, inputState, expectedCopy) in cases {
            var state = inputState
            if state.phase == .off { state.error = expectedCopy }
            else { state.lastError = expectedCopy }
            SYNC_PREVIEW = state
            check(syncWarning(state) == expectedCopy, "GitHub \(lang) \(name) exact truthful localized notice")
            for advanced in [false, true] {
                watchdog.begin("GitHub \(name) \(lang) advanced=\(advanced)")
                prefs["advanced"] = advanced; select(true, true)
                let beforePreferences = defaults.dictionaryRepresentation() as NSDictionary
                let beforeIndex = try! cachedIndexEncoder.encode(UsageLogs.shared.snapshot())
                let size = CGSize(width: PANEL_W, height: mainPanelHeight(c, x))
                guard let image = appKitBitmap(size.width * 2, size.height * 2, "GitHub main \(name) \(lang)") else { continue }
                image.scaleBy(x: 2, y: 2)
                let hits = advanced
                    ? drawAdvanced(image, size: size, claude: c, codex: x, interval: 1800, updated: nil, about: AboutState())
                    : drawPanel(image, size: size, claude: c, codex: x, interval: 1800, updated: nil, about: AboutState())
                check(hits.contains { $0.id == "settings" } && hits.allSatisfy { $0.rect.minY >= 0 && $0.rect.maxY <= size.height },
                      "GitHub \(lang) \(name) actual main controls fit and Settings reachable")
                if advanced {
                    let sh = settingsTotalHeight(AboutState())
                    guard let settingsImage = appKitBitmap(PANEL_W * 2, sh * 2, "GitHub Settings \(name) \(lang)") else { continue }
                    settingsImage.scaleBy(x: 2, y: 2)
                    let settingsHits = drawSettings(settingsImage, size: CGSize(width: PANEL_W, height: sh), about: AboutState())
                    let expectLogin = state.phase == .off || state.phase == .revoked
                    check(settingsHits.filter { $0.id == "sync:login" }.count == (expectLogin ? 1 : 0),
                          "GitHub \(lang) \(name) actual login affordance matches state")
                    check(settingsHits.contains { $0.id == "sync:logout" }, "GitHub \(lang) \(name) actual local cleanup control")
                    check(settingsHits.allSatisfy { $0.rect.minY >= 0 && $0.rect.maxY <= sh }, "GitHub settings control bounds")
                    save(settingsImage, "ccl-github-auth-settings-\(name)-\(lang).png"); githubImages += 1
                }
                check(beforePreferences.isEqual(to: defaults.dictionaryRepresentation())
                      && beforeIndex == (try! cachedIndexEncoder.encode(UsageLogs.shared.snapshot())), "GitHub actual draw leaves preferences and cached usage unchanged")
                save(image, "ccl-github-auth-main-\(name)-\(lang)-advanced-\(advanced).png"); githubImages += 1
            }
        }
    }
    check(githubImages == 42, "42 isolated RU/EN GitHub auth actual Settings/main PNG fixtures")
    runGitHubKeychainRetryAppKitSelfTests(check: check)
    SYNC_PREVIEW = SyncUIState()
    prefs["autoPoll"] = true; select(true, true)
    delegate.panelCtrl.panel.close()
    let captionFocusFailures = runCaptionEditorAppKitSelfTests(report: check)
    check(captionFocusFailures == 0, "C5-12 native focus suite (\(captionFocusFailures) failures; all independent checks completed)")
    watchdog.begin("AppKit final cleanup / Auto selection")
    do { try fm.removeItem(atPath: root) }
    catch { check(false, "AppKit fixture cleanup: " + error.localizedDescription) }
    check(pollSelected(0, manual: 1800) && !pollSelected(1800, manual: 1800, autoIntervals: ["claude": 900, "codex": 14400]),
          "Auto selection uses provider snapshots independently of the saved fixed interval")
    do {
        watchdog.begin("C3-10 write/verify final preview manifest")
        let count = try c3WritePreviewManifest(previewDir: previewDir, files: previewFiles)
        check(c3VerifyPreviewManifest(previewDir: previewDir, files: previewFiles, check: check) == 0,
              "C3-10 final preview manifest")
        print("OK C3-10 \(count) previews → \(previewDir.path)")
    } catch { check(false, "C3-10 manifest: " + error.localizedDescription) }
    if appKitFailures == 0 { print("Subscription selection and adaptive polling selftest passed") }
    print("AppKit tail: \(appKitOK) OK / \(appKitFailures) FAIL")
    watchdog.stop()
    exit(appKitFailures > 0 ? 1 : 0)
}

if CommandLine.arguments.contains("--sync-selftest") {
    // Offline (lesson 006): no GitHub or real Keychain/defaults. Normal startup creates
    // ~/.claude-limits-monitor earlier, before CLI dispatch; that mkdir is skipped for this
    // mode. The selftest reads/writes nothing there. CLI transcripts rebuild only RAM.
    let selfTestDefaults = installMemorySelfTestDefaults()
    let selfTestRoot = NSTemporaryDirectory() + "ccl-sync-test-" + UUID().uuidString
    try! FileManager.default.createDirectory(atPath: selfTestRoot, withIntermediateDirectories: true)
    func check(_ ok: Bool, _ label: String) {
        print("\(ok ? "OK" : "FAIL") \(label)")
        if !ok { selfTestDefaults.clear(); exit(1) }
    }
    // Native writer permit protocol: pure data parsing only, never spawn helper.
    let permitGeneration = UUID().uuidString.lowercased(), permitOperation = UUID().uuidString.lowercased()
    let permitEpoch = UUID().uuidString.lowercased()
    for phase in [GitHubAuthWriterPhase.prepared, .rpcStarted, .completed, .notStarted] {
        let record = GitHubAuthWriterRecord(generation: permitGeneration, operation: permitOperation, phase: phase,
            epoch: permitEpoch, status: phase == .completed ? 0 : nil)
        let parsed = githubAuthWriterRecord(try! JSONEncoder().encode(record), generation: permitGeneration)
        check(parsed != nil, "pure writer protocol parses \(phase.rawValue)")
        check(githubAuthWriterPermitAllows(record, generation: permitGeneration, operation: permitOperation, epoch: permitEpoch) == (phase == .prepared),
              "only exact prepared permit may start native RPC")
        check(!githubAuthWriterPermitAllows(record, generation: permitGeneration, operation: UUID().uuidString.lowercased(), epoch: permitEpoch), "superseded operation cannot start RPC")
        check(!githubAuthWriterPermitAllows(record, generation: UUID().uuidString.lowercased(), operation: permitOperation, epoch: permitEpoch), "permit generation binding")
        check(!githubAuthWriterPermitAllows(record, generation: permitGeneration, operation: permitOperation, epoch: UUID().uuidString.lowercased()), "permit account epoch binding")
    }
    for payload in ["{}", "{broken", "{\"schema\":true}", "{\"completed\":true,\"status\":0}"] {
        check(githubAuthWriterRecord(Data(payload.utf8), generation: permitGeneration) == nil, "corrupt/old permit cannot prove no-send")
    }
    let sync = GitHubSync(transport: OFFLINE_SYNC_HTTP, keychain: OfflineSyncKeychain(), defaults: selfTestDefaults,
                          remotePath: selfTestRoot + "/remote.json", machineId: "selftest-self")
    // Explicit temporary home with synthetic logs; no default-HOME scan/load.
    let syntheticHome = selfTestRoot + "/home"
    let fixtureStamp = ISO8601DateFormatter().string(from: Date())
    let fixtureClaude = syntheticHome + "/.claude/projects/fixture/session.jsonl"
    let fixtureCodex = syntheticHome + "/.codex/sessions/fixture/rollout.jsonl"
    for path in [fixtureClaude, fixtureCodex] {
        try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    }
    let fixtureClaudeLine = "{\"timestamp\":\"\(fixtureStamp)\",\"type\":\"assistant\",\"message\":{\"id\":\"fixture-message\",\"model\":\"fixture-model\",\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}}\n"
    let fixtureCodexLine = "{\"timestamp\":\"\(fixtureStamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"input_tokens\":50,\"output_tokens\":10}}}}\n"
    try! fixtureClaudeLine.write(toFile: fixtureClaude, atomically: true, encoding: .utf8)
    try! fixtureCodexLine.write(toFile: fixtureCodex, atomically: true, encoding: .utf8)
    var syntheticIndex = UsageIndex()
    check(UsageLogs.scan(&syntheticIndex, home: syntheticHome, isEnabled: { _ in true }), "synthetic temporary logs indexed")
    UsageLogs.shared.useForPreview(syntheticIndex)
    let mine = sync.selfTestFile()
    // Pretend the same data came from another machine: swap the id, keep everything else.
    guard var obj = (try? JSONSerialization.jsonObject(with: Data(mine.utf8))) as? [String: Any],
          var m = obj["machine"] as? [String: Any] else { check(false, "own file unparsable"); exit(1) }
    m["id"] = "00000000-test"; m["name"] = "astra-test"; m["os"] = "Astra Linux SE"; obj["machine"] = m
    let other = String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    let stale = other.replacingOccurrences(of: "00000000-test", with: "11111111-old")
        .replacingOccurrences(of: "\"updated\":\"", with: "\"updated\":\"2020-01-01T00:00:00Z\",\"x\":\"")
    let cache = GitHubSync.merge(["machine-00000000-test.json": other, "machine-\(sync.machineId).json": mine, "machine-11111111-old.json": stale, "machine-bad.json": "{"],
                                 excluding: sync.machineId)
    check(cache.machines.count == 1 && cache.machines.first?.id == "00000000-test",
          "machines merged: \(cache.machines.map { $0.name })")
    sync.setRemoteForPreview(cache)
    for p in ["claude", "codex"] {
        let local = dailyUsage(p, days: 7, index: UsageLogs.shared.snapshot()).reduce(0) { $0 + $1.turns }
        let merged = dailyUsage(p, days: 7, index: mergedUsageIndex(sync)).reduce(0) { $0 + $1.turns }
        check(merged == 2 * local, "\(p): turns 7d local=\(local) merged=\(merged) (doubled)")
    }
    print("OK file bytes:", mine.utf8.count, "machine id:", sync.machineId.prefix(8) + "…")

    for (statuses, shouldRevoke) in [([401, 401, 200], false), ([401, 401, 401], true)] {
        selfTestDefaults.clear()
        selfTestDefaults.set("selftest-login", forKey: "syncLogin")
        selfTestDefaults.set("selftest-gist", forKey: "syncGistId")
        selfTestDefaults.set(Date(), forKey: "syncDiscoveredAt")
        let token = "selftest-mem"
        let keychain = MemorySyncKeychain(token: token)
        var replies = Array(zip(["/gists/selftest-gist", "/user", "/user"], statuses))
        let scripted: SyncHTTP = { url, method, headers, _, _ in
            check(!replies.isEmpty, "scripted HTTP has a queued response")
            let (path, status) = replies.removeFirst()
            check(url == "https://api.github.com" + path && method == "GET" && headers["Authorization"] == "Bearer " + token,
                  "scripted GET \(path) -> \(status)")
            let data = status == 200 ? Data("{\"login\":\"selftest-login\"}".utf8) : nil
            return (status, data, nil, [:])
        }
        let subject = GitHubSync(transport: scripted, keychain: keychain, defaults: selfTestDefaults,
                                 remotePath: selfTestRoot + "/unused-remote.json",
                                 machineId: "selftest-self", revokeRecheckDelay: 0)
        subject.syncSynchronously()
        let tokenMatches: Bool
        switch keychain.read() {
        case .token(let stored): tokenMatches = !shouldRevoke && stored == token
        case .missing: tokenMatches = shouldRevoke
        default: tokenMatches = false
        }
        check(replies.isEmpty && tokenMatches && selfTestDefaults.bool(forKey: "syncRevoked") == shouldRevoke
              && subject.ui.phase == (shouldRevoke ? .revoked : .on),
              "401 -> 401 -> \(statuses[2]): \(shouldRevoke ? "revoked, token deleted" : "not revoked, token retained")")
        selfTestDefaults.clear()
    }

    selfTestDefaults.clear()
    let now = Date(), day = dayKey(now), fractionalISO = ISO8601DateFormatter()
    fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var oversized: [String: String] = [:]
    for id in ["selftest-large-1", "selftest-large-2"] {
        let file: [String: Any] = ["schema": 1, "machine": ["id": id, "name": id, "os": "selftest"],
                                   "updated": fractionalISO.string(from: now),
                                   "days": ["claude": [day: ["selftest-model": ["input": Int.max]]]]]
        guard let data = try? JSONSerialization.data(withJSONObject: file) else {
            check(false, "A2 fixture serialization"); exit(1)
        }
        oversized["machine-\(id).json"] = String(decoding: data, as: UTF8.self)
    }
    let large = GitHubSync.merge(oversized, excluding: "selftest-self", now: now)
    let sum = large.days["claude"]?[day]?["selftest-model"]?.input ?? 0
    check(large.machines.count == 2 && (0...1_000_000_000_000_000).contains(sum),
          "A2 two Int.max fields: merge survived, sum=\(sum) <= 1e15")
    selfTestDefaults.clear()

    // ---- Regression cases for the 401 / token-boundary / merge fix (tester, 2026-09-30).
    // Each prints OK/FAIL and keeps going; the exit code is non-zero if any FAIL.
    var failures = 0
    func expect(_ ok: Bool, _ label: String) {
        print("\(ok ? "OK" : "FAIL") \(label)")
        if !ok { failures += 1 }
    }
    let refreshWatchdog = AppKitSelfTestWatchdog.shared
    refreshWatchdog.begin("K349 sync queue, auth retries and card completion")
    k349SyncTests(root: selfTestRoot, coordinated: { (fixture: GitHubSync, writerRan: Bool, reader: RemoteManualRefreshController) -> Bool in
        guard fixture.reserveRefresh() else { return false }
        let completion: (Bool) -> Void = reader.trackRefresh()
        let pass = UUID()
        fixture.syncNow(mode: .full, deferWrite: true, passId: pass, manualRefresh: true)
        if writerRan { fixture.syncNow(mode: .writeOnly, passId: pass) }
        fixture.finishRefresh(unwrittenPass: writerRan ? nil : pass, completion: completion)
        return true
    }, check: expect)
    refreshWatchdog.stop()
    let api = "https://api.github.com"
    let gistURL = api + "/gists/selftest-gist"
    let rawURL = "https://gist.githubusercontent.com/u/selftest-gist/raw/abc/machine-aa.json"
    let tokA = "st-tok-a", tokB = "st-tok-b", tokNew = "st-tok-new"
    let remoteFile = selfTestRoot + "/remote-cases.json"
    func json(_ obj: Any) -> Data { (try? JSONSerialization.data(withJSONObject: obj)) ?? Data() }
    func reply(_ status: Int, _ obj: Any? = nil, _ headers: [String: String] = [:]) -> SyncHTTPResult {
        (status, obj.map(json), nil, headers)
    }
    func freshDefaults(gist: String? = "selftest-gist") {
        selfTestDefaults.clear()
        selfTestDefaults.set("selftest-login", forKey: "syncLogin")
        if let g = gist {
            selfTestDefaults.set(g, forKey: "syncGistId"); selfTestDefaults.set(Date(), forKey: "syncDiscoveredAt")
        }
    }
    func makeSync(_ http: SelfTestHTTP, _ store: SelfTestKeychainStore) -> GitHubSync {
        GitHubSync(transport: http.transport, keychain: ScriptedSyncKeychain(store: store), defaults: selfTestDefaults,
                   remotePath: remoteFile, machineId: "selftest-self", revokeRecheckDelay: 0)
    }
    func gistBody(_ id: String = "selftest-gist", pub: Any? = false, extra: [String: Any] = [:]) -> [String: Any] {
        var files: [String: Any] = [SYNC_MANIFEST: ["content": "{}"], "machine-selftest-self.json": ["content": "{}"]]
        for (k, v) in extra { files[k] = v }
        var g: [String: Any] = ["id": id, "created_at": "2026-01-01T00:00:00Z", "files": files]
        if let p = pub { g["public"] = p }
        return g
    }
    func hasAuth(_ c: SelfTestHTTP.Call) -> Bool { c.headers.keys.contains { $0.lowercased() == "authorization" } }
    func paths(_ http: SelfTestHTTP) -> [String] { http.calls.map { $0.method + " " + $0.url.replacingOccurrences(of: api, with: "") } }
    func waitUntil(_ seconds: Double, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.02) }
        return cond()
    }

    // 1. 401 -> 401 -> 403/429/5xx/0: token kept, lastError, backoff only on rate limits.
    let now0 = Date().timeIntervalSince1970
    let thirds: [(String, SyncHTTPResult, Bool)] = [
        ("403", reply(403), false), ("403 x-ratelimit", reply(403, nil, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": String(Int(now0 + 600))]), true),
        ("429", reply(429, nil, ["Retry-After": "120"]), true), ("500", reply(500), false), ("503", reply(503), false),
        ("0", (0, nil, "offline", [:]), false)]
    for (label, third, limited) in thirds {
        freshDefaults()
        let store = SelfTestKeychainStore(tokA)
        var users = [reply(401), third]
        let http = SelfTestHTTP { c in
            if c.url == gistURL { return reply(401) }
            if c.url == api + "/user", !users.isEmpty { return users.removeFirst() }
            return (599, nil, "unexpected \(c.url)", [:])
        }
        let s = makeSync(http, store)
        s.syncSynchronously()
        let err = s.ui.lastError ?? ""
        expect(paths(http) == ["GET /gists/selftest-gist", "GET /user", "GET /user"] && store.token == tokA && store.deletes == 0
               && !selfTestDefaults.bool(forKey: "syncRevoked") && s.ui.phase == .on && err.contains("проверка входа не прошла"),
               "M1 401 -> 401 -> \(label): token kept, lastError «\(err)»")
        if label == "403" { expect(err.contains("доступ запрещён (403)"), "M1 403 without limit headers = access error") }
        let paused = s.selfTestBackoffUntil > Date().addingTimeInterval(60)
        expect(paused == limited, "M1 \(label): backoff \(limited ? "applied" : "not applied")")
        if limited {
            http.reset(); s.syncSynchronously()
            expect(http.calls.isEmpty, "M1 \(label): next cycle skipped during backoff")
        }
    }

    // 2. 401 -> 401 -> 401 but the Keychain now holds another token: no revocation.
    do {
        freshDefaults()
        let store = SelfTestKeychainStore(tokA)
        var n = 0
        let http = SelfTestHTTP { c in
            n += 1
            if n == 3 { store.token = tokB }       // a new sign-in landed during the recheck
            return reply(401)
        }
        let s = makeSync(http, store)
        s.syncSynchronously()
        expect(http.calls.count == 3 && http.calls.allSatisfy { $0.headers["Authorization"] == "Bearer " + tokA },
               "M2 three 401 with the captured token")
        expect(!selfTestDefaults.bool(forKey: "syncRevoked") && s.ui.phase == .on && store.token == tokB && store.deletes == 0,
               "M2 Keychain holds another token -> not revoked, new token kept")
        expect((s.ui.lastError ?? "").contains("изменился"), "M2 lastError says the sign-in changed: \(s.ui.lastError ?? "nil")")
    }

    // 3. Keychain times out at revocation: flag set, token stays, background paused, sign-in/out work.
    do {
        freshDefaults()
        let store = SelfTestKeychainStore(tokA)
        store.reads = [.token(tokA), .timedOut]
        var phase = "cycle"
        let http = SelfTestHTTP { c in
            if phase == "cycle" { return reply(401) }
            switch c.url {
            case "https://github.com/login/device/code":
                return reply(200, ["device_code": "dc", "user_code": "UC-1", "interval": 0, "expires_in": 60])
            case "https://github.com/login/oauth/access_token": return reply(200, ["access_token": tokNew])
            case api + "/user": return reply(200, ["login": "selftest-login"])
            default: return reply(403)
            }
        }
        let s = makeSync(http, store)
        s.syncSynchronously()
        expect(selfTestDefaults.bool(forKey: "syncRevoked") && s.ui.phase == .revoked && store.token == tokA && store.deletes == 0,
               "M3 Keychain .timedOut at revocation: flag set, token left in place")
        expect((s.ui.lastError ?? "").contains("Связке ключей нужно разрешение. Нажмите «Повторить доступ к Связке ключей» и в окне «security» нажмите «Разрешать всегда»"),
               "M3 compound revoked notice explains explicit permission and Always Allow recovery")
        http.reset(); let reads = store.readCount
        s.syncSynchronously()
        expect(http.calls.isEmpty && store.readCount == reads, "M3 background cycle paused (no HTTP, no Keychain read)")
        phase = "login"
        s.startLogin()
        let loggedIn = waitUntil(5) { s.ui.phase == .on && s.ui.login == "selftest-login" }
        expect(loggedIn && store.token == tokNew && store.writes == 1 && !selfTestDefaults.bool(forKey: "syncRevoked"),
               "M3 sign-in works despite the Keychain backoff")
        _ = waitUntil(5) { http.calls.contains { $0.url.hasPrefix(api + "/gists") } }
        Thread.sleep(forTimeInterval: 0.2)
        s.logout()
        let out = waitUntil(5) { selfTestDefaults.string(forKey: "syncLogin") == nil && s.ui.phase == .off }
        expect(out && store.deletes == 1 && store.token == nil, "M3 sign-out works despite the Keychain backoff")
    }

    // 4. Token boundary: Bearer only to https://api.github.com; raw_url without Authorization.
    do {
        let rejected = ["https://evil.example/user", "https://api.github.com@evil.example/user",
                        "https://evil.example@api.github.com/user", "https://user:pw@api.github.com/user",
                        "https://api.github.com:8443/user", "https://api.github.com:80/user",
                        "https://api.github.com%2eevil.example/user", "https://api%2egithub.com/user",
                        "https://api.github.com./user", "https://api.github.com.evil.example/user",
                        "https://\u{0430}pi.github.com/user", "https://xn--pi-7kc.github.com/user",
                        "http://api.github.com/user", "//evil.example/user", "https://api.github.com /user",
                        "ftp://api.github.com/user"]
        let http = SelfTestHTTP { _ in reply(200, [String: Any]()) }
        let s = makeSync(http, SelfTestKeychainStore(tokA))
        for url in rejected {
            let status = s.selfTestGHStatus(url, token: tokA)
            expect(!syncAPIOrigin(url) && status == 0 && http.calls.isEmpty, "M4 rejected, not sent: \(url)")
            http.reset()
        }
        for url in ["/user", api + "/user", api + ":443/user"] {
            _ = s.selfTestGHStatus(url, token: tokA)
            let sent = http.calls.last
            expect(http.calls.count == 1 && sent?.headers["Authorization"] == "Bearer " + tokA
                   && (sent?.url.hasPrefix(api) ?? false), "M4 allowed with Bearer: \(url)")
            http.reset()
        }
        let guarded = syncHTTP("https://127.0.0.1:9/x", "GET", ["Authorization": "Bearer st"], nil, 2)
        expect(guarded.status == 0 && guarded.err == "GitHub API origin required", "M4 syncHTTP refuses Authorization off the API origin")

        freshDefaults()
        let truncated: [String: Any] = ["machine-aa.json": ["truncated": true, "raw_url": rawURL, "content": ""]]
        let file = "{\"schema\":1,\"machine\":{\"id\":\"aa\",\"name\":\"pc-aa\",\"os\":\"T\"},\"days\":{}}"
        let rawHTTP = SelfTestHTTP { c in
            if c.url == gistURL && c.method == "GET" { return reply(200, gistBody(extra: truncated)) }
            if c.url == gistURL && c.method == "PATCH" { return reply(200, [String: Any]()) }
            if c.url == rawURL { return (200, Data(file.utf8), nil, [:]) }
            return reply(599)
        }
        let rs = makeSync(rawHTTP, SelfTestKeychainStore(tokA))
        rs.syncSynchronously()
        let raw = rawHTTP.calls.first { $0.url == rawURL }
        expect(raw != nil && !hasAuth(raw!) && rs.ui.lastError == nil && rs.ui.machines.contains { $0.name == "pc-aa" },
               "M4 raw_url fetched without Authorization, file merged")

        freshDefaults()
        let redirect = SelfTestHTTP { _ in reply(302, nil, ["Location": "https://evil.example/"]) }
        let rd = makeSync(redirect, SelfTestKeychainStore(tokA))
        rd.syncSynchronously()
        expect(redirect.calls.count == 1 && (rd.ui.lastError ?? "").contains("302"), "M4 302 on an authorized request ends the cycle")
    }

    // 5. Unreadable raw_url 200 skips one file; HTTP failures keep the last success and cache.
    do {
        let okAt = Date(timeIntervalSince1970: 1_790_000_000)
        let sentinel = Data("{\"machines\":[],\"days\":{}}".utf8)
        let truncated: [String: Any] = ["machine-aa.json": ["truncated": true, "raw_url": rawURL]]
        let unreadable: [(String, SyncHTTPResult)] = [
            ("200 empty", (200, Data(), nil, [:])),
            ("200 nil body", (200, nil, nil, [:])),
            ("200 invalid UTF-8", (200, Data([0xff, 0xfe, 0xc3, 0x28]), nil, [:]))]
        for (label, rawReply) in unreadable {
            freshDefaults()
            selfTestDefaults.set(okAt, forKey: "syncLastOkAt")
            try? sentinel.write(to: URL(fileURLWithPath: remoteFile))
            let http = SelfTestHTTP { c in
                if c.url == gistURL && c.method == "GET" { return reply(200, gistBody(extra: truncated)) }
                if c.url == gistURL && c.method == "PATCH" { return reply(200, [String: Any]()) }
                if c.url == rawURL { return rawReply }
                return reply(599)
            }
            let s = makeSync(http, SelfTestKeychainStore(tokA))
            s.syncSynchronously()
            let advanced = (selfTestDefaults.object(forKey: "syncLastOkAt") as? Date) != okAt
            let remoteChanged = (try? Data(contentsOf: URL(fileURLWithPath: remoteFile))) != sentinel
            // --sync-selftest fixes appLang() to Russian.
            expect(advanced && remoteChanged && (s.ui.lastError ?? "").contains("нечитаемый ответ")
                   && !http.calls.contains { $0.url == api + "/user" } && !selfTestDefaults.bool(forKey: "syncRevoked"),
                   "M5 raw_url \(label): file skipped, syncLastOkAt and cache updated, no /user check")
        }
        let failures: [(String, SyncHTTPResult)] = [
            ("401", reply(401)), ("403", reply(403)), ("500", reply(500))]
        for (label, rawReply) in failures {
            freshDefaults()
            selfTestDefaults.set(okAt, forKey: "syncLastOkAt")
            try? sentinel.write(to: URL(fileURLWithPath: remoteFile))
            let http = SelfTestHTTP { c in
                if c.url == gistURL && c.method == "GET" { return reply(200, gistBody(extra: truncated)) }
                if c.url == gistURL && c.method == "PATCH" { return reply(200, [String: Any]()) }
                if c.url == rawURL { return rawReply }
                return reply(599)
            }
            let s = makeSync(http, SelfTestKeychainStore(tokA))
            s.syncSynchronously()
            let kept = (selfTestDefaults.object(forKey: "syncLastOkAt") as? Date) == okAt
            let remoteKept = (try? Data(contentsOf: URL(fileURLWithPath: remoteFile))) == sentinel
            expect(kept && remoteKept && (s.ui.lastError ?? "").contains("GET raw_url") && !http.calls.contains { $0.url == api + "/user" }
                   && !selfTestDefaults.bool(forKey: "syncRevoked"),
                   "M5 raw_url \(label): cycle failed, syncLastOkAt and cache kept, no /user check")
        }
    }

    // 6. Merge of hostile files: bad records/files dropped, the rest merged, no trap.
    do {
        let now = Date(), day = dayKey(now), frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func mf(_ id: String, _ models: String, updated: String? = nil) -> String {
            let upd = updated.map { "\"updated\":\($0)," } ?? ""
            return "{\"schema\":1,\(upd)\"machine\":{\"id\":\"\(id)\",\"name\":\"pc-\(id)\",\"os\":\"T\"},\"days\":{\"claude\":{\"\(day)\":\(models)}}}"
        }
        let ok7 = "\"m-ok\":{\"input\":7}"
        let files: [String: String] = [
            "machine-good.json": mf("good", "{\"m\":{\"input\":10}}"),
            "machine-bool.json": mf("bool", "{\"m\":{\"turns\":true},\(ok7)}"),
            "machine-neg.json": mf("neg", "{\"m\":{\"output\":-1},\(ok7)}"),
            "machine-big.json": mf("big", "{\"m\":{\"input\":1000000000000001},\"m-max\":{\"input\":1000000000000000}}"),
            "machine-intmax1.json": mf("intmax1", "{\"m\":{\"input\":9223372036854775807},\(ok7)}"),
            "machine-intmax2.json": mf("intmax2", "{\"m\":{\"cacheRead\":9223372036854775807},\(ok7)}"),
            "machine-twointmax.json": mf("twointmax", "{\"m\":{\"input\":18446744073709551614},\(ok7)}"),
            "machine-float.json": mf("float", "{\"m\":{\"input\":1.5},\(ok7)}"),
            "machine-frac.json": mf("frac", "{\(ok7)}", updated: "\"\(frac.string(from: now))\""),
            "machine-aa.json": mf("bb", "{\"m\":{\"input\":1000}}"),
            "machine-badupd.json": mf("badupd", "{\"m\":{\"input\":1000}}", updated: "\"2026-99-01T00:00:00Z\""),
            "machine-nullupd.json": mf("nullupd", "{\"m\":{\"input\":1000}}", updated: "null"),
            "machine-numupd.json": mf("numupd", "{\"m\":{\"input\":1000}}", updated: "12345"),
            "machine-schemabool.json": mf("schemabool", "{\"m\":{\"input\":1000}}").replacingOccurrences(of: "\"schema\":1", with: "\"schema\":true"),
            "machine-notdict.json": "{\"schema\":1,\"machine\":[\"notdict\"],\"days\":{}}",
            "machine-huge.json": mf("huge", "{\"m\":{\"input\":1" + String(repeating: "0", count: 400) + "}}"),
            "machine-list.json": "[1,2]",
        ]
        let r = GitHubSync.merge(files, excluding: "selftest-self", now: now)
        let ids = Set(r.machines.map { $0.id }).subtracting(["huge"])
        let d = r.days["claude"]?[day] ?? [:]
        expect(ids == ["good", "bool", "neg", "big", "intmax1", "intmax2", "twointmax", "float", "frac"],
               "M6 accepted machines: \(ids.sorted())")
        expect(d["m"]?.input == 10 && d["m"]?.output == 0 && d["m"]?.turns == 0 && d["m"]?.cacheRead == 0,
               "M6 bool / negative / >1e15 / Int.max / 2*Int.max / float records dropped (m.input=\(d["m"]?.input ?? -1))")
        expect(d["m-ok"]?.input == 49 && d["m-max"]?.input == 1_000_000_000_000_000,
               "M6 the valid records of those files merged (m-ok=\(d["m-ok"]?.input ?? -1))")
        expect(r.machines.contains { $0.id == "frac" }, "M6 fractional seconds in updated accepted")
        expect(!ids.contains("bb") && !ids.contains("badupd") && !ids.contains("nullupd") && !ids.contains("numupd")
               && !ids.contains("schemabool") && !ids.contains("notdict"),
               "M6 id != file name, broken/null/number updated, schema true, machine not object: file skipped")
        let dup = GitHubSync.merge(["machine-good.json": mf("good", "{\"m\":{\"input\":10}}"),
                                    "machine-GOOD.json": mf("good", "{\"m\":{\"input\":10}}")], excluding: "selftest-self", now: now)
        expect(dup.machines.count == 1 && dup.days["claude"]?[day]?["m"]?.input == 10, "M6 same id under another name counted once")
    }

    // 7. Visibility: public true / missing / non-boolean → never written, gist id and push hash reset.
    let visibilities: [(String, Any?)] = [("true", true), ("missing", nil), ("0", 0), ("\"false\"", "false")]
    for (label, pub) in visibilities {
        freshDefaults(gist: "pub-gist")
        selfTestDefaults.set("stale-hash", forKey: "syncPushHash")
        let http = SelfTestHTTP { c in
            if c.url == api + "/gists/pub-gist" && c.method == "GET" { return reply(200, gistBody("pub-gist", pub: pub)) }
            return reply(599)
        }
        let s = makeSync(http, SelfTestKeychainStore(tokA))
        s.syncSynchronously()
        expect(http.calls.count == 1 && !http.calls.contains { $0.method != "GET" }
               && selfTestDefaults.string(forKey: "syncGistId") == nil && selfTestDefaults.string(forKey: "syncPushHash") == nil,
               "M7 public=\(label): not written, gistId and pushHash cleared")
    }
    do {
        freshDefaults(gist: nil)
        let list: [[String: Any]] = [
            ["id": "pub-gist", "public": true, "created_at": "2020-01-01T00:00:00Z", "files": [SYNC_MANIFEST: [String: Any]()]],
            ["id": "nofield", "created_at": "2020-01-02T00:00:00Z", "files": [SYNC_MANIFEST: [String: Any]()]],
            ["id": "sec", "public": false, "created_at": "2026-01-01T00:00:00Z", "files": [SYNC_MANIFEST: [String: Any]()]]]
        let http = SelfTestHTTP { c in
            if c.url.hasPrefix(api + "/gists?per_page=100&page=1") { return reply(200, list) }
            if c.url == api + "/gists/sec" { return reply(200, gistBody("sec")) }
            return reply(599)
        }
        let s = makeSync(http, SelfTestKeychainStore(tokA))
        s.syncSynchronously()
        expect(selfTestDefaults.string(forKey: "syncGistId") == "sec" && !http.calls.contains { $0.url.contains("pub-gist") || $0.url.contains("nofield") }
               && http.calls.filter { $0.method == "PATCH" }.map { $0.url } == [api + "/gists/sec"],
               "M7 discovery picks the secret gist, public/unknown never touched: \(paths(http))")
    }

    // 8. Backoff from Retry-After / x-ratelimit-reset, capped at 1 h; 403 without signals = no pause.
    do {
        let t = Date().timeIntervalSince1970
        let cases: [(String, SyncHTTPResult, ClosedRange<Double>?)] = [
            ("429 Retry-After 120", reply(429, nil, ["Retry-After": "120"]), 100...125),
            ("429 Retry-After huge", reply(429, nil, ["Retry-After": "999999"]), 3500...3601),
            ("403 reset +600", reply(403, nil, ["x-ratelimit-remaining": "0", "x-ratelimit-reset": String(Int(t + 600))]), 580...605),
            ("403 reset +1 day", reply(403, nil, ["x-ratelimit-remaining": "0", "x-ratelimit-reset": String(Int(t + 86400))]), 3500...3601),
            ("403 reset in the past", reply(403, nil, ["x-ratelimit-remaining": "0", "x-ratelimit-reset": String(Int(t - 600))]), -5...2),
            ("403 bad Retry-After + reset", reply(403, nil, ["Retry-After": "soon", "x-ratelimit-remaining": "0", "x-ratelimit-reset": String(Int(t + 300))]), 280...305),
            ("429 no headers", reply(429), 890...901),
            ("403 no limit signals", reply(403, nil, ["x-ratelimit-remaining": "12"]), nil)]
        for (label, r, range) in cases {
            freshDefaults()
            let http = SelfTestHTTP { _ in r }
            let s = makeSync(http, SelfTestKeychainStore(tokA))
            s.syncSynchronously()
            let delay = s.selfTestBackoffUntil.timeIntervalSinceNow
            if let range = range {
                expect(range.contains(delay), "M8 \(label): pause \(Int(delay)) s in \(Int(range.lowerBound))…\(Int(range.upperBound))")
            } else {
                http.reset(); s.syncSynchronously()
                expect(delay <= 0 && http.calls.count == 1 && (s.ui.lastError ?? "").contains("доступ запрещён (403)"),
                       "M8 \(label): access error, no pause")
            }
        }
    }

    // 9. syncWarning: nothing before this process's first attempt; the 30-minute threshold.
    do {
        let now = Date(), m: TimeInterval = 60
        var st = SyncUIState(phase: .on, login: "selftest-login")
        st.lastSync = now.addingTimeInterval(-120 * m); st.lastError = "ответ 500"; st.lastErrorAt = now.addingTimeInterval(-m)
        expect(syncWarning(st, now: now) == nil, "M9 persisted error, no attempt in this process -> no warning")
        st.firstAttemptAt = now.addingTimeInterval(-5 * m)
        expect(syncWarning(st, now: now)?.hasPrefix("Синхронизация стоит с") == true, "M9 error after 2 h idle -> «стоит»")
        var early = st
        early.lastSync = now.addingTimeInterval(-40 * m); early.firstAttemptAt = now.addingTimeInterval(-39 * m)
        early.lastErrorAt = now.addingTimeInterval(-30 * m)
        expect(syncWarning(early, now: now) == nil, "M9 error 10 min after success (before the threshold) -> no warning")
        early.lastErrorAt = now.addingTimeInterval(-8 * m)
        expect(syncWarning(early, now: now) != nil, "M9 error 32 min after success (after the threshold) -> warning")
        var before = st
        before.lastErrorAt = now.addingTimeInterval(-10 * m)
        expect(syncWarning(before, now: now) == nil, "M9 error older than this process's first attempt -> no warning")
        var never = SyncUIState(phase: .on, login: "selftest-login")
        never.firstAttemptAt = now.addingTimeInterval(-m); never.lastError = "нет связи с GitHub"; never.lastErrorAt = now
        expect(syncWarning(never, now: now)?.hasPrefix("Синхронизация не работает") == true, "M9 never synced + error -> «не работает»")
        expect(syncWarning(SyncUIState(phase: .revoked), now: now) != nil, "M9 revoked always warns")
        // Live: a fresh instance restores the persisted error but not firstAttemptAt.
        freshDefaults()
        selfTestDefaults.set(now.addingTimeInterval(-120 * m), forKey: "syncLastOkAt")
        selfTestDefaults.set("старая ошибка", forKey: "syncLastError"); selfTestDefaults.set(now.addingTimeInterval(-m), forKey: "syncLastErrorAt")
        let http = SelfTestHTTP { _ in reply(500) }
        let s = makeSync(http, SelfTestKeychainStore(tokA))
        expect(syncWarning(s.ui) == nil, "M9 live: restored state before the first attempt -> no warning")
        s.syncSynchronously()
        expect(syncWarning(s.ui)?.contains("ответ 500") == true, "M9 live: after a failed attempt -> «\(syncWarning(s.ui) ?? "nil")»")
    }

    // 10. The token never leaves the Keychain except in Authorization: not in the gist file,
    // URLs, other headers, defaults, lastError or the remote cache (built at run time, no literal).
    do {
        let secret = "gho" + "_" + "TESTTOKEN" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let others: [String: Any] = ["machine-aa.json": ["content": "{\"schema\":1,\"machine\":{\"id\":\"aa\",\"name\":\"pc-aa\"},\"days\":{}}"]]
        var texts: [String] = []
        for step in ["ok", "inconclusive", "revoked"] {
            freshDefaults()
            var users = step == "revoked" ? [reply(401), reply(401)] : [reply(401), reply(500)]
            let http = SelfTestHTTP { c in
                if step == "ok" { return c.method == "GET" ? reply(200, gistBody(extra: others)) : reply(200, [String: Any]()) }
                if c.url == api + "/user", !users.isEmpty { return users.removeFirst() }
                return reply(401)
            }
            let s = makeSync(http, SelfTestKeychainStore(secret))
            s.syncSynchronously()
            texts.append(s.ui.lastError ?? "")
            texts.append(String(describing: selfTestDefaults.dictionaryRepresentation()))
            texts.append((try? String(contentsOfFile: remoteFile, encoding: .utf8)) ?? "")
            for c in http.calls {
                texts.append(c.url)
                texts.append(c.body.map { String(decoding: $0, as: UTF8.self) } ?? "")
                texts.append(c.headers.filter { $0.key.lowercased() != "authorization" }.description)
                if c.url.hasPrefix(api) && c.headers["Authorization"] != "Bearer " + secret { texts.append("missing bearer") }
            }
            if step == "ok" { expect(http.calls.contains { $0.method == "PATCH" && $0.body != nil }, "M10 ok cycle wrote the gist file") }
        }
        let leaked = texts.contains { $0.contains(secret) || $0.contains(String(secret.suffix(16))) || $0 == "missing bearer" }
        expect(!leaked, "M10 token substring absent from gist body, URLs, other headers, defaults, lastError, remote cache")
    }

    // 13. Cancellation after a Keychain write/read and just before publishing the login.
    for point in ["afterWrite", "afterRead", "beforePublish"] {
        for (replacement, wasRevoked) in [(false, false), (true, false), (false, true), (true, true)] {
            selfTestDefaults.clear()
            selfTestDefaults.set(wasRevoked, forKey: "syncRevoked")
            let store = SelfTestKeychainStore(wasRevoked ? tokA : nil)
            let http = SelfTestHTTP { c in
                switch c.url {
                case "https://github.com/login/device/code":
                    return reply(200, ["device_code": "dc", "user_code": "UC-13", "interval": 0, "expires_in": 60])
                case "https://github.com/login/oauth/access_token": return reply(200, ["access_token": tokA])
                case api + "/user": return reply(200, ["login": "selftest-login"])
                default: return reply(599)
                }
            }
            let s = makeSync(http, store)
            if wasRevoked { s.loadSynchronously() }
            s.selfTestLoginCheckpoint = { [weak s] checkpoint in
                if checkpoint == point {
                    s?.cancelLogin()
                    if replacement {
                        store.token = tokB
                        selfTestDefaults.set("replacement-login", forKey: "syncLogin")
                    }
                }
            }
            s.startLogin()
            check(s.selfTestWaitForQueue(), "13 \(point): queue finished, no UI-lock deadlock")
            expect(store.writes == 1 && store.deletes == (replacement ? 0 : 1)
                   && store.token == (replacement ? tokB : nil) && s.ui.phase == (wasRevoked ? .revoked : .off)
                   && (!wasRevoked || s.ui.keychainItemLeft == replacement)
                   && selfTestDefaults.string(forKey: "syncLogin") == (replacement ? "replacement-login" : nil)
                   && http.calls.count == 3,
                   "13 \(point), revoked=\(wasRevoked): cancelled login unpublished, \(replacement ? "token B retained" : "token A deleted"), no sync")
            // A restart sees only the replacement sign-in, if one was published.
            let reloadHTTP = SelfTestHTTP { _ in reply(599) }
            let reloaded = makeSync(reloadHTTP, store)
            reloaded.loadSynchronously()
            expect(reloaded.ui.phase == (wasRevoked ? .revoked : replacement ? .on : .off)
                   && reloaded.ui.login == (replacement ? "replacement-login" : nil)
                   && reloadHTTP.calls.isEmpty && store.writes == 1,
                   "13 \(point), revoked=\(wasRevoked), B=\(replacement): reload preserves only the published replacement")
        }
    }
    do {
        selfTestDefaults.clear()
        let store = SelfTestKeychainStore(tokA)
        let http = SelfTestHTTP { _ in reply(599) }
        let s = makeSync(http, store)
        s.loadSynchronously()
        expect(s.ui.phase == .off && s.ui.login == nil && store.token == tokA && http.calls.isEmpty,
               "13 token without syncLogin loads as off")
    }

    // 14. Missing credentials with a known login stay revoked after cancel/failure.
    for (knownLogin, flagged) in [(false, false), (true, false), (false, true), (true, true)] {
        selfTestDefaults.clear()
        if knownLogin { selfTestDefaults.set("selftest-login", forKey: "syncLogin") }
        selfTestDefaults.set(flagged, forKey: "syncRevoked")
        let s = GitHubSync(transport: OFFLINE_SYNC_HTTP, keychain: OfflineSyncKeychain(), defaults: selfTestDefaults,
                           remotePath: remoteFile, machineId: "selftest-self")
        let phase: SyncPhase = knownLogin || flagged ? .revoked : .off
        s.loadSynchronously(); s.cancelLogin()
        expect(s.ui.phase == phase, "14 cancel: login=\(knownLogin), revoked flag=\(flagged)")
        s.startLogin()
        check(s.selfTestWaitForQueue(), "14 failed login queue finished")
        expect(s.ui.phase == phase && s.ui.error != nil, "14 failure: login=\(knownLogin), revoked flag=\(flagged)")
    }

    // 15. Restore the manual-cleanup affordance without reading Keychain in drawSettings.
    for result in [SyncKeychainRead.token(tokA), .missing, .timedOut, .failure(-1)] {
        freshDefaults(); selfTestDefaults.set(true, forKey: "syncRevoked")
        let store = SelfTestKeychainStore(tokA); store.reads = [result]
        let http = SelfTestHTTP { _ in reply(599) }
        let s = makeSync(http, store)
        s.loadSynchronously()
        let left: Bool
        if case .missing = result { left = false } else { left = true }
        expect(s.ui.phase == .revoked && s.ui.keychainItemLeft == left && store.readCount == 1 && http.calls.isEmpty,
               "15 revoked load reads Keychain once, cleanup available=\(left)")
    }
    for status in [SyncKeychainStatus.success, .missing, .timedOut, .failure(-1)] {
        freshDefaults()
        let store = SelfTestKeychainStore(tokA); store.deleteStatus = status
        let http = SelfTestHTTP { _ in reply(401) }
        let s = makeSync(http, store)
        s.syncSynchronously()
        let left = status != .success && status != .missing
        expect(s.ui.phase == .revoked && s.ui.keychainItemLeft == left && store.deletes == 1,
               "15 revocation deletion \(status): cleanup available=\(left)")
        s.logout()
        check(s.selfTestWaitForQueue(), "15 revoked logout queue finished")
        expect(left ? (s.ui.phase == .revoked && s.ui.keychainItemLeft && s.ui.lastError != nil
                       && selfTestDefaults.bool(forKey: "syncRevoked") && store.token == tokA)
                    : (s.ui.phase == .off && !s.ui.keychainItemLeft && s.ui.lastError == nil
                       && selfTestDefaults.string(forKey: "syncLogin") == nil && !selfTestDefaults.bool(forKey: "syncRevoked")),
               "15 revoked logout \(status): \(left ? "error recorded, revoked retained" : "local state cleared")")
        if left {
            store.deleteStatus = .success
            s.logout()
            check(s.selfTestWaitForQueue(), "15 retry logout queue finished")
            expect(s.ui.phase == .off && !s.ui.keychainItemLeft && store.token == nil
                   && selfTestDefaults.string(forKey: "syncLogin") == nil,
                   "15 manual logout retries cleanup despite timeout/backoff")
        }
    }

    // M-1/M-2. Cancelled first sign-in cleanup and cancellation after publication.
    do {
        func loginHTTP() -> SelfTestHTTP {
            SelfTestHTTP { c in
                switch c.url {
                case "https://github.com/login/device/code":
                    return reply(200, ["device_code": "dc", "user_code": "UC-M1", "interval": 0, "expires_in": 60])
                case "https://github.com/login/oauth/access_token": return reply(200, ["access_token": tokA])
                case api + "/user": return reply(200, ["login": "selftest-login"])
                default: return reply(599)
                }
            }
        }
        for point in ["afterWrite", "afterRead", "beforePublish"] {
            for status in [SyncKeychainStatus.failure(-1), .timedOut] {
                selfTestDefaults.clear()
                let store = SelfTestKeychainStore(nil); store.deleteStatus = status
                let http = loginHTTP(), s = makeSync(http, store)
                s.selfTestLoginCheckpoint = { [weak s] checkpoint in
                    if checkpoint == point { s?.cancelLogin() }
                }
                s.startLogin()
                check(s.selfTestWaitForQueue(), "M-1 \(point), \(status): cancellation queue finished")
                expect(s.ui.phase == .off && s.ui.keychainItemLeft && s.ui.canSignOut
                       && store.token == tokA && store.writes == 1 && store.deletes == 1
                       && selfTestDefaults.string(forKey: "syncLogin") == nil && http.calls.count == 3,
                       "M-1 \(point), \(status): first login cancelled, off with Sign out available")
                store.deleteStatus = .success
                s.logout()
                check(s.selfTestWaitForQueue(), "M-1 retry logout queue finished")
                expect(s.ui.phase == .off && !s.ui.keychainItemLeft && !s.ui.canSignOut
                       && store.token == nil && store.deletes == 2 && s.ui.lastError == nil
                       && selfTestDefaults.string(forKey: "syncLogin") == nil && http.calls.count == 3,
                       "M-1 \(point), \(status): manual Sign out clears token and cleanup flag")
            }
        }
        for knownLogin in [false, true] {
            for result in [SyncKeychainRead.token(tokB), .missing, .timedOut, .failure(-1)] {
                selfTestDefaults.clear()
                if knownLogin { selfTestDefaults.set("selftest-login", forKey: "syncLogin") }
                let store = SelfTestKeychainStore(nil), http = loginHTTP()
                let s = makeSync(http, store)
                s.selfTestLoginCheckpoint = { [weak s] point in
                    if point == "afterWrite" {
                        s?.cancelLogin()
                        store.token = tokB; store.reads = [result]
                    }
                }
                s.startLogin()
                check(s.selfTestWaitForQueue(), "M-1 cleanup read queue finished")
                let left: Bool
                if case .missing = result { left = false } else { left = knownLogin }
                expect(s.ui.phase == (knownLogin ? .revoked : .off) && s.ui.keychainItemLeft == left
                       && s.ui.canSignOut == left && store.readCount == (knownLogin ? 1 : 0)
                       && store.deletes == (knownLogin ? 0 : 1) && store.token == (knownLogin ? tokB : nil)
                       && selfTestDefaults.string(forKey: "syncLogin") == (knownLogin ? "selftest-login" : nil)
                       && http.calls.count == 3,
                       "M-1 knownLogin=\(knownLogin), read=\(result): protect published token; otherwise delete without reading")
            }
        }
        selfTestDefaults.clear()
        let store = SelfTestKeychainStore(nil), http = loginHTTP()
        let s = makeSync(http, store)
        s.startLogin()
        check(s.selfTestWaitForQueue(), "M-2 publication queue finished")
        expect(s.ui.phase == .on && s.ui.login == "selftest-login"
               && selfTestDefaults.string(forKey: "syncLogin") == "selftest-login", "M-2 sign-in published")
        let calls = http.calls.count, reads = store.readCount
        s.cancelLogin()
        expect(s.ui.phase == .on && s.ui.login == "selftest-login" && s.ui.keychainItemLeft
               && selfTestDefaults.string(forKey: "syncLogin") == "selftest-login"
               && !selfTestDefaults.bool(forKey: "syncRevoked") && store.token == tokA
               && store.writes == 1 && store.deletes == 0 && store.readCount == reads && http.calls.count == calls,
               "M-2 cancel after publication is a no-op: live sign-in and token retained")
    }

    // 16. Clamp both a valid large sum and the accumulator returned after overflow.
    expect(usageSum(900_000_000_000_000, 900_000_000_000_000) == 1_000_000_000_000_000,
           "16 two 9e14 contributions sum to 1e15")
    expect(usageSum(7, Int.max) == 7 && usageSum(Int.max, 1) == 1_000_000_000_000_000,
           "16 overflow keeps the old accumulator, capped at 1e15")

    // 17. CoreText measurement only: no app/window, screenshot or real defaults.
    for lang in ["ru", "en"] {
        let hint = syncSignOutHint(lang)
        let a = ctAttr(hint, ctFont(10.5, .regular), cg(gray(1, 0.5)))
        let fs = CTFramesetterCreateWithAttributedString(a)
        let rect = CGRect(x: 0, y: 0, width: PANEL_W - 32 - 28, height: SET_SYNC_SIGNOUT_HINT_H)
        let frame = CTFramesetterCreateFrame(fs, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
        let lines = CTFrameGetLines(frame) as! [CTLine]
        expect(CTFrameGetVisibleStringRange(frame).length == a.length && lines.count == 2
               && hint.components(separatedBy: "\n").last == "github.com/settings/applications",
               "17 \(lang) sign-out hint fits two lines; applications address intact")
    }
    for phase in [SyncPhase.on, .revoked, .off] {
        var st = SyncUIState(phase: phase, keychainItemLeft: true)
        st.machines = (1...3).map { SyncMachine(name: "selftest-\($0)", os: "macOS", updated: nil, isSelf: $0 == 1) }
        st.lastError = "selftest error"
        let cardH = setSyncCardH(st)
        let beforeCardH = phase == .on
            ? SET_ROW_H + 3 * SET_SYNC_MROW_H + 4 + SET_SYNC_STATUS_H + SET_SYNC_STATUS_H - 4
            : SET_ROW_H + SET_SYNC_NOTE_H + (phase == .revoked ? SET_SYNC_STATUS_H : 0)
        // Advanced settings: sync card -> gap -> sounds row -> gap -> About caption.
        let caption = SET_SYNC_TOP + cardH + SET_GAP + SET_ROW_H + SET_GAP
        let beforeCaption = SET_SYNC_TOP + beforeCardH + SET_GAP + SET_ROW_H + SET_GAP
        for extraAboutLine in [false, true] {
            var about = AboutState(); about.msg = extraAboutLine ? .checkFailed : .none
            let before = settingsTotalHeight(about, aboutCap: beforeCaption)
            let after = settingsTotalHeight(about, aboutCap: caption)
            expect(after <= 860 && after - before == SET_SYNC_SIGNOUT_HINT_H,
                   "17 settings \(phase), 3 machines, lastError, About line=\(extraAboutLine): \(Int(before)) -> \(Int(after)) pt <= 860")
        }
        if phase == .revoked || phase == .off {
            st.keychainItemLeft = false
            expect(setSyncCardH(st) == beforeCardH && !st.canSignOut,
                   "17 \(phase) without Keychain item: no sign-out link or hint height")
        }
    }

    // REMOTE-LIMITS C1 (Sources/RemoteLimitsSelfTests.swift): merge v1.1, reader limits, resolver, injected now.
    failures += runRemoteLimitsSelfTests(defaults: selfTestDefaults, root: selfTestRoot)
    failures += runRemoteLimitsC4SelfTests(defaults: selfTestDefaults, root: selfTestRoot)

    selfTestDefaults.clear()
    try? FileManager.default.removeItem(atPath: remoteFile)
    try? FileManager.default.removeItem(atPath: selfTestRoot)
    print(failures == 0 ? "OK regression cases: all passed" : "FAIL regression cases: \(failures) failed")
    exit(failures == 0 ? 0 : 1)
}

if CommandLine.arguments.contains("--advanced-dump") {
    let t0 = Date()
    UsageHistory.shared.load(); UsageLogs.shared.load()
    let changed = UsageLogs.shared.scanSync()
    let ix = UsageLogs.shared.snapshot()
    print(String(format: "scan: %.1fs, changed=%@, files=%d", Date().timeIntervalSince(t0), changed ? "yes" : "no", ix.files.count))
    for product in ["claude", "codex"] {
        print("== \(product)")
        for d in dailyUsage(product, days: 10, index: ix) where d.turns > 0 {
            let models = d.byModel.map { "\(modelDisplayName($0.model)) $\(String(format: "%.2f", $0.usd))" }.joined(separator: ", ")
            print(String(format: "  %@ turns=%4d tokens=%12d usd=%7.2f  [%@]", d.day, d.turns, d.tokens, d.usd, models))
        }
        let m = moneySummary(product, plan: nil, index: ix)
        print(String(format: "  money: api35=$%.2f perDay=$%.2f perActive=$%.2f sub=$%.0f/mo%@ ratio=x%.1f", m.usdApi, m.perCalendarDay, m.perActiveDay, m.subMonthly, m.subEstimated ? " (est)" : "", m.ratio))
    }
    var c = LimitData(), x = LimitData()
    if let cd = try? Data(contentsOf: URL(fileURLWithPath: CACHE_PATH)), let cj = (try? JSONSerialization.jsonObject(with: cd)) as? [String: Any] {
        if let m = cj["claude"] as? [String: Any] { c = dict2ld(m) }
        if let m = cj["codex"] as? [String: Any] { x = dict2ld(m) }
    }
    for (name, d) in [("claude", c), ("codex", x)] {
        for l in pacedLimits(d, product: name) {
            guard let p = l.pace else { print("  \(name) \(l.name): no window"); continue }
            let f = DateFormatter(); f.dateFormat = "EEE dd.MM HH:mm"
            print(String(format: "  %@ %@: used=%.0f%% plan=%.1f%% delta=%+.1f rate=%.2f%%/h proj=%@ runsOut=%@ recent=%@", name, l.name, p.used, p.planPct, p.deltaPts, p.avgRatePerH,
                         p.projectedPct.map { String(format: "%.0f%%", $0) } ?? "—", p.runsOutAt.map { f.string(from: $0) } ?? "lasts", p.recentRatePerH.map { String(format: "%.2f", $0) } ?? "n/a"))
        }
    }
    print("history samples:", UsageHistory.shared.samples("claude", acct: localHistoryKey("claude"), since: Date(timeIntervalSince1970: 0)).count, "/", UsageHistory.shared.samples("codex", acct: localHistoryKey("codex"), since: Date(timeIntervalSince1970: 0)).count)
    exit(0)
}


if CommandLine.arguments.contains("--advanced-preview") {
    UsageHistory.shared.load(); UsageLogs.shared.load(); UsageLogs.shared.scanSync()
    var c = LimitData(), x = LimitData()
    if let cd = try? Data(contentsOf: URL(fileURLWithPath: CACHE_PATH)), let cj = (try? JSONSerialization.jsonObject(with: cd)) as? [String: Any] {
        if let m = cj["claude"] as? [String: Any] { c = dict2ld(m); c.fromCache = false }
        if let m = cj["codex"] as? [String: Any] { x = dict2ld(m); x.fromCache = false }
    }
    let dd = UserDefaults.standard
    let s: CGFloat = 2
    func save(_ ctx: CGContext, _ path: String) {
        guard let img = ctx.makeImage() else { return }
        let data = NSMutableData()
        if let dst = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dst, img, nil)
            if CGImageDestinationFinalize(dst) { try? (data as Data).write(to: URL(fileURLWithPath: path)) }
        }
    }
    func render(_ cl: LimitData, _ cx: LimitData, _ path: String) {
        let h = advancedHeight(cl, cx)
        guard let ctx = bitmapContext(Int(PANEL_W * s), Int(h * s)) else { return }
        ctx.scaleBy(x: s, y: s)
        _ = drawAdvanced(ctx, size: CGSize(width: PANEL_W, height: h), claude: cl, codex: cx, interval: POLL_DEFAULT, updated: Date(), about: AboutState())
        save(ctx, path); print(path, Int(h), "pt")
    }
    let out = CommandLine.arguments.last ?? "/tmp"
    // The preview shares the app's defaults domain — snapshot the user's settings and put them
    // back afterwards instead of wiping them (it once switched a user's panel back to Simple).
    let keep = ["lang", "advanced", "advHistExpanded", "advHistProduct"].map { ($0, dd.object(forKey: $0)) }
    dd.set(true, forKey: "advanced")
    for lang in ["ru", "en"] {
        dd.set(lang, forKey: "lang")
        dd.set(true, forKey: "advHistExpanded"); dd.set("claude", forKey: "advHistProduct"); render(c, x, "\(out)/adv-\(lang)-expanded.png")
        dd.set("codex", forKey: "advHistProduct"); render(c, x, "\(out)/adv-\(lang)-codex.png")
        dd.set(false, forKey: "advHistExpanded"); render(c, x, "\(out)/adv-\(lang)-collapsed.png")
    }
    dd.set("ru", forKey: "lang"); dd.set(true, forKey: "advHistExpanded"); dd.set("claude", forKey: "advHistProduct")
    var ex = c; ex.auth = .expired; ex.error = "sign-in expired"; ex.asOf = Date().addingTimeInterval(-22 * 3600)
    render(ex, x, "\(out)/adv-expired.png")
    var noCodex = x; noCodex.present = false
    render(c, noCodex, "\(out)/adv-claude-only.png")
    // Sync states: settings block (off / code / on / revoked) + the history header with 2 PCs.
    func renderSettings(_ path: String) {
        let about = AboutState(), sh = settingsTotalHeight(about)
        guard let ctx = bitmapContext(Int(PANEL_W * s), Int(sh * s)) else { return }
        ctx.scaleBy(x: s, y: s)
        _ = drawSettings(ctx, size: CGSize(width: PANEL_W, height: sh), about: about)
        save(ctx, path); print(path, Int(sh), "pt")
    }
    let mac = SyncMachine(name: Host.current().localizedName ?? "Mac", os: "macOS", updated: Date(), isSelf: true)
    let astra = SyncMachine(name: "astra-desktop", os: "Astra Linux SE", updated: Date().addingTimeInterval(-7 * 60), isSelf: false)
    for lang in ["ru", "en"] {
        dd.set(lang, forKey: "lang")
        SYNC_PREVIEW = SyncUIState(); renderSettings("\(out)/sync-\(lang)-off.png")
        SYNC_PREVIEW = SyncUIState(phase: .awaitingCode, userCode: "WDJB-MJHT"); renderSettings("\(out)/sync-\(lang)-code.png")
        do {
            let sh = settingsTotalHeight(AboutState())
            if let ctx = bitmapContext(Int(PANEL_W * s), Int(sh * s)) {
                ctx.scaleBy(x: s, y: s)
                _ = drawSettings(ctx, size: CGSize(width: PANEL_W, height: sh), about: AboutState(), copied: "WDJB-MJHT")
                save(ctx, "\(out)/sync-\(lang)-code-copied.png")
            }
        }
        SYNC_PREVIEW = SyncUIState(phase: .on, login: "ArrivaRUS", machines: [mac, astra], lastSync: Date()); renderSettings("\(out)/sync-\(lang)-on.png")
        render(c, x, "\(out)/sync-\(lang)-panel.png")
        SYNC_PREVIEW = SyncUIState(phase: .revoked, login: "ArrivaRUS"); renderSettings("\(out)/sync-\(lang)-revoked.png")
    }
    dd.set("ru", forKey: "lang")
    SYNC_PREVIEW = SyncUIState(phase: .on, login: "ArrivaRUS", machines: [mac, astra], lastSync: Date())
    renderSettings("\(out)/settings-sounds-closed.png")
    do {
        let sh = soundsPageHeight()
        if let ctx = bitmapContext(Int(PANEL_W * s), Int(sh * s)) {
            ctx.scaleBy(x: s, y: s)
            _ = drawSettings(ctx, size: CGSize(width: PANEL_W, height: sh), about: AboutState(), soundsPage: true)
            save(ctx, "\(out)/settings-sounds-page.png"); print("\(out)/settings-sounds-page.png", Int(sh), "pt")
        }
    }
    dd.set(false, forKey: "advanced"); SYNC_PREVIEW = nil
    renderSettings("\(out)/settings-simple-closed.png")
    SYNC_PREVIEW = nil
    for (k, v) in keep { if let v = v { dd.set(v, forKey: k) } else { dd.removeObject(forKey: k) } }
    exit(0)
}

// Regenerate all docs/ screenshots (RU + EN) from the live draw code. Run from the repo root.
if CommandLine.arguments.contains("--screenshots") {
    let s2: CGFloat = 2
    func savePNG(_ ctx: CGContext, _ path: String) {
        guard let img = ctx.makeImage() else { return }
        let data = NSMutableData()
        if let dst = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dst, img, nil)
            if CGImageDestinationFinalize(dst) { try? (data as Data).write(to: URL(fileURLWithPath: path)) }
        }
    }
    func demo(_ sess: Double, _ wk: Double, _ srOff: TimeInterval, _ wrOff: TimeInterval) -> LimitData {
        var d = LimitData(); d.present = true; d.session = sess; d.weekly = wk
        d.sessionReset = Date().addingTimeInterval(srOff); d.weeklyReset = Date().addingTimeInterval(wrOff); d.asOf = Date()
        return d
    }
    var claude = demo(24, 58, 2 * 3600, 4 * 86400)        // blue / amber
    claude.scoped = ScopedLimit(name: "Fable", percent: 46,
                                reset: Date().addingTimeInterval(4 * 86400), severity: "normal")
    var codex  = demo(76, 43, 3 * 3600 + 1800, 2 * 86400) // amber / blue
    codex.resetCredits = 2                                 // show the banked-resets badge
    let claudeOnly = claude; var noCodex = codex; noCodex.present = false

    // menu-bar strips (language-neutral)
    writePreview([(claude, "claude_128.png"), (codex, "codex_128.png")], dark: true,  to: "docs/menubar-dark.png")
    writePreview([(claude, "claude_128.png"), (codex, "codex_128.png")], dark: false, to: "docs/menubar-light.png")
    writePreview([(claudeOnly, "claude_128.png")], dark: true, to: "docs/menubar-single.png")

    let notes = [
        ReleaseNote(version: "2.2", date: "2026-06-28", body: "<!--RU-->\n**Язык интерфейса.**\n- Русский и английский, по умолчанию русский\n- Релиз-ноуты на выбранном языке\n<!--EN-->\n**Interface language.**\n- Russian and English, Russian by default\n- Release notes in the chosen language"),
        ReleaseNote(version: "2.1", date: "2026-06-28", body: "<!--RU-->\n**Экран «Что нового».**\nЗаметки за все пропущенные версии, с прокруткой.\n<!--EN-->\n**\"What's new\" screen.**\nNotes for every version you skipped, scrollable."),
        ReleaseNote(version: "2.0", date: "2026-06-28", body: "<!--RU-->\n**Автообновления.**\nФоновая проверка, скачивание с прогрессом, установка с перезапуском.\n<!--EN-->\n**Automatic updates.**\nBackground checks, download with progress, install & relaunch."),
    ]
    func renderPanel(_ c: LimitData, _ x: LimitData, _ about: AboutState, _ path: String) {
        let ph = panelMainHeight(c, x)
        guard let ctx = bitmapContext(Int(PANEL_W * s2), Int(ph * s2)) else { return }
        ctx.scaleBy(x: s2, y: s2)
        _ = drawPanel(ctx, size: CGSize(width: PANEL_W, height: ph), claude: c, codex: x, interval: POLL_DEFAULT, updated: Date(), about: about)
        savePNG(ctx, path)
    }
    func renderSettings(_ about: AboutState, _ path: String) {
        let sh = settingsTotalHeight(about)
        guard let ctx = bitmapContext(Int(PANEL_W * s2), Int(sh * s2)) else { return }
        ctx.scaleBy(x: s2, y: s2)
        _ = drawSettings(ctx, size: CGSize(width: PANEL_W, height: sh), about: about)
        savePNG(ctx, path)
    }
    func renderWhatsNew(_ about: AboutState, _ path: String) {
        let ch = notesContentHeight(notesAttributedString(notes), width: WN_CONTENT_W)
        let th = min(540, WN_HEADER + WN_FOOTER + ch), vpH = th - WN_HEADER - WN_FOOTER
        guard let ctx = bitmapContext(Int(PANEL_W * s2), Int(th * s2)) else { return }
        ctx.scaleBy(x: s2, y: s2)
        _ = drawWhatsNew(ctx, size: CGSize(width: PANEL_W, height: th), notes: notes, loading: false, error: "", scroll: 0, contentH: ch, viewportH: vpH, about: about)
        savePNG(ctx, path)
    }
    let dd = UserDefaults.standard, savedLang = dd.string(forKey: "lang")
    var wnAbout = AboutState(); wnAbout.availVersion = "2.2.2"; wnAbout.availURL = "x"
    // Advanced view on demo data: a deterministic month of usage across a few models.
    var demoIx = UsageIndex()
    let today = Calendar.current.startOfDay(for: Date())
    for back in 0..<42 {
        let day = dayKey(Calendar.current.date(byAdding: .day, value: -back, to: today)!)
        let wave = [1.0, 0.2, 0.0, 0.6, 1.4, 0.9, 0.3][back % 7] * (back < 7 ? 1.0 : 0.7)
        if wave == 0 { continue }
        var f = DayModelUsage(); f.input = Int(wave * 3_800_000); f.output = Int(wave * 40_000); f.turns = Int(wave * 60)
        var o = DayModelUsage(); o.input = Int(wave * 1_500_000); o.output = Int(wave * 20_000); o.turns = Int(wave * 20)
        demoIx.add("claude", day, "claude-fable-5-1", f); demoIx.add("claude", day, "claude-opus-5", o)
        var a = DayModelUsage(); a.input = Int(wave * 900_000); a.output = Int(wave * 12_000); a.turns = Int(wave * 25)
        var sl = DayModelUsage(); sl.input = Int(wave * 1_200_000); sl.output = Int(wave * 8_000); sl.turns = Int(wave * 15)
        demoIx.add("codex", day, "gpt-6-astra", a); demoIx.add("codex", day, "gpt-5.6-sol", sl)
    }
    UsageLogs.shared.useForPreview(demoIx)
    UsageHistory.shared.useForPreview([UsageSample(t: Date().timeIntervalSince1970 - 86400 * 3, product: "claude", session: 10, weekly: 30, scoped: nil, scopedName: nil, sessionReset: nil, weeklyReset: nil),
                                       UsageSample(t: Date().timeIntervalSince1970 - 86400 * 3, product: "codex", session: nil, weekly: 20, scoped: nil, scopedName: nil, sessionReset: nil, weeklyReset: nil)])
    var advClaude = claude; advClaude.weekly = 58; advClaude.weeklyReset = Date().addingTimeInterval(4 * 86400); advClaude.plan = "max"
    var advCodex = codex; advCodex.session = nil; advCodex.sessionReset = nil; advCodex.plan = "pro"
    let savedTier = dd.string(forKey: "claudeTier"), savedSubC = dd.object(forKey: "subClaude"), savedSubX = dd.object(forKey: "subCodex")
    dd.set("default_claude_max_20x", forKey: "claudeTier"); dd.set(200.0, forKey: "subClaude"); dd.set(200.0, forKey: "subCodex")
    let savedAdv = dd.bool(forKey: "advanced"), savedExp = dd.bool(forKey: "advHistExpanded"), savedHP = dd.string(forKey: "advHistProduct")
    dd.set(true, forKey: "advanced"); dd.set(true, forKey: "advHistExpanded"); dd.set("claude", forKey: "advHistProduct")
    func renderAdvanced(_ c: LimitData, _ x: LimitData, _ path: String) {
        let h = advancedHeight(c, x)
        guard let ctx = bitmapContext(Int(PANEL_W * s2), Int(h * s2)) else { return }
        ctx.scaleBy(x: s2, y: s2)
        _ = drawAdvanced(ctx, size: CGSize(width: PANEL_W, height: h), claude: c, codex: x, interval: POLL_DEFAULT, updated: Date(), about: AboutState())
        savePNG(ctx, path)
    }
    for lang in ["ru", "en"] {
        dd.set(lang, forKey: "lang")
        let sfx = lang == "en" ? "-en" : ""
        renderAdvanced(advClaude, advCodex, "docs/advanced\(sfx).png")
        renderPanel(claude, codex, AboutState(), "docs/panel\(sfx).png")
        renderPanel(claudeOnly, noCodex, AboutState(), "docs/panel-single\(sfx).png")
        renderSettings(AboutState(), "docs/settings\(sfx).png")
        renderWhatsNew(wnAbout, "docs/whatsnew\(sfx).png")
    }
    dd.set(savedLang, forKey: "lang")
    dd.set(savedAdv, forKey: "advanced"); dd.set(savedExp, forKey: "advHistExpanded")
    if let v = savedHP { dd.set(v, forKey: "advHistProduct") } else { dd.removeObject(forKey: "advHistProduct") }
    if let v = savedTier { dd.set(v, forKey: "claudeTier") } else { dd.removeObject(forKey: "claudeTier") }
    if let v = savedSubC { dd.set(v, forKey: "subClaude") } else { dd.removeObject(forKey: "subClaude") }
    if let v = savedSubX { dd.set(v, forKey: "subCodex") } else { dd.removeObject(forKey: "subCodex") }
    print("screenshots written to docs/"); exit(0)
}

if CommandLine.arguments.contains("--check-update") {
    if let (ver, url) = latestRelease() {
        print("latest=\(ver) current=\(APP_VERSION) newer=\(versionGreater(ver, APP_VERSION))")
        print("dmg=\(url)")
    } else { print("check failed") }
    exit(0)
}

if CommandLine.arguments.contains("--codex-live") {
    let local = fetchCodex(live: false)
    let live = fetchCodex(live: true)
    print("local : session=\(local.session.map{Int($0)} ?? -1)% weekly=\(local.weekly.map{Int($0)} ?? -1)% asOf=\(local.asOf?.description ?? "nil")")
    print("live  : session=\(live.session.map{Int($0)} ?? -1)% weekly=\(live.weekly.map{Int($0)} ?? -1)% plan=\(live.plan ?? "nil")")
    exit(0)
}

let lockFD = open(LOCK_PATH, O_CREAT | O_RDWR, 0o644)
if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
    // Another instance already owns the lock — exit quietly.
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu-bar only, no Dock icon
app.run()
