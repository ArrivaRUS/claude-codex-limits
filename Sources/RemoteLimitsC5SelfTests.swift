import Foundation
import CoreText

// C5 — written RED before implementation, 2026-10-31.
// Requirements: test-plan C5-01/02; plans C5; UX §2/§9.3; protocol captions,
// latest-setAt and text safety; C5 scope D4b/D5/D6 agreed with coordinator.
// Isolation 006/011/013: pure models only, explicit clocks and fake waits. The
// file reads use shared golden fixtures or isolated publisher/history fixtures.
// Only RAM-backed test defaults; no credentials,
// Keychain helpers, network, real timers, AppKit initialization or user logs.
// The settings-height vectors have lastError=nil, avoiding CoreText measuring.
// These checks do not establish actual system-prompt lifetime or native UI fit.
// New contracts (no production stand-ins are defined here):
// remoteCaptionValidatedInput(_:english:) -> { value:String, error:String? }
// remoteCaptionRecord(_:at:english:) -> RemoteCaption? (empty = reset tombstone)
// remoteCaptionMerge(local:remote:now:) -> [String:RemoteCaption]
// githubKeychainTimeoutSeconds(interactive:) -> Double (120 / 15)
// githubKeychainWait(timeout:now:waits:[(Double)->Bool]) -> Bool
// syncShowsKeychainRetry(_ issue:String?) -> Bool
// remoteSimpleHeaderLayout(availableWidth:measuredLabelWidth:measuredValueWidth:)
//   -> (labelWidth:Double,valueWidth:Double,gap:Double,wrapsValue:Bool)

private typealias C5Check = (Bool, String) -> Void
private let C5_NOW = Date(timeIntervalSince1970: 1_793_462_400) // 2026-10-31 16:00 UTC
private let C5_LABEL = "3f9a0c71b2d4e5f6"
private func c5ISO(_ text: String) -> Date? { ISO8601DateFormatter().date(from: text) }
private func c5CaptionEqual(_ a: RemoteCaption?, _ b: RemoteCaption?) -> Bool {
    a?.text == b?.text && a?.setAt == b?.setAt
}
private func c5MapEqual(_ a: [String: RemoteCaption], _ b: [String: RemoteCaption]) -> Bool {
    Set(a.keys) == Set(b.keys) && a.allSatisfy { c5CaptionEqual($0.value, b[$0.key]) }
}

private func c5C501(_ check: C5Check) {
    guard let dir = remoteLimitsFixturesDir(),
          let data = FileManager.default.contents(atPath: dir + "/captions-c5.json"),
          let fixture = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let nowISO = fixture["now"] as? String, let now = c5ISO(nowISO),
          let label = fixture["label"] as? String,
          let cases = fixture["cases"] as? [[String: Any]], !cases.isEmpty else {
        check(false, "C5-01 shared captions-c5.json is readable and contains cases"); return
    }
    var ids = Set<String>()
    for vector in cases {
        let id = vector["id"] as? String ?? "missing-id"; ids.insert(id)
        guard let machines = vector["machines"] as? [[String: Any]], machines.count == 2,
              let expected = vector["expected"] as? [String: Any],
              let text = expected["text"] as? String, let iso = expected["setAt"] as? String,
              let at = c5ISO(iso) else {
            check(false, "C5-01 \(id): two machines and explicit golden text/setAt"); continue
        }
        var contents: [String: String] = [:], maps: [[String: RemoteCaption]] = []
        for (index, machine) in machines.enumerated() {
            guard let body = try? JSONSerialization.data(withJSONObject: machine, options: [.sortedKeys]),
                  let raw = (machine["captions"] as? [String: [String: Any]])?[label],
                  let rawText = raw["text"] as? String, let rawISO = raw["setAt"] as? String,
                  let rawAt = c5ISO(rawISO) else {
                check(false, "C5-01 \(id)/\(index): valid golden machine envelope"); continue
            }
            let identity = (machine["machine"] as? [String: Any])?["id"] as? String ?? String(index)
            contents["machine-\(identity).json"] = String(decoding: body, as: UTF8.self)
            maps.append([label: RemoteCaption(text: rawText, setAt: rawAt)])
        }
        guard maps.count == 2 else { continue }
        let want = RemoteCaption(text: text, setAt: at)
        for (left, right) in [(maps[0], maps[1]), (maps[1], maps[0])] {
            let merged = remoteCaptionMerge(local: left, remote: right, now: now)
            check(c5CaptionEqual(merged[label], want), "C5-01 \(id): latest setAt wins in both machine directions")
            check(c5MapEqual(remoteCaptionMerge(local: merged, remote: right, now: now), merged),
                  "C5-01 \(id): replaying an older record is idempotent, including reset")
        }
        let cache = mergeV11(contents, excluding: "not-a-fixture-machine", now: now)
        check(c5CaptionEqual(cache.captions?[label], want), "C5-01 \(id): real wire reader agrees with golden merge")
        for own in machines {
            guard let ownID = (own["machine"] as? [String: Any])?["id"] as? String,
                  var accounts = own["accounts"] as? [[String: Any]], !accounts.isEmpty else {
                check(false, "C5-01 \(id): own-file parity fixture has an identity and account"); continue
            }
            var ownEnvelope = own, withOwnUsage = contents
            let usage: [String: Any] = ["2026-10-31": ["fixture": ["input": 7]]]
            accounts[0]["days"] = usage; ownEnvelope["accounts"] = accounts
            ownEnvelope["days"] = ["claude": usage]
            guard let bytes = try? JSONSerialization.data(withJSONObject: ownEnvelope, options: [.sortedKeys]) else {
                check(false, "C5-01 \(id): own-file parity envelope encodes"); continue
            }
            withOwnUsage["machine-\(ownID).json"] = String(decoding: bytes, as: UTF8.self)
            let withoutOwn = mergeV11(withOwnUsage, excluding: ownID, now: now)
            check(c5CaptionEqual(withoutOwn.captions?[label], want),
                  "C5-01 \(id)/\(ownID): own-file caption still participates in latest-setAt merge")
            check(withoutOwn.days.isEmpty && !withoutOwn.machines.contains { $0.id == ownID }
                  && !(withoutOwn.accounts ?? []).contains { $0.machineId == ownID },
                  "C5-01 own-file caption participation does not import own usage, account or machine")
        }
        let views = resolveAccounts(local: (LimitData(), LimitData()), localIds: [:], remote: cache,
            hidden: [], menu: [:], sync: ReaderSyncState(phase: .on, lastReadOkAt: now), now: now)
        guard let view = views.first(where: { $0.label == label }) else {
            check(false, "C5-01 \(id): golden account reaches resolver"); continue
        }
        check(text.isEmpty ? view.caption == remoteDefaultCaption(view) && !view.caption.isEmpty : view.caption == text,
              "C5-01 \(id): custom text displays; newer empty tombstone restores default")
    }
    check(ids.contains("latest-mac") && ids.contains("reset"), "C5-01 golden covers latest Mac caption and Linux reset")

    let old = now.addingTimeInterval(-60), newer = now.addingTimeInterval(-30)
    let a = [C5_LABEL: RemoteCaption(text: "А", setAt: old)]
    let b = [C5_LABEL: RemoteCaption(text: "Б", setAt: old)]
    let ab = remoteCaptionMerge(local: a, remote: b, now: now)
    check(c5MapEqual(ab, remoteCaptionMerge(local: b, remote: a, now: now)) && ab[C5_LABEL]?.text == "Б",
          "C5-01 equal timestamps converge by Unicode-scalar lexical max, independent of read order")
    let legacy = [C5_LABEL: RemoteCaption(text: "Я legacy", setAt: nil)]
    check(remoteCaptionMerge(local: legacy, remote: a, now: now)[C5_LABEL]?.text == "А"
          && remoteCaptionMerge(local: a, remote: legacy, now: now)[C5_LABEL]?.text == "А",
          "C5-01 valid setAt outranks a legacy nil timestamp in both directions")
    let unrelated = "0000000000000001"
    let combined = remoteCaptionMerge(local: a, remote: [unrelated: RemoteCaption(text: "Other", setAt: newer)], now: now)
    check(combined.count == 2 && combined[C5_LABEL]?.text == "А" && combined[unrelated]?.text == "Other",
          "C5-01 merging captions preserves unrelated labels")
    let bmp = [label: RemoteCaption(text: "\u{FFFD}", setAt: old)]
    let astral = [label: RemoteCaption(text: "🚀", setAt: old)]
    check(remoteCaptionMerge(local: bmp, remote: astral, now: now)[label]?.text == "🚀"
          && remoteCaptionMerge(local: astral, remote: bmp, now: now)[label]?.text == "🚀",
          "C5-01 same-time convergence uses Unicode scalar order, not UTF-16 order")
    let ceiling = [label: RemoteCaption(text: "accepted", setAt: now.addingTimeInterval(60))]
    let future = [label: RemoteCaption(text: "future", setAt: now.addingTimeInterval(61))]
    check(remoteCaptionMerge(local: ceiling, remote: future, now: now)[label]?.text == "accepted",
          "C5-01 future setAt beyond the 60-second allowance cannot win")
    c5C501Publication(check)
}

// Reviewer P1: grapheme-cluster iteration missed decorated separators. Every
// scalar below remains forbidden, including compatibility forms and suffixes
// beyond the 32-scalar limit. Exercise input and own/foreign wire paths.
private func c5DecoratedSeparators() -> [String] {
    var values: [String] = []
    for separator in ["@", "/", "\\", "＠", "／", "＼"] {
        for mark in ["\u{301}", "\u{FE0F}"] {
            for prefix in ["x", String(repeating: "a", count: 33)] {
                values.append(prefix + separator + mark + "suffix")
            }
        }
    }
    return values
}

private func c5C501Sanitization(_ check: C5Check) {
    var vectors: [(String, String?)] = [
        ("A\nB\r\tC", "ABC"), ("A\u{0}\u{202E}\u{200B}B", "AB"),
        ("A\u{2028}B\u{2029}C", "ABC"), ("e\u{301}", "é"),
        (String(repeating: "e\u{301}", count: 33), String(repeating: "é", count: 32)),
        (String(repeating: "🙂", count: 33), String(repeating: "🙂", count: 32)),
        ("user@example.invalid", nil), ("path/name", nil), ("path\\name", nil),
        ("user＠host", nil), ("path／name", nil), ("path＼name", nil),
        (String(repeating: "a", count: 33) + "@suffix", nil), ("", "")
    ]
    for raw in c5DecoratedSeparators() { vectors.append((raw, nil)) }
    let stamp = ISO8601DateFormatter().string(from: C5_NOW)
    for (index, vector) in vectors.enumerated() {
        let object: [String: Any] = ["schema": 1, "machine": ["id": "c5-hostile", "name": "fixture"],
            "updated": stamp, "days": [String: Any](),
            "captions": [C5_LABEL: ["text": vector.0, "setAt": stamp]]]
        guard let bytes = try? JSONSerialization.data(withJSONObject: object) else {
            check(false, "C5-01 hostile wire fixture encodes"); continue
        }
        let contents = ["machine-c5-hostile.json": String(decoding: bytes, as: UTF8.self)]
        for excluding in ["other", "c5-hostile"] {
            let cache = mergeV11(contents, excluding: excluding, now: C5_NOW)
            check(cache.captions?[C5_LABEL]?.text == vector.1,
                  "C5-01 hostile wire \(index): own/foreign reader cleans NFC/Cc/Cf/length and rejects separators whole")
        }
    }
}

private final class C5KeychainTrap: SyncKeychain {
    var calls = 0
    func read() -> SyncKeychainRead { calls += 1; return .failure(-1) }
    func write(_ token: String) -> SyncKeychainStatus { calls += 1; return .failure(-1) }
    func delete() -> SyncKeychainStatus { calls += 1; return .failure(-1) }
}

private func c5C501Publication(_ check: C5Check) {
    let defaults = MemorySelfTestDefaults(), keychain = C5KeychainTrap()
    defaults.set(false, forKey: "monitor_claude"); defaults.set(false, forKey: "monitor_codex")
    defaults.set("fixturegist0000000000000000000001", forKey: "syncGistId")
    defaults.set("fixture-mac", forKey: "machineName")
    let at = "2026-10-31T15:00:00Z", later = "2026-10-31T15:30:00Z"
    defaults.set([C5_LABEL: ["text": "Команда", "setAt": at]], forKey: "localAccountCaptions")
    check(localAccountCaptions(defaults: defaults)[C5_LABEL]?.text == "Команда"
          && localAccountCaptions(defaults: defaults)[C5_LABEL]?.setAt == c5ISO(at),
          "C5-01 persisted dictionary decodes text and ISO setAt from injected defaults")
    var httpCalls = 0, snapshots = 0
    let sync = GitHubSync(transport: { _, _, _, _, _ in
        httpCalls += 1; return (0, nil, "C5 offline transport trap", [:])
    }, keychain: keychain, defaults: defaults,
       remotePath: NSTemporaryDirectory() + "ccl-c5-unused-" + UUID().uuidString + "/remote.json",
       machineId: "c5-publisher", clock: { C5_NOW }, publisherSnapshot: {
        snapshots += 1
        return C4PublisherSnapshot(days: [:], accountByDay: [:], localId: nil,
            codex: LimitData(present: false), poll: AutoPollState())
    })
    func file() -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(sync.selfTestFile().utf8))) as? [String: Any] ?? [:]
    }
    let first = file(), firstHash = c4Fingerprints(first)
    let published = (first["captions"] as? [String: [String: Any]])?[C5_LABEL]
    check(published?["text"] as? String == "Команда" && published?["setAt"] as? String == at,
          "C5-01 actual machineFile publishes persisted caption and its original setAt")
    defaults.set([C5_LABEL: ["text": "Работа", "setAt": later]], forKey: "localAccountCaptions")
    let renamed = file(), renameHash = c4Fingerprints(renamed)
    check(firstHash.push == renameHash.push && firstHash.meta != renameHash.meta,
          "C5-01 rename changes metaHash, never the usage-only pushHash")
    defaults.set([C5_LABEL: ["text": "", "setAt": later]], forKey: "localAccountCaptions")
    let reset = file(), resetHash = c4Fingerprints(reset)
    let tombstone = (reset["captions"] as? [String: [String: Any]])?[C5_LABEL]
    check(tombstone?["text"] as? String == "" && tombstone?["setAt"] as? String == later
          && resetHash.push == renameHash.push && resetHash.meta != renameHash.meta,
          "C5-01 actual publication retains reset tombstone and changes only metadata fingerprint")
    defaults.set([C5_LABEL: "Legacy"], forKey: "localAccountCaptions")
    let legacy = localAccountCaptions(defaults: defaults)[C5_LABEL]
    check(legacy?.text == "Legacy" && legacy?.setAt == Date(timeIntervalSince1970: 0),
          "C5-01 legacy string caption gains a deterministic epoch timestamp in memory")
    check(httpCalls == 0 && keychain.calls == 0 && snapshots == 3,
          "C5-01 actual publication uses injected snapshot with zero HTTP or credential operations")
}

private func c5C502(_ check: C5Check) {
    for (caption, expected) in [("Team", "Team"), ("Codex · vps", "Codex · vps"),
        ("e\u{301}\n\u{0001}\u{202E}🚀", "é🚀"),
        ("Mac＠a／b＼c@d/e\\f", "Macabcdef"),
        (String(repeating: "Ж", count: 33), String(repeating: "Ж", count: 32)),
        ("", "")] {
        let seed = remoteCaptionEditorSeed(caption)
        check(seed.text == expected && seed.count == expected.unicodeScalars.count
              && seed.selection == NSRange(location: 0, length: expected.utf16.count),
              "C5-02 editor opens current L cleaned/bounded with full UTF-16 selection and scalar counter")
        check(remoteCaptionValidatedInput(seed.text).error == nil,
              "C5-02 editor seed is safe even for a default label with forbidden separators")
    }
    for text in [String(repeating: "Я", count: 32), String(repeating: "🙂", count: 32)] {
        let bounded = remoteCaptionValidatedInput(text + "X")
        check(bounded.value == text && bounded.error == nil && bounded.value.unicodeScalars.count == 32,
              "C5-02 33rd scalar is excluded without rejecting a valid 32-scalar caption")
    }
    let composedBoundary = remoteCaptionValidatedInput(String(repeating: "e\u{301}", count: 33))
    check(composedBoundary.value == String(repeating: "é", count: 32) && composedBoundary.error == nil,
          "C5-02 NFC normalization precedes the 32-scalar limit")
    for (raw, clean) in [("e\u{301}", "é"), ("A\nB\r\tC", "ABC"),
                         ("A\u{0}\u{1B}\u{7F}\u{85}B", "AB"),
                         ("A\u{200B}\u{202E}\u{2066}B", "AB"), ("A\u{2028}B\u{2029}C", "ABC")] {
        let result = remoteCaptionValidatedInput(raw)
        check(result.value == clean && result.error == nil && remoteCaptionInput(raw) == clean,
              "C5-02 newline/Cc/Cf removal and NFC agree with existing editor")
    }
    let forbidden = ["user@example.invalid", "path/name", "path\\name", "user＠host", "path／name", "path＼name",
                     String(repeating: "a", count: 33) + "@suffix"] + c5DecoratedSeparators()
    for raw in forbidden {
        for english in [false, true] {
            let result = remoteCaptionValidatedInput(raw, english: english)
            check(result.value.isEmpty && !(result.error ?? "").isEmpty,
                  "C5-02 forbidden ASCII/fullwidth separators reject whole input before truncation with visible error")
            check(remoteCaptionRecord(raw, at: C5_NOW, english: english) == nil,
                  "C5-02 forbidden input cannot produce a published record or reset")
        }
        let edit = remoteCaptionEdit(original: "Original", draft: raw, command: .enter)
        check(!edit.committed && edit.value == "Original", "C5-02 rejected Enter preserves previous caption")
    }
    for raw in ["", "  "] {
        let result = remoteCaptionValidatedInput(raw)
        let record = remoteCaptionRecord(raw, at: C5_NOW)
        check(result.error == nil && record?.text == "" && record?.setAt == C5_NOW,
              "C5-02 empty/whitespace save publishes a dated reset tombstone")
    }
    let saved = remoteCaptionRecord("e\u{301}", at: C5_NOW)
    check(saved?.text == "é" && saved?.setAt == C5_NOW, "C5-02 committed record stores normalized text and injected time")
    let enter = remoteCaptionEdit(original: "Original", draft: "Команда %n", command: .enter)
    check(enter.committed && enter.value == "Команда %n" && enter.count == 10,
          "C5-02 Enter commits safe literal percent text with matching scalar counter")
    let escape = remoteCaptionEdit(original: "Original", draft: "Changed", command: .escape)
    check(!escape.committed && escape.value == "Original" && escape.text == "Original",
          "C5-02 Escape discards draft without a write")
    for command in [RemoteCaptionCommand.enter, .reset] {
        let reset = remoteCaptionEdit(original: "Original", draft: command == .reset ? "ignored" : "", command: command)
        check(reset.committed && reset.value == nil && reset.text.isEmpty && reset.count == 0,
              "C5-02 Reset and empty Enter restore default and clear counter")
    }
}

private func c5C503(_ check: C5Check) {
    check(githubKeychainTimeoutSeconds(interactive: true) == 120
          && githubKeychainTimeoutSeconds(interactive: false) == 15,
          "C5-03 explicit Keychain action gets 120 seconds; background retains 15")
    for (interactive, elapsed, succeeds) in [(true, 119.0, true), (true, 121.0, false),
                                            (false, 14.0, true), (false, 16.0, false)] {
        var clock = 1000.0, budgets: [Double] = []
        let timeout = githubKeychainTimeoutSeconds(interactive: interactive)
        let result = githubKeychainWait(timeout: timeout, now: { clock }, waits: [{ budget in
            budgets.append(budget); clock += min(elapsed, budget); return elapsed <= budget
        }])
        check(result == succeeds && budgets == [timeout],
              "C5-03 injected timer bounds interactive=\(interactive) elapsed=\(elapsed) without wall-clock waits")
    }
    var clock = 1000.0, budgets: [Double] = []
    let completed = githubKeychainWait(timeout: 120, now: { clock }, waits: [
        { remaining in budgets.append(remaining); clock += 50; return true },
        { remaining in budgets.append(remaining); clock += 69; return true }
    ])
    check(completed && budgets == [120, 70] && clock == 1119,
          "C5-03 process exit and output drain share one 120-second deadline")
    clock = 1000; budgets = []
    var unexpectedStage = 0
    let expired = githubKeychainWait(timeout: 120, now: { clock }, waits: [
        { remaining in budgets.append(remaining); clock += 119; return true },
        { remaining in budgets.append(remaining); clock += remaining; return false },
        { _ in unexpectedStage += 1; return true }
    ])
    check(!expired && budgets == [120, 1] && clock == 1120 && unexpectedStage == 0,
          "C5-03 drain receives only remaining second and timeout prevents later stages")
    clock = 1000
    let lateSuccess = githubKeychainWait(timeout: 120, now: { clock }, waits: [{ _ in clock += 121; return true }])
    check(!lateSuccess, "C5-03 a wait reporting success after the common deadline is still a timeout")
    for timeout in [0.0, -1.0] {
        var calls = 0
        let result = githubKeychainWait(timeout: timeout, now: { 1000 }, waits: [{ _ in calls += 1; return true }])
        check(!result && calls == 0, "C5-03 exhausted deadline cannot start an operation")
    }
}

private func c5C504(_ check: C5Check) {
    for issue in ["locked", "unreachable", "timeout", "permission_required"] {
        check(syncShowsKeychainRetry(issue), "C5-04 retry visible for \(issue)")
        for phase in [SyncPhase.off, .on, .revoked, .awaitingCode] {
            var plain = SyncUIState(); plain.phase = phase
            var failed = plain; failed.authReason = issue
            let visible = phase != .awaitingCode
            check(failed.error == nil && failed.lastError == nil && failed.keychainIssue == (visible ? issue : nil),
                  "C5-04 reason alone supplies recovery without an error-message fallback; awaiting code suppresses it")
            // In .on/.revoked the reason alone also draws the Settings error line, whose
            // height is CoreText-measured; this pre-NSApplication check stays
            // Foundation-only, so there it asserts the line's text and C5-14 (AppKit
            // tail) checks the drawn error + retry geometry.
            let errorLine = phase == .on || phase == .revoked
            check(failed.canRetryKeychain == visible
                  && (errorLine || setSyncCardH(failed) - setSyncCardH(plain) == (visible ? 36 : 0)),
                  "C5-04 \(issue): retry row exists only in an actionable settings phase")
            let expectedText: String? = visible ? githubAuthMessage(issue, language: appLang()) : nil
            check(failed.settingsErrorText == expectedText,
                  "C5-04 \(issue): reason alone supplies the Settings error text; awaiting code suppresses it")
            var signingIn = failed; signingIn.keychainRetryAvailable = true
            signingIn.prepareForGitHubLogin()
            check(signingIn.phase == .awaitingCode && signingIn.authReason == nil && signingIn.keychainIssue == nil
                  && !signingIn.canRetryKeychain && !signingIn.keychainRetryAvailable && syncWarning(signingIn) == nil,
                  "C5-04 sign-in clears recognized permission reason and hides recovery throughout awaiting code")
        }
    }
    for issue: String? in [nil, "", "oauth_denied", "cleanup_pending", "revoked", "LOCKED"] {
        check(!syncShowsKeychainRetry(issue), "C5-04 retry hidden without a recognized actionable Keychain issue")
    }
    var staleAvailability = SyncUIState(); staleAvailability.keychainRetryAvailable = true
    check(!staleAvailability.canRetryKeychain && setSyncCardH(staleAvailability) == setSyncCardH(SyncUIState()),
          "C5-04 stale scheduling flag alone cannot expose a dead Retry button or allocate its row")
    for language in ["ru", "en"] {
        for issue in ["locked", "unreachable", "timeout", "permission_required"] {
            var restored = SyncUIState(phase: .on, authState: "healthy", login: "fixture")
            restored.lastError = githubAuthMessage(issue, language: language)
            let canonicalIssue = issue == "unreachable" ? issue : "permission_required"
            check(restored.keychainIssue == canonicalIssue && restored.canRetryKeychain,
                  "C5-14 persisted Keychain error retains its action after authReason clears or language changes")
            restored.lastErrorAt = C5_NOW
            restored.prepareForGitHubLogin()
            check(restored.lastError == nil && restored.lastErrorAt == nil && !restored.canRetryKeychain,
                  "C5-04 sign-in clears persisted permission message and timestamp")
        }
    }
    var unrelated = SyncUIState(phase: .on, authState: "healthy", lastError: "HTTP 500")
    unrelated.keychainRetryAvailable = true
    check(unrelated.keychainIssue == nil && !unrelated.canRetryKeychain,
          "C5-14 unrelated network error and stale scheduling flag cannot create Keychain action")
}

private func c5C505(_ check: C5Check) {
    // Injected dimensions model measured labels; actual system-font PNG checks
    // remain required. Both reset lengths must fit by shrinking only the value.
    let labels: [(String, Double)] = [("Сессия", 38), ("Неделя", 41), ("Session", 43), ("Weekly", 40)]
    let resets: [(String, Double)] = [("через 2 ч 14 мин", 81), ("11.11 15:43", 62),
                                     ("in 2 h 14 min", 69), ("11.11 15:43", 62)]
    for width in [130.0, 300.0] {
        for (label, labelWidth) in labels {
            for (reset, valueWidth) in resets {
                let layout = remoteSimpleHeaderLayout(availableWidth: width,
                    measuredLabelWidth: labelWidth, measuredValueWidth: valueWidth)
                check(layout.labelWidth == labelWidth && layout.gap >= 6 && !layout.wrapsValue,
                      "C5-05 \(label)/\(reset)/\(width): complete measured label and at least 6pt separation on existing row")
                check(layout.valueWidth >= 0 && layout.valueWidth <= valueWidth
                      && layout.labelWidth + layout.gap + layout.valueWidth <= width,
                      "C5-05 reset width yields before label/gap and cannot overlap or escape the card")
                if labelWidth + 6 + valueWidth <= width {
                    check(layout.valueWidth == valueWidth, "C5-05 reset retains natural width when measured text fits")
                }
            }
        }
    }
}

private func c5DateView(_ at: Date, state: RemoteCardState = .offline, machine: String = "vps") -> AccountView {
    var source = RemoteSource(machineId: "c5-vps", machineName: machine)
    source.asOf = at; source.lastSeenAt = at; source.status = "ok"; source.interval = 900
    let data = LimitData(session: 20, weekly: 40, asOf: at, source: source)
    return AccountView(product: "claude", label: C5_LABEL, historyKey: C5_LABEL,
        caption: "Claude Code · " + machine, data: data, isLocal: false, tier: nil,
        usageDays: [:], machines: [machine], state: state)
}

private func c5C506(_ check: C5Check) {
    let now = c5ISO("2026-10-12T16:00:00Z")!, yesterday = c5ISO("2026-10-11T15:00:00Z")!
    let zone = TimeZone(secondsFromGMT: 0)!, sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    let view = c5DateView(yesterday)
    let narrow = remotePresentationCard(view, sync: sync, language: "en", narrow: true, now: now, timeZone: zone)
    let wide = remotePresentationCard(view, sync: sync, language: "en", narrow: false, now: now, timeZone: zone)
    check(remoteVisibleSourceLine(narrow, advanced: false).isEmpty
          && narrow.sourceLine == "From vps on 11.10" && !narrow.sourceLine.contains(" at "),
          "C5-06 EN date-only source uses on, never at")
    check(wide.sourceLine == "Data from vps on 11.10 15:00" && narrow.tooltip.contains("11.10 15:00")
          && narrow.accessibilityValue == narrow.tooltip,
          "C5-06 Advanced and tooltip/AX retain full date and time with on")
    let today = c5DateView(now.addingTimeInterval(-600))
    let fresh = remotePresentationCard(today, sync: sync, language: "en", narrow: true, now: now, timeZone: zone)
    check(fresh.sourceLine == "Data from vps at 15:50", "C5-06 time-only source still uses at")
    let ru = remotePresentationCard(view, sync: sync, language: "ru", narrow: true, now: now, timeZone: zone)
    check(ru.sourceLine == "С vps от 11.10" && narrow.statusLine == "vps offline since 11.10 ›",
          "C5-06 RU source and EN offline since/chevron stay unchanged")
    let machine = String(repeating: "w", count: 16), long = c5DateView(yesterday, machine: machine)
    func measure(_ text: String) -> Double { text.reduce(0.0) { $0 + ($1 == "w" ? 8 : 4) } }
    let fitted = remoteFittedSourceLine(long, language: "en", now: now, timeZone: zone,
        narrow: true, availableWidth: 130, measure: measure)
    check(fitted.hasPrefix("From ") && fitted.contains(" on 11.10") && fitted.contains("…") && measure(fitted) <= 130,
          "C5-06 C3-39 measured machine fitting preserves on and the entire date")
    let stalled = c5DateView(yesterday, state: .syncStalled)
    let reading = remotePresentationCard(stalled, sync: ReaderSyncState(phase: .on, warning: "fixture warning"),
        language: "en", narrow: true, now: now, timeZone: zone, manual: .reading)
    check(reading.sourceLine == "From vps on 11.10" && reading.statusLine == "Reading GitHub…",
          "C5-06 C3-36 state6 and active manual phase retain date preposition and reader priority")
}

// C5-07...11 RED before production implementation (2026-10-31).
private func c5C507(_ check: C5Check) {
    let now = C5_NOW
    for (age, expected) in [(0.0, RemoteFreshnessTone.fresh), (2700, .fresh), (2701, .late),
                             (86400, .late), (86401, .old)] {
        check(remoteSourceFreshness(asOf: now.addingTimeInterval(-age), interval: 1800, now: now) == expected,
              "C5-07 exact interval+15min/day boundaries age=\(age)")
    }
    check(remoteSourceFreshness(asOf: now.addingTimeInterval(-2000), interval: 900, now: now) == .late
          && remoteSourceFreshness(asOf: now.addingTimeInterval(-2000), interval: 3600, now: now) == .fresh,
          "C5-07 selected/Auto local cadence changes only its own freshness horizon")
    check(remoteSourceFreshness(asOf: nil, interval: 900, now: now) == .unknown,
          "C5-07 no reading is grey")
    for ahead in [1.0, 300, 301, 86400] {
        let future = now.addingTimeInterval(ahead)
        check(remoteSourceFreshness(asOf: future, interval: 900, now: now) == .fresh,
              "C5-07 future asOf has age zero, including beyond protocol clock tolerance")
        let header = remoteSourceHeader(c5DateView(future), now: now, language: "en", timeZone: TimeZone(secondsFromGMT: 0)!)
        check(header.tooltip.contains(remoteCardTimestamp(future, now: now, timeZone: TimeZone(secondsFromGMT: 0)!, compactOtherDay: false))
              && !header.tooltip.contains("no readings"), "C5-07 future tooltip keeps the actual timestamp")
    }
    let defaults = localAccountIntervals(auto: true, states: [:], manual: 14400)
    check(defaults["claude"] == AutoPollState().interval && defaults["codex"] == AutoPollState().interval,
          "C5-07 missing saved Auto states use the scheduler's initial interval")
    let age = AutoPollState().interval + 901
    check(remoteSourceFreshness(asOf: now.addingTimeInterval(-age), interval: defaults["codex"], now: now) == .late,
          "C5-07 local default Auto dot does not silently fall back to four hours")
    var saved = AutoPollState(); saved.interval = 3600
    check(localAccountIntervals(auto: true, states: ["codex": saved], manual: 14400)["codex"] == 3600
          && localAccountIntervals(auto: false, states: [:], manual: 900)["codex"] == 900,
          "C5-07 saved Auto and selected manual cadence remain authoritative")
    check(remoteSourceFreshness(asOf: now.addingTimeInterval(-15300), interval: nil, now: now) == .fresh,
          "C5-07 absent schedule uses four hours plus fifteen minutes")
    check(remoteSourceFreshness(asOf: now.addingTimeInterval(-15301), interval: nil, now: now) == .late,
          "C5-07 fallback boundary plus one second")
}
private func c5C508(_ check: C5Check) {
    var view = c5DateView(C5_NOW.addingTimeInterval(-120))
    view.machines = ["macbook", "vps", "third"]
    view.caption = remoteDefaultCaption(view)
    view.sourceReadings = [
        RemoteMachineReading(machineId: "mac", name: "macbook", asOf: C5_NOW.addingTimeInterval(-120), interval: 900, isLocal: true),
        RemoteMachineReading(machineId: "vps", name: "vps", asOf: C5_NOW.addingTimeInterval(-86401), interval: 1800, isLocal: false),
        RemoteMachineReading(machineId: "third", name: "third", asOf: nil, interval: nil, isLocal: false)]
    for language in ["ru", "en"] {
        let model = remoteSourceHeader(view, now: C5_NOW, language: language, timeZone: TimeZone(secondsFromGMT: 0)!)
        check(model.sources.map { $0.tone } == [.fresh, .old, .unknown] && model.overflow == 1,
              "C5-08 provenance retains independent times/statuses and undotted +N")
        check(model.tooltip.split(separator: "\n").count == 3
              && model.tooltip.contains(language == "ru" ? "в срок" : "on time")
              && model.tooltip.contains(language == "ru" ? "больше суток" : "over a day")
              && model.tooltip.contains(language == "ru" ? "нет показаний" : "no readings"),
              "C5-08 each machine has its own timestamp/status in RU/EN tooltip and AX")
        let fitted = remoteSourceHeaderLayout(model, availableWidth: 55, measure: { Double($0.count) * 6 })
        check(fitted.runs.count == 2 && fitted.runs.allSatisfy { $0.dotWidth == 6 && $0.nameGap == 3 }
              && fitted.width <= 55 && fitted.overflow == 1,
              "C5-08 narrow fit shortens names without ever truncating either dot")
    }
    view.caption = "Моя полная пользовательская подпись"
    let custom = remoteSourceHeader(view, now: C5_NOW, language: "ru", timeZone: TimeZone(secondsFromGMT: 0)!)
    let rect = CGRect(x: 0, y: 0, width: 100, height: 31)
    let hits = [Hit(id: "open:fixture", rect: rect, tooltip: "card fallback"),
                Hit(id: "sourceheader:claude:fixture", rect: rect, tooltip: custom.tooltip)]
    check(panelTooltip(at: CGPoint(x: 10, y: 10), hits: hits)?.components(separatedBy: "\n").first == view.caption
          && panelTooltip(at: CGPoint(x: 10, y: 10), hits: hits)?.contains("macbook —") == true,
          "C5-08 real tooltip hit resolver prioritizes the complete caption followed by machine lines")
    var local = view; local.isLocal = true; local.machines = []; local.sourceReadings = []
    local.data.source = nil; local.data.asOf = C5_NOW
    let header = remoteSourceHeader(local, now: C5_NOW, language: "ru", timeZone: TimeZone(secondsFromGMT: 0)!)
    check(header.sources.count == 1 && header.sources[0].name == "этот компьютер" && header.sources[0].tone == .fresh,
          "C5-08 solo local account without sync still has its source dot and fallback name")
}
private func c5C509(_ check: C5Check) {
    for count in 1...4 {
        let views = (0..<count).map { index -> AccountView in
            var view = c5DateView(C5_NOW); view.historyKey = "c509-\(index)"; return view
        }
        let layout = remoteSimplePanelLayout(views: views, now: C5_NOW)
        check(layout.cards.allSatisfy { $0.height == 183 }
              && layout.windowHeight == (count <= 2 ? 317 : 512),
              "C5-09 Simple \(count) cards remove one 14pt source row per grid row")
        check(remoteQuotaFooterHeight(advanced: false) == 18 && remoteQuotaFooterHeight(advanced: true) == 0
              && remoteQuotaFooterHeight(advanced: true, statusLine: "status") == 18,
              "C5-09 shared footer geometry reserves Advanced space only for a status row")
    }
    let view = c5DateView(C5_NOW.addingTimeInterval(-86400))
    for narrow in [true, false] {
        let p = remotePresentationCard(view, sync: ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW), language: "en", narrow: narrow,
            now: C5_NOW, timeZone: TimeZone(secondsFromGMT: 0)!)
        check(remoteVisibleSourceLine(p, advanced: false).isEmpty
              && remoteVisibleSourceLine(p, advanced: true).isEmpty && !p.statusLine.isEmpty,
              "C5-09 source is hidden in both modes; action/status survive")
    }
}
private func c5C510(_ check: C5Check) {
    let start = 10000.0
    func reading(_ pct: Double, _ at: Double) -> LimitData {
        LimitData(session: pct, sessionReset: Date(timeIntervalSince1970: 100000),
                  asOf: Date(timeIntervalSince1970: at), apiFresh: true)
    }
    var poll = AutoPollState(); poll.interval = 14400; poll.lastAttempt = start - 100
    var tracker = RemoteAutoActivity()
    let before = poll.lastAttempt
    check(!tracker.observe(product: "codex", label: C5_LABEL, data: reading(20, start), state: &poll, now: start),
          "C5-10 first peer reading establishes a baseline")
    check(tracker.observe(product: "codex", label: C5_LABEL, data: reading(21, start + 900), state: &poll, now: start + 900)
          && poll.interval == 900 && poll.lastAttempt == before && poll.observedAt == 0,
          "C5-10 remote 1pp/15min wakes Auto without a local attempt or local observation")
    var overwritten = poll; overwritten.interval = 14400
    var mirrors = ["codex": overwritten]
    tracker.apply(to: &mirrors, now: start + 901)
    check(mirrors["codex"]?.interval == 900 && mirrors["codex"]?.lastAttempt == before,
          "C5-10 a late C4 poll-state save cannot undo a fresh peer wakeup")
    var rolled = tracker
    var rollbackMirrors = mirrors
    rollbackMirrors["codex"]?.interval = 14400
    rolled.apply(to: &rollbackMirrors, now: start + 900)
    check(rollbackMirrors["codex"]?.interval == 14400,
          "C5-10 rollback before expiry clears the wake hint rather than extending fifteen minutes")
    rolled.apply(to: &rollbackMirrors, now: start + 1000)
    check(rollbackMirrors["codex"]?.interval == 14400, "C5-10 cleared rollback hint cannot reappear as clocks recover")
    mirrors["codex"]?.interval = 14400; tracker.apply(to: &mirrors, now: start + 1800)
    check(mirrors["codex"]?.interval == 14400, "C5-10 wake hint expires after fifteen minutes")
    tracker.apply(to: &mirrors, now: start - 1000)
    check(mirrors["codex"]?.interval == 14400, "C5-10 rollback after expiry cannot resurrect a discarded wake hint")
    poll.interval = 14400
    check(!tracker.observe(product: "codex", label: C5_LABEL, data: reading(21, start + 900), state: &poll, now: start + 901)
          && poll.interval == 14400, "C5-10 duplicate cannot wake again")
    check(!tracker.observe(product: "codex", label: C5_LABEL, data: reading(90, start + 899), state: &poll, now: start + 901)
          && poll.interval == 14400, "C5-10 recent but out-of-order data cannot wake Auto")
    check(!tracker.observe(product: "codex", label: C5_LABEL, data: reading(90, start + 1), state: &poll, now: start + 2000),
          "C5-10 old/out-of-order remote reading ignored")
    for kind in 0..<4 {
        var bad = reading(80, start + 1200)
        if kind == 0 { bad.fromCache = true }; if kind == 1 { bad.stale = true }
        if kind == 2 { bad.error = "synthetic" }; if kind == 3 { bad.apiFresh = false }
        check(!tracker.observe(product: "codex", label: C5_LABEL, data: bad, state: &poll, now: start + 1200)
              && poll.interval == 14400, "C5-10 cached/stale/error/nonfresh reading ignored")
    }
    check(!tracker.observe(product: "codex", label: "0000000000000002", data: reading(99, start + 1201), state: &poll, now: start + 1201),
          "C5-10 changed account starts a new baseline, never compares another account")
    var low = RemoteAutoActivity(), lowState = AutoPollState(); lowState.interval = 14400
    _ = low.observe(product: "codex", label: C5_LABEL, data: reading(20, start), state: &lowState, now: start)
    check(!low.observe(product: "codex", label: C5_LABEL, data: reading(20.99, start + 900), state: &lowState, now: start + 900),
          "C5-10 growth below one percentage point per fifteen minutes stays idle")
    var reset = reading(90, start + 901); reset.sessionReset = Date(timeIntervalSince1970: 200000)
    check(!low.observe(product: "codex", label: C5_LABEL, data: reset, state: &lowState, now: start + 901),
          "C5-10 different reset windows cannot manufacture growth")
    var own = AutoPollState(); own.interval = 14400
    own.observe(reading(20, start), now: start); own.observe(reading(21, start + 900), now: start + 900)
    check(own.interval == 900 && own.lastAttempt == start + 900, "C5-10 existing own-growth semantics remain unchanged")
}
private func c5C511(_ check: C5Check) {
    let id = "account-c511", key = accountLabelKey(gistId: "c511")!
    let label = accountLabel(product: "codex", localId: id, labelKey: key)!
    var cache = SyncRemoteCache(); cache.labelKey = key
    var peer = RemoteAccount(product: "codex", label: label, status: "ok")
    peer.machineId = "vps"; peer.machineName = "vps"; peer.asOf = C5_NOW
    peer.windows = RemoteWindows(session: RemoteWindow(pct: 21, resetAt: C5_NOW.addingTimeInterval(3600)))
    peer.schedule = RemoteSchedule(mode: "auto", interval: 900)
    var other = peer; other.label = "0000000000000002"
    cache.accounts = [other, peer]
    let samples = remoteAutoCandidates(cache, localIds: ["codex": id], now: C5_NOW, freshRead: true)
    check(samples.count == 1 && samples["codex"]?.label == label && samples["codex"]?.data.session == 21,
          "C5-11 only the matching localId/HMAC account can wake this product")
    check(remoteAutoCandidates(cache, localIds: ["codex": id], now: C5_NOW, freshRead: false).isEmpty,
          "C5-11 disk-cache projection cannot feed Auto")
    var datedPeer = peer; datedPeer.asOf = C5_NOW.addingTimeInterval(-4000)
    datedPeer.machineLastSeenAt = C5_NOW; datedPeer.schedule?.interval = 1800
    cache.accounts = [datedPeer]
    let own = LimitData(session: 20, asOf: C5_NOW.addingTimeInterval(-800), apiFresh: true)
    let frame = remoteAccountFrame(local: (LimitData(present: false), own), localIds: ["codex": id], remote: cache,
        hidden: [], menu: [:], sync: ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW), now: C5_NOW,
        localMachineName: "macbook", localMachineId: "mac", localIntervals: ["codex": 900])
    let resolved = frame.allViews.first { $0.label == label }
    check(resolved?.sourceReadings.map { $0.asOf } == [own.asOf, datedPeer.asOf]
          && resolved?.sourceReadings.map { $0.interval } == [900, 1800],
          "C5-11 resolver preserves own/peer observation times and their independent schedules")
    if let resolved = resolved {
        check(remoteSourceHeader(resolved, now: C5_NOW, language: "en", timeZone: TimeZone(secondsFromGMT: 0)!)
            .sources.map { $0.tone } == [.fresh, .late], "C5-11 file heartbeat cannot make an old account reading green")
    }
    var stale = peer; stale.asOf = C5_NOW.addingTimeInterval(-901); cache.accounts = [stale]
    check(remoteAutoCandidates(cache, localIds: ["codex": id], now: C5_NOW, freshRead: true).isEmpty,
          "C5-11 remote readings older than fifteen minutes do not feed Auto")
    peer.status = "error"; cache.accounts = [peer]
    check(remoteAutoCandidates(cache, localIds: ["codex": id], now: C5_NOW, freshRead: true).isEmpty,
          "C5-11 failed remote account ignored even with retained percentages")
}

private func c5C513(_ check: C5Check) {
    let generation = "01234567-89ab-cdef-0123-456789abcdef"
    let ref = GitHubAuthRef(generation: generation)
    let secret = "c5-private-access", refresh = "c5-private-refresh"
    let credential = GitHubCredentialV2(epoch: generation, generation: generation,
        accessToken: secret, refreshToken: refresh, obtainedAt: 1000)
    let encoded = try! JSONEncoder().encode(credential).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    for interactive in [false, true] {
        var calls: [GitHubAuthReadCommand] = [], logs: [String] = []
        let result = githubAuthReadWithCommand(ref, interactive: interactive, probe: { _ in .success }, run: { command in
            calls.append(command); return (.success, encoded + "\n")
        }, log: { logs.append($0) })
        if case .ready(let value) = result { check(value == credential, "C5-13 private system-tool output decodes complete credential pair") }
        else { check(false, "C5-13 successful system-tool read is ready") }
        check(calls.count == 1 && calls[0].systemTool
              && calls[0].arguments == ["find-generic-password", "-s", "Claude Codex Limits GitHub Credential V2", "-a", generation, "-w"]
              && calls[0].timeout == (interactive ? 120 : 15), "C5-13 exact service/generation argv and background/manual budget; no second native read")
        let publicText = calls.flatMap { $0.arguments }.joined() + logs.joined()
        check(![secret, refresh, encoded].contains(where: { publicText.contains($0) }),
              "C5-13 access/refresh/envelope stay out of argv and diagnostics")
        let legacy = githubAuthReadCommand(GitHubAuthRef(generation: "legacy", backend: "legacy-keychain"), interactive: interactive)
        check(legacy?.systemTool == false && legacy?.arguments == ["--github-auth-keychain-helper", "read", "legacy", interactive ? "interactive" : "quiet"],
              "C5-13 legacy without guaranteed system-tool ACL keeps explicit native permission policy")
    }
    let cases: [(Int32?, Bool, SyncKeychainStatus)] = [(0, false, .success), (44, false, .failure(44)),
        (51, false, .failure(36)), (128, false, .failure(36)), (36, false, .failure(36)), (29, false, .failure(36)),
        (1, false, .failure(1)), (nil, false, .failure(-1)), (0, true, .timedOut)]
    for (code, timedOut, expected) in cases {
        let status = githubSecurityReadStatus(exitCode: code, timedOut: timedOut)
        check(status == expected, "C5-13 security exit classification preserves missing/denial/timeout distinctions")
        if status != .success {
            var logs: [String] = [], calls = 0
            let result = githubAuthReadWithCommand(ref, interactive: false, probe: { _ in .success }, run: { _ in
                calls += 1; return (status, secret)
            }, log: { logs.append($0) })
            let matches: Bool
            switch (status, result) {
            case (.missing, .missing), (.timedOut, .timeout), (.failure(36), .locked): matches = true
            case (.failure(44), .locked): matches = true // Native attributes found it: tool's 44 is not absence.
            case (.failure(let value), .unreachable): matches = ![36, 44, 65].contains(value)
            default: matches = false
            }
            check(matches && calls == 1 && !logs.joined().contains(secret), "C5-13 failure does not downgrade to success, expose stdout or launch fallback")
        }
    }
    for invalid in [GitHubAuthRef(generation: "legacy"), GitHubAuthRef(generation: "../escape"), GitHubAuthRef(generation: generation, backend: "file")] {
        var ran = false
        let result = githubAuthReadWithCommand(invalid, interactive: false, probe: { _ in .success }, run: { _ in ran = true; return (.success, encoded) })
        if case .corrupt = result { check(!ran, "C5-13 invalid reference rejected before process creation") }
        else { check(false, "C5-13 invalid reference is corrupt") }
    }
    for malformed in ["", secret, String(repeating: "A", count: 128 * 1024 + 1)] {
        let result = githubAuthReadWithCommand(ref, interactive: false, probe: { _ in .success }, run: { _ in (.success, malformed) })
        if case .corrupt = result { check(true, "C5-13 empty/malformed/oversized successful output fails closed") }
        else { check(false, "C5-13 malformed envelope cannot become a credential") }
    }
}

private func c5C515(_ check: C5Check) {
    let ref = GitHubAuthRef(generation: "01234567-89ab-cdef-0123-456789abcdef")
    for interactive in [false, true] {
        for status in [SyncKeychainStatus.success, .missing, .failure(36), .failure(1), .failure(65)] {
            var probes: [Bool] = [], executions = 0
            let result = githubAuthReadWithCommand(ref, interactive: interactive, probe: { unlocked in
                probes.append(unlocked)
                return unlocked ? .success : status
            }, run: { _ in executions += 1; return (githubSecurityReadStatus(exitCode: 44), "") })
            let matches: Bool
            switch (status, result) {
            case (.missing, .missing), (.success, .locked), (.failure(36), .locked), (.failure(1), .unreachable), (.failure(65), .unreachable): matches = true
            default: matches = false
            }
            check(matches && executions == 1 && probes == (interactive ? [false] : [true, false]),
                  "C5-15 S1 tool44 becomes missing only after native attributes confirms absence")
        }
    }
    for status in [SyncKeychainStatus.failure(36), .failure(1), .missing, .timedOut] {
        var ran = false
        let result = githubAuthReadWithCommand(ref, interactive: false, probe: { _ in status }, run: { _ in ran = true; return (.success, "") })
        let blocked: Bool
        switch result { case .locked, .unreachable, .missing, .timeout: blocked = true; default: blocked = false }
        check(!ran && blocked, "C5-15 S2 quiet locked/unavailable/missing preflight never launches security")
    }
    for operation in ["attributes", "preflight"] {
        let quiet = githubAuthKeychainArguments(operation: operation, ref: ref)
        check(quiet != nil && githubAuthKeychainArguments(operation: operation, ref: ref, interactive: true) == nil,
              "C5-15 metadata helper is exact-ref, quiet-only and cannot request secret data")
    }
}

private func c5C516(_ check: @escaping C5Check) {
    let generation = "01234567-89ab-cdef-0123-456789abcdef", ref = GitHubAuthRef(generation: "01234567-89ab-cdef-0123-456789abcdef")
    let credential = GitHubCredentialV2(epoch: generation, generation: generation, accessToken: "c5-action-token",
        obtainedAt: 1000, userID: "1001", login: "fixture")
    var manifest = GitHubAuthManifest(epoch: generation, active: ref, userID: "1001", login: "fixture")
    manifest.securityWriterRefs = [ref] // C5-16 tests permission timing, not old-generation migration.
    let encoded = try! JSONEncoder().encode(credential).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    var quiet = 0, probes = 0, deadlines: [Double] = []
    let deps = GitHubAuthDependencies(clock: { 1000 }, loadManifest: { manifest }, saveManifest: { manifest = $0 },
        readStore: { _ in quiet += 1; return .timeout }, stageStore: { _, _ in .failed }, deleteStore: { _ in .success },
        transport: { _ in check(false, "C5-16 no issuer request"); return GitHubAuthHTTP(status: 0, json: nil) },
        identity: { _ in .ready(userID: "1001", login: "fixture") }, withLock: { try $0() },
        checkpoint: { _, _, _ in }, jitter: { 0 }, legacy: { .signedOut }, settled: { _ in true },
        interactiveReadStore: { requested, action in
            githubAuthReadWithCommand(requested, interactive: true, probe: { _ in probes += 1; return .success }, run: { _ in
                let deadline = githubKeychainProcessTimeout(action: action)
                guard action.admit({ deadlines.append(deadline) }) else { return (.failure(36), "") }
                // A human takes 16s; this would fail under the old quiet-first 15s path.
                return 16 < deadline ? (.success, encoded) : (.timedOut, "")
            })
        })
    let owner = GitHubAuthOwner(dependencies: deps, clientID: "fixture")
    let result = owner.retryKeychainAccess()
    if case .ready = result {
        check(quiet == 0 && probes == 0 && deadlines == [120], "C5-16 S3 owner retry -> interactive adapter -> child timeout120, no prior quiet read")
    } else { check(false, "C5-16 owner retry survives simulated16s password entry") }
    _ = owner.ensureAccess(reason: "background")
    check(quiet == 1 && deadlines == [120] && githubKeychainProcessTimeout(action: nil) == 15,
          "C5-16 successful manual permission does not turn later background reads interactive")
    check(manifest.keychainPermissionRequired == true && owner.keychainRetryDelay() == .infinity,
          "C5-16 later background timeout persists manual permission requirement")
    let restarted = GitHubAuthOwner(dependencies: deps, clientID: "fixture")
    _ = restarted.ensureAccess(reason: "startup")
    check(quiet == 1 && deadlines == [120], "C5-16 restart cannot relaunch background security after timeout")
    let remainingAction = GitHubAuthUserAction()
    check(githubKeychainProcessTimeout(action: remainingAction, remaining: 7) == 7
          && githubKeychainProcessTimeout(action: nil, remaining: 7) == 7
          && githubKeychainProcessTimeout(action: remainingAction, remaining: -1) == 0,
          "C5-16 metadata/tool confirmation share remaining budget instead of restarting15/120")
    for attributes in [SyncKeychainStatus.success, .failure(36), .failure(1), .missing] {
        manifest.keychainPermissionRequired = nil // Each ambiguous44 case is an independent clean read.
        var confirming = deps
        confirming.readStore = { requested in
            githubAuthReadWithCommand(requested, interactive: false, probe: { unlocked in unlocked ? .success : attributes },
                run: { _ in (githubSecurityReadStatus(exitCode: 44), "") })
        }
        let checkingOwner = GitHubAuthOwner(dependencies: confirming, clientID: "fixture")
        let result = checkingOwner.ensureAccess(reason: "background")
        let confirmed: Bool
        switch (attributes, result) {
        case (.missing, .actionRequired("missing")): confirmed = true
        case (.success, .temporary), (.failure, .temporary): confirmed = true
        default: confirmed = false
        }
        check(confirmed && !manifest.signedOut && manifest.active == ref,
              "C5-16 S1 owner requests sign-in only for native-confirmed absence, never for ambiguous tool44")
    }
}

private func c5C517(_ check: C5Check) {
    for size in [128 * 1024 - 1, 128 * 1024, 128 * 1024 + 1, 256 * 1024] {
        var offset = 0, stops = 0, requests: [Int] = []
        let result = githubBoundedReadOutput(read: { count in
            requests.append(count)
            let length = min(count, size - offset); offset += length
            return Data(repeating: 65, count: length)
        }, stop: { stops += 1 })
        check(result.corrupt == (size > 128 * 1024) && result.data.count == (result.corrupt ? 0 : size)
              && stops == (result.corrupt ? 1 : 0) && requests.allSatisfy { $0 <= 8192 }
              && offset <= 128 * 1024 + 1, "C5-17 S4 stdout is bounded during accumulation; overflow stops child immediately")
    }
    let ref = GitHubAuthRef(generation: "01234567-89ab-cdef-0123-456789abcdef")
    let result = githubAuthReadWithCommand(ref, interactive: true, probe: { _ in .success }, run: { _ in (.failure(65), "") })
    if case .corrupt = result { check(true, "C5-17 oversized child output reaches auth as corrupt") }
    else { check(false, "C5-17 oversized output cannot become timeout/success") }
}

private func c5C518(_ check: C5Check) {
    for language in ["ru", "en"] {
        var pending = SyncUIState(phase: .awaitingCode, authReason: "locked")
        pending.lastError = githubAuthMessage("locked", language: language)
        pending.keychainRetryAvailable = true
        var plain = pending; plain.lastError = nil; plain.authReason = nil; plain.keychainRetryAvailable = false
        check(!pending.canRetryKeychain && pending.keychainIssue == nil && setSyncCardH(pending) == setSyncCardH(plain),
              "C5-18 S5 awaiting-code hides stale recovery action and its height")
        pending.phase = .on; pending.lastErrorAt = Date(); pending.prepareForGitHubLogin()
        check(pending.phase == .awaitingCode && pending.lastError == nil && pending.lastErrorAt == nil
              && pending.authReason == nil && !pending.keychainRetryAvailable,
              "C5-18 startLogin transition clears stale Keychain UI state")
    }
}

// C5-19: restart with account-bound cache, then the exact frame/presentation
// consumed by the panel. Supplying localIds directly would hide the live bug.
private func c5C519(_ check: C5Check) {
    let id = "c519-codex-account", gist = "c519-fixture-gist"
    let label = accountLabel(product: "codex", localId: id, gistId: gist)!
    let otherLabel = accountLabel(product: "codex", localId: "c519-other-account", gistId: gist)!
    let ownAt = C5_NOW.addingTimeInterval(-9000), peerAt = C5_NOW.addingTimeInterval(-300)
    let reset = C5_NOW.addingTimeInterval(4 * 86400)
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW), zone = TimeZone(secondsFromGMT: 0)!
    let own = LimitData(weekly: 49, weeklyReset: reset, plan: "pro", asOf: ownAt, apiFresh: true)
    // c4CacheQuotaCompletion persists accountId beside ld2dict's values.
    var entry = ld2dict(own); entry["accountId"] = id
    let disk: [String: Any] = ["codex": entry]
    let store = ReaderLocalSnapshot()
    store.restore(cache: disk)
    let restored = store.snapshot()
    check(restored.local.1.fromCache && restored.local.1.asOf == ownAt && restored.ids["codex"] == id,
          "C5-19 startup retains the cached reading's identity without a provider request")

    func frame(_ peerLabel: String, local: (LimitData, LimitData)? = nil) -> RemoteAccountFrame {
        var peer = RemoteAccount(product: "codex", label: peerLabel, status: "ok")
        peer.machineId = "c519-vps"; peer.machineName = "vps"; peer.machineLastSeenAt = C5_NOW
        peer.plan = "pro"; peer.asOf = peerAt; peer.attemptAt = peerAt; peer.resetCredits = 1
        peer.windows = RemoteWindows(weekly: RemoteWindow(pct: 57, resetAt: reset))
        peer.schedule = RemoteSchedule(mode: "fixed", interval: 900)
        var cache = SyncRemoteCache(); cache.labelKey = accountLabelKey(gistId: gist); cache.accounts = [peer]
        return remoteAccountFrame(local: local ?? restored.local, localIds: restored.ids, remote: cache,
            hidden: [], menu: [:], sync: sync, now: C5_NOW,
            localMachineName: "macbook", localMachineId: "c519-mac", localIntervals: ["codex": 1800])
    }
    let merged = frame(label)
    check(merged.allViews.count == 1 && merged.visibleViews.count == 1 && merged.displayedViews.count == 1,
          "C5-19 same account after restart produces one canonical, visible and menu card")
    // Do not return early on a split: print the values/header failures as well.
    if let view = merged.visibleViews.first {
        check(view.label == label && view.isLocal && view.machines == ["macbook", "vps"],
              "C5-19 one account retains the local login and both machine names, local first")
        check(view.data.weekly == 57 && view.data.resetCredits == 1 && view.data.session == nil
              && view.data.weeklyReset == reset && view.data.asOf == peerAt && view.data.source?.machineName == "vps",
              "C5-19 V3 uses the freshest asOf for all values, including reset credits and missing session")
        for language in ["ru", "en"] {
            let presentation = remotePresentationCard(view, sync: sync, language: language, narrow: true,
                now: C5_NOW, timeZone: zone)
            check(presentation.simpleMachines == "● macbook, ● vps"
                  && presentation.sourceHeader?.sources.map { $0.tone } == [.late, .fresh],
                  "C5-19 \(language) panel has orange macbook and green vps dots with independent asOf")
            let titles = merged.visibleViews.map { card in
                remotePresentationCard(card, sync: sync, language: language, narrow: true,
                    now: C5_NOW, timeZone: zone,
                    productAccountCount: merged.visibleViews.filter { $0.product == card.product }.count).simpleTitle
            }
            check(remoteSimplePanelSubtitle(titles, paused: false, language: language) == "Codex",
                  "C5-19 \(language) actual Simple subtitle has one Codex title after restart")
        }
    } else { check(false, "C5-19 merged panel card exists") }
    let distinct = frame(otherLabel)
    check(distinct.visibleViews.count == 2 && Set(distinct.visibleViews.compactMap { $0.label }) == Set([label, otherLabel])
          && distinct.visibleViews.first?.machines == ["macbook"] && distinct.visibleViews.last?.machines == ["vps"],
          "C5-19 distinct labels remain two cards even with identical plan and reset")

    var tied = restored.local.1; tied.asOf = peerAt
    let tiedFrame = frame(label, local: (restored.local.0, tied))
    check(tiedFrame.visibleViews.count == 1 && tiedFrame.visibleViews.first?.data.weekly == 49
          && tiedFrame.visibleViews.first?.data.source == nil,
          "C5-19 V3 equal asOf keeps local values")
    for badID in [nil, "bad/id", "", "tiny"] as [String?] {
        var legacy = entry; legacy["accountId"] = badID
        let unbound = ReaderLocalSnapshot(); unbound.restore(cache: ["codex": legacy])
        check(unbound.snapshot().ids.isEmpty && unbound.snapshot().local.1.weekly == 49,
              "C5-19 legacy/malformed identity stays unlabelled without discarding cached values")
    }
}

// C5-20: the production Simple views/body/footer must not attach an old local
// failure to a newer successful peer reading. Written before the V3 status fix.
private func c5C520(_ check: C5Check) {
    let id = "c520-codex-account", gist = "c520-fixture-gist"
    let label = accountLabel(product: "codex", localId: id, gistId: gist)!
    let ownAt = C5_NOW.addingTimeInterval(-4 * 3600), peerAt = C5_NOW.addingTimeInterval(-360)
    let reset = C5_NOW.addingTimeInterval(4 * 86400)
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW), zone = TimeZone(secondsFromGMT: 0)!
    let own = LimitData(weekly: 65, weeklyReset: reset, plan: "pro", asOf: ownAt, apiFresh: true)
    var entry = ld2dict(own); entry["accountId"] = id
    let store = ReaderLocalSnapshot(); store.restore(cache: ["codex": entry])
    let restored = store.snapshot()

    func frame(attempt: Date?, peer: Bool = true, local: Bool = true,
               hasPoll: Bool = true, failed: Bool = true) -> RemoteAccountFrame {
        var poll = AutoPollState(); poll.lastAttempt = attempt?.timeIntervalSince1970 ?? 0; poll.failed = failed
        // Same Codable round trip as autoPollState; no real defaults or disk.
        let restoredPoll = try! JSONDecoder().decode(AutoPollState.self, from: JSONEncoder().encode(poll))
        var data = withPollStatus(restored.local.1, state: hasPoll ? restoredPoll : nil, next: C5_NOW)
        data.error = "synthetic local failure"
        var account = RemoteAccount(product: "codex", label: label, status: "ok")
        account.machineId = "c520-vps"; account.machineName = "vps"; account.machineLastSeenAt = C5_NOW
        account.asOf = peerAt; account.attemptAt = peerAt; account.resetCredits = 1
        account.windows = RemoteWindows(weekly: RemoteWindow(pct: 65, resetAt: reset))
        account.schedule = RemoteSchedule(mode: "fixed", interval: 900)
        var cache = SyncRemoteCache(); cache.labelKey = accountLabelKey(gistId: gist)
        cache.accounts = peer ? [account] : []
        return remoteAccountFrame(local: (LimitData(present: false), local ? data : LimitData(present: false)),
            localIds: local ? restored.ids : [:], remote: cache, hidden: [], menu: [:], sync: sync, now: C5_NOW,
            localMachineName: "macbook", localMachineId: "c520-mac", localIntervals: ["codex": 14400])
    }
    for language in ["ru", "en"] {
        for (name, attempt, peer, failure) in [
            ("older failure", C5_NOW.addingTimeInterval(-2.7 * 3600), true, false),
            ("newer failure", C5_NOW.addingTimeInterval(-60), true, true),
            ("equal attempt", peerAt, true, false),
            ("local only", C5_NOW.addingTimeInterval(-2.7 * 3600), false, true)
        ] {
            withRemoteRenderScene(frame: frame(attempt: attempt, peer: peer), timeZone: zone, manual: .idle) {
                // This is the very projection drawPanelSimple uses, not raw resolver output.
                let views = simpleCardViews(restored.local.0, restored.local.1)
                check(views.count == 1, "C5-20 \(language)/\(name): one Simple account card")
                guard let view = views.first else { return }
                let presentation = remotePresentationCard(view, sync: sync, language: language, narrow: true,
                    now: C5_NOW, timeZone: zone)
                let status = simpleCardStatus(view, now: C5_NOW, language: language)
                check(limitPollFailed(view.data) == failure && (view.data.error != nil) == failure,
                      "C5-20 \(language)/\(name): Simple data compares the known failed attempt with the selected success")
                check(status.showsSnapshotWarning == failure && status.showsResetRows == !failure,
                      "C5-20 \(language)/\(name): actual Simple body decision preserves reset rows after newer success")
                check(status.feedback.action == (failure ? .retry : .none)
                      && status.feedback.actionTitle == (failure ? (language == "en" ? "Retry" : "Повторить") : ""),
                      "C5-20 \(language)/\(name): actual quota footer decision and localized Retry")
                check(view.data.asOf == (peer ? peerAt : ownAt) && view.data.weeklyReset == reset
                      && view.data.weekly == 65 && view.data.session == nil
                      && presentation.simpleMachines == (peer ? "● macbook, ● vps" : "● macbook"),
                      "C5-20 \(language)/\(name): selected reading/reset and source header remain intact")
            }
        }
        for (name, attempt, hasPoll, failed) in [
            ("missing Auto", nil as Date?, false, false),
            ("zero attempt", nil as Date?, true, true),
            ("error without pollFailed", C5_NOW.addingTimeInterval(-2.7 * 3600) as Date?, true, false)
        ] {
            withRemoteRenderScene(frame: frame(attempt: attempt, hasPoll: hasPoll, failed: failed),
                                  timeZone: zone, manual: .idle) {
                let views = simpleCardViews(restored.local.0, restored.local.1)
                check(views.count == 1, "C5-20 \(language)/\(name): one merged Simple card")
                guard let view = views.first else { return }
                let status = simpleCardStatus(view, now: C5_NOW, language: language)
                check(view.data.error != nil && view.data.pollFailed == failed && limitPollFailed(view.data)
                      && view.data.asOf == peerAt
                      && (attempt == nil ? view.data.pollAttemptAt == nil : view.data.pollAttemptAt == attempt),
                      "C5-20 \(language)/\(name): fresh VPS cannot clear an error without a known failed attempt")
                check(status.showsSnapshotWarning && !status.showsResetRows
                      && status.feedback.action == .retry
                      && status.feedback.actionTitle == (language == "en" ? "Retry" : "Повторить"),
                      "C5-20 \(language)/\(name): actual Simple body/footer retain warning and localized Retry")
            }
        }
        withRemoteRenderScene(frame: frame(attempt: C5_NOW, local: false), timeZone: zone, manual: .idle) {
            let foreign = simpleCardViews(LimitData(present: false), LimitData(present: false))
            check(foreign.count == 1 && foreign.first?.isLocal == false
                  && foreign.first.map { !limitPollFailed($0.data)
                      && !simpleCardStatus($0, now: C5_NOW, language: language).showsSnapshotWarning } == true,
                  "C5-20 \(language): card without a local login keeps its existing state")
        }
    }
}

private func k343ExpiredCard(_ check: C5Check) {
    let id = "k343-codex-account", gist = "k343-fixture-gist"
    let label = accountLabel(product: "codex", localId: id, gistId: gist)
    let ownAt = C5_NOW.addingTimeInterval(-14400), peerAt = C5_NOW.addingTimeInterval(-300)
    let oldAttempt = C5_NOW.addingTimeInterval(-3600), reset = C5_NOW.addingTimeInterval(86400)
    let zone = TimeZone(secondsFromGMT: 0)!, sync = ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ccl-k343-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("publisher.json").path
    let store = C4PublisherStore(path: path)
    var state = C4TickState()
    state.status = "expired"
    state.expiredReason = "cli_refresh_pending"
    state.poll.lastAttempt = oldAttempt.timeIntervalSince1970
    state.snapshot = try? JSONSerialization.data(withJSONObject: ld2dict(
        LimitData(weekly: 45, weeklyReset: reset, plan: "pro", asOf: ownAt)))
    let saved = store.save(state, id: id)
    let before = FileManager.default.contents(atPath: path)
    let restored = C4PublisherStore(path: path).state(id)

    let cases: [(number: Int, name: String, attempt: Date?, hasPeer: Bool, hasReading: Bool, hide: Bool)] = [
        (19, "older", oldAttempt, true, true, true),
        (20, "equal", peerAt, true, true, true),
        (21, "newer than asOf", peerAt.addingTimeInterval(30), true, true, false),
        (22, "unknown", nil, true, true, false),
        (23, "local only", ownAt, false, false, false),
        (24, "non-finite", Date(timeIntervalSince1970: -Double.infinity), true, true, false),
        (25, "peer without reading", ownAt, true, false, false)
    ]
    for test in cases {
        var poll = restored.poll
        poll.lastAttempt = test.attempt?.timeIntervalSince1970 ?? 0
        var own = withPollStatus(c4StoredReading(restored), state: poll, next: C5_NOW)
        // Normally withPollStatus filters out non-finite times before resolution.
        // Give the resolver a malformed input as well to cover its own guard.
        if let attempt = test.attempt, !attempt.timeIntervalSince1970.isFinite { own.pollAttemptAt = attempt }
        own.failureKind = "auth"
        own.httpStatus = 401

        var peer = RemoteAccount(product: "codex", label: label, status: "ok")
        peer.machineId = "k343-vps"; peer.machineName = "vps"; peer.machineLastSeenAt = C5_NOW
        peer.attemptAt = peerAt.addingTimeInterval(60)
        if test.hasReading {
            peer.asOf = peerAt
            peer.windows = RemoteWindows(weekly: RemoteWindow(pct: 65, resetAt: reset))
            peer.schedule = RemoteSchedule(mode: "auto", interval: 900)
        }
        var cache = SyncRemoteCache(); cache.labelKey = accountLabelKey(gistId: gist)
        cache.accounts = test.hasPeer ? [peer] : []
        let local = (LimitData(present: false), own)
        let frame = remoteAccountFrame(local: local, localIds: ["codex": id], remote: cache, hidden: [], menu: [:],
            sync: sync, now: C5_NOW, localMachineName: "macbook", localMachineId: "k343-mac")
        for language in ["ru", "en"] {
            let matches = withRemoteRenderScene(frame: frame, timeZone: zone, manual: .idle) { () -> Bool in
                let views = simpleCardViews(local.0, local.1)
                guard views.count == 1, let view = views.first, view.isLocal, view.label == label,
                      view.data.asOf == (test.hasReading ? peerAt : ownAt),
                      view.data.weekly == (test.hasReading ? 65.0 : 45.0), view.data.weeklyReset == reset,
                      view.data.source?.machineId == (test.hasReading ? peer.machineId : nil) else { return false }
                let status = simpleCardStatus(view, now: C5_NOW, language: language)
                let action = quotaActionID(status.feedback, product: "codex")
                if test.hide {
                    return view.data.auth == .ok && view.data.error == nil && view.data.expiredReason == nil
                        && view.data.failureKind == nil && view.data.httpStatus == nil && !view.data.pollFailed
                        && status.showsResetRows && action == nil
                }
                return view.data.auth == .expired && view.data.error == "expired" && !view.data.pollFailed
                    && view.data.expiredReason == "cli_refresh_pending" && view.data.failureKind == "auth"
                    && view.data.httpStatus == 401 && status.showsSnapshotWarning && action == "restorequota:codex"
                    && status.feedback.actionTitle == (language == "en" ? "Restore access" : "Восстановить доступ")
            }
            check(matches, "K343-\(test.number) \(language)/\(test.name): Codex card sign-in action and selected reading")
        }
    }
    let after = C4PublisherStore(path: path).state(id)
    check(saved && before != nil && before == FileManager.default.contents(atPath: path)
          && after.status == "expired" && after.expiredReason == state.expiredReason
          && after.poll.lastAttempt == state.poll.lastAttempt && after.snapshot == state.snapshot,
          "K343-26 rendering leaves the saved expired poll state intact")
    k343ObservedExpiredCards(check, publisherPath: directory.appendingPathComponent("observed-publisher.json").path)
}

private func k343ObservedExpiredCards(_ check: C5Check, publisherPath: String) {
    guard let defaults = UserDefaults.standard as? MemorySelfTestDefaults else {
        check(false, "K343-27 observed expiry requires isolated preferences"); return
    }
    let savedArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    var arguments = savedArguments
    // Exercise the ordinary Auto-state key without masking writes behind the argument domain.
    arguments.removeValue(forKey: "autoPollState")
    defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    let savedAuto = defaults.object(forKey: "autoPollState")
    defer {
        defaults.set(savedAuto, forKey: "autoPollState")
        defaults.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
    }

    let gist = "k343-observed-gist", publisher = C4PublisherStore(path: publisherPath)
    let ownAt = C5_NOW.addingTimeInterval(-14400), peerAt = C5_NOW.addingTimeInterval(-300)
    let oldAttempt = peerAt.addingTimeInterval(-60), newAttempt = peerAt.addingTimeInterval(30)
    let reset = C5_NOW.addingTimeInterval(86400), next = C5_NOW.addingTimeInterval(900)
    let zone = TimeZone(secondsFromGMT: 0)!, sync = ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW)
    let cases: [(number: Int, product: String, attempt: Date, hide: Bool)] = [
        (27, "codex", oldAttempt, true), (28, "codex", newAttempt, false),
        (29, "claude", oldAttempt, true), (30, "claude", newAttempt, false)
    ]
    for test in cases {
        let id = "k343-observed-" + test.product
        let label = accountLabel(product: test.product, localId: id, gistId: gist)
        let previous = LimitData(weekly: 45, weeklyReset: reset, asOf: ownAt, apiFresh: true)
        let expired = LimitData(error: "synthetic expiry", auth: .expired, expiredReason: "cli_refresh_pending",
                                failureKind: "auth", httpStatus: 401)
        let completed = quotaSelectSnapshot(expired, previous: previous)
        let attempt = test.attempt.timeIntervalSince1970
        var poll = AutoPollState()
        poll.begin(ownAt.timeIntervalSince1970)
        poll.observe(previous, now: ownAt.timeIntervalSince1970)
        let wasHealthy = !poll.failed
        poll.begin(attempt - 1)
        // Codex observes the provider result. Claude observes the selected fallback.
        poll.observe(test.product == "codex" ? expired : completed, now: attempt)
        let storedAuto = try? JSONEncoder().encode([test.product: poll])
        defaults.set(storedAuto, forKey: "autoPollState")

        var storedPublisher: Data? = nil
        if test.product == "codex" {
            var state = C4TickState(poll: poll)
            state.status = "expired"; state.expiredReason = expired.expiredReason
            state.snapshot = try? JSONSerialization.data(withJSONObject: ld2dict(previous))
            if publisher.save(state, id: id) { storedPublisher = FileManager.default.contents(atPath: publisherPath) }
        }
        let own = withPollStatus(completed, state: loadAutoPollStates()[test.product], next: next)
        let empty = LimitData(present: false)
        let local = test.product == "claude" ? (own, empty) : (empty, own)
        var peer = RemoteAccount(product: test.product, label: label, status: "ok")
        peer.machineId = "k343-observed-vps"; peer.machineName = "vps"; peer.machineLastSeenAt = C5_NOW
        peer.asOf = peerAt; peer.attemptAt = peerAt
        peer.windows = RemoteWindows(weekly: RemoteWindow(pct: 65, resetAt: reset))
        peer.schedule = RemoteSchedule(mode: "auto", interval: 900)
        var cache = SyncRemoteCache(); cache.labelKey = accountLabelKey(gistId: gist); cache.accounts = [peer]

        for language in ["ru", "en"] {
            arguments["lang"] = language
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            let frame = remoteAccountFrame(local: local, localIds: [test.product: id], remote: cache, hidden: [], menu: [:],
                sync: sync, now: C5_NOW)
            let matches = withRemoteRenderScene(frame: frame, timeZone: zone, manual: .idle) { () -> Bool in
                let cards = advCards(local.0, local.1)
                guard cards.count == 1, let card = cards.first, let account = card.account, account.isLocal,
                      label != nil, account.label == label, card.product == test.product,
                      card.data.source?.machineId == peer.machineId,
                      card.data.asOf == peerAt, card.data.weekly == 65, card.data.weeklyReset == reset
                      else { return false }
                // The renderer's local header gate and its inline Claude sign-in gate.
                let badge = card.paused || limitPollFailed(card.data) ? limitDataBadge(card.data) : ""
                let needsLogin = !test.hide && test.product == "claude"
                let expiredBadge = language == "en" ? "sign-in expired" : "вход истёк"
                let restore = language == "en" ? "Restore access" : "Восстановить доступ"
                guard badge == (test.hide ? "" : expiredBadge), limitCanFix(remote: account) == needsLogin,
                      card.noticeHeight == (needsLogin ? ADV_NOTICE : 0),
                      quotaCardFooterText(account, now: C5_NOW) == (test.hide ? "" : restore) else { return false }
                if test.hide {
                    return card.data.auth == .ok && card.data.expiredReason == nil && !card.data.pollFailed
                        && card.data.error == nil && card.data.nextPollAt == nil
                        && card.data.failureKind == nil && card.data.httpStatus == nil
                }
                return card.data.auth == .expired && card.data.expiredReason == expired.expiredReason && card.data.pollFailed
                    && card.data.error == expired.error && card.data.nextPollAt == next
                    && card.data.failureKind == expired.failureKind && card.data.httpStatus == expired.httpStatus
            }
            let autoAfter = loadAutoPollStates()[test.product]
            let autoUnchanged = storedAuto != nil && defaults.data(forKey: "autoPollState") == storedAuto
                && autoAfter?.failed == true && autoAfter?.lastAttempt == attempt
            let publisherUnchanged: Bool
            if test.product == "codex" {
                let after = C4PublisherStore(path: publisherPath).state(id)
                publisherUnchanged = storedPublisher != nil && storedPublisher == FileManager.default.contents(atPath: publisherPath)
                    && after.status == "expired" && after.expiredReason == expired.expiredReason
                    && after.poll.failed && after.poll.lastAttempt == attempt
            } else {
                publisherUnchanged = true
            }
            check(wasHealthy && own.auth == .expired && own.pollFailed && own.pollAttemptAt == test.attempt
                  && matches && autoUnchanged && publisherUnchanged,
                  "K343-\(test.number) \(test.product)/\(language): observed expiry, Advanced badge and sign-in hint, saved poll")
        }
    }
}

enum K344CopyVariant: String, CaseIterable {
    case claudeLogin = "Claude A", claudeRenewal = "Claude B", codexLogin = "Codex A", codexRenewal = "Codex B"
}

func k344ExpectedRemoteCopy(_ variant: K344CopyVariant, language: String, machine: String = "vps") -> ClaudeFixCopy {
    // Approved text, selected explicitly by the test fixture.
    func t(_ ru: String, _ en: String) -> String { language == "en" ? en : ru }
    let product = variant == .claudeLogin || variant == .claudeRenewal ? "Claude Code" : "Codex"
    let intro: String
    switch variant {
    case .claudeLogin, .codexLogin:
        intro = t("Машина \(machine) сообщила о проблеме со входом в \(product). Войдите на \(machine). На этом Mac ничего делать не нужно.",
                  "The machine \(machine) reported a \(product) sign-in problem. Sign in on \(machine). Nothing to do on this Mac.")
    case .claudeRenewal, .codexRenewal:
        intro = t("Машина \(machine) сообщила, что срок входа в \(product) истёк. \(product) может продлить вход на этой машине. На этом Mac ничего делать не нужно.",
                  "The machine \(machine) reported that the \(product) sign-in has expired. \(product) can renew the sign-in on that machine. Nothing to do on this Mac.")
    }
    let openTerminal = t("1. Откройте терминал на \(machine) (например, по ssh) и выполните:",
                         "1. Open a terminal on \(machine) (for example, over ssh) and run:")
    let claudeLink = t("Команда входа покажет ссылку. Откройте её в браузере на любом компьютере и войдите в нужный аккаунт Claude. Если появится запрос кода, вставьте код в терминал на \(machine).",
                       "The sign-in command shows a link. Open it in a browser on any computer and sign in to the right Claude account. If prompted for a code, paste it into the terminal on \(machine).")
    let codexLink = t("Команда входа покажет ссылку и код. Откройте ссылку в браузере на любом компьютере. Войдите в нужный аккаунт ChatGPT и введите код.",
                      "The sign-in command shows a link and a code. Open the link in a browser on any computer. Sign in to the right ChatGPT account and enter the code.")
    let verifySignIn = t("Когда команда входа сообщит об успехе, проверьте вход в том же терминале:",
                         "When the sign-in command reports success, check the sign-in in the same terminal:")
    let deviceCodeHelp = t("Если вход по коду устройства отключён, включите его в настройках безопасности личного аккаунта ChatGPT. Для рабочего аккаунта попросите администратора включить его в разрешениях рабочего пространства. После включения повторите команду входа.",
                           "If device code login is disabled, enable it in your personal ChatGPT account's security settings. For a work account, ask an admin to enable it in workspace permissions. After it is enabled, run the sign-in command again.")
    let s1: String, s2: String, s3: String
    let cmd1: String, cmd2: String
    switch variant {
    case .claudeLogin:
        s1 = openTerminal
        s2 = "2. " + claudeLink + " " + verifySignIn
        s3 = t("3. Если вход не выполнен или указан другой аккаунт, повторите шаги 1–2 с нужным аккаунтом.",
               "3. If you are signed out or the status shows a different account, repeat steps 1–2 with the right account.")
        cmd1 = "claude auth login"; cmd2 = "claude auth status"
    case .claudeRenewal:
        s1 = t("1. Откройте терминал на \(machine) (например, по ssh) и запустите Claude Code — он сам продлит вход. Затем выйдите командой /exit:",
               "1. Open a terminal on \(machine) (for example, over ssh) and start Claude Code — it renews the sign-in itself. Then quit with /exit:")
        s2 = t("2. Если Claude Code попросит войти заново, выполните:", "2. If Claude Code asks you to sign in again, run:")
        s3 = "3. " + claudeLink
        cmd1 = "claude"; cmd2 = "claude auth login"
    case .codexLogin:
        s1 = openTerminal
        s2 = "2. " + codexLink + " " + verifySignIn
        s3 = "3. " + deviceCodeHelp
        cmd1 = "codex login --device-auth"; cmd2 = "codex login status"
    case .codexRenewal:
        s1 = t("1. Запустите Codex в терминале на \(machine) (например, по ssh). Если сессия открылась, введите /status и дождитесь результата. При проверке лимитов Codex попробует продлить вход. Затем выйдите командой /exit:",
               "1. Start Codex in a terminal on \(machine) (for example, over ssh). If the session opens, enter /status and wait for the result. Codex will try to renew the sign-in when it checks your limits. Then quit with /exit:")
        s2 = t("2. Если Codex попросит войти заново или сообщит об ошибке входа, закройте его и выполните в терминале:",
               "2. If Codex asks you to sign in again or reports a sign-in error, quit Codex and run this in the terminal:")
        s3 = "3. " + codexLink + " " + deviceCodeHelp
        cmd1 = "codex"; cmd2 = "codex login --device-auth"
    }
    return ClaudeFixCopy(title: t("Вход на \(machine)", "Sign in on \(machine)"), intro: intro,
        s1: s1, cmd1: cmd1, s2: s2, cmd2: cmd2, s3: s3,
        s4: t("4. Карточка обновится сама после следующего опроса на \(machine).",
              "4. The card updates by itself after the next poll on \(machine)."),
        note: t("Вход в браузере или в приложении на этом Mac карточку не починит: лимиты публикует \(product) CLI на \(machine).",
                "Signing in through a browser or an app on this Mac won't fix this card: \(machine) publishes the limits from its \(product) CLI."),
        copy: t("Скопировать", "Copy"), copied: t("Скопировано", "Copied"), showsRefresh: false)
}

private func k344ExpectedLocalCopy(expired: Bool, language: String) -> ClaudeFixCopy {
    func t(_ ru: String, _ en: String) -> String { language == "en" ? en : ru }
    let s4 = t("4. Вернитесь сюда и нажмите «Обновить».", "4. Come back here and tap “Refresh”.")
    let copy = t("Скопировать", "Copy"), copied = t("Скопировано", "Copied")
    if expired {
        return ClaudeFixCopy(title: t("Вход устарел", "Sign-in expired"),
            intro: t("Токен входа Claude Code CLI истёк, и обновить его больше нечем — такой токен живёт ограниченное время. Нужно войти заново, это займёт полминуты.",
                     "The Claude Code CLI sign-in has expired and can no longer be refreshed — that token has a limited lifetime. Signing in again takes half a minute."),
            s1: t("1. Запустите Claude Code в Терминале:", "1. Start Claude Code in Terminal:"), cmd1: "claude",
            s2: t("2. Внутри выполните команду входа:", "2. Inside, run the sign-in command:"), cmd2: "/login",
            s3: t("3. Войдите через браузер — Claude Code перезапишет токен.",
                  "3. Sign in through the browser — Claude Code rewrites the token."),
            s4: s4,
            note: t("Работающая сессия в настольном приложении Claude монитору не поможет: у него свой вход, а читается именно токен Claude Code CLI. Пока вы не войдёте заново, монитор не запрашивает лимиты — старые цифры остаются на карточке как есть.",
                    "An active session in the Claude desktop app won't help: it has its own sign-in, while the monitor reads the Claude Code CLI token. Until you sign in again the monitor stops asking for limits — the old numbers just stay on the card."),
            copy: copy, copied: copied, showsRefresh: true)
    }
    return ClaudeFixCopy(title: t("Подключить Claude Code", "Connect Claude Code"),
        intro: t("Монитор читает лимиты из входа Claude Code CLI — не из настольного приложения Claude.",
                 "The monitor reads limits from the Claude Code CLI login — not the Claude desktop app."),
        s1: t("1. Установите Claude Code CLI (если ещё не установлен):", "1. Install the Claude Code CLI (if you don’t have it yet):"),
        cmd1: "curl -fsSL https://claude.ai/install.sh | bash",
        s2: t("2. Если после установки команда claude не находится — добавьте её в PATH и откройте новое окно Терминала:",
              "2. If claude isn’t found afterward, add it to your PATH and open a new Terminal window:"),
        cmd2: "echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> ~/.zshrc",
        s3: t("3. Запустите claude и войдите через браузер (или командой /login).",
              "3. Run claude and sign in through the browser (or the /login command)."),
        s4: s4,
        note: t("Вход в настольное приложение Claude не подходит: нужен именно вход Claude Code CLI — он создаёт токен, который читает монитор.",
                "Signing into the Claude desktop app won’t work — you need the Claude Code CLI login, which creates the token the monitor reads."),
        copy: copy, copied: copied, showsRefresh: true)
}

private func k344CopyDifferences(_ actual: ClaudeFixCopy, _ expected: ClaudeFixCopy) -> [String] {
    let fields: [(String, KeyPath<ClaudeFixCopy, String>)] = [
        ("title", \.title), ("intro", \.intro), ("s1", \.s1), ("s2", \.s2), ("s3", \.s3), ("s4", \.s4),
        ("note", \.note), ("cmd1", \.cmd1), ("cmd2", \.cmd2), ("copy", \.copy), ("copied", \.copied)
    ]
    var changed = fields.compactMap { name, key -> String? in
        actual[keyPath: key].utf8.elementsEqual(expected[keyPath: key].utf8) ? nil : name
    }
    if actual.showsRefresh != expected.showsRefresh { changed.append("showsRefresh") }
    return changed
}

private func k344CheckCopy(_ actual: ClaudeFixCopy, _ expected: ClaudeFixCopy, label: String, check: C5Check) {
    let changed = k344CopyDifferences(actual, expected)
    check(changed.isEmpty, label + (changed.isEmpty ? "" : " (different: " + changed.joined(separator: ", ") + ")"))
}

func k344HasWalkthroughHits(_ hits: [Hit], firstCommand: String, secondCommand: String) -> Bool {
    guard let first = hits.first(where: { $0.id == "copy:" + firstCommand }),
          let second = hits.first(where: { $0.id == "copy:" + secondCommand }) else { return false }
    // AppKit's y axis grows upward. The first box must be entirely above the second.
    return first.rect.minY > second.rect.maxY && hits.contains { $0.id == "back" }
        && !hits.contains { $0.id == "fixrefresh" || $0.id.hasPrefix("open:") }
}

// Keep actual bitmap drawing after NSApplication initialization. The returned
// block receives the AppKit tail's check so its render checks are counted there.
private func k344RemoteSignIn(_ check: C5Check) -> (C5Check) -> Void {
    guard let defaults = UserDefaults.standard as? MemorySelfTestDefaults else {
        check(false, "K344-00 requires memory-only preferences")
        return { _ in }
    }
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
    let zone = TimeZone(secondsFromGMT: 0)!, sync = ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW)
    let empty = LimitData(present: false)
    let products = [
        ("claude", "open:https://claude.ai/settings/usage"),
        ("codex", "open:https://chatgpt.com/codex/cloud/settings/analytics#usage")
    ]
    let cardInputs: [(status: String, reason: String?)] = [
        ("expired", "signin_required"), ("expired", "cli_refresh_pending"), ("signed_out", nil)
    ]
    let cardScenes = cardInputs.map { input -> (name: String, views: [AccountView], ids: [String: String]) in
        var ids: [String: String] = [:]
        var cache = SyncRemoteCache()
        cache.accounts = products.map { product, _ in
            let label = accountLabel(product: product, localId: "k344-offline-account", gistId: "k344-offline-fixture")!
            ids[product] = "remotesignin:\(product):\(label)"
            var account = RemoteAccount(product: product, label: label, status: input.status)
            account.machineId = "k344-fixture-machine"; account.machineName = "vps"
            account.attemptAt = C5_NOW; account.machineLastSeenAt = C5_NOW; account.expiredReason = input.reason
            return account
        }
        let views = resolveAccounts(local: (empty, empty), localIds: [:], remote: cache, hidden: [], menu: [:], sync: sync, now: C5_NOW)
        return (input.reason ?? input.status, views, ids)
    }
    let otherStates: [RemoteCardState] = [.fresh, .stale, .serviceWait, .offline, .syncStalled, .signedOut]
    func otherStateView(_ product: String, _ state: RemoteCardState) -> AccountView {
        AccountView(product: product, label: nil, historyKey: "fixture:other", caption: "Fixture",
            data: LimitData(), isLocal: false, tier: nil, usageDays: [:], machines: ["vps"], state: state)
    }
    let copyInputs: [(variant: K344CopyVariant, product: String, status: String, reason: String?)] = [
        (.claudeLogin, "claude", "expired", "signin_required"),
        (.claudeLogin, "claude", "signed_out", nil),
        (.claudeLogin, "claude", "expired", "fixture-unknown"),
        (.claudeLogin, "claude", "expired", nil),
        (.claudeLogin, "claude", "signed_out", "cli_refresh_pending"),
        (.claudeRenewal, "claude", "expired", "cli_refresh_pending"),
        (.codexLogin, "codex", "expired", "signin_required"),
        (.codexRenewal, "codex", "expired", "cli_refresh_pending"),
        (.codexLogin, "codex", "signed_out", nil),
        (.codexLogin, "codex", "expired", "fixture-unknown"),
        (.codexLogin, "codex", "expired", nil),
        (.codexLogin, "codex", "signed_out", "cli_refresh_pending")
    ]
    let languages = ["ru", "en"], localCases: [(String, AuthState)] = [("loggedOut", .loggedOut), ("expired", .expired)]
    let hostileMachine = "vps;\n$(fixture)-0123456789"
    let safeMachine = "vps;$(fixture)-0"
    var preferences = saved
    preferences["advHistExpanded"] = false
    let wrongCodexRoutes = copyInputs.filter { $0.product == "codex" }.compactMap { input -> String? in
        let actual = remoteSignInStrings(product: input.product, machine: "vps", status: input.status, expiredReason: input.reason)
        let expected = k344ExpectedRemoteCopy(input.variant, language: "en")
        return actual.cmd1 == expected.cmd1 && actual.cmd2 == expected.cmd2 ? nil : "\(input.status)/\(input.reason ?? "nil")"
    }
    check(wrongCodexRoutes.isEmpty,
          "K344-17 Codex command pairs by status and reason" + (wrongCodexRoutes.isEmpty ? "" : " (wrong: " + wrongCodexRoutes.joined(separator: ", ") + ")"))
    for language in languages {
        preferences["lang"] = language
        defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
        func presentation(_ view: AccountView) -> RemoteCardPresentation {
            remoteCardPresentation(view, sync: sync, language: language, narrow: true, now: C5_NOW, timeZone: zone)
        }
        for scene in cardScenes {
            for (product, _) in products {
                let view = scene.views.first { $0.product == product }
                check(view.map { !$0.isLocal && $0.state == .signInRequired && presentation($0).cardHit == scene.ids[product] } == true,
                      "K344-01 \(language)/\(product)/\(scene.name): resolved foreign sign-in hit")
            }
        }
        for (product, url) in products {
            for state in otherStates {
                check(presentation(otherStateView(product, state)).cardHit == url,
                      "K344-02 \(language)/\(product)/\(state): foreign usage hit")
            }
        }
        let isEnglish = language == "en"
        let linkHint = isEnglish ? "The sign-in command shows a link" : "Команда входа покажет ссылку"
        let codeHint = isEnglish ? "code" : "код"
        let verifyHint = isEnglish ? "When the sign-in command reports success, check the sign-in in the same terminal:"
            : "Когда команда входа сообщит об успехе, проверьте вход в том же терминале:"
        let deviceCodeHint = isEnglish ? "device code login" : "вход по коду устройства"
        let enableDeviceCode = isEnglish ? "If device code login is disabled, enable it"
            : "Если вход по коду устройства отключён, включите его"
        let retiredIntro = isEnglish ? "card shows data from" : "данные карточки"
        let statusCommands = ["claude auth status", "codex login status", "/status"]
        let introMachine = "review-host"
        let introPrefix = isEnglish ? "The machine \(introMachine) reported" : "Машина \(introMachine) сообщила"
        for variant in K344CopyVariant.allCases {
            let input = copyInputs.first { $0.variant == variant }!
            let hostileCopy = remoteSignInStrings(product: input.product, machine: hostileMachine,
                status: input.status, expiredReason: input.reason)
            let expected = k344ExpectedRemoteCopy(variant, language: language)
            let label = "\(language)/\(variant.rawValue)"
            check(hostileCopy.cmd1.utf8.elementsEqual(expected.cmd1.utf8) && hostileCopy.cmd2.utf8.elementsEqual(expected.cmd2.utf8),
                  "K344-09 \(label): hostile machine does not change either command")
            let actual = remoteSignInStrings(product: input.product, machine: introMachine,
                status: input.status, expiredReason: input.reason)
            if variant == .claudeLogin || variant == .codexLogin {
                let linkBeforeStatus: Bool
                if let link = actual.s2.range(of: linkHint), let code = actual.s2.range(of: codeHint),
                   let verify = actual.s2.range(of: verifyHint) {
                    linkBeforeStatus = link.upperBound <= code.lowerBound && code.upperBound <= verify.lowerBound
                } else {
                    linkBeforeStatus = false
                }
                let prose = [actual.s1, actual.s2, actual.s3]
                check(linkBeforeStatus && actual.s2.hasSuffix(verifyHint)
                      && !actual.s1.contains(linkHint) && !actual.s3.contains(linkHint)
                      && prose.allSatisfy { step in statusCommands.allSatisfy { !step.contains($0) } },
                      "K344-18 \(label): step 2 explains the link and code before the status check")
            }
            let deviceCodeIsCorrect = input.product == "codex" ? actual.s3.contains(enableDeviceCode)
                : !actual.s3.lowercased().contains(deviceCodeHint)
            check(deviceCodeIsCorrect, "K344-19 \(label): step 3 gives device code help only for Codex")
            check(actual.intro.hasPrefix(introPrefix) && !actual.intro.lowercased().contains(retiredIntro),
                  "K344-20 \(label): introduction names the reporting machine and omits the old card-data wording")
        }
        for input in copyInputs {
            let actual = remoteSignInStrings(product: input.product, machine: "vps", status: input.status, expiredReason: input.reason)
            k344CheckCopy(actual, k344ExpectedRemoteCopy(input.variant, language: language),
                          label: "K344-08 \(language)/\(input.variant.rawValue)/\(input.status)/\(input.reason ?? "nil"): exact remote copy",
                          check: check)
        }
        let hostile = AccountView(product: "claude", label: nil, historyKey: "fixture:hostile", caption: "Fixture",
            data: LimitData(source: RemoteSource(machineId: "k344-fixture-machine", machineName: "other-host",
                status: "expired", statusMachineName: hostileMachine)),
            isLocal: false, tier: nil, usageDays: [:], machines: ["other-host"], state: .signInRequired)
        let status = language == "en" ? "Renew sign-in on \(safeMachine)" : "Обновите вход на \(safeMachine)"
        let machine = remoteStatusMachine(hostile)
        let walkthrough = remoteSignInStrings(product: "claude", machine: machine, status: "expired", expiredReason: nil)
        let wantWalkthrough = k344ExpectedRemoteCopy(.claudeLogin, language: language, machine: safeMachine)
        check(machine == safeMachine && machine.unicodeScalars.count == 16
              && presentation(hostile).statusLine == status
              && k344CopyDifferences(walkthrough, wantWalkthrough).isEmpty,
              "K344-10 \(language): card status and walkthrough use the same sanitized 16-scalar status machine")
        for (name, auth) in localCases {
            let expired = auth == .expired
            k344CheckCopy(claudeFixStrings(expired: expired), k344ExpectedLocalCopy(expired: expired, language: language),
                          label: "K344-13 \(language)/\(name): exact existing Claude copy", check: check)
        }
    }

    return { check in
        let beforeRender = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(beforeRender, forName: UserDefaults.argumentDomain) }
        var preferences = beforeRender
        preferences["advHistExpanded"] = false
        // Return the complete hit list and actual card bounds, in bitmap coordinates.
        func render(_ views: [AccountView], advanced: Bool) -> (hits: [Hit], cards: [CGRect]) {
            let frame = RemoteAccountFrame(now: C5_NOW, sync: sync, allViews: views, visibleViews: views, displayedViews: views)
            return withRemoteRenderScene(frame: frame, timeZone: zone, manual: .idle) {
                let height = advanced ? advancedHeight(empty, empty) : panelMainHeight(empty, empty)
                let size = CGSize(width: PANEL_W, height: height)
                guard let ctx = bitmapContext(Int(PANEL_W), Int(ceil(height))) else { return ([], []) }
                if advanced {
                    var cards: [CGRect] = []
                    let hits = drawAdvanced(ctx, size: size, claude: empty, codex: empty, interval: 1800, updated: nil) {
                        if $0.id.hasPrefix("card:") { cards.append($0.rect) }
                    }
                    return (hits, cards)
                }
                let slots = remoteSimplePanelLayout(views: simpleCardViews(empty, empty), now: C5_NOW).cards
                let hits = drawPanel(ctx, size: size, claude: empty, codex: empty, interval: 1800, updated: nil)
                return (hits, slots.map { CGRect(x: $0.minX, y: height - $0.maxY, width: $0.width, height: $0.height) })
            }
        }
        func fixHits(_ copy: ClaudeFixCopy, height: CGFloat) -> [Hit] {
            guard let ctx = bitmapContext(Int(PANEL_W), Int(ceil(height))) else { return [] }
            return drawClaudeFix(ctx, size: CGSize(width: PANEL_W, height: height), copiedCmd: nil, copy: copy)
        }
        for language in languages {
            AppKitSelfTestWatchdog.shared.begin("K344 bitmap checks " + language)
            preferences["lang"] = language
            defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
            for advanced in [false, true] {
                let style = advanced ? "Advanced" : "Simple"
                let cardCheck = advanced ? "K344-05" : "K344-03"
                let footerCheck = advanced ? "K344-06" : "K344-04"
                for scene in cardScenes {
                    let drawn = render(scene.views, advanced: advanced)
                    for (index, entry) in products.enumerated() {
                        let (product, _) = entry
                        let id = scene.ids[product] ?? ""
                        let card = drawn.cards.indices.contains(index) ? drawn.cards[index] : nil
                        let label = "\(language)/\(style)/\(product)/\(scene.name)"
                        let wholeCard = drawn.hits.filter { $0.rect == card }.map { $0.id }
                        check(wholeCard == [id] && drawn.hits.filter { $0.id == id }.count == 1,
                              "\(cardCheck) \(label): whole-card hit")
                        let footer = drawn.hits.first { $0.id == "quotafeedback:" + product }
                        let selected = footer.flatMap {
                            panelHit(at: CGPoint(x: $0.rect.midX, y: $0.rect.midY), hits: drawn.hits)?.id
                        }
                        check(selected == id, "\(footerCheck) \(label): center of the status footer chooses the card hit")
                    }
                }
                for state in otherStates {
                    let drawn = render(products.map { otherStateView($0.0, state) }, advanced: advanced)
                    for (index, entry) in products.enumerated() {
                        let (product, url) = entry
                        let label = "\(language)/\(style)/\(product)/\(state)"
                        let card = drawn.cards.indices.contains(index) ? drawn.cards[index] : nil
                        let bodyHit = card.flatMap {
                            panelHit(at: CGPoint(x: $0.midX, y: $0.midY), hits: drawn.hits)
                        }
                        check(bodyHit?.id == url && bodyHit?.rect == card,
                              "K344-15 \(label): center and bounds of foreign card use its product URL")
                        if state == .syncStalled || state == .signedOut {
                            let footer = drawn.hits.first { $0.id == "quotafeedback:" + product }
                            let footerHit = footer.flatMap {
                                panelHit(at: CGPoint(x: $0.rect.midX, y: $0.rect.midY), hits: drawn.hits)
                            }
                            check(footerHit?.id == "syncsettings:" + product,
                                  "K344-16 \(label): center of footer opens GitHub settings for its product")
                        }
                    }
                }
                for (name, auth) in localCases {
                    let local = AccountView(product: "claude", label: nil, historyKey: "fixture:local", caption: "Local fixture",
                        data: LimitData(auth: auth), isLocal: true, tier: nil, usageDays: [:], machines: ["mac"], state: .fresh)
                    let drawn = render([local], advanced: advanced)
                    check(drawn.cards.count == 1 && drawn.hits.filter { $0.id == "claudefix" }.map { $0.rect } == drawn.cards,
                          "K344-07 \(language)/\(style)/\(name): local Claude keeps its whole-card recovery hit")
                }
            }
            for variant in K344CopyVariant.allCases {
                let input = copyInputs.first { $0.variant == variant }!
                let actual = remoteSignInStrings(product: input.product, machine: "vps", status: input.status, expiredReason: input.reason)
                let expected = k344ExpectedRemoteCopy(variant, language: language)
                let height = claudeFixHeight(actual)
                let hits = fixHits(actual, height: height)
                check(k344HasWalkthroughHits(hits, firstCommand: expected.cmd1, secondCommand: expected.cmd2),
                      "K344-11 \(language)/\(variant.rawValue): remote walkthrough hits and command order")
                var withRefresh = actual
                withRefresh.showsRefresh = true
                check(claudeFixHeight(withRefresh) == height + CFIX_FOOTER,
                      "K344-12 \(language)/\(variant.rawValue): removing Refresh saves exactly CFIX_FOOTER")
            }
            for (name, auth) in localCases {
                let copy = claudeFixStrings(expired: auth == .expired)
                check(copy.showsRefresh && fixHits(copy, height: claudeFixHeight(copy)).contains { $0.id == "fixrefresh" },
                      "K344-14 \(language)/\(name): existing Claude walkthrough has Refresh")
            }
        }
    }
}

// C5-21…23: owner decisions 2026-11-01. Production row/height/money models,
// explicit language, clock and in-memory usage only; registered before AppKit.
private func c5C521(_ check: C5Check) {
    // 3.4.6: a reading without a session window omits the row for either product.
    let zone = TimeZone(secondsFromGMT: 0)!, sync = ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW)
    typealias Scene = (rows: [String], height: Double, sessionUsed: Double?)
    func scene(_ view: AccountView) -> Scene {
        let frame = RemoteAccountFrame(now: C5_NOW, sync: sync, allViews: [view], visibleViews: [view], displayedViews: [view])
        return withRemoteRenderScene(frame: frame, timeZone: zone, manual: .idle) { () -> Scene in
            let cards = view.product == "claude" ? advCards(view.data, LimitData(present: false))
                : advCards(LimitData(present: false), view.data)
            guard let card = cards.first else { return ([], 0, nil) }
            let session = card.rows.first(where: { $0.limit?.id == "session" })
            return (card.rows.compactMap { $0.limit?.id }, Double(card.height), session?.limit?.used)
        }
    }
    for language in ["ru", "en"] {
        var withSession = c5DateView(C5_NOW); withSession.product = "codex"
        var view = withSession; view.data.session = nil; view.data.sessionReset = nil
        let empty = scene(view), reported = scene(withSession)
        check(!empty.rows.contains("session") && empty.rows.contains("weekly"),
              "C5-21 \(language): foreign Codex without a session value has no session row in Advanced")
        check(!remoteAdvancedMetrics(view).contains("session") && remoteAdvancedMetrics(withSession).contains("session"),
              "C5-21 \(language): shared Advanced metrics follow the Codex session value")
        check(reported.rows.contains("session") && reported.sessionUsed == 20,
              "C5-21 \(language): Codex with a reported session keeps its row")
        check(empty.height > 0 && empty.height < reported.height,
              "C5-21 \(language): Codex card without session is shorter than with one")
        let p = remotePresentationCard(view, sync: sync, language: language, narrow: false, now: C5_NOW, timeZone: zone)
        check(remoteVisibleSourceLine(p, advanced: true).isEmpty && remoteVisibleSourceLine(p, advanced: false).isEmpty
              && remoteQuotaFooterHeight(advanced: true, statusLine: p.statusLine) == remoteQuotaFooterHeight(advanced: false)
              && p.sourceHeader?.tooltip.isEmpty == false && !p.statusLine.isEmpty && !p.advancedBadge.isEmpty,
              "C5-21 \(language): both modes hide source ink, retaining source tooltip/AX model")
        var own = view; own.isLocal = true; own.data.source = nil
        var ownReported = withSession; ownReported.isLocal = true; ownReported.data.source = nil
        let ownEmpty = scene(own), ownWith = scene(ownReported)
        check(!ownEmpty.rows.contains("session") && ownWith.rows.contains("session")
              && ownEmpty.height < ownWith.height,
              "C5-21 \(language): own Codex card drops the inactive session row and its height")
        var claude = c5DateView(C5_NOW); claude.data.session = nil; claude.data.sessionReset = nil
        let claudeScene = scene(claude)
        check(claudeScene.rows == ["weekly"] && claudeScene.sessionUsed == nil
              && remoteAdvancedMetrics(claude) == ["weekly"],
              "C5-21 \(language): foreign Claude with a weekly reading omits the unreported session")
        var reportedClaude = claude; reportedClaude.data.sessionReportedWithoutUsage = true
        let claudeFrame = RemoteAccountFrame(now: C5_NOW, sync: sync,
            allViews: [reportedClaude], visibleViews: [reportedClaude], displayedViews: [reportedClaude])
        withRemoteRenderScene(frame: claudeFrame, timeZone: zone, manual: .idle) {
            let card = advCards(reportedClaude.data, LimitData(present: false)).first
            let row = card?.rows.first { $0.limit?.id == "session" }
            check(row.map { $0.limit?.used == nil && remoteAdvancedVerdict($0, data: reportedClaude.data,
                        now: C5_NOW, language: language, timeZone: zone) == "—" } == true
                  && (card.map { Double($0.height) } ?? 0) > claudeScene.height,
                  "C5-21 \(language): foreign reported Claude session without usage keeps its dash and row height")
        }
        var ownClaude = claude; ownClaude.isLocal = true; ownClaude.data.source = nil
        let ownClaudeScene = scene(ownClaude)
        var ownReportedClaude = ownClaude; ownReportedClaude.data.sessionReportedWithoutUsage = true
        let ownClaudeFrame = RemoteAccountFrame(now: C5_NOW, sync: sync,
            allViews: [ownReportedClaude], visibleViews: [ownReportedClaude], displayedViews: [ownReportedClaude])
        withRemoteRenderScene(frame: ownClaudeFrame, timeZone: zone, manual: .idle) {
            let card = advCards(ownReportedClaude.data, LimitData(present: false)).first
            let row = card?.rows.first { $0.limit?.id == "session" }
            check(ownClaudeScene.rows == ["weekly"] && ownClaudeScene.height > 0
                  && row?.kind == .inactive && row?.limit?.used == nil
                  && (card.map { Double($0.height) } ?? 0) > ownClaudeScene.height,
                  "C5-21 \(language): local Claude omits an unreported session and keeps an inactive reported one")
        }
    }
}
private func c5C522(_ check: C5Check) {
    let id = "c522-only-codex", key = accountLabelKey(gistId: "c522-gist")!
    let label = accountLabel(product: "codex", localId: id, labelKey: key)!
    let day = "2026-10-30", model = "gpt-6.1-sol"
    var u = DayModelUsage(); u.input = 1_000_000; u.turns = 1
    let days: RemoteDays = [day: [model: u]]
    for count in [0, 1, 2] {
        let records: [[String: Any]] = (0..<count).map { n in
            ["product": "codex", "label": n == 0 ? label : "abcdef0123456789", "status": "signed_out", "days": [String: Any]()]
        }
        let body: [String: Any] = ["schema": 1, "machine": ["id": "c522-peer", "name": "vps"],
            "updated": ISO8601DateFormatter().string(from: C5_NOW), "accounts": records,
            "days": ["codex": [day: [model: ["input": 1_000_000, "turns": 1]]]],
            "unattributedDays": ["codex": [day: [model: ["input": 1_000_000, "turns": 1]]]]]
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        let cache = mergeV11(["machine-c522-peer.json": json], excluding: "mac", now: C5_NOW)
        check((cache.unattributedDays?["codex"]?.isEmpty ?? true) == (count == 1),
              "C5-22 reader: \(count) same-product accounts, only singleton absorbs unlabelled days")
        check((cache.accounts ?? []).reduce(0) { $0 + ($1.days[day]?[model]?.input ?? 0) }
              + (cache.unattributedDays?["codex"]?[day]?[model]?.input ?? 0) == 1_000_000,
              "C5-22 reader projection conserves usage without root double counting")
    }
    // Account-split history/F3 tests retired: the product model is covered by C5-24.
    // Publisher R4 remains part of the wire contract and is intentionally unchanged.
    let wireDays: [String: Any] = ["codex": [day: [model: ["input": 1_000_000, "turns": 1]]]]
    for count in [0, 1, 2] {
        var attribution = [day: ""]
        if count == 2 { attribution["2026-10-01"] = "c522-other-codex" }
        let file = c4MachineFile(days: wireDays, accountByDay: ["codex": attribution], localId: count == 0 ? nil : id,
            codex: LimitData(plan: "pro"), poll: AutoPollState(), gistId: "c522-gist", machineId: "mac",
            machineName: "macbook", osName: "fixture", now: C5_NOW)
        let records = file["accounts"] as? [[String: Any]] ?? []
        let byDay = records.first { $0["label"] as? String == label }?["days"] as? [String: Any]
        let other = (file["unattributedDays"] as? [String: Any])?["codex"] as? [String: Any]
        check(count == 1 ? byDay?[day] != nil && other?[day] == nil : other?[day] != nil,
              "C5-22 publisher R4 empty marker, \(count) known IDs: wire attribution remains unchanged")
    }

}
private func c5C523(_ check: C5Check) {
    let price = modelPrice("gpt-6.1-sol-2026-09-29")
    check(price?.input == 2 && price?.output == 10 && price?.cacheRead == 0.10 && price?.cacheWrite == 2.50,
          "C5-23 6.1 Sol price covers all token classes")
    var u = DayModelUsage(); u.input = 1_000_000
    check(apiCost("unknown-c523", u) == nil, "C5-23 unknown model stays unpriced")
    for language in ["ru", "en"] {
        for model in ["gpt-5.6-sol", "gpt-6-sol", "gpt-6.1-sol"] {
            check(advModelFamily(model, product: "codex").name == "Sol", "C5-23 all Sol IDs share a bar family")
        }
        check(remoteMoneyDaily(6.6667, language: language) == (language == "ru" ? "$6,67" : "$6.67")
              && remoteMoneyDaily(44.88, language: language) == "$45"
              && remoteMoneyDaily(10, language: language) == "$10"
              && remoteMoneyValue(29.7, language: language) == (language == "ru" ? "×29,7" : "×29.7")
              && remoteMoneyValue(16, language: language) == (language == "ru" ? "×16,0" : "×16.0")
              && remoteMoneyValue(101.2, language: language) == "×101", "C5-23 \(language): daily money and value precision")
        check(remoteModelLegend(product: "codex", language: language) == ["Astra", "Sol", language == "ru" ? "прочие" : "other"]
              && remoteMoneyValueHeading(language: language) == (language == "ru" ? "ВЫГОДА" : "VALUE"),
              "C5-23 \(language): actual legend/heading omit old Sol versions and machine count")
        // Note wrapping and section geometry now follow the accepted C5-26 model.

    }
}

let k345Now = Date(timeIntervalSince1970: 1_797_177_600) // 2026-12-13 16:00 UTC
let k345TimeZone = TimeZone(secondsFromGMT: 0)!

// Shared with the actual Advanced previews. Fix the input rates in the fixture
// so a pricing regression cannot be hidden by changing the input token counts.
func k345CodexWeek() -> (index: UsageIndex, dailyUSD: [[String: Double]], dates: [String]) {
    let models: [(id: String, inputRate: Int, usd: [Int])] = [
        ("gpt-6.2-sol",   2, [72, 66, 80, 60, 100, 64, 84]),
        ("gpt-6.2-astra", 8, [40, 46, 48, 32,  64, 48, 40]),
        ("gpt-6.1-sol",   2, [20, 16, 24, 18,  22, 14, 20]),
        ("gpt-6.3-astra", 8, [ 6,  8, 10,  6,  12,  8, 10])
    ]
    let dates = (7...13).map { String(format: "2026-12-%02d", $0) }
    var index = UsageIndex(), dailyUSD: [[String: Double]] = []
    for (offset, date) in dates.enumerated() {
        var expected: [String: Double] = [:]
        for model in models {
            let usd = model.usd[offset]
            index.add("codex", date, model.id, DayModelUsage(input: usd * (1_000_000 / model.inputRate), turns: 1))
            expected[model.id] = Double(usd)
        }
        dailyUSD.append(expected)
    }
    return (index, dailyUSD, dates)
}

func k345SignedCodexDay() -> (index: UsageIndex, date: String) {
    let date = "2026-12-13"
    var index = UsageIndex()
    index.add("codex", date, "gpt-6.1-sol", DayModelUsage(input: 49_500_000, turns: 1)) // $99
    index.add("codex", date, "gpt-6-luna", DayModelUsage(input: 2_000_000, turns: 1))   // $2 in other
    index.add("codex", date, "gpt-6-astra", DayModelUsage(output: -60_000, turns: 1))   // −$3 in other
    return (index, date)
}

private func k345Pricing(_ check: C5Check) {
    func rates(_ price: ModelPrice?) -> [Double]? {
        price.map { [$0.input, $0.output, $0.cacheRead, $0.cacheWrite] }
    }
    let astra: [Double] = [8, 40, 0.40, 10]
    let sol: [Double] = [2, 10, 0.10, 2.50]
    let legacyAstra: [Double] = [10, 50, 1.0, 12.5]
    let usage = DayModelUsage(input: 1_000_000, output: 2_000_000, cacheRead: 3_000_000,
                              cacheWrite5m: 4_000_000, cacheWrite1h: 5_000_000, turns: 1)
    let newModels: [(model: String, rates: [Double], usd: Double, priceID: String, costID: String)] = [
        ("gpt-6.2-astra", astra, 209.20, "01", "04"),
        ("gpt-6.3-astra", astra, 209.20, "02", "05"),
        ("gpt-6.2-sol", sol, 52.30, "03", "06")
    ]
    for (model, expectedRates, expectedUSD, priceID, costID) in newModels {
        let entry = MODEL_PRICES.first { $0.prefix == model }
        check(rates(entry?.price) == expectedRates && rates(modelPrice(model)) == expectedRates,
              "K345-\(priceID) \(model) has an explicit price with all four rates")
        check(apiCost(model, usage).map { abs($0 - expectedUSD) < 1e-9 } ?? false,
              "K345-\(costID) \(model) bills all five token counters")
    }
    let standard: [Double] = [4, 20, 0.4, 5.0]
    let legacy: [(String, [Double])] = [
        ("claude-fable-5-1", [10, 50, 0.25, 12.5]), ("claude-fable-5", [10, 50, 1.0, 12.5]),
        ("claude-opus-4-6", [5, 25, 0.5, 6.25]), ("claude-sonnet-4-6", [2, 10, 0.2, 2.5]),
        ("claude-haiku-4-5", [1, 5, 0.1, 1.25]), ("gpt-6-astra", legacyAstra), ("gpt-6.1-sol", [2, 10, 0.10, 2.50]),
        ("gpt-6-sol", standard), ("gpt-6-luna", [1, 5, 0.1, 1.25]), ("gpt-5.6", standard),
        ("gpt-reserve", standard), ("codex-auto-review", standard)
    ]
    let repriced = legacy.filter { rates(modelPrice($0.0)) != $0.1 }.map { $0.0 }
    check(repriced.isEmpty, "K345-07 legacy Claude and Codex rates are unchanged" +
          (repriced.isEmpty ? "" : " (mismatch: \(repriced.joined(separator: ", ")))"))
    check(rates(modelPrice("gpt-6-astra-x")) == legacyAstra, "K345-08 a direct prefix wins over family fallback")
    check(rates(modelPrice("gpt-6.4-astra")) == astra, "K345-09 an unlisted Astra uses the newest Astra rate")
    check(rates(modelPrice("gpt-6.3-sol")) == sol, "K345-10 an unlisted Sol uses the newest Sol rate")
    check(rates(modelPrice("gpt-7-sol")) == sol, "K345-11 a new major version of Sol uses the newest Sol rate")
    let unknown = ["gpt-7-luna", "gpt-x-astra", "gpt--astra", "astra", "unknown-k345"]
    check(unknown.allSatisfy { modelPrice($0) == nil && apiCost($0, usage) == nil },
          "K345-12 nonfamily and malformed model IDs stay unpriced")

    let joinedSuffixes = ["gpt-6.3-astral", "gpt-6.2-solar", "gpt-6-astral", "gpt-6.1-solar"]
    check(joinedSuffixes.allSatisfy { modelPrice($0) == nil }, "K345-27 Astra and Sol prices require a family boundary")

    let olderAstra = ModelPrice(input: 11, output: 51, cacheRead: 1.1, cacheWrite: 13)
    let newerAstra = ModelPrice(input: 12, output: 52, cacheRead: 1.2, cacheWrite: 14)
    let olderSol = ModelPrice(input: 3, output: 13, cacheRead: 0.3, cacheWrite: 3.5)
    let newerSol = ModelPrice(input: 4, output: 14, cacheRead: 0.4, cacheWrite: 4.5)
    let table: [(prefix: String, price: ModelPrice)] = [
        ("gpt-6.9-astra", olderAstra), ("gpt-6.10-astra", newerAstra),
        ("gpt-6.9-sol", olderSol), ("gpt-6.10-sol", newerSol)
    ]
    let tableOrders = [table, Array(table.reversed())]
    check(rates(modelPrice("gpt-6.3-astra-2026-12-01")) == astra
          && rates(modelPrice("gpt-6.3-astra-mini")) == astra
          && rates(modelPrice("gpt-6.2-sol-2026-11-30")) == sol
          && tableOrders.allSatisfy { entries in
              rates(modelPrice("gpt-6.9-astra-2026-12-01", table: entries)) == rates(olderAstra)
                  && rates(modelPrice("gpt-6.9-astra-mini", table: entries)) == rates(olderAstra)
                  && rates(modelPrice("gpt-6.9-sol-2026-11-30", table: entries)) == rates(olderSol)
          }, "K345-28 dated and mini suffixes keep the rate of their own version")
    check(rates(modelPrice("claude-fable-5-1latest")) == [10, 50, 0.25, 12.5]
          && rates(modelPrice("codex-auto-reviewer")) == standard
          && rates(modelPrice("gpt-6-lunar")) == [1, 5, 0.1, 1.25],
          "K345-29 Claude, auto-review and Luna keep ordinary prefix matching")
    check(tableOrders.allSatisfy { rates(modelPrice("gpt-6.11-astra", table: $0)) == rates(newerAstra) },
          "K345-30 Astra fallback chooses 6.10 over 6.9 in either table order")
    check(tableOrders.allSatisfy { rates(modelPrice("gpt-6.11-sol", table: $0)) == rates(newerSol) },
          "K345-31 Sol fallback chooses 6.10 over 6.9 in either table order")
    check(tableOrders.allSatisfy { entries in
        rates(modelPrice("gpt-6.9-astra", table: entries)) == rates(olderAstra)
            && rates(modelPrice("gpt-6.9-sol", table: entries)) == rates(olderSol)
    }, "K345-32 a direct match in the supplied table wins over a newer fallback")
}

private func k345AdvancedModels(_ check: C5Check) {
    let astra = advModelFamily("gpt-6-astra", product: "codex")
    let astraIDs = ["gpt-6.2-astra", "gpt-6.3-astra", "gpt-6.3-astra-mini", "gpt-6-astra"]
    let astraVersions = astraIDs.map { advModelFamily($0, product: "codex") }
    check(astraVersions.allSatisfy { $0.name == "Astra" }, "K345-13 numeric Astra versions and suffixes share the Astra name")
    check(astraVersions.allSatisfy { $0.color.isEqual(astra.color) }, "K345-14 numeric Astra versions share the original Astra color")
    check(advModelFamily("gpt-6.2-sol", product: "codex").name == "Sol", "K345-15 Sol 6.2 belongs to Sol")

    let week = k345CodexWeek()
    let frame = RemoteAccountFrame(now: k345Now, sync: ReaderSyncState(phase: .on, lastReadOkAt: k345Now),
        allViews: [], visibleViews: [], displayedViews: [])
    withRemoteRenderScene(frame: frame, timeZone: k345TimeZone, manual: .idle) {
        let limits = LimitData(present: false)
        let codex = advancedProduct(limits, product: "codex", index: week.index)
        let hasWeek = codex.days7.map { $0.day } == week.dates
        check(hasWeek && codex.days7.allSatisfy { !$0.parts.contains { $0.model == "other" } },
              "K345-16 all seven Codex bars have no other bucket with only two eligible families")
        let astraIDs: Set<String> = ["gpt-6.2-astra", "gpt-6.3-astra"]
        check(hasWeek && codex.days7.allSatisfy { day in
            let paidModels = day.parts.filter { $0.usd > 0 }.map { $0.model }
            return astraIDs.isSubset(of: paidModels)
        }, "K345-17 both Astra versions contribute to parts on every day")
        check(hasWeek && codex.days7.allSatisfy { day in
            let sum = day.parts.reduce(0) { $0 + $1.usd }
            return day.usd > 0 && abs(sum - day.usd) < 1e-9
        }, "K345-18 the parts sum to each Codex day's spend exactly once")

        var thresholds = UsageIndex()
        func add(_ product: String, _ day: String, _ model: String, _ input: Int) {
            thresholds.add(product, day, model, DayModelUsage(input: input, turns: 1))
        }
        let first = "2026-12-11", second = "2026-12-12", today = "2026-12-13"
        add("codex", second, "gpt-6.2-sol", 48_000_000) // $96 + $2 + $2
        add("codex", second, "gpt-6.2-astra", 250_000)
        add("codex", second, "gpt-6.3-astra", 250_000)
        add("codex", today, "gpt-6.2-sol", 48_500_000) // $97 + $3
        add("codex", today, "gpt-6.2-astra", 375_000)

        add("claude", first, "claude-opus-4-6", 18_800_000) // $94 + $2 + $2 + $2
        add("claude", first, "claude-fable-5", 200_000)
        add("claude", first, "claude-fable-5-1", 200_000)
        add("claude", first, "claude-sonnet-4-6", 1_000_000)
        add("claude", second, "claude-fable-5", 9_600_000) // $96 + $2 + $2
        add("claude", second, "claude-opus-4-6", 400_000)
        add("claude", second, "claude-opus-4-7", 400_000)
        add("claude", today, "claude-opus-4-6", 18_200_000) // $91 + $2.50 + $2.50 + $4
        add("claude", today, "claude-sonnet-4-5", 1_250_000)
        add("claude", today, "claude-sonnet-4-6", 1_250_000)
        add("claude", today, "claude-haiku-4-5", 4_000_000)

        let codexThreshold = advancedProduct(limits, product: "codex", index: thresholds)
        let claudeThreshold = advancedProduct(limits, product: "claude", index: thresholds)
        func parts(_ product: AdvancedProduct, _ date: String, _ model: String, usd: Double) -> Bool {
            guard let day = product.days7.first(where: { $0.day == date }), day.usd == 100 else { return false }
            let matches = day.parts.filter { $0.model == model }
            return matches.count == 1 && matches.first?.usd == usd
        }
        check(parts(codexThreshold, second, "gpt-6.2-astra", usd: 2)
              && parts(codexThreshold, second, "gpt-6.3-astra", usd: 2), "K345-19 two 2% Astra versions stay visible at 4% together")
        check(parts(codexThreshold, today, "gpt-6.2-astra", usd: 3), "K345-20 exactly 3% stays visible")
        let lowSonnet = claudeThreshold.days7.first { $0.day == first }
        check(parts(claudeThreshold, first, "other", usd: 2)
              && lowSonnet?.parts.contains(where: { $0.model == "claude-sonnet-4-6" }) == false,
              "K345-21 a weekly top-three Sonnet day at 2% folds into other")
        check(parts(claudeThreshold, first, "claude-fable-5", usd: 2)
              && parts(claudeThreshold, first, "claude-fable-5-1", usd: 2), "K345-22 two 2% Fable versions stay visible together")
        check(parts(claudeThreshold, second, "claude-opus-4-6", usd: 2)
              && parts(claudeThreshold, second, "claude-opus-4-7", usd: 2), "K345-23 two 2% Opus versions stay visible together")
        let lowHaiku = claudeThreshold.days7.first { $0.day == today }
        check(parts(claudeThreshold, today, "other", usd: 4)
              && lowHaiku?.parts.contains(where: { $0.model == "claude-haiku-4-5" }) == false,
              "K345-24 fourth-ranked Haiku folds into other despite a 4% day")
        check(parts(claudeThreshold, today, "claude-sonnet-4-5", usd: 2.5)
              && parts(claudeThreshold, today, "claude-sonnet-4-6", usd: 2.5), "K345-25 Sonnet versions group by the first word of their display name")

        let calendarWeek = Array(codex.calendar.suffix(7))
        let keepsVersions = calendarWeek.map { $0.day } == week.dates && zip(calendarWeek, week.dailyUSD).allSatisfy { day, expected in
            day.byModel.count == expected.count && Set(day.byModel.map { $0.model }) == Set(expected.keys)
                && day.byModel.allSatisfy { expected[$0.model] == $0.usd }
        }
        let claudeCalendarDay = claudeThreshold.calendar.first { $0.day == first }
        let keepsFoldedModel = claudeCalendarDay?.byModel.contains { $0.model == "claude-sonnet-4-6" && $0.usd == 2 }
        check(keepsVersions && keepsFoldedModel == true, "K345-26 calendar rows retain each model version and its API spend")

        func fractionalDay(astra63Input: Int) -> StackedDay? {
            var index = UsageIndex()
            index.add("codex", today, "gpt-6.2-astra", DayModelUsage(input: 18_750, turns: 1))
            index.add("codex", today, "gpt-6.3-astra", DayModelUsage(input: astra63Input, turns: 1))
            index.add("codex", today, "gpt-6.2-sol", DayModelUsage(input: 7_275_000, turns: 1))
            return advancedProduct(limits, product: "codex", index: index).days7.first { $0.day == today }
        }
        let onBoundary = fractionalDay(astra63Input: 37_500)?.parts ?? []
        check(onBoundary.map { $0.model }.sorted() == ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.3-astra"],
              "K345-33 both Astra versions stay visible at a fractional 3% boundary")
        let belowBoundary = fractionalDay(astra63Input: 37_499)?.parts ?? []
        let remainder = belowBoundary.first { $0.model == "other" }?.usd ?? 0
        check(belowBoundary.map { $0.model }.sorted() == ["gpt-6.2-sol", "other"]
              && abs(remainder - 0.449_992) < 1e-9,
              "K345-34 one input token below the boundary folds both Astra versions into other")

        let signed = k345SignedCodexDay()
        let signedProduct = advancedProduct(limits, product: "codex", index: signed.index)
        let signedDay = signedProduct.days7.first { $0.day == signed.date }
        let signedParts = signedDay?.parts ?? []
        let signedSum = signedParts.reduce(0) { $0 + $1.usd }
        check(signedDay?.usd == 98 && signedSum == signedDay?.usd
              && signedParts.contains { $0.model == "other" && $0.usd == -1 },
              "K345-35 a negative other remainder preserves the day's signed total")
        check(signedProduct.legend == ["Sol"], "K345-36 a negative other remainder stays out of the legend")
    }
}

private func c5C524Fixture() -> (UsageIndex, SyncRemoteCache, [AccountView]) {
    let day = "2026-10-30", stamp = ISO8601DateFormatter().string(from: C5_NOW)
    let codexLabel = accountLabel(product: "codex", localId: "c524-own-codex", gistId: "c524-gist")!
    let claudeLabel = accountLabel(product: "claude", localId: "c524-vps-claude", gistId: "c524-gist")!
    func days(_ product: String, _ count: Int) -> [String: Any] {
        [day: [product == "codex" ? "gpt-6.1-sol" : "claude-opus": ["input": count * 1_000_000, "turns": 1]]]
    }
    func file(_ id: String, _ body: [String: Any]) -> String {
        var object = body; object["schema"] = 1; object["machine"] = ["id": id, "name": id]; object["updated"] = stamp
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    let weekly: [String: Any] = ["pct": 40, "resetAt": ISO8601DateFormatter().string(from: C5_NOW.addingTimeInterval(100 * 3600))]
    func record(_ product: String, _ label: String, _ plan: String, _ count: Int) -> [String: Any] {
        ["product": product, "label": label, "status": "ok", "plan": plan, "asOf": stamp,
         "windows": ["weekly": weekly], "days": days(product, count)]
    }
    let macAccounts: [[String: Any]] = [record("codex", codexLabel, "pro", 1)]
    let vpsAccounts: [[String: Any]] = [record("claude", claudeLabel, "max", 2), record("codex", codexLabel, "pro", 3)]
    let mac = file("mac", ["days": ["codex": days("codex", 1)], "accounts": macAccounts])
    let vps = file("vps", ["days": ["claude": days("claude", 2), "codex": days("codex", 3)], "accounts": vpsAccounts])
    let thinkpad = file("thinkpad", ["days": ["claude": days("claude", 4), "codex": days("codex", 5)]])
    var cache = mergeV11(["machine-mac.json": mac, "machine-vps.json": vps, "machine-thinkpad.json": thinkpad], excluding: "mac", now: C5_NOW)
    cache.labelKey = accountLabelKey(gistId: "c524-gist")
    var local = UsageIndex(); var usage = DayModelUsage(); usage.input = 1_000_000; usage.turns = 1
    local.add("codex", day, "gpt-6.1-sol", usage); local.accountByDay = ["codex": [day: ""]]
    let views = resolveAccounts(local: (LimitData(present: false), LimitData(plan: "pro", asOf: C5_NOW)),
        localIds: ["codex": "c524-own-codex"], remote: cache, hidden: [], menu: [:], sync: ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW), now: C5_NOW)
    return (local, cache, views)
}
private func k346View(_ data: LimitData, product: String = "claude") -> AccountView {
    var view = c5DateView(C5_NOW, state: .fresh, machine: "mac")
    view.product = product; view.data = data; view.isLocal = true
    view.caption = ""; view.label = nil; view.historyKey = "l:k346-" + product
    return view
}

private func k346Rows(_ view: AccountView) -> [AdvRow] {
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW)
    let frame = RemoteAccountFrame(now: C5_NOW, sync: sync,
        allViews: [view], visibleViews: [view], displayedViews: [view])
    return withRemoteRenderScene(frame: frame, timeZone: k345TimeZone, manual: .idle) {
        advCards(LimitData(present: false), LimitData(present: false)).first?.rows ?? []
    }
}

private func k346WithoutSession(_ data: LimitData) -> Bool {
    data.session == nil && data.sessionReset == nil && !data.sessionReportedWithoutUsage
        && !limitShowsSessionRow(product: "claude", data: data)
}

private func k346CacheRoundTrip(_ data: LimitData) -> LimitData {
    var entry = ld2dict(data)
    entry["accountId"] = "k346-claude"
    guard let bytes = try? JSONSerialization.data(withJSONObject: ["claude": entry]),
          let cache = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
        return LimitData(present: false)
    }
    return ReaderLocalSnapshot().restore(cache: cache).0
}

private func k346CacheChecks(_ check: C5Check, old: LimitData, success: LimitData, failure: LimitData) {
    let localId = "k346-claude", codexId = "k346-codex", empty = LimitData(present: false)
    var aged = old
    aged.asOf = C5_NOW.addingTimeInterval(-5 * 3600)
    aged.sessionReset = C5_NOW.addingTimeInterval(-1)
    aged.weekly = 41
    var claudeEntry = ld2dict(aged); claudeEntry["accountId"] = localId
    var codexEntry = ld2dict(LimitData(session: 31, weekly: 64, resetCredits: 2, asOf: aged.asOf))
    codexEntry["accountId"] = codexId

    func matchesFreshWeek(_ data: LimitData) -> Bool {
        let weeklyMatches: Bool = data.weekly == 47
        let resetMatches: Bool = data.weeklyReset == success.weeklyReset
        let fablePercentMatches: Bool = data.scoped?.percent == 55
        let fableMatches: Bool = data.scoped?.name == "Fable" && fablePercentMatches
        return data.asOf == C5_NOW && weeklyMatches && resetMatches && fableMatches && k346WithoutSession(data)
    }
    func matchesFreshCache(_ cache: [String: Any]) -> Bool {
        guard let claude = cache["claude"] as? [String: Any], let codex = cache["codex"] as? [String: Any] else { return false }
        let lacksSessionKeys: Bool = ["session", "sReset", "sessionReported"].allSatisfy { (key: String) -> Bool in
            claude[key] == nil
        }
        return lacksSessionKeys && matchesFreshWeek(dict2ld(claude)) && NSDictionary(dictionary: codex).isEqual(to: codexEntry)
    }

    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent("ccl-k346-cache-" + UUID().uuidString, isDirectory: true)
    let url = directory.appendingPathComponent("cache.json"), path = url.path
    var results: [(Bool, String)] = []
    do {
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let seed = try JSONSerialization.data(withJSONObject: ["claude": claudeEntry, "codex": codexEntry])
        try seed.write(to: url)

        let failedFirst = cacheQuotaCompletion("claude", response: failure, previous: empty,
            previousId: nil, readingId: localId, path: path).data
        let warning = simpleCardStatus(k346View(failedFirst), now: C5_NOW, language: "en")
        let bytesAfterFirstFailure = try Data(contentsOf: url)
        let retainsOldSession: Bool = failedFirst.session == 23
        let retainsOldWeek: Bool = failedFirst.weekly == 41
        let retainsOldReset: Bool = failedFirst.sessionReset == aged.sessionReset
        let retainsOldDate: Bool = failedFirst.asOf == aged.asOf
        let restoredOldValues: Bool = retainsOldSession && retainsOldWeek && retainsOldReset && retainsOldDate
        let staleFallback: Bool = isStale(failedFirst, C5_NOW) && failedFirst.fromCache && !failedFirst.apiFresh
        let showsFailure: Bool = failedFirst.pollFailed && failedFirst.error == "HTTP 503"
            && warning.showsSnapshotWarning && warning.feedback.action == .retry
        let keepsSessionMetric: Bool = remoteAdvancedMetrics(k346View(failedFirst)).contains("session")
        let cacheUnchangedOnFirstFailure: Bool = bytesAfterFirstFailure == seed
        let failedFirstOK: Bool = restoredOldValues && staleFallback && showsFailure
            && keepsSessionMetric && cacheUnchangedOnFirstFailure
        results.append((failedFirstOK,
            "K346-08 failure before replacement keeps the old disk snapshot and its warning"))
        let selected = cacheQuotaCompletion("claude", response: success, previous: failedFirst,
            previousId: localId, readingId: localId, path: path)
        let updatedCache = loadQuotaCache(path: path) ?? [:]
        let updatedBytes = try Data(contentsOf: url)
        let selectedFresh: Bool = selected.id == localId && selected.data.apiFresh && !selected.data.fromCache
        let wroteFresh: Bool = matchesFreshWeek(selected.data) && matchesFreshCache(updatedCache)
        results.append((selectedFresh && wroteFresh,
            "K346-09 live cache writer replaces the entire Claude snapshot and preserves the Codex entry"))
        let failedAfter = cacheQuotaCompletion("claude", response: failure, previous: selected.data,
            previousId: selected.id, readingId: localId, path: path).data
        let bytesAfterFailure = try Data(contentsOf: url)
        let failedWithNewValues: Bool = failedAfter.fromCache && failedAfter.pollFailed && failedAfter.error == "HTTP 503"
        let keptNewValues: Bool = matchesFreshWeek(failedAfter) && bytesAfterFailure == updatedBytes
        results.append((failedWithNewValues && keptNewValues,
            "K346-10 failure after replacement neither restores the session nor rewrites the cache"))
        let restarted = ReaderLocalSnapshot()
        let restored = restarted.restore(cache: loadQuotaCache(path: path) ?? [:])
        let restoredIds = restarted.snapshot().ids
        let afterRestart = cacheQuotaCompletion("claude", response: failure, previous: restored.0,
            previousId: restoredIds["claude"], readingId: localId, path: path).data
        let codexSessionRestored: Bool = restored.1.session == 31
        let codexWeekRestored: Bool = restored.1.weekly == 64
        let idsRestored: Bool = restoredIds == ["claude": localId, "codex": codexId]
        let claudeRestored: Bool = restored.0.fromCache && matchesFreshWeek(restored.0)
        let restartFailureReported: Bool = afterRestart.fromCache && afterRestart.pollFailed && afterRestart.error == "HTTP 503"
        let restartKeepsNewWeek: Bool = matchesFreshWeek(afterRestart)
        let restartOK: Bool = codexSessionRestored && codexWeekRestored && idsRestored
            && claudeRestored && restartFailureReported && restartKeepsNewWeek
        results.append((restartOK,
            "K346-11 real startup restore and next failed poll keep the new snapshot without a session"))

        // The preview path uses applyCache with the same on-disk format.
        try seed.write(to: url)
        var claude = failure, codex = empty
        applyCache(&claude, &codex, path: path)
        let usedOld = claude.fromCache && claude.pollFailed && claude.session == 23 && claude.asOf == aged.asOf
        claude = success
        applyCache(&claude, &codex, path: path)
        let appliedCache = loadQuotaCache(path: path) ?? [:]
        claude = failure
        codex = LimitData()
        applyCache(&claude, &codex, path: path)
        let appliedFresh: Bool = matchesFreshCache(appliedCache)
        let appliedClaudeFallback: Bool = claude.fromCache && claude.pollFailed && matchesFreshWeek(claude)
        let codexSessionKept: Bool = codex.session == 31
        let codexWeekKept: Bool = codex.weekly == 64
        let codexCreditsKept: Bool = codex.resetCredits == 2
        let appliedCodexFallback: Bool = codex.fromCache && codexSessionKept && codexWeekKept && codexCreditsKept
        results.append((usedOld && appliedFresh && appliedClaudeFallback && appliedCodexFallback,
            "K346-34 applyCache replaces the Claude entry and falls back to the latest on-disk data"))
        try fm.removeItem(at: directory)
    } catch {
        check(false, "K346-09 isolated cache fixture I/O failed: " + error.localizedDescription)
        return
    }
    for (ok, message) in results { check(ok, message) }
}

private func k346HistoryChecks(_ check: C5Check, old: LimitData, weekly: LimitData,
                               peer: SyncRemoteCache, label: String) {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent("ccl-k346-history-" + UUID().uuidString, isDirectory: true)
    do {
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    } catch {
        check(false, "K346-33 isolated history directory unavailable"); return
    }
    let now = C5_NOW, empty = LimitData(present: false), account = "l:k346-claude"
    let path = directory.appendingPathComponent("history.jsonl").path
    let written = UsageHistory(path: path)
    written.record(old, product: "claude", acct: account, now: now)
    written.record(weekly, product: "claude", acct: account, now: now)
    readerDidSync(peer, at: now, local: (empty, empty), localIds: [:], hidden: [],
        sync: ReaderSyncState(phase: .on, lastReadOkAt: now), history: written,
        pollLog: directory.appendingPathComponent("poll-log.jsonl").path)
    _ = written.samples("claude", acct: account, since: .distantPast) // drain the writer before reload
    let reloaded = UsageHistory(path: path)
    reloaded.load(now: now)
    let local = reloaded.samples("claude", acct: account, since: .distantPast)
    let remote = reloaded.samples("claude", acct: label, since: .distantPast)
    let removed: Bool = (try? fm.removeItem(at: directory)) != nil
    let expectedCounts: Bool = local.count == 2 && remote.count == 1
    let earlierSessionKept: Bool = local.first?.session == 23
    let latestSamples: [UsageSample?] = [local.last, remote.first]
    let latestReadingsMatch: Bool = latestSamples.allSatisfy { (sample: UsageSample?) -> Bool in
        let weekMatches: Bool = sample?.weekly == 47
        let fablePercentMatches: Bool = sample?.scoped == 55
        let fableNameMatches: Bool = sample?.scopedName == "Fable"
        let sessionAbsent: Bool = sample?.session == nil && sample?.sessionReset == nil
        return weekMatches && fablePercentMatches && fableNameMatches && sessionAbsent
    }
    let historyMatches: Bool = removed && expectedCounts && earlierSessionKept && latestReadingsMatch
    check(historyMatches, "K346-33 new local and gist history entries omit the session and keep the earlier sample")
}

private func k346GistChecks(_ check: C5Check, old: LimitData, reported: LimitData,
                            weekly: LimitData, defaults: UserDefaults) {
    let now = C5_NOW, empty = LimitData(present: false)
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    let id = "k346-claude", ids = ["claude": id], key = accountLabelKey(gistId: "k346-fixture")!
    let label = accountLabel(product: "claude", localId: id, labelKey: key)!
    func gist(at: Date, session: Double? = nil) -> SyncRemoteCache {
        let fmt = ISO8601DateFormatter()
        var windows: [String: Any] = ["weekly": ["pct": 47, "resetAt": fmt.string(from: now.addingTimeInterval(86_400))]]
        if let session = session {
            windows["session"] = ["pct": session, "resetAt": fmt.string(from: now.addingTimeInterval(7200))]
        }
        let account: [String: Any] = [
            "product": "claude", "label": label, "status": "ok", "asOf": fmt.string(from: at),
            "windows": windows, "models": [["name": "Fable", "pct": 55, "resetAt": fmt.string(from: now.addingTimeInterval(86_400))]],
            "schedule": ["mode": "auto", "interval": 900]
        ]
        let file: [String: Any] = ["schema": 1, "machine": ["id": "k346-vps", "name": "vps", "os": "Test"],
            "updated": fmt.string(from: now), "lastSeenAt": fmt.string(from: now), "accounts": [account]]
        guard let bytes = try? JSONSerialization.data(withJSONObject: file) else { return SyncRemoteCache() }
        var cache = mergeV11(["machine-k346-vps.json": String(decoding: bytes, as: UTF8.self)],
            excluding: "k346-mac", now: now)
        cache.labelKey = key
        return cache
    }
    func resolve(_ own: LimitData, _ remote: SyncRemoteCache, hasLocalIdentity: Bool = true) -> [AccountView] {
        resolveAccounts(local: (own, empty), localIds: hasLocalIdentity ? ids : [:], remote: remote,
            hidden: [], menu: [:], sync: sync, now: now)
    }
    let newerAt = now.addingTimeInterval(-60), newer = gist(at: newerAt)
    let selected = resolve(old, newer)
    let selectedMatches: Bool = selected.first.map { (view: AccountView) -> Bool in
        let sameAccount: Bool = view.isLocal && view.label == label
        let newerPeer: Bool = view.data.source?.machineId == "k346-vps" && view.data.asOf == newerAt
        let weekMatches: Bool = view.data.weekly == 47
        let fableMatches: Bool = view.data.scoped?.percent == 55
        let visibleMetricsMatch: Bool = remoteAdvancedMetrics(view) == ["scoped", "weekly"]
        return sameAccount && newerPeer && weekMatches && fableMatches
            && k346WithoutSession(view.data) && visibleMetricsMatch
    } == true
    check(selected.count == 1 && selectedMatches, "K346-12 newer gist for the same account removes the local session and reset")
    var oldReported = reported; oldReported.asOf = old.asOf
    let reportedReplaced: Bool = resolve(oldReported, newer).first.map { (view: AccountView) -> Bool in
        view.isLocal && view.data.asOf == newerAt && k346WithoutSession(view.data)
    } == true
    check(oldReported.sessionReportedWithoutUsage && reportedReplaced, "K346-13 newer gist also clears the local session-without-usage flag")
    var ownWeek = weekly; ownWeek.asOf = newerAt
    let older = gist(at: now.addingTimeInterval(-900), session: 81)
    let stillLocal = resolve(ownWeek, older)
    let olderHasSession: Bool = older.accounts?.first?.windows?.session?.pct == 81
    let localWeekKept: Bool = stillLocal.first.map { (view: AccountView) -> Bool in
        view.isLocal && view.data.source == nil && view.data.asOf == newerAt && k346WithoutSession(view.data)
    } == true
    check(olderHasSession && stillLocal.count == 1 && localWeekKept, "K346-14 older gist with a session cannot restore the row")
    let onlyVPS = resolve(empty, newer, hasLocalIdentity: false)
    let vpsWeekMatches: Bool = onlyVPS.first.map { (view: AccountView) -> Bool in
        let fromVPS: Bool = !view.isLocal && view.data.source?.machineId == "k346-vps"
        let weekMatches: Bool = view.data.weekly == 47
        let fableMatches: Bool = view.data.scoped?.percent == 55
        let visibleMetricsMatch: Bool = remoteAdvancedMetrics(view) == ["scoped", "weekly"]
        return fromVPS && weekMatches && fableMatches && k346WithoutSession(view.data) && visibleMetricsMatch
    } == true
    check(onlyVPS.count == 1 && vpsWeekMatches, "K346-15 VPS-only Claude shows weekly and Fable without a session")

    // Observe the alarm decisions through their RAM baselines with playback disabled.
    // The same local sample must qualify for both alerts when no peer supplants it.
    let oldReset = now.timeIntervalSince1970
    defaults.set(oldReset, forKey: "rst_c5"); defaults.set(100.0, forKey: "use_c5"); defaults.set(false, forKey: "rch_c5")
    let rollover = LimitData(session: 100, sessionReset: now.addingTimeInterval(7200), asOf: old.asOf)
    let delegate = AppDelegate()
    delegate.soundBaseline = true
    delegate.checkAlarms(rollover, empty, views: resolve(rollover, newer))
    let skippedReset = defaults.double(forKey: "rst_c5") == oldReset
    let skippedReached = !defaults.bool(forKey: "rch_c5")
    delegate.checkAlarms(rollover, empty, views: resolve(rollover, SyncRemoteCache()))
    check(skippedReset && defaults.double(forKey: "rst_c5") == oldReset + 7200,
          "K346-16 a newer weekly-only gist suppresses the session reset alarm input")
    check(skippedReached && defaults.bool(forKey: "rch_c5"),
          "K346-17 a newer weekly-only gist suppresses the session threshold alarm input")

    k347GistVisibilityChecks(check, cache: gist(at: newerAt, session: 0), weekly: weekly, label: label)

    let candidate = remoteAutoCandidates(newer, localIds: ids, now: now, freshRead: true)["claude"]
    var peerActivity = RemoteAutoActivity(), poll = AutoPollState(interval: 3600)
    var baseline = weekly; baseline.asOf = old.asOf; baseline.session = 23
    if let peer = candidate {
        let stayedAsleep = !peerActivity.observe(product: "claude", label: peer.label, data: peer.data,
            state: &poll, now: now.timeIntervalSince1970, baseline: baseline) && poll.interval == 3600
        let metrics = autoReadingValues(peer.data)
        let peerMetricsMatch: Bool = Set(metrics.keys) == ["weekly", "model:Fable"]
        let peerWeekMatches: Bool = metrics["weekly"]?.used == 47
        let peerFableMatches: Bool = metrics["model:Fable"]?.used == 55
        check(stayedAsleep && peerMetricsMatch && peerWeekMatches && peerFableMatches,
              "K346-29 a weekly-only peer contributes week and Fable without session activity")
    } else {
        check(false, "K346-29 missing peer Auto candidate")
    }

    var signedOut = onlyVPS.first ?? k346View(reported)
    signedOut.data.sessionReportedWithoutUsage = true
    let presented = remotePresentationView(signedOut, sync: ReaderSyncState(phase: .off), now: now)
    let remoteSignedOut: Bool = !presented.isLocal && presented.state == .signedOut
    let sessionCleared: Bool = !presented.data.hasSessionWindow && presented.data.sessionReset == nil
    let weeklyCleared: Bool = presented.data.weekly == nil && presented.data.scoped == nil
    check(remoteSignedOut && sessionCleared && weeklyCleared,
          "K346-30 signing out of sync clears the remote session flag along with quota values")
    k346HistoryChecks(check, old: old, weekly: weekly, peer: newer, label: label)
}

private func k346PeerSessionGap(_ check: C5Check, old: LimitData) {
    let start = C5_NOW.addingTimeInterval(-600)
    var first = old; first.asOf = start; first.scoped = nil
    var gap = first; gap.asOf = start.addingTimeInterval(540); gap.session = nil; gap.sessionReset = nil
    var returned = first; returned.asOf = start.addingTimeInterval(600); returned.session = 60
    let label = "3460000000000001"
    var activity = RemoteAutoActivity(), poll = AutoPollState(interval: 3600)
    let firstWoke = activity.observe(product: "claude", label: label, data: first,
        state: &poll, now: start.timeIntervalSince1970)
    let gapWoke = activity.observe(product: "claude", label: label, data: gap,
        state: &poll, now: start.timeIntervalSince1970 + 540)
    let returnedWoke = activity.observe(product: "claude", label: label, data: returned,
        state: &poll, now: start.timeIntervalSince1970 + 600)

    var continuous = RemoteAutoActivity(), control = AutoPollState(interval: 3600)
    continuous.observe(product: "claude", label: label, data: first,
        state: &control, now: start.timeIntervalSince1970)
    let continuousWoke = continuous.observe(product: "claude", label: label, data: returned,
        state: &control, now: start.timeIntervalSince1970 + 600)
    let firstSessionMatches: Bool = first.session == 23
    let firstWeekMatches: Bool = first.weekly == 47
    let baselineMatches: Bool = firstSessionMatches && firstWeekMatches && first.sessionReset != nil
    let stayedAsleep: Bool = !firstWoke && !gapWoke && !returnedWoke && poll.interval == 3600
    let controlWoke: Bool = continuousWoke && control.interval == 900
    check(baselineMatches && stayedAsleep && controlWoke,
          "K346-35 peer Auto forgets the old session across a weekly-only reading")
}

private func k346TimerWiring(_ check: C5Check) {
    // The timer is installed by live launch, which also starts polling. Inspect its
    // call site in the repository and exercise the callback itself in the AppKit tail.
    guard let fixtures = remoteLimitsFixturesDir(),
          let source = try? String(contentsOfFile: fixtures + "/../../Sources/LimitsMonitor.swift", encoding: .utf8)
    else {
        print("SKIP K346-36 repository source unavailable for display timer wiring check")
        return
    }
    let timer = #"let\s+displayTimer\s*=\s*Timer\s*\(\s*timeInterval:\s*1\s*,\s*repeats:\s*true\s*\)"#
    let callback = #"(?m)^\h*self\.panelCtrl\.refreshContentLayout\(\)\h*$"#
    let callsLayout = source.range(of: timer, options: .regularExpression).flatMap { start in
        source.range(of: "RunLoop.main.add(displayTimer", range: start.upperBound..<source.endIndex).map { end in
            source[start.upperBound..<end.lowerBound].range(of: callback, options: .regularExpression) != nil
        }
    } ?? false
    check(callsLayout, "K346-36 the one-second display timer refreshes content layout")
}

private func k346PresentationChecks(_ check: C5Check, weekly: LimitData, old: LimitData) {
    let now = C5_NOW, zone = k345TimeZone, sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    let noData: [(String, LimitData, Int, QuotaRefreshAction, String)] = [
        ("K346-18 loading", LimitData(refreshInFlight: true), 1, .none, "Refreshing…"),
        ("K346-19 failed without cache", LimitData(error: "HTTP 503", pollFailed: true), 1, .retry, "Could not refresh"),
        ("K346-20 signed out", LimitData(auth: .loggedOut), 2, .restoreAccess, "Access needs attention"),
        ("K346-21 expired login", LimitData(auth: .expired), 2, .restoreAccess, "Access needs attention")
    ]
    for (name, data, notices, action, copy) in noData {
        let view = k346View(data), rows = k346Rows(view)
        let layout = remoteSimplePanelLayout(views: [view], now: now)
        let status = simpleCardStatus(view, now: now, language: "en")
        let expectedRows: [String] = ["session", "weekly"]
        let actualRows = rows.compactMap { (row: AdvRow) -> String? in row.limit?.id }
        let placeholderMatches: Bool = limitShowsSessionRow(product: "claude", data: data)
            && remoteAdvancedMetrics(view) == expectedRows && actualRows == expectedRows
        let sessionInactive: Bool = rows.first?.kind == .inactive && rows.first?.limit?.used == nil
        let sessionIsDash: Bool = pctText(data.session) == "—"
        let noticesMatch: Bool = remoteAdvancedNoticeLines(view, now: now) == notices
        let heightMatches: Bool = layout.cards.first?.height == 183
        let feedbackMatches: Bool = status.feedback.action == action && status.feedback.status == copy
            && status.feedback.dataAt == nil
        let layoutMatches: Bool = noticesMatch && heightMatches && status.showsSnapshotWarning
        check(placeholderMatches && sessionInactive && sessionIsDash && layoutMatches && feedbackMatches,
              name + " keeps its 3.4.5 placeholder, height and action")
    }
    let disabled = LimitData(present: false)
    let noSubscriptions = resolveAccounts(local: (disabled, disabled), localIds: [:], remote: SyncRemoteCache(),
        hidden: [], menu: [:], sync: sync, now: now)
    let footer = remoteAutoFooter(views: noSubscriptions, enabled: [], intervals: [:], language: "en", now: now, timeZone: zone)
    check(noSubscriptions.isEmpty && footer.noSubscriptions && footer.products.isEmpty
          && remoteSimplePanelLayout(views: noSubscriptions, now: now).cards.isEmpty,
          "K346-22 no subscriptions keeps the empty card grid and no-subscriptions footer")

    let claude = k346View(weekly)
    var withWindow = weekly; withWindow.session = old.session; withWindow.sessionReset = old.sessionReset
    let claudeWithWindow = k346View(withWindow)
    var codexData = weekly; codexData.scoped = nil; codexData.resetCredits = 2
    let codex = k346View(codexData, product: "codex")
    var codexWithWindow = codex
    codexWithWindow.data.session = 23; codexWithWindow.data.sessionReset = old.sessionReset
    let codexRows = k346Rows(codex), codexFullRows = k346Rows(codexWithWindow)
    let codexCompact = remoteSimplePanelLayout(views: [codex], now: now)
    let codexFull = remoteSimplePanelLayout(views: [codexWithWindow], now: now)
    let modelMetricsMatch: Bool = remoteAdvancedMetrics(codex) == ["weekly"]
        && remoteAdvancedMetrics(codexWithWindow) == ["session", "weekly"]
    let compactRowIDs = codexRows.compactMap { (row: AdvRow) -> String? in row.limit?.id }
    let fullRowIDs = codexFullRows.compactMap { (row: AdvRow) -> String? in row.limit?.id }
    let drawnRowsMatch: Bool = compactRowIDs == ["weekly"] && fullRowIDs == ["weekly", "session"]
    let sessionRow = codexFullRows.first { (row: AdvRow) -> Bool in row.limit?.id == "session" }
    let sessionMatches: Bool = sessionRow?.limit?.used == 23
    let creditsMatch: Bool = [codexRows, codexFullRows].allSatisfy { (rows: [AdvRow]) -> Bool in
        let hasCreditsRow: Bool = rows.last?.kind == .credits
        let creditsCountMatches: Bool = rows.last?.credits == 2
        return hasCreditsRow && creditsCountMatches
    }
    let compactHeightMatches: Bool = codexCompact.cards.first?.height == 168
    let fullHeightMatches: Bool = codexFull.cards.first?.height == 183
    let windowHeightsMatch: Bool = codexCompact.windowHeight == 302 && codexFull.windowHeight == 317
    let codexGeometryMatches: Bool = compactHeightMatches && fullHeightMatches && windowHeightsMatch
    check(modelMetricsMatch && drawnRowsMatch && sessionMatches && creditsMatch && codexGeometryMatches,
          "K346-23 Codex keeps its Advanced rows and credits while Simple compacts by 15pt")
    let claudeCompact = remoteSimplePanelLayout(views: [claude], now: now)
    let claudeFull = remoteSimplePanelLayout(views: [claudeWithWindow], now: now)
    let expectedCompactCards: [CGRect] = [CGRect(x: 16, y: 58, width: 328, height: 183)]
    let expectedFullCards: [CGRect] = [CGRect(x: 16, y: 58, width: 328, height: 198)]
    let claudeCardsMatch: Bool = claudeCompact.cards == expectedCompactCards && claudeFull.cards == expectedFullCards
    let claudeHeightsMatch: Bool = claudeCompact.windowHeight == 317 && claudeFull.windowHeight == 332
    check(claudeCardsMatch && claudeHeightsMatch,
          "K346-24 a single Simple Claude card and panel shrink by 15pt without a session")
    var failedWeek = claude; failedWeek.data.pollFailed = true
    let warningLayout = remoteSimplePanelLayout(views: [failedWeek], now: now)
    check(!limitShowsSessionRow(product: "claude", data: failedWeek.data)
          && simpleCardStatus(failedWeek, now: now).showsSnapshotWarning
          && warningLayout.cards == claudeFull.cards && warningLayout.windowHeight == claudeFull.windowHeight,
          "K346-32 a failed poll keeps room for the Simple snapshot warning")
    let mixed = remoteSimplePanelLayout(views: [claude, codexWithWindow, codex], now: now)
    let expectedMixedCards: [CGRect] = [CGRect(x: 16, y: 58, width: 158, height: 183),
                                       CGRect(x: 186, y: 58, width: 158, height: 198),
                                       CGRect(x: 16, y: 268, width: 328, height: 183)]
    let mixedCardsMatch: Bool = mixed.cards == expectedMixedCards
    let mixedFooterFits: Bool = mixed.windowHeight == 527 && mixed.intervalRect.minY >= 451
    check(mixedCardsMatch && mixedFooterFits,
          "K346-25 mixed Simple row advances by the taller card and preserves the next-row gap")

    let font = CTFontCreateWithName("Menlo" as CFString, 12, nil)
    func trayText(_ view: AccountView) -> String? {
        let menu = remoteMenuPresentation(views: [view], selected: [:], language: "en",
            dark: false, now: now, timeZone: zone, metrics: ["session", "weekly"])
        let frame = RemoteAccountFrame(now: now, sync: sync,
            allViews: [view], visibleViews: [view], displayedViews: [view])
        return withRemoteRenderScene(frame: frame, timeZone: zone, manual: .idle) {
            groupString(view.data, dark: false, font: font, menuLine: menu.lines.first)?.string
        }
    }
    check(trayMetrics() == [.session, .weekly] && trayText(claude) == "47%" && trayText(claudeWithWindow) == "23/47%",
          "K346-26 session/week tray format displays just 47% without a dangling separator")

    var orphanReset = claude; orphanReset.data.sessionReset = old.sessionReset
    let noReset = remotePresentationCard(orphanReset, sync: sync, language: "en", narrow: false, now: now, timeZone: zone)
    let withReset = remotePresentationCard(claudeWithWindow, sync: sync, language: "en", narrow: false, now: now, timeZone: zone)
    check(noReset.sessionResetText == "—" && withReset.sessionResetText != "—"
          && !noReset.tooltip.isEmpty && !noReset.sourceLine.isEmpty,
          "K346-27 a leftover reset timestamp cannot surface for a missing session")

    var auto = AutoPollState()
    auto.observe(old, now: old.asOf?.timeIntervalSince1970 ?? 0)
    let previouslyObservedSession: Bool = auto.readings["session"]?.used == 23
    auto.observe(weekly, now: now.timeIntervalSince1970)
    let localAutoStayedAsleep: Bool = !auto.failed && auto.interval != 900
    let localMetricsMatch: Bool = Set(auto.readings.keys) == ["weekly", "model:Fable"]
    let localWeekMatches: Bool = auto.readings["weekly"]?.used == 47
    let localFableMatches: Bool = auto.readings["model:Fable"]?.used == 55
    let localAutoReadingsMatch: Bool = localMetricsMatch && localWeekMatches && localFableMatches
    check(previouslyObservedSession && localAutoStayedAsleep && localAutoReadingsMatch,
          "K346-28 local Auto replaces its metric set when the session disappears")
}

private func k346ClaudeSessions(_ check: C5Check) {
    let defaults = UserDefaults.standard
    guard defaults is MemorySelfTestDefaults else {
        check(false, "K346 requires isolated selftest defaults"); return
    }
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let changedKeys = ["scopedName", "rst_c5", "use_c5", "rch_c5"]
    var preferences = saved
    for key in changedKeys { preferences.removeValue(forKey: key) }
    preferences["monitor_claude"] = true; preferences["interval"] = 1800
    preferences["trayMetrics"] = "session,weekly"
    for key in ["sound5h", "sound7d", "reachedOn"] { preferences[key] = false }
    defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
    let originalValues = changedKeys.compactMap { key in defaults.object(forKey: key).map { (key, $0) } }
    defer {
        for key in changedKeys { defaults.removeObject(forKey: key) }
        for (key, value) in originalValues { defaults.set(value, forKey: key) }
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
    }

    let now = C5_NOW, fmt = ISO8601DateFormatter()
    let sessionReset = now.addingTimeInterval(7200)
    let weekReset = fmt.string(from: now.addingTimeInterval(86_400))
    let week: [String: Any] = ["kind": "weekly_all", "percent": 47, "resets_at": weekReset]
    let fable: [String: Any] = ["kind": "weekly_scoped", "percent": 55, "resets_at": weekReset,
        "scope": ["model": ["display_name": "Fable"]]]
    func fetch(_ payload: [String: Any], at: Date = C5_NOW, status: Int = 200) -> LimitData {
        let expiry = Int(at.addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        let credentials = #"{"claudeAiOauth":{"accessToken":"k346-fixture","expiresAt":\#(expiry),"subscriptionType":"max"}}"#
        let bytes = try? JSONSerialization.data(withJSONObject: payload)
        let io = ClaudeQuotaIO(keychain: { operation, _ in
            operation == "read" ? (.success, credentials) : (.failure(37), "")
        }, permissionRead: { _ in (.failure(37), "") }, http: { url, method, _, _, _, _ in
            let endpointMatches: Bool = url == "https://api.anthropic.com/api/oauth/usage?cedar_ember=1"
            let methodMatches: Bool = method == "GET"
            guard endpointMatches, methodMatches else { return (0, nil, nil, [:]) }
            return (status, bytes, nil, [:])
        }, now: { at }, credentialWrite: { "never" })
        return fetchClaude(io: io)
    }
    let weekly = fetch(["five_hour": NSNull(), "limits": [week, fable]])
    let omitted = fetch(["limits": [week, fable]])
    let modelOnly = fetch(["limits": [fable]])
    func preservesWeekAndModel(_ data: LimitData) -> Bool {
        let rows = k346Rows(k346View(data))
        let fresh: Bool = data.apiFresh && data.error == nil
        let weekMatches: Bool = data.weekly == 47
        let fablePercentMatches: Bool = data.scoped?.percent == 55
        let fableMatches: Bool = data.scoped?.name == "Fable" && fablePercentMatches
        let expectedRows: [String] = ["scoped", "weekly"]
        let expectedUsage: [Double] = [55, 47]
        let rowIDs = rows.compactMap { (row: AdvRow) -> String? in row.limit?.id }
        let rowUsage = rows.compactMap { (row: AdvRow) -> Double? in row.limit?.pace?.used }
        let advancedMatches: Bool = remoteAdvancedMetrics(k346View(data)) == expectedRows
            && rowIDs == expectedRows && rowUsage == expectedUsage
        return fresh && weekMatches && fableMatches && advancedMatches && k346WithoutSession(data)
    }
    check(preservesWeekAndModel(weekly), "K346-01 null five_hour keeps 47% weekly and 55% Fable without a session")
    check(preservesWeekAndModel(omitted), "K346-02 absent five_hour keeps weekly and Fable without a session")
    let modelIsFresh: Bool = modelOnly.apiFresh && modelOnly.error == nil
    let modelFablePercentMatches: Bool = modelOnly.scoped?.percent == 55
    let modelFableMatches: Bool = modelOnly.scoped?.name == "Fable" && modelFablePercentMatches
    let noReportedWeek: Bool = modelOnly.weekly == nil
    let modelRowsMatch: Bool = remoteAdvancedMetrics(k346View(modelOnly)) == ["scoped", "weekly"]
    check(modelIsFresh && modelFableMatches && noReportedWeek && modelRowsMatch && k346WithoutSession(modelOnly),
          "K346-03 a lone model limit is a reading with no session placeholder")
    let reset = fmt.string(from: sessionReset)
    let resetOnly = fetch(["five_hour": ["resets_at": reset], "limits": [week]])
    check(resetOnly.apiFresh && resetOnly.weekly == 47 && k346WithoutSession(resetOnly),
          "K346-31 a flat reset timestamp alone does not leave a cached session reset")
    let flatZero = fetch(["five_hour": ["utilization": 0, "resets_at": reset], "limits": [week]])
    let listedZero = fetch(["five_hour": NSNull(), "limits": [week, ["kind": "session", "percent": 0, "resets_at": reset]]])
    func showsZero(_ data: LimitData) -> Bool {
        let sessionIsZero: Bool = data.session == 0
        let sessionResetMatches: Bool = data.sessionReset == sessionReset
        let liveSessionMatches: Bool = data.apiFresh && sessionIsZero && sessionResetMatches && !data.sessionReportedWithoutUsage
        let sessionRowVisible: Bool = limitShowsSessionRow(product: "claude", data: data)
            && remoteAdvancedMetrics(k346View(data)) == ["session", "weekly"]
        let firstRow = k346Rows(k346View(data)).first
        let rowIsZero: Bool = firstRow?.limit?.used == 0
        let showsZeroPercent: Bool = pctText(data.session) == "0%"
        return liveSessionMatches && sessionRowVisible && rowIsZero && showsZeroPercent
    }
    check(showsZero(flatZero), "K346-04 flat five_hour utilization zero is a real 0% session")
    check(showsZero(listedZero), "K346-05 structured session percent zero is a real 0% session")
    let reported = fetch(["limits": [week, ["kind": "session", "resets_at": reset]]])
    let reportedRow = k346Rows(k346View(reported)).first
    let reportedWeekMatches: Bool = reported.weekly == 47
    let liveWeekMatches: Bool = reported.apiFresh && reportedWeekMatches
    let reportedSessionMatches: Bool = reported.sessionReportedWithoutUsage
        && reported.session == nil && reported.sessionReset == sessionReset
    let reportedRowsMatch: Bool = remoteAdvancedMetrics(k346View(reported)) == ["session", "weekly"]
    let reportedRowIsEmpty: Bool = reportedRow?.limit?.id == "session" && reportedRow?.limit?.used == nil
    let reportedDashMatches: Bool = pctText(reported.session) == "—"
    check(liveWeekMatches && reportedSessionMatches && reportedRowsMatch && reportedRowIsEmpty && reportedDashMatches,
          "K346-06 structured session without a percent keeps its row and dash")
    let restored = k346CacheRoundTrip(reported)
    let restoredWeekMatches: Bool = restored.weekly == 47
    let restoredSessionMatches: Bool = restored.sessionReportedWithoutUsage
        && restored.session == nil && restored.sessionReset == sessionReset
    let restoredRowsMatch: Bool = remoteAdvancedMetrics(k346View(restored)) == ["session", "weekly"]
    check(restored.fromCache && restoredWeekMatches && restoredSessionMatches && restoredRowsMatch,
          "K346-07 cache serialization and startup restore preserve the reported session flag")

    let old = fetch(["five_hour": ["utilization": 23, "resets_at": reset], "limits": [week, fable]],
        at: now.addingTimeInterval(-600))
    k346CacheChecks(check, old: old, success: weekly, failure: fetch([:], status: 503))
    k346GistChecks(check, old: old, reported: reported, weekly: weekly, defaults: defaults)
    k346PeerSessionGap(check, old: old)
    k346PresentationChecks(check, weekly: weekly, old: old)
    k346TimerWiring(check)
    k346WeeklyPanelHeightCheck(check)
}

// 3.4.7-A: visible session rows and genuine windows in hidden accounts keep Sounds controls.
private func k347GistVisibilityChecks(_ check: C5Check, cache: SyncRemoteCache, weekly: LimitData, label: String) {
    let empty = LimitData(present: false)
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: C5_NOW)
    func frame(_ local: LimitData, ids: [String: String], hidden: Set<String>,
               remote: SyncRemoteCache? = nil) -> RemoteAccountFrame {
        remoteAccountFrame(local: (local, empty), localIds: ids, remote: remote ?? cache, hidden: hidden,
            menu: [:], sync: sync, now: C5_NOW)
    }
    let gistOnly = frame(empty, ids: [:], hidden: [])
    let gistVisible: Bool = gistOnly.visibleViews.count == 1
    let gistRemote: Bool = gistOnly.visibleViews.first?.isLocal == false
    let gistSession: Bool = gistOnly.visibleViews.first?.data.session == 0
    let gistShown: Bool = soundsShowSessionControls(frame: gistOnly)
    let ownIDs: [String: String] = ["claude": "k347-other-local-account"]
    let mixed = frame(weekly, ids: ownIDs, hidden: [])
    let mixedCount: Bool = mixed.visibleViews.count == 2
    let selectedIsLocal: Bool = mixed.displayedViews.first?.isLocal == true
    let selectedHasNoSession: Bool = mixed.displayedViews.first?.data.hasSessionWindow == false
    let mixedShown: Bool = soundsShowSessionControls(frame: mixed)
    let gistHidden = frame(empty, ids: [:], hidden: [label])
    let hiddenGistRetained: Bool = gistHidden.allViews.count == 1
    let hiddenGistInvisible: Bool = gistHidden.visibleViews.isEmpty
    let hiddenGistShown: Bool = soundsShowSessionControls(frame: gistHidden)
    let hiddenGistHeight: Bool = soundsPageHeight(frame: gistHidden) == 540
    let gistMatches: Bool = gistVisible && gistRemote && gistSession && gistShown
    let menuMatches: Bool = mixedCount && selectedIsLocal && selectedHasNoSession && mixedShown
    let hiddenGistMatches: Bool = hiddenGistRetained && hiddenGistInvisible && hiddenGistShown && hiddenGistHeight
    check(gistMatches && menuMatches && hiddenGistMatches,
          "K347-02 gist-only sessions expose controls even when hidden or outside the menu selection")

    let hidden = frame(weekly, ids: ownIDs, hidden: [label])
    let departed = frame(weekly, ids: ownIDs, hidden: [label], remote: SyncRemoteCache())
    let returnedHidden = frame(weekly, ids: ownIDs, hidden: [label])
    let returned = frame(weekly, ids: ownIDs, hidden: [])
    let allRetained: Bool = hidden.allViews.count == 2
    let oneVisible: Bool = hidden.visibleViews.count == 1
    let onlyWeekVisible: Bool = hidden.visibleViews.first?.data.hasSessionWindow == false
    let hiddenRule: Bool = soundsShowSessionControls(frame: hidden)
    let hiddenHeight: Bool = soundsPageHeight(frame: hidden) == 540
    let onlyWeekRemains: Bool = departed.allViews.count == 1
    let departedRule: Bool = !soundsShowSessionControls(frame: departed)
    let departedHeight: Bool = soundsPageHeight(frame: departed) == 504
    let returnedHiddenRule: Bool = soundsShowSessionControls(frame: returnedHidden)
    let returnedHiddenHeight: Bool = soundsPageHeight(frame: returnedHidden) == 540
    let restoredRule: Bool = soundsShowSessionControls(frame: returned)
    let restoredHeight: Bool = soundsPageHeight(frame: returned) == 540
    let visibilityMatches: Bool = allRetained && oneVisible && onlyWeekVisible
    let hiddenMatches: Bool = hiddenRule && hiddenHeight
    let departedMatches: Bool = onlyWeekRemains && departedRule && departedHeight
    let returnedMatches: Bool = returnedHiddenRule && returnedHiddenHeight && restoredRule && restoredHeight
    // The same hidden gist account can be signed out without any snapshot.
    // Claude's placeholder then counts only if that card is visible.
    let stamp = ISO8601DateFormatter().string(from: C5_NOW)
    let signedOutAccount: [String: Any] = ["product": "claude", "label": label, "status": "signed_out"]
    let signedOutFile: [String: Any] = ["schema": 1,
        "machine": ["id": "k347-vps", "name": "vps", "os": "Linux"],
        "updated": stamp, "lastSeenAt": stamp, "accounts": [signedOutAccount]]
    guard let bytes = try? JSONSerialization.data(withJSONObject: signedOutFile) else {
        print("DIAG K347-03 signedOutFixtureJSON=false")
        check(false, "K347-03 signed-out gist fixture unavailable")
        return
    }
    var signedOutCache = mergeV11(["machine-k347-vps.json": String(decoding: bytes, as: UTF8.self)],
        excluding: "k347-mac", now: C5_NOW)
    signedOutCache.labelKey = cache.labelKey
    var weeklyOnly = weekly
    weeklyOnly.scoped = nil
    let signedOutHidden = frame(weeklyOnly, ids: ownIDs, hidden: [label], remote: signedOutCache)
    let signedOutVisible = frame(weeklyOnly, ids: ownIDs, hidden: [], remote: signedOutCache)
    let record = signedOutCache.accounts?.first
    let signedOutStatus: Bool = record?.status == "signed_out"
    let noAsOf: Bool = record?.asOf == nil
    let noWindows: Bool = record?.windows == nil
    let noSnapshot: Bool = noAsOf && noWindows
    let placeholder = signedOutHidden.allViews.first { (view: AccountView) -> Bool in view.label == label }
    let placeholderMatches: Bool = placeholder.map { (view: AccountView) -> Bool in
        let isClaude: Bool = view.product == "claude"
        let isRemote: Bool = !view.isLocal
        let remoteClaude: Bool = isClaude && isRemote
        let noReading: Bool = !quotaHasReadings(view.data)
        let noWindow: Bool = !view.data.hasSessionWindow
        let placeholderRow: Bool = limitShowsSessionRow(product: view.product, data: view.data)
        return remoteClaude && noReading && noWindow && placeholderRow
    } == true
    let allAccountsRetained: Bool = signedOutHidden.allViews.count == 2
    let hiddenPlaceholderAbsent: Bool = !signedOutHidden.visibleViews.contains { (view: AccountView) -> Bool in
        view.label == label
    }
    let visibleWeekOnly: Bool = signedOutHidden.visibleViews.first.map { (view: AccountView) -> Bool in
        let weekPresent: Bool = view.data.weekly != nil
        let sessionAbsent: Bool = !view.data.hasSessionWindow
        let modelAbsent: Bool = view.data.scoped == nil
        return weekPresent && sessionAbsent && modelAbsent
    } == true
    let singleVisible: Bool = signedOutHidden.visibleViews.count == 1
    let onlyWeekCard: Bool = singleVisible && visibleWeekOnly
    let bothVisible: Bool = signedOutVisible.visibleViews.count == 2
    let visiblePlaceholderPresent: Bool = signedOutVisible.visibleViews.contains { (view: AccountView) -> Bool in
        view.label == label
    }
    let visibleMembership: Bool = bothVisible && visiblePlaceholderPresent
    let hiddenPlaceholderRule: Bool = !soundsShowSessionControls(frame: signedOutHidden)
    let hiddenPlaceholderHeight: Bool = soundsPageHeight(frame: signedOutHidden) == 504
    let visiblePlaceholderRule: Bool = soundsShowSessionControls(frame: signedOutVisible)
    let visiblePlaceholderHeight: Bool = soundsPageHeight(frame: signedOutVisible) == 540

    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
    var prefs = saved
    prefs["lang"] = "ru"
    prefs["sound5h"] = true
    prefs["sound7d"] = true
    prefs["reachedOn"] = false
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    let hiddenSummary = soundsSummary(frame: signedOutHidden)
    let visibleSummary = soundsSummary(frame: signedOutVisible)
    let hiddenSummaryMatches: Bool = hiddenSummary == "сброс недели"
    let visibleSummaryMatches: Bool = visibleSummary == "сброс 5 ч и недели"
    let recordMatches: Bool = signedOutStatus && noSnapshot && placeholderMatches
    let membershipMatches: Bool = allAccountsRetained && hiddenPlaceholderAbsent && onlyWeekCard && visibleMembership
    let hiddenPlaceholderMatches: Bool = hiddenPlaceholderRule && hiddenPlaceholderHeight && hiddenSummaryMatches
    let visiblePlaceholderMatches: Bool = visiblePlaceholderRule && visiblePlaceholderHeight && visibleSummaryMatches
    let realWindowMatches: Bool = visibilityMatches && hiddenMatches && departedMatches && returnedMatches
    let placeholderScenarioMatches: Bool = recordMatches && membershipMatches
        && hiddenPlaceholderMatches && visiblePlaceholderMatches
    let matches: Bool = realWindowMatches && placeholderScenarioMatches
    if !matches {
        print("DIAG K347-03 realWindow=\(realWindowMatches) status=\(signedOutStatus) noSnapshot=\(noSnapshot) placeholder=\(placeholderMatches) allRetained=\(allAccountsRetained) hiddenAbsent=\(hiddenPlaceholderAbsent) onlyWeek=\(onlyWeekCard) bothVisible=\(bothVisible) visiblePresent=\(visiblePlaceholderPresent)")
        print("DIAG K347-03 hiddenRuleFalse=\(hiddenPlaceholderRule) hiddenHeight504=\(hiddenPlaceholderHeight) hiddenSummary=\(hiddenSummary) visibleRuleTrue=\(visiblePlaceholderRule) visibleHeight540=\(visiblePlaceholderHeight) visibleSummary=\(visibleSummary)")
    }
    check(matches, "K347-03 hidden real windows keep Sounds full, departure compacts it, and Claude's signed-out placeholder counts only when visible")
}

private func k347SoundModelChecks(_ check: C5Check) {
    let now = C5_NOW
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    func frame(_ views: [AccountView]) -> RemoteAccountFrame {
        RemoteAccountFrame(now: now, sync: sync, allViews: views, visibleViews: views, displayedViews: views)
    }
    let weekly = LimitData(weekly: 47, asOf: now)
    let claude = k346View(weekly)
    let codex = k346View(weekly, product: "codex")
    let noViews = frame([])
    let weeks = frame([claude, codex])
    let emptyRule: Bool = !soundsShowSessionControls(frame: noViews)
    let weekRule: Bool = !soundsShowSessionControls(frame: weeks)
    let emptyHeight: Bool = soundsPageHeight(frame: noViews) == 504
    let weekHeight: Bool = soundsPageHeight(frame: weeks) == 504
    check(emptyRule && weekRule && emptyHeight && weekHeight,
          "K347-01 empty and weekly-only accounts have compact Sounds")

    let pending = LimitData(refreshInFlight: true)
    let pendingClaude = frame([k346View(pending)])
    let pendingCodex = frame([k346View(pending, product: "codex")])
    var reported = weekly
    reported.sessionReportedWithoutUsage = true
    reported.sessionReset = now.addingTimeInterval(7200)
    let reportedClaude = frame([k346View(reported)])
    let reportedCodex = frame([k346View(reported, product: "codex")])
    let claudePlaceholder: Bool = limitShowsSessionRow(product: "claude", data: pending)
    let codexPlaceholder: Bool = limitShowsSessionRow(product: "codex", data: pending)
    let pendingClaudeRule: Bool = soundsShowSessionControls(frame: pendingClaude) == claudePlaceholder
    let pendingCodexRule: Bool = soundsShowSessionControls(frame: pendingCodex) == codexPlaceholder
    let reportedClaudeRule: Bool = soundsShowSessionControls(frame: reportedClaude)
    let reportedCodexRule: Bool = soundsShowSessionControls(frame: reportedCodex)
    let reportedClaudeRow: Bool = limitShowsSessionRow(product: "claude", data: reported)
    let reportedCodexRow: Bool = limitShowsSessionRow(product: "codex", data: reported)
    let placeholdersMatch: Bool = claudePlaceholder && !codexPlaceholder && pendingClaudeRule && pendingCodexRule
    let reportedMatches: Bool = reportedClaudeRule && reportedCodexRule && reportedClaudeRow && reportedCodexRow
    check(placeholdersMatch && reportedMatches,
          "K347-04 loading Claude and reported sessions without percent follow limitShowsSessionRow")

    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let soundKeys = ["sound5h", "sound7d", "reachedOn", "sound5hChoice", "sound7dChoice", "reachedChoice"]
    var unmasked = saved
    for key in soundKeys { unmasked.removeValue(forKey: key) }
    defaults.setVolatileDomain(unmasked, forName: UserDefaults.argumentDomain)
    let original = soundKeys.map { (key: String) -> (String, Any?) in
        (key, defaults.object(forKey: key))
    }
    defer {
        for (key, value) in original { defaults.set(value, forKey: key) }
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
    }
    var withSession = codex
    withSession.data.session = 0
    let session = frame([claude, withSession])
    // Index bits: 1 = 5-hour reset, 2 = weekly reset, 4 = reached.
    let ruFull = ["выключены", "сброс 5 ч", "сброс недели", "сброс 5 ч и недели",
                  "лимит", "сброс 5 ч · лимит", "сброс недели · лимит", "сброс 5 ч и недели · лимит"]
    let enFull = ["off", "5 h reset", "week reset", "5 h & week reset",
                  "limit reached", "5 h reset · limit reached", "week reset · limit reached", "5 h & week reset · limit reached"]
    for language in ["ru", "en"] {
        let full: [String] = language == "ru" ? ruFull : enFull
        for showSession in [false, true] {
            let scene = showSession ? session : weeks
            for mask in 0..<8 {
                var prefs = saved
                prefs["lang"] = language
                prefs["sound5h"] = (mask & 1) != 0
                prefs["sound7d"] = (mask & 2) != 0
                prefs["reachedOn"] = (mask & 4) != 0
                defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
                let expectedIndex: Int = showSession ? mask : (mask & 6)
                let expected: String = full[expectedIndex]
                let actual: String = soundsSummary(frame: scene)
                let matches: Bool = actual == expected
                check(matches, "K347-09 \(language) session=\(showSession) flags=\(mask) summary: \(expected)")
            }
        }
    }
}

private func k347AlarmChecks(_ check: C5Check) {
    let defaults = UserDefaults.standard
    guard defaults is MemorySelfTestDefaults else {
        check(false, "K347-15 isolated alarm defaults required")
        return
    }
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let suffixes = ["c5", "x5", "c7", "x7", "cs_fable"]
    var keys: [String] = []
    for suffix in suffixes {
        keys.append(contentsOf: ["rst_" + suffix, "use_" + suffix, "rch_" + suffix])
    }
    var prefs = saved
    for key in keys { prefs.removeValue(forKey: key) }
    prefs["sound5h"] = false
    prefs["sound7d"] = false
    prefs["reachedOn"] = false
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    let prior = keys.compactMap { (key: String) -> (String, Any)? in
        guard let value = defaults.object(forKey: key) else { return nil }
        return (key, value)
    }
    defer {
        for key in keys { defaults.removeObject(forKey: key) }
        for (key, value) in prior { defaults.set(value, forKey: key) }
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
    }

    let now = C5_NOW
    let oldReset: Double = now.timeIntervalSince1970
    let nextReset = now.addingTimeInterval(7200)
    let nextWeek = now.addingTimeInterval(604800)
    let delegate = AppDelegate()
    delegate.soundBaseline = true
    for suffix in suffixes {
        defaults.set(oldReset, forKey: "rst_" + suffix)
        defaults.set(100.5, forKey: "use_" + suffix)
        defaults.set(false, forKey: "rch_" + suffix)
    }
    for suffix in ["c5", "c7", "x7", "cs_fable"] {
        defaults.set(true, forKey: "rch_" + suffix)
    }
    func matches(_ suffix: String, reset: Double, used: Double, reached: Bool) -> Bool {
        let resetMatches: Bool = defaults.double(forKey: "rst_" + suffix) == reset
        let useMatches: Bool = defaults.double(forKey: "use_" + suffix) == used
        let reachedMatches: Bool = defaults.bool(forKey: "rch_" + suffix) == reached
        return resetMatches && useMatches && reachedMatches
    }

    // A stale date alone is not a session. A selected weekly-only reading
    // also suppresses an obsolete local session.
    var claude = LimitData(weekly: 0, sessionReset: nextReset, weeklyReset: nextWeek, asOf: now)
    claude.scoped = ScopedLimit(name: "Fable", percent: 0, reset: nextWeek, severity: nil)
    let codex = LimitData(weekly: 0, sessionReset: nextReset, weeklyReset: nextWeek, asOf: now)
    let views = [k346View(claude), k346View(codex, product: "codex")]
    delegate.checkAlarms(claude, codex, views: views)
    let claudeAbsent: Bool = matches("c5", reset: oldReset, used: 100.5, reached: true)
    let codexAbsent: Bool = matches("x5", reset: oldReset, used: 100.5, reached: false)
    let weekResetClaude: Bool = matches("c7", reset: nextWeek.timeIntervalSince1970, used: 0, reached: false)
    let weekResetCodex: Bool = matches("x7", reset: nextWeek.timeIntervalSince1970, used: 0, reached: false)
    let modelReset: Bool = matches("cs_fable", reset: nextWeek.timeIntervalSince1970, used: 0, reached: false)

    defaults.set(false, forKey: "rch_c5")
    claude.session = 100
    claude.weekly = 100
    claude.scoped?.percent = 100
    var localCodex = codex
    localCodex.session = 100
    localCodex.weekly = 100
    delegate.checkAlarms(claude, localCodex, views: views)
    let claudeSuppressed: Bool = matches("c5", reset: oldReset, used: 100.5, reached: false)
    let codexSuppressed: Bool = matches("x5", reset: oldReset, used: 100.5, reached: false)
    check(claudeAbsent && codexAbsent && claudeSuppressed && codexSuppressed,
          "K347-15 absent selected sessions preserve both products' rst/use/rch baselines")

    let weekReachedClaude: Bool = matches("c7", reset: nextWeek.timeIntervalSince1970, used: 100, reached: true)
    let weekReachedCodex: Bool = matches("x7", reset: nextWeek.timeIntervalSince1970, used: 100, reached: true)
    let modelReached: Bool = matches("cs_fable", reset: nextWeek.timeIntervalSince1970, used: 100, reached: true)
    let resetsMatch: Bool = weekResetClaude && weekResetCodex && modelReset
    let reachesMatch: Bool = weekReachedClaude && weekReachedCodex && modelReached
    check(resetsMatch && reachesMatch, "K347-16 weekly and Fable rollovers and threshold crossings retain their alarm baselines")

    // Positive control for both session alarm inputs, with playback still disabled.
    let restoredViews = [k346View(claude), k346View(localCodex, product: "codex")]
    delegate.checkAlarms(claude, localCodex, views: restoredViews)
    let claudeRestored: Bool = matches("c5", reset: nextReset.timeIntervalSince1970, used: 100, reached: true)
    let codexRestored: Bool = matches("x5", reset: nextReset.timeIntervalSince1970, used: 100, reached: true)
    check(claudeRestored && codexRestored, "K347-18 session alarm baselines advance again when the windows return")
}

// 3.4.7-В: exercise the actual row formatter and its pure note layout.
// MoneySummary fixes the inputs without using preferences, real usage or AppKit.
private func k347MoneyNoteChecks(_ check: C5Check) {
    let locale = Locale(identifier: "en_US_POSIX")
    let measure: (String) -> Double = { (text: String) -> Double in Double(text.count) * 3 }
    for language in ["ru", "en"] {
        let russian: Bool = language == "ru"
        let prefix: String = russian ? "в активный день по API: " : "on an active day at API price: "
        func row(_ product: String, _ title: String, _ amount: Double) -> RemoteMoneyRow {
            let subscription = HistorySubscription(product: product, title: title, usageDays: [:], accounts: [])
            let hasSpend: Bool = amount > 0
            let summary = MoneySummary(days: 35, activeDays: hasSpend ? 1 : 0,
                usdApi: amount, perCalendarDay: amount / 35, perActiveDay: amount,
                subMonthly: 200, subEstimated: false)
            return remoteMoneyRow(subscription, summary: summary, language: language)
        }
        func notes(_ rows: [RemoteMoneyRow], width: Double = 1000) -> [String] {
            remoteMoneyNoteLines(rows, language: language, width: width, measure: measure)
        }

        let claude = row("claude", "Claude Max", 350.4)
        let codex = row("codex", "Codex Pro", 190.4)
        let third = row("claude", "Claude Pro", 60)
        let zero = row("codex", "Codex Free", 0)
        let two = [claude, codex]
        let three = [claude, codex, third]

        let empty: Bool = notes([]).isEmpty
        let zeroNotes: Bool = notes([zero]).isEmpty
        let noAmount: Bool = zero.activeAmount == nil
        let noNumber: Bool = zero.activeUSD == nil
        check(empty && zeroNotes && noAmount && noNumber,
              "K347-19 \(language): empty and zero-spend subscriptions have no active-day note")

        let singleFull = prefix + "Claude Max ≈ $350"
        let singleShort = prefix + "Claude ≈ $350"
        let singleWrap = [String(prefix.dropLast()), "Claude ≈ $350"]
        let oneFull: Bool = notes([claude], width: measure(singleFull)) == [singleFull]
        let oneShort: Bool = notes([claude], width: measure(singleShort)) == [singleShort]
        let oneWrap: Bool = notes([claude], width: measure(singleShort) - 0.25) == singleWrap
        check(oneFull && oneShort && oneWrap,
              "K347-20 \(language): one subscription keeps its full, short and wrapped notes without sum signs")

        let twoFull = prefix + "Claude Max ≈ $350 + Codex Pro ≈ $190 = $540"
        let reversedFull = prefix + "Codex Pro ≈ $190 + Claude Max ≈ $350 = $540"
        let twoExact: Bool = notes(two) == [twoFull]
        let reversedExact: Bool = notes([codex, claude]) == [reversedFull]
        check(twoExact && reversedExact,
              "K347-21 \(language): two terms keep input order, two approximations, one plus and one exact result")

        let threeFull = prefix + "Claude Max ≈ $350 + Codex Pro ≈ $190 + Claude Pro ≈ $60 = $600"
        let threeExact: Bool = notes(three) == [threeFull]
        check(threeExact, "K347-22 \(language): three ordered terms, including a repeated product, keep all summands and the result")

        let claudeRounded: Bool = claude.activeAmount == "$350"
        let codexRounded: Bool = codex.activeAmount == "$190"
        let claudeDigits: Bool = claude.activeUSD == Decimal(350)
        let codexDigits: Bool = codex.activeUSD == Decimal(190)
        let wholeText: Bool = claudeRounded && codexRounded
        let wholeNumbers: Bool = claudeDigits && codexDigits
        check(wholeText && wholeNumbers && twoExact,
              "K347-23 \(language): 350.4 and 190.4 sum the stored displayed integers to 540")

        let smallClaude = row("claude", "Claude Max", 1.236)
        let smallCodex = row("codex", "Codex Pro", 2.346)
        let smallClaudeText: String = russian ? "$1,24" : "$1.24"
        let smallCodexText: String = russian ? "$2,35" : "$2.35"
        let smallSum: String = russian ? "$3,59" : "$3.59"
        let smallExpected = "\(prefix)Claude Max ≈ \(smallClaudeText) + Codex Pro ≈ \(smallCodexText) = \(smallSum)"
        let smallClaudeAmount: Bool = smallClaude.activeAmount == smallClaudeText
        let smallCodexAmount: Bool = smallCodex.activeAmount == smallCodexText
        let smallClaudeDigits: Bool = smallClaude.activeUSD == Decimal(string: "1.24", locale: locale)
        let smallCodexDigits: Bool = smallCodex.activeUSD == Decimal(string: "2.35", locale: locale)
        let smallNote: Bool = notes([smallClaude, smallCodex]) == [smallExpected]
        let smallText: Bool = smallClaudeAmount && smallCodexAmount
        let smallNumbers: Bool = smallClaudeDigits && smallCodexDigits
        check(smallText && smallNumbers && smallNote,
              "K347-24 \(language): decimal inputs round individually to cents and sum to 3.59")

        // The formatting threshold applies to the input before rounding, so
        // 9.999 retains two decimal places even though it displays as 10.00.
        let boundaries: [(usd: Double, digits: String)] = [(9.994, "9.99"), (9.999, "10.00"), (10, "10"), (10.6, "11")]
        var boundariesMatch: Bool = true
        for boundary in boundaries {
            let localized: String = russian ? boundary.digits.replacingOccurrences(of: ".", with: ",") : boundary.digits
            let expected = "$" + localized
            let formatted = remoteMoneyDailyParts(boundary.usd, language: language)
            let formattedRow = row("claude", "Claude Max", boundary.usd)
            let textMatches: Bool = formatted.text == expected
            let digitsMatch: Bool = formatted.number == boundary.digits
            let dailyMatches: Bool = remoteMoneyDaily(boundary.usd, language: language) == expected
            let rowText: Bool = formattedRow.activeAmount == expected
            let rowDigits: Bool = formattedRow.activeUSD == Decimal(string: boundary.digits, locale: locale)
            let formattingMatches: Bool = textMatches && digitsMatch && dailyMatches
            let rowMatches: Bool = rowText && rowDigits
            let matches: Bool = formattingMatches && rowMatches
            if !matches {
                print("DIAG K347-25 \(language) usd=\(boundary.usd) expected=\(expected) text=\(formatted.text) digits=\(formatted.number) rowMatches=\(rowMatches)")
            }
            boundariesMatch = boundariesMatch && matches
        }
        check(boundariesMatch, "K347-25 \(language): the shared daily formatter and rounded row digits respect the 10 USD threshold")

        // The exact displayed sum retains cents at any magnitude, and
        // keeps two places below $10 even for an integral result.
        let sums: [(first: Double, second: Double, body: String)] = [
            (4.246, 5.744, "Claude Max ≈ $4.25 + Codex Pro ≈ $5.74 = $9.99"),
            (4.246, 5.746, "Claude Max ≈ $4.25 + Codex Pro ≈ $5.75 = $10"),
            (9.994, 0.02, "Claude Max ≈ $9.99 + Codex Pro ≈ $0.02 = $10.01"),
            (9.994, 1.6, "Claude Max ≈ $9.99 + Codex Pro ≈ $1.60 = $11.59"),
            (350.4, 1.6, "Claude Max ≈ $350 + Codex Pro ≈ $1.60 = $351.60"),
            (1.236, 2.346, "Claude Max ≈ $1.24 + Codex Pro ≈ $2.35 = $3.59"),
            (2.5, 2.5, "Claude Max ≈ $2.50 + Codex Pro ≈ $2.50 = $5.00"),
            (350.4, 190.4, "Claude Max ≈ $350 + Codex Pro ≈ $190 = $540")
        ]
        var sumsMatch: Bool = true
        for sum in sums {
            let a = row("claude", "Claude Max", sum.first)
            let b = row("codex", "Codex Pro", sum.second)
            let body: String = russian ? sum.body.replacingOccurrences(of: ".", with: ",") : sum.body
            let expected = prefix + body
            let actual = notes([a, b])
            let matches: Bool = actual == [expected]
            if !matches { print("DIAG K347-26 \(language) expected=\(expected) actual=\(actual)") }
            sumsMatch = sumsMatch && matches
        }
        check(sumsMatch, "K347-26 \(language): exact totals keep nonzero cents and two places below 10 USD")

        // Deliberately incomplete legacy/manual rows must not enter the equation.
        let noNumeric = RemoteMoneyRow(product: "codex", title: "Missing numeric amount", monthly: "",
            apiDaily: "", value: "", editable: false, activeAmount: "$999", activeUSD: nil)
        let noText = RemoteMoneyRow(product: "claude", title: "Missing text amount", monthly: "",
            apiDaily: "", value: "", editable: false, activeAmount: nil, activeUSD: Decimal(999))
        let neitherValid: Bool = notes([zero, noNumeric, noText]).isEmpty
        let onlyOneValid: Bool = notes([zero, claude, noNumeric, noText]) == [singleFull]
        let mixedValid: Bool = notes([zero, claude, noNumeric, codex, noText]) == [twoFull]
        check(neitherValid && onlyOneValid && mixedValid,
              "K347-27 \(language): zero spend and incomplete rows are excluded from both terms and sum")

        let twoShort = prefix + "Claude ≈ $350 + Codex ≈ $190 = $540"
        let threeShort = prefix + "Claude ≈ $350 + Codex ≈ $190 + Claude ≈ $60 = $600"
        let twoWithoutTotal = prefix + "Claude ≈ $350 + Codex ≈ $190"
        let threeWithoutTotal = prefix + "Claude ≈ $350 + Codex ≈ $190 + Claude ≈ $60"
        let cases: [(rows: [RemoteMoneyRow], full: String, short: String, wrapped: [String])] = [
            (two, twoFull, twoShort, [twoWithoutTotal, "= $540"]),
            (three, threeFull, threeShort, [threeWithoutTotal, "= $600"])
        ]
        var limitsMatch: Bool = true
        for scene in cases {
            let fullWidth: Double = measure(scene.full)
            let shortWidth: Double = measure(scene.short)
            let equalFull: Bool = notes(scene.rows, width: fullWidth) == [scene.full]
            let justUnderFull: Bool = notes(scene.rows, width: fullWidth - 0.25) == [scene.short]
            let equalShort: Bool = notes(scene.rows, width: shortWidth) == [scene.short]
            let justUnderShort: Bool = notes(scene.rows, width: shortWidth - 0.25) == scene.wrapped
            let fullBoundary: Bool = equalFull && justUnderFull
            let shortBoundary: Bool = equalShort && justUnderShort
            let boundariesMatch: Bool = fullBoundary && shortBoundary
            if !boundariesMatch {
                print("DIAG K347-28 \(language) rows=\(scene.rows.count) equalFull=\(equalFull) underFull=\(justUnderFull) equalShort=\(equalShort) underShort=\(justUnderShort)")
            }
            limitsMatch = limitsMatch && boundariesMatch
        }
        check(limitsMatch, "K347-28 \(language): exact-width full and compact lines fit; removing 0.25pt forces the next step including the result")

        let firstLine = prefix + "Claude ≈ $350"
        let width: Double = measure(firstLine)
        let twoWrapped = notes(two, width: width)
        let threeWrapped = notes(three, width: width)
        let twoExpected = [firstLine, "+ Codex ≈ $190 = $540"]
        let threeExpected = [firstLine, "+ Codex ≈ $190 + Claude ≈ $60 = $600"]
        let totalWrapped = notes(three, width: measure(threeWithoutTotal))
        let totalExpected = [threeWithoutTotal, "= $600"]
        let twoLines: Bool = twoWrapped == twoExpected
        let threeLines: Bool = threeWrapped == threeExpected
        let totalLines: Bool = totalWrapped == totalExpected
        let twoJoined: Bool = twoWrapped.joined(separator: " ") == twoShort
        let threeJoined: Bool = threeWrapped.joined(separator: " ") == threeShort
        let totalJoined: Bool = totalWrapped.joined(separator: " ") == threeShort

        // Long amounts require three real note lines, with the total on its own line.
        let largeRows = [row("claude", "Claude Max", 3_500_000_000),
                         row("codex", "Codex Pro", 1_900_000_000),
                         row("claude", "Claude Pro", 6_000_000_000)]
        let largeFirst = prefix + "Claude ≈ $3500000000"
        let largeSecond = "+ Codex ≈ $1900000000 + Claude ≈ $6000000000"
        let largeExpected = [largeFirst, largeSecond, "= $11400000000"]
        let largeShort = prefix + "Claude ≈ $3500000000 + Codex ≈ $1900000000 + Claude ≈ $6000000000 = $11400000000"
        let largeWrapped = notes(largeRows, width: measure(largeFirst))
        let largeLines: Bool = largeWrapped == largeExpected
        let largeJoined: Bool = largeWrapped.joined(separator: " ") == largeShort
        let allLines: Bool = twoLines && threeLines && totalLines && largeLines
        let allJoined: Bool = twoJoined && threeJoined && totalJoined && largeJoined
        if !allLines || !allJoined {
            print("DIAG K347-29 \(language) two=\(twoWrapped) three=\(threeWrapped) total=\(totalWrapped) large=\(largeWrapped)")
        }
        check(allLines && allJoined,
              "K347-29 \(language): wrapped terms and result keep leading signs and reconstruct the complete compact equation")

        let noHeight: Bool = remoteMoneyNotesHeight([]) == 0
        let oneHeight: Bool = remoteMoneyNotesHeight(notes([claude])) == 12
        let twoHeight: Bool = remoteMoneyNotesHeight(twoWrapped) == 24
        let threeHeight: Bool = remoteMoneyNotesHeight(largeWrapped) == 36
        check(noHeight && oneHeight && twoHeight && threeHeight,
              "K347-30 \(language): active-day note geometry adds exactly 12pt per line")
    }
}

// 3.4.7-Б: all quota inputs, including the current time, are synthetic.
private func k347ResetCreditCountChecks(_ check: C5Check) {
    let now = ISO8601DateFormatter().date(from: "2026-12-25T08:00:00Z")!
    func count(_ grants: [Any]) -> Int? {
        let block: [String: Any] = ["eligible": true, "grants": grants]
        return claudeResetCredits(["cedar_ember": block], now: now)
    }
    func payload(eligible: Any, grants: Any) -> [String: Any] {
        let block: [String: Any] = ["eligible": eligible, "grants": grants]
        return ["cedar_ember": block]
    }
    let missingOrInvalid: [[String: Any]] = [
        [:], ["cedar_ember": NSNull()], ["cedar_ember": "invalid"], ["cedar_ember": [Any]()],
        ["cedar_ember": ["grants": [Any]()]],
        payload(eligible: false, grants: [Any]()),
        payload(eligible: NSNumber(value: 1), grants: [Any]()),
        payload(eligible: "true", grants: [Any]()),
        payload(eligible: NSNull(), grants: [Any]()),
        ["cedar_ember": ["eligible": true]],
        payload(eligible: true, grants: NSNull()),
        payload(eligible: true, grants: [String: Any]()),
        payload(eligible: true, grants: "invalid")
    ]
    let unknown: Bool = missingOrInvalid.allSatisfy { (payload: [String: Any]) -> Bool in
        claudeResetCredits(payload, now: now) == nil
    }
    check(unknown, "K347-31 unknown or ineligible cedar_ember is nil and requires JSON true plus a grants array")

    let empty: Bool = count([]) == 0
    let live: Bool = count([["resets_left": 1], ["resets_left": 1]]) == 2
    let summed: Bool = count([["resets_left": 2], ["resets_left": 3]]) == 5
    check(empty && live && summed, "K347-32 eligible empty is zero and positive grants sum their remaining resets")

    let good: [String: Any] = ["resets_left": 2]
    let invalidValues: [Any] = [true, false, 1.5, "3", 0, -4, NSNull()]
    let invalidSkipped: Bool = invalidValues.allSatisfy { (value: Any) -> Bool in
        let invalid: [String: Any] = ["resets_left": value]
        return count([good, invalid]) == 2
    }
    let paused: [String: Any] = ["resets_left": 8, "paused": true]
    let unpaused: [String: Any] = ["resets_left": 3, "paused": false]
    let numericPaused: [String: Any] = ["resets_left": 1, "paused": NSNumber(value: 1)]
    let mixed: [Any] = [good, NSNull(), 7, [Any](), "invalid", [String: Any](),
        paused, unpaused, numericPaused]
    let mixedMatches: Bool = count(mixed) == 6
    check(invalidSkipped && mixedMatches, "K347-33 invalid/non-object/paused grants are skipped individually, not counted")

    let timed: [[String: Any]] = [
        ["resets_left": 2, "starts_at": "2026-12-25T08:00:00Z", "ends_at": "2026-12-25T08:00:00Z"],
        ["resets_left": 10, "starts_at": "2026-12-25T08:00:01Z"],
        ["resets_left": 20, "ends_at": "2026-12-25T07:59:59Z"],
        ["resets_left": 3],
        ["resets_left": 4, "starts_at": "invalid", "ends_at": "not-a-date"],
        ["resets_left": 5, "starts_at": NSNull(), "ends_at": 7]
    ]
    let inclusive: Bool = count([timed[0]]) == 2
    let future: Bool = count([timed[1]]) == 0
    let past: Bool = count([timed[2]]) == 0
    let unrestricted: Bool = count(Array(timed.dropFirst(3))) == 12
    let allTimed: Bool = count(timed) == 14
    let boundaries: Bool = inclusive && future && past
    check(boundaries && unrestricted && allTimed,
          "K347-34 start/end boundaries include equality, future/expired grants are excluded and missing/bad dates are unrestricted")

    // The offset (and optional fraction) must parse even for grants on the
    // wrong side of now. Dates are a minute apart so both second and
    // microsecond precision have the same expected eligibility.
    let micro: [[String: Any]] = [
        ["resets_left": 2, "starts_at": "2026-12-25T07:59:00.123456+00:00",
            "ends_at": "2026-12-25T11:01:00.123456+03:00"],
        ["resets_left": 10, "starts_at": "2026-12-25T11:01:00.123456+03:00"],
        ["resets_left": 20, "ends_at": "2026-12-25T07:59:00.123456+00:00"],
        ["resets_left": 3, "starts_at": "2026-12-25T10:59:00+03:00",
            "ends_at": "2026-12-25T08:01:00+00:00"],
        ["resets_left": 30, "starts_at": "2026-12-25T11:01:00+03:00"],
        ["resets_left": 40, "ends_at": "2026-12-25T10:59:00+03:00"]
    ]
    let micros: Bool = count(Array(micro.prefix(3))) == 2
    let plainOffset: Bool = count(Array(micro.suffix(3))) == 3
    let total: Bool = count(micro) == 5
    check(micros && plainOffset && total, "K347-35 ISO dates with and without fractional seconds and with offsets constrain grants")

    let unavailable: [[String: Any]] = [
        ["resets_left": 1, "usable_now": false, "use_requires_limit": true, "unavailable_reason": "fixture",
            "cooldown_until": "2026-12-26T08:00:00Z", "at_limit": false],
        ["resets_left": 1, "usable_now": true, "at_limit": true]
    ]
    let banked: Bool = count(unavailable) == 2
    check(banked, "K347-36 immediate usability, cooldown and limit flags do not affect banked resets")

    let below: Bool = count([["resets_left": 999]]) == 999
    let boundary: Bool = count([["resets_left": 1000]]) == 1000
    let overflow: Bool = count([["resets_left": 999], ["resets_left": 3]]) == 1000
    let enormous: Bool = count([["resets_left": NSNumber(value: UInt64.max)]]) == 1000
    check(below && boundary && overflow && enormous, "K347-37 reset count caps at 1000 before conversion or addition")
}

private func k347ResetCreditFetchChecks(_ check: C5Check) -> LimitData {
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    var prefs = saved
    prefs["monitor_claude"] = true
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }

    let fmt = ISO8601DateFormatter()
    let now = fmt.date(from: "2026-12-25T08:00:00Z")!
    let before = now.addingTimeInterval(-60)
    let after = now.addingTimeInterval(60)
    let endpoint = "https://api.anthropic.com/api/oauth/usage?cedar_ember=1"
    let expectedUA = "claude-cli/2.1.357 (external, cli)"
    struct Request {
        let url: String
        let method: String
        let agent: String?
        let hasBody: Bool
    }
    struct FetchResult {
        let data: LimitData
        let calls: [Request]
        let clockReads: Int
    }

    func fetch(_ eligible: Bool, windows: Bool) -> FetchResult {
        let grant: [String: Any] = ["resets_left": 2, "starts_at": fmt.string(from: now),
            "ends_at": fmt.string(from: now)]
        let block: [String: Any] = ["eligible": eligible, "grants": [grant]]
        var payload: [String: Any] = ["cedar_ember": block]
        if windows {
            payload["five_hour"] = ["utilization": 17]
            payload["seven_day"] = ["utilization": 99]
        }
        let bytes = try? JSONSerialization.data(withJSONObject: payload)
        let expiry = Int(now.addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        let credentials = #"{"claudeAiOauth":{"accessToken":"k347-fixture","expiresAt":\#(expiry),"subscriptionType":"max"}}"#
        var requests: [Request] = []
        var ticks: Int = 0
        let io = ClaudeQuotaIO(keychain: { (operation: String, _: String?) -> (status: SyncKeychainStatus, out: String) in
            operation == "read" ? (.success, credentials) : (.failure(37), "")
        }, permissionRead: { (_: QuotaKeychainReadPermit) -> (status: SyncKeychainStatus, out: String) in
            (.failure(37), "")
        }, http: { (url: String, method: String, headers: [String: String], body: Data?, _: Double, _: Bool) -> SyncHTTPResult in
            requests.append(Request(url: url, method: method, agent: headers["User-Agent"], hasBody: body != nil))
            let urlOK: Bool = url == endpoint
            let methodOK: Bool = method == "GET"
            guard urlOK, methodOK else { return (0, nil, nil, [:]) }
            return (200, bytes, nil, [:])
        }, now: { () -> Date in
            ticks += 1
            if ticks == 1 { return before }
            if ticks == 2 { return now }
            return after
        }, credentialWrite: { () -> String in "never" })
        let data = fetchClaude(io: io)
        return FetchResult(data: data, calls: requests, clockReads: ticks)
    }
    let eligible = fetch(true, windows: true)
    let ineligible = fetch(false, windows: true)
    let noWindows = fetch(true, windows: false)
    func oneUsageRequest(_ result: FetchResult) -> Bool {
        guard result.calls.count == 1, let call = result.calls.first else { return false }
        let urlMatches: Bool = call.url == endpoint
        let methodMatches: Bool = call.method == "GET"
        let headerMatches: Bool = call.agent == UA
        let noReset: Bool = !call.url.contains("reset_rate_limits")
        let noBody: Bool = !call.hasBody
        return urlMatches && methodMatches && headerMatches && noReset && noBody
    }
    let uaMatches: Bool = UA == expectedUA
    let allRequests: Bool = [eligible, ineligible, noWindows].allSatisfy { (result: FetchResult) -> Bool in
        oneUsageRequest(result)
    }
    check(uaMatches && allRequests, "K347-38 Claude uses just one GET with cedar_ember=1 and exact external CLI UA")

    func correctWindows(_ data: LimitData) -> Bool {
        let session: Bool = data.session == 17
        let week: Bool = data.weekly == 99
        let fresh: Bool = data.apiFresh && data.error == nil
        return session && week && fresh
    }
    let goodWindows: Bool = correctWindows(eligible.data)
    let goodCredits: Bool = eligible.data.resetCredits == 2
    let otherWindows: Bool = correctWindows(ineligible.data)
    let unknownCredits: Bool = ineligible.data.resetCredits == nil
    check(goodWindows && goodCredits && otherWindows && unknownCredits,
          "K347-39 fetch preserves quota windows and distinguishes known and ineligible resets")

    let rejected: Bool = noWindows.data.error == "invalid usage response"
    let notFresh: Bool = !noWindows.data.apiFresh && noWindows.data.asOf == nil
    let cleanedCredits: Bool = noWindows.data.resetCredits == nil
    check(rejected && notFresh && cleanedCredits, "K347-40 cedar_ember without any quota window is an invalid response and carries no credits")

    let asOfMatches: Bool = eligible.data.asOf == now
    let countedAtAsOf: Bool = eligible.data.resetCredits == 2
    let clockMatches: Bool = eligible.clockReads == 2
    check(asOfMatches && countedAtAsOf && clockMatches,
          "K347-41 fetch uses one post-response clock reading for the inclusive grant boundary and asOf")
    return eligible.data
}

private func k347ResetCreditCacheCheck(_ check: C5Check, data: LimitData) {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent("ccl-k347-credits-" + UUID().uuidString)
    do {
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    } catch {
        check(false, "K347-42 isolated quota cache directory unavailable")
        return
    }
    defer { try? fm.removeItem(at: directory) }
    let file = directory.appendingPathComponent("cache.json")
    let values: [Int?] = [2, 0, nil]
    var passes: Bool = true
    for value in values {
        var claude = data
        claude.resetCredits = value
        var absent = LimitData(present: false)
        applyCache(&claude, &absent, path: file.path)
        guard let cache = loadQuotaCache(path: file.path),
              let entry = cache["claude"] as? [String: Any] else {
            passes = false
            continue
        }
        let saved: Bool = (entry["resetCredits"] as? Int) == value
        let fieldPresent: Bool = (entry["resetCredits"] != nil) == (value != nil)
        let restored = ReaderLocalSnapshot().restore(cache: cache).0
        let restoredCredits: Bool = restored.resetCredits == value
        let restoredQuota: Bool = restored.weekly == 99 && restored.asOf == data.asOf
        let cached: Bool = restored.fromCache
        let serialization: Bool = saved && fieldPresent
        let restoration: Bool = restoredCredits && restoredQuota && cached
        passes = passes && serialization && restoration
    }
    check(passes, "K347-42 Claude disk cache and startup restore retain positive and zero credits and omit unknown credits")
}

private func k347ResetCreditGistCheck(_ check: C5Check) {
    let now = C5_NOW
    let stamp = ISO8601DateFormatter().string(from: now)
    let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(86_400))
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    let empty = LimitData(present: false)
    let values: [Int?] = [2, 0, nil]
    var passes: Bool = true
    for value in values {
        var account: [String: Any] = ["product": "claude", "label": "abcdef0123456789",
            "status": "ok", "asOf": stamp, "plan": "max",
            "windows": ["weekly": ["pct": 99, "resetAt": reset]],
            "schedule": ["mode": "auto", "interval": 900]]
        if let value = value { account["resetCredits"] = value }
        let file: [String: Any] = ["schema": 1,
            "machine": ["id": "k347-vps", "name": "vps", "os": "Linux"],
            "updated": stamp, "lastSeenAt": stamp, "accounts": [account]]
        guard let bytes = try? JSONSerialization.data(withJSONObject: file) else {
            passes = false
            continue
        }
        let cache = mergeV11(["machine-k347-vps.json": String(decoding: bytes, as: UTF8.self)],
            excluding: "k347-mac", now: now)
        let frame = remoteAccountFrame(local: (empty, empty), localIds: [:], remote: cache, hidden: [],
            menu: [:], sync: sync, now: now)
        let merged: Bool = cache.accounts?.first?.resetCredits == value
        let oneCard: Bool = frame.visibleViews.count == 1
        guard let view = frame.visibleViews.first else {
            passes = false
            continue
        }
        let presented = remotePresentationView(view, sync: sync, now: now)
        let sourceMatches: Bool = presented.data.source?.machineId == "k347-vps"
        let remoteClaude: Bool = presented.product == "claude" && !presented.isLocal
        let quotaMatches: Bool = presented.data.weekly == 99
        let creditsMatch: Bool = presented.data.resetCredits == value
        let identityMatches: Bool = oneCard && sourceMatches && remoteClaude
        let valuesMatch: Bool = merged && quotaMatches && creditsMatch
        passes = passes && identityMatches && valuesMatch
    }
    check(passes, "K347-43 Claude Linux-style gist credits including zero reach the visible remote card; absent stays nil")
}

private func k346PublishedMachineDisappears(file: String, machineID: String, now: Date) -> Bool {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent("ccl-k346-reader-" + UUID().uuidString)
    do { try fm.createDirectory(at: directory, withIntermediateDirectories: false) }
    catch { return false }
    defer { try? fm.removeItem(at: directory) }
    var readAt: Date = now.addingTimeInterval(-2)
    let defaults = MemorySelfTestDefaults()
    let gistID = "k346-reader-fixture"
    defaults.set("fixture", forKey: "syncLogin")
    defaults.set(gistID, forKey: "syncGistId")
    defaults.set(readAt, forKey: "syncDiscoveredAt")
    let files: [String: Any] = ["machine-\(machineID).json": ["content": file]]
    let gist: [String: Any] = ["id": gistID, "public": false, "files": files]
    guard let bytes = try? JSONSerialization.data(withJSONObject: gist) else { return false }
    let http = SelfTestHTTP { (call: SelfTestHTTP.Call) -> SyncHTTPResult in
        let expectedURL = "https://api.github.com/gists/" + gistID
        guard call.method == "GET", call.url == expectedURL else { return (599, nil, nil, [:]) }
        return (200, bytes, nil, [:])
    }
    let keychain = SelfTestKeychainStore("fixture-token")
    let sync = GitHubSync(transport: http.transport, keychain: ScriptedSyncKeychain(store: keychain),
        defaults: defaults, remotePath: directory.appendingPathComponent("cache.json").path,
        machineId: "k346-reader", clock: { () -> Date in readAt })
    let first = sync.syncSynchronously(mode: .readOnly)
    let initialUI = sync.ui
    let initialNames = initialUI.machines.filter { (machine: SyncMachine) -> Bool in !machine.isSelf }
    let initiallyListed: Bool = initialNames.count == 1 && initialNames.first?.name == machineID
    let initialHeight: CGFloat = k346PublishedMachineSettingsHeight(initialUI, now: readAt)
    readAt = now
    let second = sync.syncSynchronously(mode: .readOnly)
    let finalUI = sync.ui
    let missingFromUI: Bool = finalUI.machines.count == 1 && finalUI.machines.first?.isSelf == true
    let finalHeight: CGFloat = k346PublishedMachineSettingsHeight(finalUI, now: readAt)
    let heightShrank: Bool = initialHeight - finalHeight == 30
    let readBoth: Bool = first.readable && second.readable && http.calls.count == 2
    let finalCacheEmpty: Bool = sync.remoteSnapshot().machines.isEmpty
    return readBoth && initiallyListed && missingFromUI && heightShrank && finalCacheEmpty
}

private func k346MachineAgeChecks(_ check: C5Check) {
    let now: Date = C5_NOW
    let day: String = dayKey(now)
    let ownID = "k346-own"
    let edgeID = "k346-edge", agedID = "k346-aged", undatedID = "k346-undated"
    let sharedLabel = "3460000000000041", undatedLabel = "3460000000000042"
    let agedLabel = "3460000000000043", ownLabel = "3460000000000044"
    let sonnet = "claude-sonnet-4-6", codexModel = "gpt-6.2-sol"
    let fmt = ISO8601DateFormatter()
    let boundary = now.addingTimeInterval(-14 * 86_400)
    let agedAt = boundary.addingTimeInterval(-1)
    let observed = fmt.string(from: now.addingTimeInterval(-60))
    let stamp = fmt.string(from: now)

    func file(_ id: String, updated: Date?, label: String, millionInput: Int,
              includeCodex: Bool = false, captions: [String: [String: String]] = [:]) -> String {
        func days(_ model: String, _ input: Int) -> [String: [String: [String: Int]]] {
            [day: [model: ["input": input * 1_000_000, "turns": 1]]]
        }
        func account(_ product: String, _ label: String, _ days: [String: [String: [String: Int]]]) -> [String: Any] {
            ["product": product, "label": label, "status": "ok", "plan": "pro", "asOf": observed,
             "windows": ["weekly": ["pct": 47]], "days": days]
        }
        let claudeDays = days(sonnet, millionInput)
        var productDays: [String: Any] = ["claude": claudeDays]
        var accounts: [[String: Any]] = [account("claude", label, claudeDays)]
        if includeCodex {
            let codexDays = days(codexModel, 3)
            productDays["codex"] = codexDays
            accounts.append(account("codex", agedLabel, codexDays))
        }
        var object: [String: Any] = ["schema": 1, "machine": ["id": id, "name": id, "os": "Test"],
            "lastSeenAt": stamp, "days": productDays, "accounts": accounts, "captions": captions]
        if let updated = updated { object["updated"] = fmt.string(from: updated) }
        let bytes = try? JSONSerialization.data(withJSONObject: object)
        return bytes.map { (data: Data) -> String in String(decoding: data, as: UTF8.self) } ?? ""
    }
    func filename(_ id: String) -> String { "machine-\(id).json" }
    let agedCaptions = [agedLabel: ["text": "Aged account", "setAt": stamp]]
    let ownCaptions = [ownLabel: ["text": "Own saved caption", "setAt": stamp]]
    var files: [String: String] = [
        filename(edgeID): file(edgeID, updated: boundary, label: sharedLabel, millionInput: 1),
        filename(agedID): file(agedID, updated: agedAt, label: sharedLabel, millionInput: 4, includeCodex: true, captions: agedCaptions),
        filename(undatedID): file(undatedID, updated: nil, label: undatedLabel, millionInput: 2),
        filename(ownID): file(ownID, updated: now.addingTimeInterval(-46 * 86_400), label: ownLabel, millionInput: 8, captions: ownCaptions)
    ]
    let expectedMachines: Set<String> = [edgeID, undatedID]
    let cache = mergeV11(files, excluding: ownID, now: now)
    let records = cache.accounts ?? []
    let machineIDs = Set(cache.machines.map { (machine: SyncCachedMachine) -> String in machine.id })
    let recordIDs = Set(records.map { (account: RemoteAccount) -> String in account.machineId })
    let edge = cache.machines.first { (machine: SyncCachedMachine) -> Bool in machine.id == edgeID }
    let undated = cache.machines.first { (machine: SyncCachedMachine) -> Bool in machine.id == undatedID }
    let datesMatch: Bool = edge?.updated == boundary && undated?.updated == nil
    let machinesMatch: Bool = machineIDs == expectedMachines && datesMatch
    let recordsMatch: Bool = records.count == 2 && recordIDs == expectedMachines
    let claudeTotalMatches: Bool = cache.days["claude"]?[day]?[sonnet]?.input == 3_000_000
    let onlyCurrentUsage: Bool = claudeTotalMatches && cache.days["codex"] == nil
    check(machinesMatch && recordsMatch && onlyCurrentUsage,
          "K346-41 mergeV11 keeps the exact boundary and undated peers and drops the older peer whole")
    let ownCaptionKept: Bool = cache.captions?[ownLabel]?.text == "Own saved caption"
    let agedCaptionDropped: Bool = cache.captions?[agedLabel] == nil
    let ownUsageNotMerged: Bool = !machineIDs.contains(ownID) && !recordIDs.contains(ownID) && claudeTotalMatches
    check(ownCaptionKept && agedCaptionDropped && ownUsageNotMerged,
          "K346-42 a 46-day-old own file supplies captions without duplicating its machine, days or accounts")

    let none = LimitData(present: false)
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    func frame(_ cache: SyncRemoteCache) -> RemoteAccountFrame {
        remoteAccountFrame(local: (none, none), localIds: [:], remote: cache,
            hidden: [], menu: [:], sync: sync, now: now)
    }
    func sharedSources(_ frame: RemoteAccountFrame) -> Set<String> {
        guard let shared = frame.visibleViews.first(where: { (view: AccountView) -> Bool in view.label == sharedLabel })
        else { return [] }
        let header = remoteSourceHeader(shared, now: now, language: "en", timeZone: k345TimeZone)
        return Set(header.sources.map { (source: RemoteHeaderSource) -> String in source.reading.machineId })
    }
    let withoutAged = frame(cache)
    let settings = remoteSettingsModel(views: withoutAged.allViews, hidden: [], polling: [:],
        sync: sync, advanced: true, language: "en")
    let keptLabels: Set<String> = [sharedLabel, undatedLabel]
    let cardLabels = withoutAged.visibleViews.compactMap { (view: AccountView) -> String? in view.label }
    let settingsLabels = settings.accounts.map { (row: RemoteSettingsAccount) -> String in row.historyKey }
    let cardsMatch: Bool = Set(cardLabels) == keptLabels
    let settingsMatch: Bool = Set(settingsLabels) == keptLabels
    let sourcesMatch: Bool = sharedSources(withoutAged) == [edgeID]
    let agedFile: String = files[filename(agedID)] ?? ""
    let uiUpdated: Bool = k346PublishedMachineDisappears(file: agedFile, machineID: agedID, now: now)
    let resolvedCardsMatch: Bool = cardsMatch && settingsMatch && sourcesMatch
    check(machinesMatch && resolvedCardsMatch && uiUpdated,
          "K346-43 a repeated read removes the published machine row, shrinks Settings and removes the aged account and source")

    func history(_ cache: SyncRemoteCache, _ frame: RemoteAccountFrame) -> (UsageIndex, [HistorySubscription], Double?) {
        let index = historyUsageIndex(local: UsageIndex(), remote: cache)
        let subscriptions = historySubscriptions(views: frame.allViews, index: index, now: now,
            language: "en", remoteAccounts: cache.accounts ?? [])
        let claude = subscriptions.first { (row: HistorySubscription) -> Bool in row.product == "claude" }
        let cost = claude.map { (row: HistorySubscription) -> Double in
            subscriptionMoneySummary(row, price: (20, false), now: now).usdApi
        }
        return (index, subscriptions, cost)
    }
    let filtered = history(cache, withoutAged)
    let filteredUsage: Bool = filtered.0.days["claude"]?[day]?[sonnet]?.input == 3_000_000
    let codexHistoryAbsent: Bool = filtered.0.days["codex"] == nil
    let onlyClaudeSubscription: Bool = filtered.1.map { (row: HistorySubscription) -> String in row.product } == ["claude"]
    let filteredSpend: Bool = filtered.2 == 6
    check(filteredUsage && codexHistoryAbsent && onlyClaudeSubscription && filteredSpend,
          "K346-44 history and money exclude all usage from the aged machine")

    let legacy = GitHubSync.merge(files, excluding: ownID, now: now)
    let legacyIDs = Set(legacy.machines.map { (machine: SyncCachedMachine) -> String in machine.id })
    let legacyWeek: Bool = legacy.days["claude"]?[day]?[sonnet]?.input == 3_000_000
    let legacyCodexAbsent: Bool = legacy.days["codex"] == nil
    check(legacyIDs == expectedMachines && legacyWeek && legacyCodexAbsent,
          "K346-45 legacy merge has the same strict 14-day boundary and accepts an absent updated")

    files[filename(agedID)] = file(agedID, updated: now, label: sharedLabel, millionInput: 4,
        includeCodex: true, captions: agedCaptions)
    let freshCache = mergeV11(files, excluding: ownID, now: now)
    let freshFrame = frame(freshCache)
    let freshHistory = history(freshCache, freshFrame)
    let machineReturned: Bool = freshCache.machines.contains { (machine: SyncCachedMachine) -> Bool in machine.id == agedID }
    let sourcesReturned: Bool = sharedSources(freshFrame) == [edgeID, agedID]
    let cardReturned: Bool = freshFrame.visibleViews.contains { (view: AccountView) -> Bool in view.label == agedLabel }
    let usageReturned: Bool = freshHistory.0.days["claude"]?[day]?[sonnet]?.input == 7_000_000
    let codexUsageReturned: Bool = freshHistory.0.days["codex"]?[day]?[codexModel]?.input == 3_000_000
    let moneyReturned: Bool = freshHistory.2 == 14
    let displayReturned: Bool = machineReturned && sourcesReturned && cardReturned
    let heartbeatRetainsMachine: Bool = k346PublisherHeartbeatKeepsMachine()
    let historyReturned: Bool = usageReturned && codexUsageReturned && moneyReturned
    check(displayReturned && historyReturned && heartbeatRetainsMachine,
          "K346-46 fresh updated restores machine data and a real heartbeat PATCH keeps the publisher visible at day 15")
}

private func k346OwnWriterRetention(_ check: C5Check) {
    let now: Date = C5_NOW
    let day20 = dayKey(now.addingTimeInterval(-20 * 86_400))
    let day44 = dayKey(now.addingTimeInterval(-44 * 86_400))
    let day45 = dayKey(now.addingTimeInterval(-45 * 86_400))
    let day46 = dayKey(now.addingTimeInterval(-46 * 86_400))
    let model = "claude-sonnet-4-6"
    var index = UsageIndex()
    for day in [day20, day44, day45, day46] {
        index.add("claude", day, model, DayModelUsage(input: 20, turns: 1))
    }
    func publishedDays() -> Set<String> {
        let saved = UsageLogs.shared.snapshot()
        UsageLogs.shared.useForPreview(index)
        defer { UsageLogs.shared.useForPreview(saved) }
        let defaults = MemorySelfTestDefaults()
        defaults.set(true, forKey: "monitor_claude")
        let writer = GitHubSync(transport: OFFLINE_SYNC_HTTP, keychain: OfflineSyncKeychain(),
            defaults: defaults, machineId: "k346-writer", clock: { () -> Date in now })
        let bytes = Data(writer.selfTestFile().utf8)
        guard let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              let root = object["days"] as? [String: Any], let days = root["claude"] as? [String: Any]
        else { return [] }
        return Set(days.keys)
    }
    let expected: Set<String> = [day20, day44, day45]
    check(publishedDays() == expected, "K346-47 own writer keeps day 45 and drops day 46")
}

private func k346StartupCacheChecks(_ check: (Bool, String) -> Void) {
    let now: Date = Date(timeIntervalSince1970: 1_800_000_000)
    let agedAt: Date = now.addingTimeInterval(-14 * 86_400 - 1)
    let agedDay: String = dayKey(agedAt)
    let freshDay: String = dayKey(now)
    let gistID: String = "k346-startup-fixture"
    let model: String = "claude-sonnet-4-6"
    let agedInput: Int = 3_000_000
    let freshInput: Int = 1_000_000
    let aged = SyncCachedMachine(id: "k346-startup-aged", name: "cached-aged", os: "Test", updated: agedAt)
    let fresh = SyncCachedMachine(id: "k346-startup-fresh", name: "cached-fresh", os: "Test", updated: now)
    let formatter = ISO8601DateFormatter()

    func file(_ machine: SyncCachedMachine, updated: Date, day: String, input: Int, label: String) -> String? {
        let stamp: String = formatter.string(from: updated)
        let days: [String: [String: [String: Int]]] = [day: [model: ["input": input, "turns": 1]]]
        let account: [String: Any] = [
            "product": "claude", "label": label, "status": "ok", "asOf": stamp,
            "windows": ["weekly": ["pct": 47]], "days": days
        ]
        let object: [String: Any] = [
            "schema": 1, "machine": ["id": machine.id, "name": machine.name, "os": machine.os],
            "updated": stamp, "days": ["claude": days], "accounts": [account]
        ]
        guard let bytes = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
    func machineIDs(_ cache: SyncRemoteCache) -> Set<String> {
        Set(cache.machines.map { (machine: SyncCachedMachine) -> String in machine.id })
    }
    func accountLabels(_ cache: SyncRemoteCache) -> [String] {
        (cache.accounts ?? []).compactMap { (account: RemoteAccount) -> String? in account.label }
    }
    func peerNames(_ state: SyncUIState) -> Set<String> {
        let peers = state.machines.filter { (row: SyncMachine) -> Bool in !row.isSelf }
        return Set(peers.map { (row: SyncMachine) -> String in row.name })
    }
    func apiSpend(_ cache: SyncRemoteCache) -> Double {
        let index = historyUsageIndex(local: UsageIndex(), remote: cache)
        let subscriptions = historySubscriptions(views: [], index: index, now: now, language: "en")
        guard let claude = subscriptions.first(where: { (row: HistorySubscription) -> Bool in row.product == "claude" })
        else { return 0 }
        return subscriptionMoneySummary(claude, price: (20, false), now: now).usdApi
    }
    func run(useOwner: Bool) -> Bool {
        guard let labelKey = accountLabelKey(gistId: gistID),
              let agedLabel = accountLabel(product: "claude", localId: aged.id, labelKey: labelKey),
              let freshLabel = accountLabel(product: "claude", localId: fresh.id, labelKey: labelKey) else { return false }
        guard let agedFile = file(aged, updated: agedAt, day: agedDay, input: agedInput, label: agedLabel),
              let freshFile = file(fresh, updated: now, day: freshDay, input: freshInput, label: freshLabel) else { return false }
        let files: [String: Any] = [
            "machine-\(aged.id).json": ["content": agedFile],
            "machine-\(fresh.id).json": ["content": freshFile]
        ]
        let gist: [String: Any] = ["id": gistID, "public": false, "files": files]
        guard let bytes = try? JSONSerialization.data(withJSONObject: gist) else { return false }
        let http = SelfTestHTTP { (call: SelfTestHTTP.Call) -> SyncHTTPResult in
            let expectedURL: String = "https://api.github.com/gists/" + gistID
            guard call.method == "GET", call.url == expectedURL else { return (599, nil, nil, [:]) }
            return (200, bytes, nil, [:])
        }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("ccl-k346-startup-" + UUID().uuidString)
        do { try fm.createDirectory(at: directory, withIntermediateDirectories: false) }
        catch { return false }
        defer { try? fm.removeItem(at: directory) }
        let path = directory.appendingPathComponent("remote.json")
        let auth = useOwner ? k346ReadyAuthFixture() : nil
        if useOwner {
            guard auth?.binding.epoch != nil, auth?.binding.userID != nil else { return false }
        }
        var written = SyncRemoteCache()
        // Non-nil fixture metadata also exercises restoration in the ownerless adapter.
        written.authEpoch = auth?.binding.epoch ?? "fixture-epoch"
        written.authUserID = auth?.binding.userID ?? "fixture-user"
        written.labelKey = labelKey
        written.machines = [aged, fresh]
        let agedUsage = DayModelUsage(input: agedInput, turns: 1)
        let freshUsage = DayModelUsage(input: freshInput, turns: 1)
        written.days = ["claude": [agedDay: [model: agedUsage], freshDay: [model: freshUsage]]]
        let agedAccount = RemoteAccount(product: "claude", label: agedLabel, status: "ok", asOf: agedAt,
            days: [agedDay: [model: agedUsage]], machineId: aged.id, machineName: aged.name)
        let freshAccount = RemoteAccount(product: "claude", label: freshLabel, status: "ok", asOf: now,
            days: [freshDay: [model: freshUsage]], machineId: fresh.id, machineName: fresh.name)
        written.accounts = [agedAccount, freshAccount]
        do { try JSONEncoder().encode(written).write(to: path, options: .atomic) }
        catch { return false }
        let defaults = MemorySelfTestDefaults()
        defaults.set("fixture", forKey: "syncLogin")
        defaults.set(gistID, forKey: "syncGistId")
        defaults.set(now, forKey: "syncDiscoveredAt")
        let keychain = SelfTestKeychainStore("fixture-token")
        let sync = GitHubSync(transport: http.transport, keychain: ScriptedSyncKeychain(store: keychain),
            defaults: defaults, remotePath: path.path, machineId: "k346-startup-own",
            authOwner: auth?.makeOwner(), clock: { () -> Date in now })

        sync.loadSynchronously()
        let restored = sync.remoteSnapshot()
        let restoredUI = sync.ui
        let restoredIDs: Set<String> = [aged.id, fresh.id]
        let restoredNames: Set<String> = [aged.name, fresh.name]
        let restoredLabels: Set<String> = [agedLabel, freshLabel]
        let restoredAgedInput: Int? = restored.days["claude"]?[agedDay]?[model]?.input
        let restoredFreshInput: Int? = restored.days["claude"]?[freshDay]?[model]?.input
        let restoredSpend: Double = apiSpend(restored)
        guard restoredUI.phase == .on, http.calls.isEmpty else { return false }
        guard machineIDs(restored) == restoredIDs, peerNames(restoredUI) == restoredNames else { return false }
        guard Set(accountLabels(restored)) == restoredLabels else { return false }
        guard restoredAgedInput == agedInput, restoredFreshInput == freshInput, restoredSpend == 8 else { return false }
        guard restored.labelKey == labelKey, restored.authEpoch == written.authEpoch,
              restored.authUserID == written.authUserID else { return false }

        let outcome = sync.syncSynchronously(mode: .readOnly)
        guard case .success = outcome, http.calls.count == 1 else { return false }
        let current = sync.remoteSnapshot()
        let currentUI = sync.ui
        let currentIDs: Set<String> = [fresh.id]
        let currentNames: Set<String> = [fresh.name]
        let agedDayAbsent: Bool = current.days["claude"]?[agedDay] == nil
        let currentFreshInput: Int? = current.days["claude"]?[freshDay]?[model]?.input
        let currentSpend: Double = apiSpend(current)
        guard currentUI.phase == .on, currentUI.lastSync == now else { return false }
        guard machineIDs(current) == currentIDs, peerNames(currentUI) == currentNames else { return false }
        guard agedDayAbsent, currentFreshInput == freshInput, currentSpend == 2 else { return false }
        guard current.labelKey == labelKey, accountLabels(current) == [freshLabel] else { return false }
        guard current.authEpoch == auth?.binding.epoch, current.authUserID == auth?.binding.userID else { return false }

        guard let savedBytes = try? Data(contentsOf: path),
              let saved = try? JSONDecoder().decode(SyncRemoteCache.self, from: savedBytes) else { return false }
        let savedIDsMatch: Bool = machineIDs(saved) == currentIDs
        let savedLabelMatches: Bool = saved.labelKey == labelKey
        let savedSpendMatches: Bool = apiSpend(saved) == currentSpend
        return savedIDsMatch && savedLabelMatches && savedSpendMatches
    }
    let ownerless: Bool = run(useOwner: false)
    let withOwner: Bool = run(useOwner: true)
    check(ownerless, "K346-53 startup without authOwner restores the cache and the first read drops the aged machine")
    check(withOwner, "K346-54 startup with authOwner restores the cache and the first read drops the aged machine")
}

private func c5C524(_ check: C5Check) {
    let (local, cache, views) = c5C524Fixture()
    let index = historyUsageIndex(local: local, remote: cache)
    for language in ["ru", "en"] {
        let subscriptions = historySubscriptions(views: views, index: index, now: C5_NOW, language: language)
        check(subscriptions.map { $0.title } == ["Claude Max", "Codex Pro"] && subscriptions.count == 2,
              "C5-24 \(language): three machines, empty old marker and legacy file produce exactly two product tabs")
        check(subscriptions.allSatisfy { !$0.title.contains("mac") && !$0.title.contains("vps") && !$0.title.contains("thinkpad") },
              "C5-24 \(language): subscription names never include machine names")
        for subscription in subscriptions {
            let summary = subscriptionMoneySummary(subscription, price: (200, false), now: C5_NOW)
            check(summary.usdApi == (subscription.product == "codex" ? 18 : 30),
                  "C5-24 \(language)/\(subscription.product): sum root totals of peers plus own history once, excluding own gist file")
        }
        let codex = historySubscriptions(views: views.filter { $0.product == "codex" }, index: local, now: C5_NOW, language: language)
        check(codex.count == 1 && codex[0].title == "Codex Pro", "C5-24 \(language): Codex-only has one tab")
        let usageOnly = historySubscriptions(views: [], index: local, now: C5_NOW, language: language)
        let unknown = subscriptionMoneySummary(usageOnly[0], price: (100, true), now: C5_NOW)
        let row = remoteMoneyRow(usageOnly[0], summary: unknown, language: language)
        check(usageOnly.count == 1 && row.title == "Codex" && row.monthly.isEmpty && row.value.isEmpty && !row.editable && unknown.usdApi == 2,
              "C5-24 \(language): usage without plan keeps API spending, without subscription price/pencil/value")
        let migrated = migratedProductSubscriptionPrices(codex, existing: [:],
            legacy: [remoteAccountID(codex[0].accounts[0]): 150])
        let explicit = historySubscriptionPrice(codex[0], overrides: migrated, fallback: (200, true))
        check(explicit.usd == 150 && !explicit.estimated, "C5-24 \(language): owner subscription price takes precedence")
        var named = views.first { $0.product == "codex" }!; named.customCaption = "Работа"; named.isLocal = true
        var peer = named; peer.historyKey = "c524-peer"; peer.isLocal = false; peer.customCaption = "Personal"
        let tied = historySubscriptions(views: [peer, named], index: local, now: C5_NOW, language: language)
        check(tied.first?.title == "Работа", "C5-24 \(language): L wins over plan, own L wins equal asOf")
        peer.data.asOf = C5_NOW.addingTimeInterval(1)
        check(historySubscriptions(views: [named, peer], index: local, now: C5_NOW, language: language).first?.title == "Personal",
              "C5-24 \(language): freshest asOf selects between historical captions")
        let accountOnly = historySubscriptions(views: views.filter { $0.product == "codex" }, index: UsageIndex(), now: C5_NOW, language: language)
        check(accountOnly.count == 1, "C5-24 \(language): an account without recent spending still has its tab")
        var metadataOnly = views.first { $0.product == "codex" }!; metadataOnly.data.plan = nil
        metadataOnly.caption = remoteDefaultCaption(metadataOnly)
        var record = RemoteAccount(product: "codex", label: metadataOnly.label, status: "signed_out")
        record.plan = "pro"; record.asOf = C5_NOW
        let planned = historySubscriptions(views: [metadataOnly], index: UsageIndex(), now: C5_NOW,
            language: language, remoteAccounts: [record])
        check(planned.first?.title == "Codex Pro" && metadataOnly.data.plan == nil,
              "C5-24 \(language): account plan metadata without quota windows names the subscription without changing a limit card")
        var stale = record; stale.plan = nil; stale.tier = "default_claude_max_20x"
        stale.asOf = C5_NOW.addingTimeInterval(-60)
        let paired = historySubscriptions(views: [metadataOnly], index: UsageIndex(), now: C5_NOW,
            language: language, remoteAccounts: [stale, record])
        check(paired[0].representative?.data.plan == "pro" && paired[0].representative?.tier == nil,
              "C5-24 P3 \(language): freshest plan/tier pair never borrows an older tier")
        let noPlan = usageOnly[0]
        for owner in [false, true] {
            let zero = remoteMoneyRow(noPlan, summary: subscriptionMoneySummary(noPlan, price: (0, false),
                ownerPrice: owner, now: C5_NOW), language: language)
            check(owner ? (!zero.monthly.isEmpty && !zero.value.isEmpty && !zero.editable)
                        : (zero.monthly.isEmpty && zero.value.isEmpty && !zero.editable),
                  "C5-24 P2 \(language): zero price requires explicit ownership when plan/tier are absent")
        }
        let noPlanDefaults = MemorySelfTestDefaults()
        check(historyMoneyRows(usageOnly, defaults: noPlanDefaults)[0].monthly.isEmpty,
              "C5-24 P2 \(language): actual row resolver hides the absent-plan (0,false) fallback")
        for amount in [0.0, 150.0] {
            setProductSubscriptionPrice("codex", usd: amount, defaults: noPlanDefaults)
            let owned = historyMoneyRows(usageOnly, defaults: noPlanDefaults)[0]
            check(owned.monthly.contains("$" + String(Int(amount))) && !owned.value.isEmpty && !owned.editable,
                  "C5-24 P2 \(language): actual row resolver honors an explicit owner price without a plan")
        }
        let currentPrice = historySubscriptionPrice(codex[0], overrides: [:], fallback: (200, true))
        let current = remoteMoneyRow(codex[0], summary: subscriptionMoneySummary(codex[0],
            price: (currentPrice.usd, currentPrice.estimated), ownerPrice: currentPrice.ownerSet, now: C5_NOW), language: language)
        check(current.monthly.contains("$200") && !current.editable, "C5-24 P2 \(language): current Pro pricing remains unchanged")
        named.data.asOf = C5_NOW; peer.data.asOf = C5_NOW
        var priced = codex[0]; priced.accounts = [peer, named]
        let legacy = [remoteAccountID(named): 100.0, remoteAccountID(peer): 200.0]
        let memory = MemorySelfTestDefaults(); memory.set(legacy, forKey: "accountSubscriptionUSD")
        migrateProductSubscriptionPrices([priced], defaults: memory)
        check(effectiveProductSubscriptionPrices([priced], defaults: memory)["codex"] == 100,
              "C5-24 P1 \(language): tied legacy prices migrate to the local account")
        peer.data.asOf = C5_NOW.addingTimeInterval(1); priced.accounts = [named, peer]
        check(migratedProductSubscriptionPrices([priced], existing: [:], legacy: legacy)["codex"] == 200,
              "C5-24 P1 \(language): newest account price wins independent of input order")
        migrateProductSubscriptionPrices([priced], defaults: memory)
        check(effectiveProductSubscriptionPrices([priced], defaults: memory)["codex"] == 100
              && (memory.object(forKey: "accountSubscriptionUSD") as? [String: Double]) == legacy,
              "C5-24 P1 \(language): migration runs once and retains every original account price")
        setProductSubscriptionPrice("codex", usd: 0, defaults: memory)
        let shared = historyMoneyRows([priced], defaults: memory)
        check(shared.count == 1 && shared[0].monthly.contains("$0") && !shared[0].editable,
              "C5-24 P1 \(language): settings product selection is exactly history's price, including explicit zero")
        let empty = historySubscriptions(views: [], index: UsageIndex(), now: C5_NOW, language: language)
        check(empty.isEmpty, "C5-24 \(language): no account and no recent usage means no tab")
    }
}
// C5-25/26 require actual CoreText/AppKit rendering. Registered in the AppKit tail
// through runRemoteLimitsC5AppKitTests, not approximated by Foundation geometry.

func runRemoteLimitsC5SelfTests(check: (Bool, String) -> Void) -> ((Bool, String) -> Void) -> Void {
    c5C501(check); c5C501Sanitization(check); c5C502(check); c5C503(check)
    c5C504(check); c5C505(check); c5C506(check)
    c5C507(check); c5C508(check); c5C509(check); c5C510(check); c5C511(check)
    c5C513(check)
    c5C515(check); withoutActuallyEscaping(check) { c5C516($0) }; c5C517(check); c5C518(check)
    c5C519(check)
    c5C520(check); k343ExpiredCard(check)
    let k344Render = k344RemoteSignIn(check)
    c5C521(check); c5C522(check); c5C523(check)
    k345Pricing(check); k345AdvancedModels(check)
    k346ClaudeSessions(check)
    k347SoundModelChecks(check); k347AlarmChecks(check)
    k347MoneyNoteChecks(check)
    k347ResetCreditCountChecks(check)
    let k347Credits = k347ResetCreditFetchChecks(check)
    k347ResetCreditCacheCheck(check, data: k347Credits)
    k347ResetCreditGistCheck(check)
    k346MachineAgeChecks(check); k346OwnWriterRetention(check)
    k346StartupCacheChecks(check)
    k346SettingsHeightCheck(check)
    c5C524(check)
    return k344Render
}
