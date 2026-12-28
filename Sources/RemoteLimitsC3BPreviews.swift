import AppKit
import CryptoKit
import ImageIO
import ObjectiveC

// C3-10 assertions were written before the renderer (2026-10-28).
// AppKit-only: invoke AFTER NSApplication registration in --subscriptions-selftest.
// Input defaults must already be MemorySelfTestDefaults. No app delegate, callback,
// provider, credential, runtime history or live sync is created by these fixtures.
// Render clocks/timezone/manual phase are scoped by withRemoteRenderScene.
// Expanded history is used only inside the isolated scene: the production seam
// substitutes an empty UsageIndex and RAM history before touching any singleton.
// Naming covers V5 1...7, both 3a/3b, and both explanatory 7 off/revoked scenes.
// Actual presentation strings come from the C3-A golden JSON files, never new copies.

private struct C3PreviewManifest: Decodable {
    struct File: Decodable { var filename: String; var sha256: String }
    var files: [File]
}

/// Shared output directory for both the legacy and C3 subscription bitmap fixtures.
func c3PreviewDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
    let base = [environment["CCL_PREVIEW_DIR"], environment["TMPDIR"]]
        .compactMap { $0 }.first { !$0.isEmpty } ?? NSTemporaryDirectory()
    let directory = URL(fileURLWithPath: (base as NSString).expandingTildeInPath, isDirectory: true)
        .appendingPathComponent("ccl-c3-previews", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Call once, AFTER every legacy and C3 save. Never includes leftovers from an older run.
@discardableResult
func c3WritePreviewManifest(previewDir: URL, files: [String]) throws -> Int {
    let names = Set(files).sorted()
    var entries: [[String: String]] = []
    for name in names {
        guard !name.isEmpty, URL(fileURLWithPath: name).lastPathComponent == name, name.hasSuffix(".png") else {
            throw NSError(domain: "C3Preview", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid preview filename"])
        }
        let png = try Data(contentsOf: previewDir.appendingPathComponent(name))
        let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        entries.append(["filename": name, "sha256": digest])
    }
    let data = try JSONSerialization.data(withJSONObject: ["files": entries], options: [.prettyPrinted, .sortedKeys])
    try data.write(to: previewDir.appendingPathComponent("manifest.json"), options: .atomic)
    return entries.count
}

private struct C3PreviewGolden: Decodable {
    var `case`: String; var state: Int; var status: String; var language: String; var narrow: Bool
    var statusLine: String; var tone: String; var badge: String; var tooltip: String; var action: String?
}
private struct C3PreviewManualGolden: Decodable { var language: String; var phase: String; var text: String }
private let C3_PREVIEW_ZONE = TimeZone(secondsFromGMT: 0)!
private func c3PreviewDate(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
private let C3_PREVIEW_NOW = c3PreviewDate("2026-10-12T16:00:00Z")

private func c3PreviewView(state: RemoteCardState = .fresh, status: String = "ok", product: String = "claude",
                           identity: Int = 1, machines: [String] = ["vps"]) -> AccountView {
    var source = RemoteSource(machineId: "c3-vps", machineName: machines.last ?? "vps")
    source.asOf = c3PreviewDate("2026-10-12T15:43:00Z")
    source.nextAt = c3PreviewDate("2026-10-12T16:43:00Z")
    source.interval = 3600; source.mode = "auto"; source.status = status
    source.lastSeenAt = c3PreviewDate("2026-10-12T15:52:00Z")
    source.freshUntil = c3PreviewDate("2026-10-12T17:03:00Z")
    source.attemptAt = source.asOf
    if status == "rate_limited" { source.retryUntil = c3PreviewDate("2026-10-12T16:30:00Z") }
    var data = LimitData(session: product == "claude" ? 42.5 : 28, weekly: product == "claude" ? 61 : 47,
                         sessionReset: c3PreviewDate("2026-10-12T18:00:00Z"), weeklyReset: c3PreviewDate("2026-10-15T07:00:00Z"),
                         plan: product == "claude" ? "max" : "pro", asOf: source.asOf, fromCache: true, source: source)
    if product == "claude" {
        data.scoped = ScopedLimit(name: "Fable", percent: 30, reset: c3PreviewDate("2026-10-16T07:00:00Z"), severity: nil)
    }
    if state == .stale {
        // State 2 is beyond V4 while its publishing machine is still online.
        let at = c3PreviewDate("2026-10-12T15:00:00Z")
        data.asOf = at; data.source?.asOf = at; data.source?.attemptAt = at
        data.source?.interval = 1800; data.source?.nextAt = c3PreviewDate("2026-10-12T15:30:00Z")
        data.source?.freshUntil = c3PreviewDate("2026-10-12T15:50:00Z")
        data.source?.lastSeenAt = c3PreviewDate("2026-10-12T15:59:00Z")
    }
    // Keep provenance for the mandatory no-data footer in state 7. The reader
    // frame clears all snapshot values uniformly for every foreign account.
    let label = "c3000000000000" + String(format: "%02x", identity)
    return AccountView(product: product, label: label, historyKey: label,
        caption: (product == "claude" ? "Claude Max 20x" : "Codex Pro") + " · " + machines.joined(separator: ", "),
        data: data, isLocal: false, tier: product == "claude" ? "default_claude_max_20x" : nil,
        usageDays: [:], machines: machines, state: state)
}

/// Returns the number of successfully written C3 PNGs. A shared registry is also
/// filled by the caller's legacy save helper, then passed to the final manifest.
@discardableResult
func runRemoteLimitsC3BPreviews(previewDir: URL, files: inout [String], check: (Bool, String) -> Void) -> Int {
    guard CommandLine.arguments.contains("--subscriptions-selftest"), UserDefaults.standard is MemorySelfTestDefaults else {
        check(false, "C3-10 requires isolated subscription selftest defaults"); return 0
    }
    let watchdog = AppKitSelfTestWatchdog.shared
    watchdog.begin("C3-10 preview fixture setup")
    guard let fixtures = remoteLimitsFixturesDir() else {
        check(false, "C3-10 explicit C3 golden fixture directory missing"); return 0
    }
    let golden: [C3PreviewGolden], manual: [C3PreviewManualGolden]
    do {
        golden = try JSONDecoder().decode([C3PreviewGolden].self,
            from: Data(contentsOf: URL(fileURLWithPath: fixtures).appendingPathComponent("c3-v5-golden.json")))
        manual = try JSONDecoder().decode([C3PreviewManualGolden].self,
            from: Data(contentsOf: URL(fileURLWithPath: fixtures).appendingPathComponent("c3-manual-golden.json")))
        try FileManager.default.createDirectory(at: previewDir, withIntermediateDirectories: true)
    } catch { check(false, "C3-10 fixture/output preparation: " + error.localizedDescription); return 0 }
    check(golden.count == 32 && manual.count == 10, "C3-10 C3-A golden fixtures readable (32 + 10 rows)")
    guard golden.count == 32, manual.count == 10 else { return 0 }

    let defaults = UserDefaults.standard
    let savedArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    let savedManual = REMOTE_MANUAL_PHASE, savedZone = NSTimeZone.default
    defer {
        defaults.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync; REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
        REMOTE_MANUAL_PHASE = savedManual; NSTimeZone.default = savedZone
    }
    NSTimeZone.default = C3_PREVIEW_ZONE
    var written = 0
    func save(_ image: CGImage?, _ name: String) {
        guard let image = image,
              let destination = CGImageDestinationCreateWithURL(previewDir.appendingPathComponent(name) as CFURL,
                  "public.png" as CFString, 1, nil) else {
            check(false, "C3-10 cannot create PNG " + name); return
        }
        CGImageDestinationAddImage(destination, image, nil)
        let ok = CGImageDestinationFinalize(destination)
        check(ok, "C3-10 PNG " + name)
        if ok { files.append(name); written += 1 }
    }
    func configure(_ language: String, advanced: Bool, views: [AccountView], sync: ReaderSyncState,
                   hidden: Set<String> = [], expanded: Bool = false) {
        var preferences = savedArguments
        preferences["lang"] = language; preferences["advanced"] = advanced
        preferences["advHistExpanded"] = expanded; preferences["autoPoll"] = true
        preferences["advHistProduct"] = "claude"; preferences["trayMetrics"] = "session,weekly"
        preferences["scopedName"] = "Fable"; preferences["localAccountCaptions"] = [String: String]()
        preferences["accountSubscriptionUSD"] = [String: Double]()
        preferences["claudeTier"] = "default_claude_max_20x"; preferences["codexPlan"] = "pro"
        preferences["subClaude"] = 200.0; preferences["subCodex"] = 200.0
        preferences["sound5h"] = false; preferences["sound7d"] = false; preferences["reachedOn"] = false
        preferences["sound5hChoice"] = "rise"; preferences["sound7dChoice"] = "celebrate"; preferences["reachedChoice"] = "outage"
        preferences["interval"] = 1800; preferences["hiddenAccounts"] = hidden.sorted()
        preferences["menuAccount"] = [String: String]()
        preferences["monitor_claude"] = views.contains { $0.product == "claude" && $0.isLocal }
        preferences["monitor_codex"] = views.contains { $0.product == "codex" && $0.isLocal }
        preferences["machineName"] = "mac"; preferences["autoPollState"] = try! JSONEncoder().encode([String: AutoPollState]())
        defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = SyncUIState(phase: sync.phase, login: sync.phase == .on ? "fixture-account" : nil,
            machines: [SyncMachine(name: "mac", os: "macOS", updated: C3_PREVIEW_NOW, isSelf: true),
                       SyncMachine(name: "vps", os: "Linux", updated: C3_PREVIEW_NOW, isSelf: false)], lastSync: sync.lastReadOkAt)
        REMOTE_ACCOUNT_VIEWS_PREVIEW = views
    }
    func render(_ name: String, language: String, view: String, accounts: [AccountView], sync: ReaderSyncState,
                now: Date = C3_PREVIEW_NOW, phase: RemoteManualPhase = .idle, readerManual: RemoteManualPhase? = nil, settings: Bool = false,
                hidden: Set<String> = [], expanded: Bool = false, settingsState: SyncUIState? = nil,
                subscriptions: [HistorySubscription]? = nil) {
        watchdog.begin("C3-10 scene " + name)
        let advanced = view == "advanced"
        let accounts = remoteSortedPresentationViews(views: accounts.map {
            remotePresentationView($0, sync: sync, now: now)
        }, language: language)
        configure(language, advanced: advanced, views: accounts, sync: sync, hidden: hidden, expanded: expanded)
        if let settingsState = settingsState { SYNC_PREVIEW = settingsState }
        let visible = accounts.filter { !remoteAccountIsHidden($0, hidden: hidden) }
        if sync.phase != .on || sync.isStalled(now: now) {
            check(accounts.filter { !$0.isLocal }.allSatisfy {
                sync.phase == .on ? $0.state == .syncStalled
                    : ($0.state == .signedOut && $0.data.session == nil && $0.data.weekly == nil && $0.data.scoped == nil)
            }, "C3-10 reader state governs every foreign account " + name)
        }
        var frame = RemoteAccountFrame(now: now, sync: sync, allViews: accounts, visibleViews: visible, displayedViews: visible)
        frame.subscriptions = subscriptions ?? historySubscriptions(views: accounts, index: historyPreviewIndex(accounts), now: now, language: language)
        withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: phase, readerManual: readerManual) {
            let empty = LimitData(present: false)
            let height = settings ? settingsTotalHeight(AboutState()) : mainPanelHeight(empty, empty)
            guard height.isFinite, height > 0, let context = bitmapContext(Int(PANEL_W * 2), Int(ceil(height * 2))) else {
                check(false, "C3-10 bitmap size " + name); return
            }
            context.scaleBy(x: 2, y: 2)
            let size = CGSize(width: PANEL_W, height: height)
            let hits: [Hit]
            if settings { hits = drawSettings(context, size: size, about: AboutState()) }
            else if advanced { hits = drawAdvanced(context, size: size, claude: empty, codex: empty, interval: 1800, updated: nil, about: AboutState()) }
            else { hits = drawPanel(context, size: size, claude: empty, codex: empty, interval: 1800, updated: nil, about: AboutState()) }
            check(hits.allSatisfy { $0.rect.minY >= 0 && $0.rect.maxY <= height }, "C3-10 actual draw hit bounds " + name)
            if !settings {
                for account in visible where account.data.present && !account.caption.isEmpty && account.caption != remoteDefaultCaption(account) {
                    guard let hit = hits.first(where: { $0.id == "sourceheader:" + account.product + ":" + account.historyKey }) else {
                        check(false, "C5-08 actual header hit exists for custom caption " + name); continue
                    }
                    let actual = panelTooltip(at: CGPoint(x: hit.rect.midX, y: hit.rect.midY), hits: hits) ?? ""
                    let titleHover = panelTooltip(at: CGPoint(x: hit.rect.minX + 30, y: hit.rect.maxY - 3), hits: hits)
                    check(actual.components(separatedBy: "\n").first == account.caption
                          && actual.contains(" — ") && actual == hit.tooltip && titleHover == actual,
                          "C5-08 actual Simple/Advanced hover and AX hit keep the complete caption then machine status " + name)
                }
            }
            if name.hasPrefix("c5-freshness-") {
                let headerHits = hits.filter { $0.id.hasPrefix("sourceheader:") }
                check(headerHits.count == visible.count && headerHits.allSatisfy {
                    ($0.tooltip ?? "").contains(language == "ru" ? "в срок" : "on time")
                }, "C5-08 actual header hit/AX exposes per-machine times and status " + name)
                for account in visible {
                    let p = cardPresentation(account, narrow: !advanced && visible.count > 1)
                    check(remoteVisibleSourceLine(p, advanced: advanced).isEmpty,
                          "C5-09 source/time row is absent in both panel modes " + name)
                    if !advanced, let header = p.sourceHeader {
                        let budget = visible.count > 1 ? 94.0 : 264.0
                        let font = NSFont.systemFont(ofSize: 10.5, weight: .regular, width: .condensed)
                        let layout = remoteSourceHeaderLayout(header, availableWidth: budget, measure: {
                            Double(lineWidth(CTLineCreateWithAttributedString(ctAttr($0, font as CTFont, cg(.white)))))
                        })
                        check(layout.width <= budget && layout.runs.count == min(2, header.sources.count),
                              "C5-08 actual condensed widths retain every source dot " + name)
                    }
                }
            }
            if name.hasPrefix("c3-date-5-longname-"), let account = visible.first(where: { $0.state == .offline }) {
                let p = cardPresentation(account, narrow: true, now: now)
                func measure(_ value: String) -> Double {
                    Double(lineWidth(CTLineCreateWithAttributedString(ctAttr(value, ctFont(10, .regular), cg(.white)))))
                }
                let status = remoteFittedStatusLine(account, presentation: p, language: language, narrow: true,
                    now: now, timeZone: C3_PREVIEW_ZONE, availableWidth: 130, measure: measure)
                let source = remoteFittedSourceLine(account, language: language, now: now, timeZone: C3_PREVIEW_ZONE,
                    narrow: true, availableWidth: 130, measure: measure)
                let machine = String(repeating: "w", count: 16)
                check(measure(p.statusLine) > 130 && measure(status) <= 130
                      && status.hasSuffix("28.10 ›") && status.hasPrefix("w")
                      && status.contains("…") && !status.contains(machine),
                      "C3-10 measured long machine yields before the complete offline date and chevron " + name)
                check(measure(source) <= 130 && source.hasSuffix("28.10")
                      && source.contains("…") && !source.contains(machine)
                      && p.tooltip.contains(machine) && p.tooltip.contains("28.10 19:30")
                      && p.accessibilityValue == p.tooltip,
                      "C3-10 fitted source preserves date and complete long machine/time remain in tooltip/AX " + name)
            }
            if settings, let state = settingsState {
                let error = remoteSyncErrorPresentation(state)
                var short = state; short.lastError = language == "ru" ? "Тест" : "Test"
                let shortError = remoteSyncErrorPresentation(short)
                let errorHits = hits.filter { $0.id == "syncerror:github" }
                check(error.lines.count == 3 && error.text == error.accessibilityValue
                      && error.text.contains(state.lastError ?? "") && shortError.lines.count == 1,
                      "C3-10 long GitHub error wraps to three lines with complete model/AX text " + name)
                check(remoteSyncCardHeight(state) - remoteSyncCardHeight(short) == 28
                      && errorHits.count == 1 && errorHits.first?.tooltip == error.accessibilityValue
                      && errorHits.first?.rect.height == CGFloat(error.height),
                      "C3-10 actual GitHub block grows28pt and exposes complete passive error hit " + name)
            }
            if name.hasPrefix("c3-manual-pollAllowed-"), let foreign = visible.first(where: { (account: AccountView) -> Bool in !account.isLocal }) {
                let narrow: Bool = view == "simple-narrow"
                let foreignCard = cardPresentation(foreign, narrow: narrow, now: now)
                let foreignPhase = remotePresentationManualPhase(isLocal: foreign.isLocal, manual: phase,
                    readerManual: readerManual, now: now)
                let checked: Bool
                if case .checked(let at) = foreignPhase { checked = at == c3PreviewDate("2026-10-12T15:45:00Z") }
                else { checked = false }
                let idle = remotePresentationCard(foreign, sync: sync, language: language, narrow: narrow,
                    now: now, timeZone: C3_PREVIEW_ZONE, manual: .idle)
                let emptyLine: Bool = foreignCard.statusLine.isEmpty
                let sameTooltip: Bool = foreignCard.tooltip == idle.tooltip
                let sameAX: Bool = foreignCard.accessibilityValue == idle.accessibilityValue
                // A visible reader phase verifies the renderer actually forwards this card's reader result.
                let readingLine: String = withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE,
                    manual: phase, readerManual: .reading) { () -> String in
                    cardPresentation(foreign, narrow: narrow, now: now).statusLine
                }
                let expectedReading: String = language == "ru" ? "Читаем GitHub…" : "Reading GitHub…"
                let forwarded: Bool = readingLine == expectedReading
                check(checked && emptyLine && sameTooltip && sameAX && forwarded,
                      "C3-10 local provider cooldown coexists with a silent successful read on the foreign card " + name)
            }

            if !settings && accounts.filter({ $0.product == "codex" && $0.state == .syncStalled }).count == 2 {
                let actions = hits.filter { $0.id.hasPrefix("syncsettings:") }
                check(actions.count == 2 && Set(actions.map { $0.id }).count == 2,
                      "C3-10 two Codex sync actions have distinct native button identities " + name)
            }
            if advanced && !settings {
                func textWidth(_ value: String, _ size: CGFloat, _ weight: NSFont.Weight, kern: CGFloat = 0) -> Double {
                    let a = NSMutableAttributedString(attributedString: ctAttr(value, ctFont(size, weight), cg(.white)))
                    if kern != 0 { a.addAttribute(NSAttributedString.Key(kCTKernAttributeName as String), value: kern,
                        range: NSRange(location: 0, length: a.length)) }
                    return Double(ceil(lineWidth(CTLineCreateWithAttributedString(a))))
                }
                for account in visible {
                    let p = cardPresentation(account, narrow: false)
                    let productName = account.product == "claude" ? "Claude Code" : "Codex"
                    let title = textWidth(p.advancedTitle, 13, .semibold)
                    let minimumTitle = textWidth(String(p.advancedTitle.prefix(8)), 13, .semibold)
                    let plan = p.planBadge.isEmpty ? 0 : textWidth(p.planBadge, 9.5, .semibold, kern: 0.19) + 14
                    let suffix = textWidth(p.machineSuffix, 11, .regular)
                    let warning = account.isLocal ? "" : p.advancedBadge
                    let available = remoteAdvancedHeaderRightBoundary(cardMaxX: 345) - Double(ADV_IX) - 23
                    let minimumSources = p.sourceHeader.map {
                        textWidth("· ", 11, .regular) + remoteSourceHeaderMinimumWidth($0, measure: { textWidth($0, 11, .regular) })
                    } ?? 0
                    let protectedTitle = p.advancedTitle == productName ? title : minimumTitle
                    let badgeGaps = 7.0 + (plan > 0 ? 5.0 : 0) + (p.machineSuffix.isEmpty ? 0 : 5.0)
                    let badge = warning.isEmpty ? 0 : min(max(14, available - protectedTitle - plan - badgeGaps - minimumSources),
                        textWidth(warning, 9.5, .semibold, kern: 0.19) + 14)
                    let allocation = remoteAdvancedHeaderWidths(availableWidth: available, titleWidth: title,
                        badgeWidth: badge, planWidth: plan, machineWidth: suffix,
                        isCustomTitle: p.advancedTitle != productName, minimumTitleWidth: minimumTitle, minimumMachineWidth: minimumSources)
                    let gaps = (badge > 0 || plan > 0 || suffix > 0 ? 7.0 : 0)
                        + (badge > 0 && (plan > 0 || suffix > 0) ? 5.0 : 0) + (plan > 0 && suffix > 0 ? 5.0 : 0)
                    check(allocation.title + allocation.badge + allocation.plan + allocation.machines + gaps <= available,
                          "C3-10 measured Advanced header stays before317pt, clear of arrow " + name)
                    if language == "en", (name == "c3-3a-en-advanced.png" || name == "c3-3b-en-advanced.png") {
                        if let header = p.sourceHeader {
                            let prefix = textWidth("· ", 11, .regular)
                            let dots = remoteSourceHeaderLayout(header, availableWidth: allocation.machines - prefix,
                                measure: { textWidth($0, 11, .regular) })
                            check(p.machineSuffix == "· ● vps" && dots.runs.count == 1
                                  && dots.runs[0].dotWidth == 6 && dots.width + prefix <= allocation.machines,
                                  "C3-10 EN3a/3b preserve the source dot before317pt; names may shorten " + name)
                        }
                    }
                }
                let toggles = hits.filter { $0.id == "hist:toggle" }
                let accounts = hits.filter { $0.id.hasPrefix("histsubscription:") }
                check(toggles.allSatisfy { toggle in accounts.allSatisfy { !toggle.rect.intersects($0.rect) } },
                      "C3-10 actual history toggle does not intercept account selection " + name)
                var separateAccounts = true
                for i in accounts.indices {
                    for j in accounts.indices where j > i {
                        if accounts[i].rect.intersects(accounts[j].rect) { separateAccounts = false }
                    }
                }
                check(separateAccounts, "C3-10 actual history account selection hits do not overlap " + name)
                if name.hasPrefix("c3-history-two-codex-"), expanded {
                    let expected = ["Codex Pro"]
                    check(accounts.compactMap { $0.tooltip } == expected && accounts.count == 1,
                          "C3-10 both Codex account cards share one product history tab " + name)
                }
                if name.hasPrefix("c3-long-names-"), expanded {
                    let caption = frame.allViews.first?.caption ?? ""
                    check(caption.unicodeScalars.count == 32 && accounts.count == 1
                          && accounts.first?.tooltip == caption,
                          "C3-10 expanded long-caption history exposes the complete 32-scalar selector label " + name)
                    check(accounts.first.map { $0.rect.width <= 308 && $0.rect.height > 0
                          && !remoteHistoryFittedTitle(caption, width: Double($0.rect.width - 10), measure: { textWidth($0, 10.5, .semibold) }).isEmpty } == true,
                          "C3-10 fixed-size long-caption selector uses measured ellipsis and full tooltip " + name)
                }
                if expanded && visible.isEmpty && frame.subscriptions?.isEmpty == false {
                    check(!toggles.isEmpty && hits.contains { $0.id == "moneysubscription:codex" }
                          && !hits.contains { $0.id.hasPrefix("quotafeedback:") }
                          && accounts.count == 1 && accounts.first?.tooltip == "Codex",
                          "C3-10 usage-only product has one history tab and no synthetic quota card " + name)
                }
            }
            save(context.makeImage(), name)
        }
    }
    func sceneAccounts(_ primary: AccountView, view: String) -> [AccountView] {
        view == "simple-narrow" ? [primary, c3PreviewView(product: "codex", identity: 2)] : [primary]
    }
    let stateNames = ["1", "2", "3a", "3b", "4", "5", "6", "7-off", "7-revoked"]
    for name in stateNames {
        for language in ["ru", "en"] {
            for view in ["simple-narrow", "simple-wide", "advanced"] {
                let goldenCase = name.hasPrefix("7-") ? "7" : name
                guard let row = golden.first(where: { $0.case == goldenCase && $0.language == language && $0.narrow == (view == "simple-narrow") }),
                      let state = RemoteCardState(rawValue: row.state) else {
                    check(false, "C3-10 missing state golden " + name); continue
                }
                let account = c3PreviewView(state: state, status: row.status)
                let sync = ReaderSyncState(phase: name == "7-revoked" ? .revoked : (state == .signedOut ? .off : .on),
                    warning: state == .syncStalled ? (language == "ru" ? "Нет связи с GitHub." : "GitHub is unreachable.") : nil,
                    lastReadOkAt: state == .syncStalled || state == .signedOut ? nil : C3_PREVIEW_NOW)
                let presentation = remotePresentationCard(account, sync: sync, language: language, narrow: row.narrow,
                    now: C3_PREVIEW_NOW, timeZone: C3_PREVIEW_ZONE, manual: .idle)
                if name != "7-revoked" {
                    check(presentation.statusLine == row.statusLine && presentation.statusTone == row.tone
                          && presentation.advancedBadge == row.badge && presentation.action == row.action
                          && (state == .stale || presentation.tooltip == row.tooltip)
                          && presentation.accessibilityValue == presentation.tooltip,
                          "C3-10 actual scene agrees with C3-A golden " + name + "/" + language + "/" + view)
                } else {
                    check(!presentation.showsValues && presentation.action == row.action && presentation.statusTone == row.tone,
                          "C3-10 revoked explanatory scene has no cached values")
                }
                if state == .stale {
                    check(["session", "weekly", "model"].allSatisfy { metricIsStale(account.data, metric: $0, now: C3_PREVIEW_NOW) },
                          "C3-10 state2 values exceed V4 horizon; body is dim")
                    check(presentation.sourceLine.contains("15:00")
                          && presentation.tooltip.contains(language == "ru" ? "Авто · 30 мин" : "Auto · 30 min"),
                          "C3-10 state2 tooltip describes coherent snapshot and source schedule")
                }
                render("c3-\(name)-\(language)-\(view).png", language: language, view: view,
                    accounts: sceneAccounts(account, view: view), sync: sync)
                if view == "simple-wide" {
                    configure(language, advanced: false, views: [account], sync: sync)
                    let trayAccount = remotePresentationView(account, sync: sync, now: C3_PREVIEW_NOW)
                    let frame = RemoteAccountFrame(now: C3_PREVIEW_NOW, sync: sync, allViews: [trayAccount], visibleViews: [trayAccount], displayedViews: [trayAccount])
                    for dark in [true, false] {
                        watchdog.begin("C3-10 tray \(name) \(language) dark=\(dark)")
                        withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) {
                            let model = remoteMenuPresentation(views: [trayAccount], selected: [:], language: language,
                                dark: dark, now: C3_PREVIEW_NOW, timeZone: C3_PREVIEW_ZONE)
                            check(model.tooltip.contains(account.caption), "C3-10 tray tooltip includes account caption")
                            save(renderStrip([(trayAccount.data, "claude_128.png")], dark: dark),
                                 "c3-tray-\(name)-\(language)-\(dark ? "dark" : "light").png")
                        }
                    }
                }
            }
        }
    }
    for row in manual {
        let phase: RemoteManualPhase
        var account = c3PreviewView()
        switch row.phase {
        case "reading": phase = .reading
        case "checked": phase = .checked(c3PreviewDate("2026-10-12T15:45:00Z"))
        case "cooldown": phase = .cooldown(12)
        case "failed": phase = .failed
        case "pollAllowed":
            phase = .pollAllowed(c3PreviewDate("2026-10-12T15:58:00Z"))
            account.isLocal = true; account.machines = ["mac", "vps"]
            account.caption = "Claude Max 20x · mac, vps"
        default: check(false, "C3-10 unknown manual golden phase"); continue
        }
        let now = c3PreviewDate("2026-10-12T15:45:59Z"), sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
        let readerManual: RemoteManualPhase? = row.phase == "pollAllowed"
            ? .checked(c3PreviewDate("2026-10-12T15:45:00Z")) : nil
        for view in ["simple-narrow", "simple-wide", "advanced"] {
            let presentation = remotePresentationCard(account, sync: sync, language: row.language, narrow: view == "simple-narrow",
                now: now, timeZone: C3_PREVIEW_ZONE, manual: phase, readerManual: readerManual)
            let matchesLine: Bool = presentation.statusLine == row.text
            let matchesDetail: Bool
            if row.phase == "checked" {
                let routed = remotePresentationManualPhase(isLocal: account.isLocal, manual: phase,
                    readerManual: readerManual, now: now)
                let checked: Bool
                if case .checked(let at) = routed { checked = at == c3PreviewDate("2026-10-12T15:45:00Z") }
                else { checked = false }
                let idle = remotePresentationCard(account, sync: sync, language: row.language, narrow: view == "simple-narrow",
                    now: now, timeZone: C3_PREVIEW_ZONE, manual: .idle)
                let sameTooltip: Bool = presentation.tooltip == idle.tooltip
                let sameAX: Bool = presentation.accessibilityValue == idle.accessibilityValue
                matchesDetail = checked && sameTooltip && sameAX
            } else {
                let noText: Bool = row.text.isEmpty
                let includesText: Bool = presentation.tooltip.contains(row.text)
                matchesDetail = noText || includesText
            }
            let noRetryEN: Bool = !presentation.tooltip.contains("Retry in")
            let noRetryRU: Bool = !presentation.tooltip.contains("Повтор через")
            let keepsSource: Bool = presentation.sourceLine.contains("15:43")
            check(matchesLine && matchesDetail && noRetryEN && noRetryRU && keepsSource,
                  "C3-10 manual scene agrees with C3-A golden " + row.phase + "/" + row.language + "/" + view)
            render("c3-manual-\(row.phase)-\(row.language)-\(view).png", language: row.language, view: view,
                accounts: sceneAccounts(account, view: view), sync: sync, now: now, phase: phase, readerManual: readerManual)
        }
    }
    var localCodex = c3PreviewView(product: "codex", identity: 2, machines: ["mac"])
    localCodex.isLocal = true; localCodex.data.source = nil
    var otherClaude = c3PreviewView(identity: 4, machines: ["desktop"]); otherClaude.data.session = 18
    let remoteCodex = c3PreviewView(product: "codex", identity: 3)
    var sharedCodex = c3PreviewView(product: "codex", identity: 2, machines: ["mac", "vps"])
    sharedCodex.isLocal = true // this Mac is signed in, newest observation is from VPS
    let layouts: [(String, [AccountView])] = [
        ("three", [c3PreviewView(), localCodex, remoteCodex]),
        ("four", [c3PreviewView(), otherClaude, localCodex, remoteCodex]),
        ("two-codex", [localCodex, remoteCodex]),
        ("shared-codex", [sharedCodex])
    ]
    for (name, accounts) in layouts {
        for language in ["ru", "en"] {
            for view in ["simple", "advanced"] {
                render("c3-layout-\(name)-\(language)-\(view).png", language: language, view: view,
                    accounts: accounts, sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW))
            }
            render("c3-history-\(name)-\(language)-advanced.png", language: language, view: "advanced",
                accounts: accounts, sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW), expanded: true)
        }
    }
    let usageOnly = HistorySubscription(product: "codex", title: "Codex",
        usageDays: ["2026-10-12": ["gpt-6.1-sol": DayModelUsage(input: 10000, output: 2000, turns: 3)]], accounts: [])
    for language in ["ru", "en"] {
        render("c5-history-only-product-\(language)-advanced.png", language: language, view: "advanced",
            accounts: [], sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW), expanded: true, subscriptions: [usageOnly])
        let accounts = [c3PreviewView(state: .syncStalled, product: "codex", identity: 11),
                        c3PreviewView(state: .syncStalled, product: "codex", identity: 12, machines: ["desktop"])]
        let sync = ReaderSyncState(phase: .on, warning: language == "ru" ? "Нет связи с GitHub." : "GitHub is unreachable.", lastReadOkAt: nil)
        for view in ["simple", "advanced"] {
            render("c3-actions-two-codex-\(language)-\(view).png", language: language, view: view, accounts: accounts, sync: sync)
        }
    }
    // Additional edge scenes keep source freshness and metric validity aligned
    // with the fixed clock. States 3/5/6 deliberately retain values within V4:
    // §5 dims their body by horizon, independently of the remote state badge.
    for condition in ["stale", "reset", "future-asOf"] {
        var account = c3PreviewView()
        let timestamp: String
        switch condition {
        case "stale":
            let asOf = c3PreviewDate("2026-10-12T15:00:00Z")
            account.state = .stale; account.data.asOf = asOf; account.data.source?.asOf = asOf
            account.data.source?.attemptAt = asOf; account.data.source?.interval = 1800
            account.data.source?.nextAt = c3PreviewDate("2026-10-12T15:30:00Z")
            account.data.source?.freshUntil = c3PreviewDate("2026-10-12T15:50:00Z")
            account.data.source?.lastSeenAt = c3PreviewDate("2026-10-12T15:59:00Z")
            account.data.sessionReset = c3PreviewDate("2026-10-12T19:30:00Z")
            timestamp = "15:00"
            check(C3_PREVIEW_NOW.timeIntervalSince(asOf) > snapshotHorizon(account.data)
                  && ["session", "weekly", "model"].allSatisfy { metricIsStale(account.data, metric: $0, now: C3_PREVIEW_NOW) },
                  "C3-10 coherent stale source exceeds freshness horizon; all gauges dim")
            let kind = remoteAdvancedRowKind(account, metric: "session", now: C3_PREVIEW_NOW)
            check(kind == .stale && remoteAdvancedRowHeight(kind) == 50,
                  "C3-10 coherent stale snapshot uses dimmed 50pt Advanced row")
        case "reset":
            account.data.sessionReset = c3PreviewDate("2026-10-12T15:55:00Z")
            timestamp = "15:43"
            check(account.data.sessionReset! > account.data.asOf! && account.data.sessionReset! <= C3_PREVIEW_NOW
                  && metricIsStale(account.data, metric: "session", now: C3_PREVIEW_NOW)
                  && !metricIsStale(account.data, metric: "weekly", now: C3_PREVIEW_NOW),
                  "C3-10 coherent reset occurred after snapshot; session alone dims")
            check(remoteAdvancedRowKind(account, metric: "session", now: C3_PREVIEW_NOW) == .stale
                  && remoteAdvancedRowKind(account, metric: "weekly", now: C3_PREVIEW_NOW) == .full,
                  "C3-10 coherent reset pauses session row, keeps valid week")
        default:
            let asOf = C3_PREVIEW_NOW.addingTimeInterval(301)
            account.data.asOf = asOf; account.data.source?.asOf = asOf
            account.data.source?.attemptAt = asOf; account.data.source?.futureAsOf = true
            account.data.source?.nextAt = asOf.addingTimeInterval(3600)
            account.data.source?.freshUntil = asOf.addingTimeInterval(4800)
            account.data.source?.lastSeenAt = c3PreviewDate("2026-10-12T15:59:00Z")
            timestamp = "16:05"
            check(!remotePaceTimeValid(account.data, now: C3_PREVIEW_NOW)
                  && ["session", "weekly", "model"].allSatisfy { metricIsStale(account.data, metric: $0, now: C3_PREVIEW_NOW) }
                  && remoteAdvancedRowKind(account, metric: "session", now: C3_PREVIEW_NOW) == .stale,
                  "C3-10 coherent future snapshot exceeds five-minute allowance; pace paused")
        }
        for language in ["ru", "en"] {
            for view in ["simple-narrow", "simple-wide", "advanced"] {
                let p = remotePresentationCard(account, sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW), language: language,
                    narrow: view == "simple-narrow", now: C3_PREVIEW_NOW, timeZone: C3_PREVIEW_ZONE, manual: .idle)
                check(p.sourceLine.contains(timestamp), "C3-10 coherent " + condition + " preserves source timestamp")
                if condition == "stale" {
                    let pace = snapshotWindowPace(used: account.data.session, reset: account.data.sessionReset,
                        windowH: 5, asOf: account.data.asOf, now: C3_PREVIEW_NOW)
                    let limit = PacedLimit(id: "session", name: "", pace: pace, color: 0, used: account.data.session)
                    let row = AdvRow(limit: limit, kind: .stale, credits: nil)
                    let verdict = advVerdict(row, data: account.data, now: C3_PREVIEW_NOW, language: language)
                    check(verdict.hasPrefix(language == "ru" ? "Прогноз на снимке: " : "Snapshot forecast: "),
                          "C3-10 coherent stale Advanced row retains snapshot forecast")
                }
                if condition == "reset" { check(p.sessionDimmed, "C3-10 coherent reset presentation dims session") }
                if condition == "future-asOf" { check(p.paceNotice != nil, "C3-10 coherent future presentation has pace notice") }
                render("c3-data-\(condition)-\(language)-\(view).png", language: language, view: view,
                    accounts: sceneAccounts(account, view: view), sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW))
            }
        }
    }
    for name in ["on", "off", "revoked"] {
        for language in ["ru", "en"] {
            for view in ["simple", "advanced"] {
                let accounts = name == "on" ? [c3PreviewView(), localCodex, remoteCodex] : []
                render("c3-settings-\(name)-\(language)-\(view).png", language: language, view: view,
                    accounts: accounts, sync: ReaderSyncState(phase: name == "on" ? .on : (name == "off" ? .off : .revoked),
                        lastReadOkAt: name == "on" ? C3_PREVIEW_NOW : nil), settings: true)
            }
        }
    }
    // D1 live-run regression: a different calendar day must leave room for the
    // complete date and offline chevron in the158pt Simple card.
    let datedNow = c3PreviewDate("2026-10-29T16:00:00Z")
    let datedSeen = c3PreviewDate("2026-10-28T19:30:00Z")
    for state in [RemoteCardState.offline, .syncStalled] {
        for language in ["ru", "en"] {
            var account = c3PreviewView(state: state)
            account.data.asOf = datedSeen; account.data.source?.asOf = datedSeen
            account.data.source?.attemptAt = datedSeen; account.data.source?.lastSeenAt = datedSeen
            account.data.source?.nextAt = datedSeen.addingTimeInterval(3600)
            account.data.source?.freshUntil = datedSeen.addingTimeInterval(4800)
            account.data.sessionReset = c3PreviewDate("2026-10-29T18:00:00Z")
            account.data.weeklyReset = c3PreviewDate("2026-11-01T07:00:00Z")
            account.data.scoped?.reset = c3PreviewDate("2026-11-02T07:00:00Z")
            let warning = language == "ru" ? "Синхронизация стоит с 28.10 19:30: нет связи с GitHub."
                : "Sync stalled since 28.10 19:30: GitHub is unreachable."
            let sync = ReaderSyncState(phase: .on, warning: state == .syncStalled ? warning : nil,
                                       lastReadOkAt: state == .syncStalled ? nil : datedNow)
            let p = remotePresentationCard(account, sync: sync, language: language, narrow: true,
                now: datedNow, timeZone: C3_PREVIEW_ZONE)
            check(remoteVisibleSourceLine(p, advanced: false).isEmpty
                  && p.sourceLine == (language == "ru" ? "С vps от 28.10" : "From vps on 28.10")
                  && p.tooltip.contains("28.10 19:30") && p.accessibilityValue == p.tooltip,
                  "C3-10 dated narrow source is compact and full timestamp remains in tooltip/AX")
            if state == .offline {
                check(p.statusLine == (language == "ru" ? "vps не на связи с 28.10 ›" : "vps offline since 28.10 ›"),
                      "C3-10 dated offline action retains complete date and chevron")
            }
            render("c3-date-\(state.rawValue)-\(language)-simple-narrow.png", language: language, view: "simple-narrow",
                accounts: sceneAccounts(account, view: "simple-narrow"), sync: sync, now: datedNow)
            if state == .offline {
                var longName = account
                let machine = String(repeating: "w", count: 16)
                longName.machines = [machine]; longName.data.source?.machineName = machine
                longName.data.source?.statusMachineName = machine
                longName.caption = remoteDefaultCaption(longName)
                render("c3-date-5-longname-\(language)-simple-narrow.png", language: language, view: "simple-narrow",
                    accounts: sceneAccounts(longName, view: "simple-narrow"), sync: sync, now: datedNow)
            }
        }
    }
    // D3 uses only the isolated SyncUIState preview; no live sync is constructed.
    for language in ["ru", "en"] {
        let error = language == "ru"
            ? "Не удалось восстановить результат предыдущего запроса к GitHub. Проверьте подключение к сети и повторите вход в настройках синхронизации. Последние полученные данные сохранены на этом компьютере."
            : "Could not recover the result of the previous GitHub request. Check your network connection and sign in again in sync settings. The last received data remains saved on this computer."
        let state = SyncUIState(phase: .on, login: "fixture-account",
            machines: [SyncMachine(name: "mac", os: "macOS", updated: C3_PREVIEW_NOW, isSelf: true),
                       SyncMachine(name: "vps", os: "Linux", updated: C3_PREVIEW_NOW, isSelf: false)],
            lastSync: C3_PREVIEW_NOW, lastError: error, lastErrorAt: c3PreviewDate("2026-10-12T15:38:00Z"))
        render("c3-settings-long-error-\(language)-simple.png", language: language, view: "simple",
            accounts: [c3PreviewView(), localCodex], sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW), settings: true, settingsState: state)
    }
    // §11.13: 32-scalar custom title and a long source name share the real card
    // layout. Only the source name may shorten; the HH:mm source time must survive.
    for language in ["ru", "en"] {
        var account = c3PreviewView()
        account.caption = String((language == "ru" ? "Рабочая подписка для больших задач" : "Work subscription for large tasks").prefix(32))
        let machine = "build-machine-with-an-intentionally-long-source-name"
        account.machines = [machine]; account.data.source?.machineName = machine
        for view in ["simple-narrow", "simple-wide", "advanced"] {
            let p = remotePresentationCard(account, sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW), language: language,
                narrow: view == "simple-narrow", now: C3_PREVIEW_NOW, timeZone: C3_PREVIEW_ZONE, manual: .idle)
            check(p.accessibilityLabel == account.caption && p.sourceLine.contains("15:43"),
                  "C3-10 long caption/source retains full AX label and source time")
            render("c3-long-names-\(language)-\(view).png", language: language, view: view,
                accounts: sceneAccounts(account, view: view), sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW), expanded: view == "advanced")
        }
        let hiddenClaude = c3PreviewView()
        let accounts = [hiddenClaude, localCodex, remoteCodex]
        let hidden: Set<String> = [hiddenClaude.historyKey]
        for view in ["simple", "advanced"] {
            let model = remoteSettingsModel(views: accounts, hidden: hidden, polling: ["claude": false, "codex": true],
                sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW), advanced: view == "advanced", language: language)
            check(model.accounts.contains { $0.historyKey == hiddenClaude.historyKey && !$0.visible }
                  && model.menuProducts.contains("codex"), "C3-10 settings hidden accounts and chooser fixture")
            render("c3-settings-accounts-\(language)-\(view).png", language: language, view: view,
                accounts: accounts, sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW), settings: true, hidden: hidden)
        }
    }
    // D5 regression: both rows in each narrow card show the longest reset value.
    for language in ["ru", "en"] {
        var accounts = [c3PreviewView(), c3PreviewView(product: "codex", identity: 2)]
        for index in accounts.indices {
            accounts[index].data.sessionReset = c3PreviewDate("2026-10-12T15:55:00Z")
            accounts[index].data.weeklyReset = c3PreviewDate("2026-10-12T15:55:00Z")
            check(["session", "weekly"].allSatisfy { metricIsStale(accounts[index].data, metric: $0, now: C3_PREVIEW_NOW) },
                  "C5/D5 both windows reset in narrow " + language)
        }
        render("c5-both-reset-\(language)-simple-narrow.png", language: language, view: "simple-narrow",
            accounts: accounts, sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW))
    }
    // C5 freshness: every card has exactly two source dots. Two wide variants
    // cover all three age colors without inventing a third source.
    func freshnessAccount(product: String, identity: Int, ages: [Double]) -> AccountView {
        var account = c3PreviewView(product: product, identity: identity, machines: ["macbook", "vps"])
        account.sourceReadings = zip(["macbook", "vps"], ages).map { name, age in
            RemoteMachineReading(machineId: "c5-" + name, name: name,
                asOf: C3_PREVIEW_NOW.addingTimeInterval(-age), interval: 1800, isLocal: false)
        }
        let winner = account.sourceReadings.max { $0.asOf! < $1.asOf! }!
        account.data.asOf = winner.asOf; account.data.source?.asOf = winner.asOf
        account.data.source?.machineId = winner.machineId; account.data.source?.machineName = winner.name
        account.data.source?.status = "ok"; account.data.source?.interval = 1800
        account.data.source?.nextAt = winner.asOf?.addingTimeInterval(1800)
        account.data.source?.lastSeenAt = C3_PREVIEW_NOW
        return account
    }
    for language in ["ru", "en"] {
        let timely = freshnessAccount(product: "claude", identity: 91, ages: [60, 2701])
        let old = freshnessAccount(product: "codex", identity: 92, ages: [86401, 60])
        for view in ["simple-narrow", "advanced"] {
            render("c5-freshness-\(language)-\(view).png", language: language, view: view,
                accounts: [timely, old], sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW))
        }
        for (variant, account) in [("late", timely), ("old", old)] {
            render("c5-freshness-\(variant)-\(language)-simple-wide.png", language: language, view: "simple-wide",
                accounts: [account], sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW))
        }
        let header = remoteSourceHeader(timely, now: C3_PREVIEW_NOW, language: language, timeZone: C3_PREVIEW_ZONE)
        check(header.sources.map { $0.tone } == [.fresh, .late], "C5-08 preview has independent green/orange sources")
        check(remoteSourceHeader(old, now: C3_PREVIEW_NOW, language: language, timeZone: C3_PREVIEW_ZONE)
            .sources.map { $0.tone } == [.old, .fresh], "C5-08 preview includes red and retains two sources")
    }
    var solo = c3PreviewView(product: "codex", identity: 93, machines: ["macbook"])
    solo.isLocal = true; solo.data.source = nil
    solo.sourceReadings = [RemoteMachineReading(machineId: "mac", name: "macbook",
        asOf: solo.data.asOf, interval: 1800, isLocal: true)]
    render("c5-freshness-solo-ru-simple-wide.png", language: "ru", view: "simple-wide", accounts: [solo], sync: ReaderSyncState(phase: .off))
    check(written == 209, "C3-10 209 actual AppKit matrix PNGs saved")
    return written
}

/// Independent output checks, called after legacy and C3 renders and final manifest.
/// Returns failed checks; the callback also integrates into the subscription checks.
func c3VerifyPreviewManifest(previewDir: URL, files: [String], check: (Bool, String) -> Void) -> Int {
    var failures = 0
    func expect(_ condition: Bool, _ message: String) {
        if !condition { failures += 1 }
        check(condition, "C3-10 " + message)
    }
    let states = ["1", "2", "3a", "3b", "4", "5", "6", "7-off", "7-revoked"]
    let languages = ["ru", "en"]
    let views = ["simple-narrow", "simple-wide", "advanced"]
    var expected = Set<String>()
    for state in states {
        for language in languages {
            for view in views { expected.insert("c3-\(state)-\(language)-\(view).png") }
            for theme in ["dark", "light"] { expected.insert("c3-tray-\(state)-\(language)-\(theme).png") }
        }
    }
    for phase in ["reading", "checked", "cooldown", "failed", "pollAllowed"] {
        for language in languages {
            for view in views { expected.insert("c3-manual-\(phase)-\(language)-\(view).png") }
        }
    }
    for layout in ["three", "four", "two-codex", "shared-codex"] {
        for language in languages {
            for view in ["simple", "advanced"] { expected.insert("c3-layout-\(layout)-\(language)-\(view).png") }
            expected.insert("c3-history-\(layout)-\(language)-advanced.png")
        }
    }
    for condition in ["stale", "reset", "future-asOf"] {
        for language in languages {
            for view in views { expected.insert("c3-data-\(condition)-\(language)-\(view).png") }
        }
    }
    for phase in ["on", "off", "revoked"] {
        for language in languages {
            for view in ["simple", "advanced"] { expected.insert("c3-settings-\(phase)-\(language)-\(view).png") }
        }
    }
    for language in languages {
        expected.insert("c5-both-reset-\(language)-simple-narrow.png")
        for state in [5, 6] { expected.insert("c3-date-\(state)-\(language)-simple-narrow.png") }
        expected.insert("c3-date-5-longname-\(language)-simple-narrow.png")
        expected.insert("c3-settings-long-error-\(language)-simple.png")
        for view in views { expected.insert("c3-long-names-\(language)-\(view).png") }
        for view in ["simple", "advanced"] { expected.insert("c3-settings-accounts-\(language)-\(view).png") }
        expected.insert("c5-history-only-product-\(language)-advanced.png")
        for view in ["simple", "advanced"] { expected.insert("c3-actions-two-codex-\(language)-\(view).png") }
    }
    expected.insert("c5-freshness-solo-ru-simple-wide.png")
    for language in languages {
        for view in ["simple-narrow", "advanced"] { expected.insert("c5-freshness-\(language)-\(view).png") }
        for variant in ["late", "old"] { expected.insert("c5-freshness-\(variant)-\(language)-simple-wide.png") }
    }
    expected.formUnion(["c5-26-advanced-ru.png", "c5-26-advanced-en.png",
        "c5-26-one-subscription-ru.png", "c5-26-long-labels-ru.png"])
    let registered = Set(files)
    expect(expected.count == 213, "matrix has 213 specified scenes")
    expect(expected.isSubset(of: registered), "complete V5/manual/layout/history/data/tray/settings matrix")
    expect(files.count == registered.count, "registered filenames are unique")
    expect(files.allSatisfy { !$0.isEmpty && URL(fileURLWithPath: $0).lastPathComponent == $0 && $0.hasSuffix(".png") },
           "registered PNG paths remain inside previewDir")
    do {
        let data = try Data(contentsOf: previewDir.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(C3PreviewManifest.self, from: data)
        let names = manifest.files.map { $0.filename }
        expect(names == registered.sorted(), "manifest contains only this run, sorted with no duplicates")
        for entry in manifest.files {
            guard registered.contains(entry.filename), URL(fileURLWithPath: entry.filename).lastPathComponent == entry.filename else {
                expect(false, "manifest contains an unregistered or unsafe filename"); continue
            }
            let png = try Data(contentsOf: previewDir.appendingPathComponent(entry.filename))
            expect(Array(png.prefix(8)) == [137, 80, 78, 71, 13, 10, 26, 10], "PNG signature " + entry.filename)
            let sha = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            expect(entry.sha256 == sha, "SHA256 " + entry.filename)
            let source = CGImageSourceCreateWithData(png as CFData, nil)
            let image = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            expect(image.map { $0.width > 0 && $0.height > 0 } ?? false, "readable nonempty PNG " + entry.filename)
        }
    } catch {
        expect(false, "manifest/PNG verification: " + error.localizedDescription)
    }
    return failures
}

private struct K346WeeklyPanelFixture {
    let beforeReset = C3_PREVIEW_NOW
    let empty = LimitData(present: false)
    var afterReset: Date { beforeReset.addingTimeInterval(120) }
    var initial: LimitData {
        LimitData(weekly: 47, weeklyReset: beforeReset.addingTimeInterval(60), asOf: beforeReset, apiFresh: true)
    }
    var refreshed: LimitData {
        LimitData(weekly: 51, weeklyReset: afterReset.addingTimeInterval(86_400), asOf: afterReset, apiFresh: true)
    }

    func scene<T>(_ data: LimitData, now: Date, count: Int = 1, _ body: () -> T) -> T {
        let views = (0..<count).map { index -> AccountView in
            var view = c3PreviewView(identity: index, machines: ["mac"])
            view.data = data; view.isLocal = true; view.caption = ""; view.historyKey = "l:k346-\(index)"
            return view
        }
        let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
        let frame = RemoteAccountFrame(now: now, sync: sync,
            allViews: views, visibleViews: views, displayedViews: views)
        return withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle, body: body)
    }
}

func k346WeeklyPanelHeightCheck(_ check: (Bool, String) -> Void) {
    let fixture = K346WeeklyPanelFixture()
    let before = fixture.scene(fixture.initial, now: fixture.beforeReset) { panelMainHeight(fixture.initial, fixture.empty) }
    let expired = fixture.scene(fixture.initial, now: fixture.afterReset) { panelMainHeight(fixture.initial, fixture.empty) }
    let recovered = fixture.scene(fixture.refreshed, now: fixture.afterReset) { panelMainHeight(fixture.refreshed, fixture.empty) }
    check([before, expired, recovered] == [302, 317, 302],
          "K346-37 Simple panel grows at the weekly reset without a response and compacts after a fresh reading")
}

private func k346OpenPanelChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K346 open Simple panel height")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    var preferences = saved
    preferences["advanced"] = false
    preferences["monitor_claude"] = true; preferences["monitor_codex"] = false
    defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }

    let controller = PanelController(), window = controller.panel, fixture = K346WeeklyPanelFixture()
    window.isReleasedWhenClosed = false
    defer { window.close() }
    guard let visible = NSScreen.main?.visibleFrame else {
        check(false, "K346-39 no screen for the open Simple panel")
        check(false, "K346-40 no screen for the screen-clamped panel")
        return
    }
    window.setFrame(CGRect(x: visible.minX + 20, y: visible.minY + 20, width: PANEL_W,
                           height: min(290, visible.height - 24)), display: false)
    window.orderFrontRegardless()
    guard window.isVisible, let screen = window.screen else {
        check(false, "K346-39 the fixture panel is not visible on a screen")
        check(false, "K346-40 the fixture panel is not visible on a screen")
        return
    }
    let screenFrame = screen.visibleFrame
    let screenCap = screenFrame.height - 24
    func heightMatches(_ needed: CGFloat) -> Bool {
        abs(window.frame.height - min(needed, screenCap)) <= 0.5
    }
    let before = fixture.scene(fixture.initial, now: fixture.beforeReset) {
        controller.update(claude: fixture.initial, codex: fixture.empty, interval: 1800, updated: fixture.beforeReset)
        return heightMatches(302)
    }
    let expired = fixture.scene(fixture.initial, now: fixture.afterReset) {
        controller.refreshContentLayout()
        return heightMatches(317) && controller.view.claude.asOf == fixture.beforeReset
    }
    let recovered = fixture.scene(fixture.refreshed, now: fixture.afterReset) {
        controller.update(claude: fixture.refreshed, codex: fixture.empty, interval: 1800, updated: fixture.afterReset)
        return heightMatches(302) && controller.view.claude.asOf == fixture.afterReset
    }
    check(before && expired && recovered, "K346-39 open Simple panel resizes on the reset tick and on the next quota update")

    struct LayoutSnapshot {
        let frame: CGRect
        let rawHeight: CGFloat
        let target: CGFloat
        let delta: CGFloat
        let visible: Bool
        let mainMode: Bool
        let wouldResize: Bool
        let windowScreenCap: CGFloat?
        let effectiveScreenCap: CGFloat?
        let visibleFrame: CGRect?
        let screenFrame: CGRect?
        let screenScale: CGFloat?
        let windowScale: CGFloat
        let screenCount: Int
    }
    struct RepaintSnapshot {
        let initialFrame: CGRect
        let positioned: CGRect
        let before: CGRect
        let positioningAccepted: Bool
        var dirtyAfterClear: Bool? = nil
        var beforeRefresh: LayoutSnapshot? = nil
        var afterRefresh: LayoutSnapshot? = nil
        var frameUnchanged: Bool? = nil
        var dirtyAfter: Bool? = nil

        var passed: Bool {
            let unchanged: Bool = frameUnchanged == true
            return positioningAccepted && unchanged
        }
    }
    struct ClampSnapshot {
        let beforeRefresh: LayoutSnapshot
        let afterRefresh: LayoutSnapshot
        let rawHeight: CGFloat
        let testTarget: CGFloat
        let overflow: Bool
        let heightOK: Bool
        let repaintAttempted: Bool
        let repaint: RepaintSnapshot?
    }
    func layoutSnapshot(frame: CGRect) -> LayoutSnapshot {
        let currentScreen: NSScreen? = window.screen
        let visibleFrame: CGRect? = currentScreen?.visibleFrame
        let currentScreenFrame: CGRect? = currentScreen?.frame
        let screenScale: CGFloat? = currentScreen?.backingScaleFactor
        let windowScale: CGFloat = window.backingScaleFactor
        let screenCount: Int = NSScreen.screens.count
        let windowScreenCap: CGFloat? = visibleFrame.map { (frame: CGRect) -> CGFloat in frame.height - 24 }
        // Mirror screenClampedContentHeight's fallback for the diagnostic target.
        let effectiveFrame: CGRect? = visibleFrame ?? NSScreen.main?.visibleFrame
        let effectiveCap: CGFloat? = effectiveFrame.map { (frame: CGRect) -> CGFloat in frame.height - 24 }
        let visible: Bool = window.isVisible
        let mainMode: Bool = controller.view.mode == .main
        let rawHeight: CGFloat = mainPanelHeight(controller.view.claude, controller.view.codex)
        let target: CGFloat = min(rawHeight, effectiveCap ?? rawHeight)
        let delta: CGFloat = abs(frame.height - target)
        let exceedsTolerance: Bool = delta > 0.5
        let wouldResize: Bool = visible && mainMode && exceedsTolerance
        return LayoutSnapshot(frame: frame, rawHeight: rawHeight, target: target, delta: delta,
            visible: visible, mainMode: mainMode, wouldResize: wouldResize,
            windowScreenCap: windowScreenCap, effectiveScreenCap: effectiveCap, visibleFrame: visibleFrame,
            screenFrame: currentScreenFrame, screenScale: screenScale, windowScale: windowScale,
            screenCount: screenCount)
    }
    func repaintsWithoutResizing() -> RepaintSnapshot {
        // resizeToContent anchors the bottom at least 8pt above the visible frame.
        // At 4pt a redundant call moves the panel even when the height is unchanged.
        let initialFrame: CGRect = window.frame
        var positioned: CGRect = initialFrame
        positioned.origin.y = screenFrame.minY + 4
        window.setFrame(positioned, display: false)
        let before: CGRect = window.frame
        let positioningAccepted: Bool = abs(before.minY - positioned.minY) <= 0.5
        var snapshot = RepaintSnapshot(initialFrame: initialFrame, positioned: positioned, before: before,
            positioningAccepted: positioningAccepted)
        if !positioningAccepted {
            snapshot.beforeRefresh = layoutSnapshot(frame: before)
            return snapshot
        }
        controller.view.needsDisplay = false
        let dirtyAfterClear: Bool = controller.view.needsDisplay
        let beforeRefresh: LayoutSnapshot = layoutSnapshot(frame: window.frame)
        controller.refreshContentLayout()
        let after: CGRect = window.frame
        let dirtyAfter: Bool = controller.view.needsDisplay
        let frameUnchanged: Bool = after == before
        let afterRefresh: LayoutSnapshot = layoutSnapshot(frame: after)
        snapshot.dirtyAfterClear = dirtyAfterClear
        snapshot.beforeRefresh = beforeRefresh
        snapshot.afterRefresh = afterRefresh
        snapshot.frameUnchanged = frameUnchanged
        snapshot.dirtyAfter = dirtyAfter
        return snapshot
    }

    let sameHeightSnapshot: RepaintSnapshot = fixture.scene(fixture.refreshed, now: fixture.afterReset) { () -> RepaintSnapshot in
        repaintsWithoutResizing()
    }
    let sameHeight: Bool = sameHeightSnapshot.passed
    let count = 2 * (Int(ceil(screenFrame.height / 180)) + 1)
    let clampSnapshot: ClampSnapshot = fixture.scene(fixture.refreshed, now: fixture.afterReset, count: count) { () -> ClampSnapshot in
        let rawHeight: CGFloat = mainPanelHeight(fixture.refreshed, fixture.empty)
        let beforeRefresh: LayoutSnapshot = layoutSnapshot(frame: window.frame)
        controller.refreshContentLayout()
        let after: CGRect = window.frame
        let overflow: Bool = rawHeight > screenCap + 0.5
        let testTarget: CGFloat = min(rawHeight, screenCap)
        let heightOK: Bool = abs(after.height - testTarget) <= 0.5
        let afterRefresh: LayoutSnapshot = layoutSnapshot(frame: after)
        let repaintAttempted: Bool = overflow && heightOK
        let repaint: RepaintSnapshot? = repaintAttempted ? repaintsWithoutResizing() : nil
        return ClampSnapshot(beforeRefresh: beforeRefresh, afterRefresh: afterRefresh,
            rawHeight: rawHeight, testTarget: testTarget, overflow: overflow, heightOK: heightOK,
            repaintAttempted: repaintAttempted, repaint: repaint)
    }
    let repaintPassed: Bool = clampSnapshot.repaint?.passed == true
    let clamped: Bool = clampSnapshot.overflow && clampSnapshot.heightOK && repaintPassed

    if !sameHeight || !clamped {
        func valueText<T>(_ value: T?) -> String {
            guard let value: T = value else { return "n/a" }
            return "\(value)"
        }
        func rectText(_ rect: CGRect?) -> String {
            guard let rect: CGRect = rect else { return "n/a" }
            let origin: String = "x=\(rect.origin.x) y=\(rect.origin.y)"
            let size: String = "width=\(rect.width) height=\(rect.height)"
            return "(\(origin) \(size))"
        }
        func printLayout(_ phase: String, _ step: String, _ snapshot: LayoutSnapshot?) {
            let prefix: String = "DIAG K346-40 \(phase) \(step)"
            guard let snapshot: LayoutSnapshot = snapshot else {
                print("\(prefix) n/a")
                return
            }
            let height: String = "rawHeight=\(snapshot.rawHeight) screenCap=\(screenCap) target=\(snapshot.target) delta=\(snapshot.delta)"
            let caps: String = "windowScreenCap=\(valueText(snapshot.windowScreenCap)) effectiveScreenCap=\(valueText(snapshot.effectiveScreenCap))"
            let flags: String = "visible=\(snapshot.visible) mainMode=\(snapshot.mainMode) wouldResize=\(snapshot.wouldResize)"
            print("\(prefix) frame=\(rectText(snapshot.frame)) \(height) \(caps) \(flags)")
            let screenFrames: String = "visibleFrame=\(rectText(snapshot.visibleFrame)) screenFrame=\(rectText(snapshot.screenFrame))"
            let scales: String = "screenBackingScaleFactor=\(valueText(snapshot.screenScale)) backingScaleFactor=\(snapshot.windowScale)"
            print("\(prefix) \(screenFrames) \(scales) screenCount=\(snapshot.screenCount)")
        }
        func printRepaint(_ phase: String, _ snapshot: RepaintSnapshot?) {
            let positioning: String = valueText(snapshot?.positioningAccepted)
            let refreshAttempted: Bool = snapshot?.afterRefresh != nil
            let unchanged: String = valueText(snapshot?.frameUnchanged)
            let dirtyAfter: String = valueText(snapshot?.dirtyAfter)
            let positioningFlags: String = "positioningAccepted=\(positioning) refreshAttempted=\(refreshAttempted)"
            print("DIAG K346-40 \(phase) repaint \(positioningFlags) frameUnchanged=\(unchanged) dirtyAfter=\(dirtyAfter)")
            let initial: String = rectText(snapshot?.initialFrame)
            let positioned: String = rectText(snapshot?.positioned)
            let before: String = rectText(snapshot?.before)
            let after: String = rectText(snapshot?.afterRefresh?.frame)
            print("DIAG K346-40 \(phase) frames prePosition=\(initial) positioned=\(positioned) before=\(before) after=\(after)")
            let dirtyAfterClear: String = valueText(snapshot?.dirtyAfterClear)
            print("DIAG K346-40 \(phase) needsDisplay afterClear=\(dirtyAfterClear) afterRefresh=\(dirtyAfter)")
            printLayout(phase, "beforeRepaintRefresh", snapshot?.beforeRefresh)
            printLayout(phase, "afterRepaintRefresh", snapshot?.afterRefresh)
        }
        let screenCount: Int = NSScreen.screens.count
        let level: String = "\(window.level.rawValue)"
        let wantsLayer: Bool = controller.view.wantsLayer
        let hasLayer: Bool = controller.view.layer != nil
        let os: String = ProcessInfo.processInfo.operatingSystemVersionString
        let layerFlags: String = "wantsLayer=\(wantsLayer) hasLayer=\(hasLayer)"
        print("DIAG K346-40 context screenCount=\(screenCount) windowLevel=\(level) \(layerFlags) os=\(os)")
        print("DIAG K346-40 sameHeight pass=\(sameHeight) overflow=n/a heightOK=n/a repaintAttempted=true")
        printRepaint("sameHeight", sameHeightSnapshot)
        let clampFlags: String = "overflow=\(clampSnapshot.overflow) heightOK=\(clampSnapshot.heightOK)"
        let attempted: Bool = clampSnapshot.repaintAttempted
        print("DIAG K346-40 clamped pass=\(clamped) \(clampFlags) repaintAttempted=\(attempted)")
        let clampHeights: String = "rawHeight=\(clampSnapshot.rawHeight) screenCap=\(screenCap) target=\(clampSnapshot.testTarget)"
        print("DIAG K346-40 clamped heightCheck \(clampHeights)")
        printLayout("clamped", "beforeInitialRefresh", clampSnapshot.beforeRefresh)
        printLayout("clamped", "afterInitialRefresh", clampSnapshot.afterRefresh)
        printRepaint("clamped", clampSnapshot.repaint)
    }
    check(sameHeight && clamped, "K346-40 unchanged and screen-clamped panel heights do not resize the open panel again")
}

private func k346SettingsSync(machineCount: Int, now: Date) -> SyncUIState {
    let machines = (0..<machineCount).map { (index: Int) -> SyncMachine in
        SyncMachine(name: "fixture-\(index)", os: "Test", updated: now, isSelf: index == 0)
    }
    return SyncUIState(phase: .on, login: "fixture", machines: machines, lastSync: now)
}

private func k346SettingsHeight(views: [AccountView], now: Date) -> CGFloat {
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    let frame = RemoteAccountFrame(now: now, sync: sync,
        allViews: views, visibleViews: views, displayedViews: views)
    return withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) { () -> CGFloat in
        settingsTotalHeight(AboutState())
    }
}

func k346PublishedMachineSettingsHeight(_ ui: SyncUIState, now: Date) -> CGFloat {
    let saved = SYNC_PREVIEW
    SYNC_PREVIEW = ui
    defer { SYNC_PREVIEW = saved }
    return k346SettingsHeight(views: [], now: now)
}

func k346SettingsHeightCheck(_ check: (Bool, String) -> Void) {
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain), savedSync = SYNC_PREVIEW
    var prefs = saved
    prefs["advanced"] = true
    prefs["hiddenAccounts"] = [String]()
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    let now: Date = C3_PREVIEW_NOW
    let views = [c3PreviewView(), c3PreviewView(product: "codex", identity: 2)]
    func height(_ machineCount: Int) -> CGFloat {
        SYNC_PREVIEW = k346SettingsSync(machineCount: machineCount, now: now)
        return k346SettingsHeight(views: views, now: now)
    }
    let two: CGFloat = height(2)
    let three: CGFloat = height(3)
    let four: CGFloat = height(4)
    SYNC_PREVIEW = savedSync
    defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
    let screenCap: CGFloat = 897 - 24
    let heightStepsMatch: Bool = three - two == 30 && four - three == 30
    let threeExcess: CGFloat = max(0, three - screenCap)
    let fourExcess: CGFloat = max(0, four - screenCap)
    let fits: Bool = three == 866 && threeExcess == 0
    let overflows: Bool = four == 896 && fourExcess == 23
    check(heightStepsMatch && fits && overflows,
          "K346-48 Settings grows by 30pt per machine; on a 897pt screen three fit and four overflow by 23pt")
}

private func k346OpenSettingsChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K346 open Settings layout and scrolling")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    defer {
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    var prefs = saved
    prefs["advanced"] = false
    prefs["monitor_claude"] = true
    prefs["monitor_codex"] = true
    prefs["hiddenAccounts"] = [String]()
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)

    let now: Date = Date()
    let controller = PanelController()
    let view = controller.view, window = controller.panel
    window.isReleasedWhenClosed = false
    defer { window.close() }
    guard let physicalScreen = NSScreen.main, let screenClass = object_getClass(physicalScreen) else {
        check(false, "K346-49 no screen for the open Settings panel")
        return
    }
    // The live controller still measures and resizes. Give it the same work area
    // on every Mac, and keep WindowServer constraints on other windows intact.
    let origin: CGPoint = physicalScreen.visibleFrame.origin
    let visible = CGRect(origin: origin, size: CGSize(width: 1200, height: 897))
    let visibleSelector = NSSelectorFromString("visibleFrame")
    let constrainSelector = NSSelectorFromString("constrainFrameRect:toScreen:")
    guard let visibleMethod = class_getInstanceMethod(screenClass, visibleSelector),
          let constrainMethod = class_getInstanceMethod(LimitsPanelWindow.self, constrainSelector)
    else {
        check(false, "K346-49 could not install the fixed Settings screen fixture")
        return
    }
    typealias ConstrainFrame = @convention(c) (NSWindow, Selector, CGRect, NSScreen?) -> CGRect
    let originalConstrain = unsafeBitCast(method_getImplementation(constrainMethod), to: ConstrainFrame.self)
    let limitFrame: @convention(block) (NSScreen) -> CGRect = { (_: NSScreen) -> CGRect in visible }
    let constrain: @convention(block) (NSWindow, CGRect, NSScreen?) -> CGRect = {
        (candidate: NSWindow, frame: CGRect, screen: NSScreen?) -> CGRect in
        if candidate === window { return frame }
        return originalConstrain(candidate, constrainSelector, frame, screen)
    }
    let visibleIMP = imp_implementationWithBlock(limitFrame)
    let constrainIMP = imp_implementationWithBlock(constrain)
    let savedVisible = method_setImplementation(visibleMethod, visibleIMP)
    let savedConstrain = method_setImplementation(constrainMethod, constrainIMP)
    defer {
        method_setImplementation(constrainMethod, savedConstrain)
        method_setImplementation(visibleMethod, savedVisible)
        _ = imp_removeBlock(constrainIMP)
        _ = imp_removeBlock(visibleIMP)
    }
    let empty = LimitData(present: false)
    view.claude = empty; view.codex = empty
    REMOTE_ACCOUNT_VIEWS_PREVIEW = []
    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: now)
    let oneHeight: CGFloat = k346SettingsHeight(views: [], now: now)
    view.setMode(.settings)
    var start: CGRect = window.frame
    start.origin = CGPoint(x: visible.minX + 20, y: visible.minY + 20)
    window.setFrame(start, display: false)
    window.orderFrontRegardless()
    guard window.isVisible, let screenFrame = window.screen?.visibleFrame, screenFrame == visible else {
        check(false, "K346-49 the Settings panel does not see the fixed screen fixture")
        return
    }
    let screenCap: CGFloat = screenFrame.height - 24
    func heightMatches(_ content: CGFloat) -> Bool {
        let target: CGFloat = min(content, screenCap)
        return abs(window.frame.height - target) <= 0.5
    }
    func refreshMachines(_ count: Int) {
        SYNC_PREVIEW = k346SettingsSync(machineCount: count, now: now)
        controller.refreshContentLayout()
    }
    func frameStaysPut() -> Bool {
        var positioned: CGRect = window.frame
        positioned.origin.y = screenFrame.minY + 4
        window.setFrame(positioned, display: false)
        let before: CGRect = window.frame
        let positioningAccepted: Bool = abs(before.minY - positioned.minY) <= 0.5
        guard positioningAccepted else { return false }
        controller.refreshContentLayout()
        return window.frame == before
    }
    func drawFixture() -> Bool {
        let bounds: CGRect = view.bounds
        let width: Int = Int(ceil(bounds.width))
        let height: Int = Int(ceil(bounds.height))
        guard let ctx = bitmapContext(width, height) else { return false }
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.current = previous }
        view.draw(bounds)
        return true
    }
    func hasScroller() -> Bool {
        view.subviews.contains { (subview: NSView) -> Bool in subview is NSScroller && !subview.isHidden }
    }
    func accountRows() -> Set<String> {
        let ids = view.hits.compactMap { (hit: Hit) -> String? in
            hit.id.hasPrefix("accountvisible:") ? hit.id : nil
        }
        return Set(ids)
    }

    refreshMachines(1)
    let before: CGFloat = window.frame.height
    let originalFits: Bool = heightMatches(oneHeight)
    refreshMachines(2)
    let twoHeight: CGFloat = oneHeight + 30
    let grew: Bool = window.frame.height > before + 0.5 && heightMatches(twoHeight)
    refreshMachines(1)
    let shrank: Bool = abs(window.frame.height - before) <= 0.5 && heightMatches(oneHeight)
    check(originalFits && grew && shrank, "K346-49 the open Settings panel grows and shrinks when a machine is added and removed")

    let normalStable: Bool = frameStaysPut()
    let additional: Int = max(3, Int(ceil((screenCap - oneHeight) / 30)) + 1)
    let tallHeight: CGFloat = oneHeight + CGFloat(additional) * 30
    refreshMachines(1 + additional)
    let tallOverflows: Bool = tallHeight > screenCap
    let reachedCap: Bool = heightMatches(tallHeight)
    let cappedStable: Bool = frameStaysPut()
    check(normalStable && tallOverflows && reachedCap && cappedStable,
          "K346-50 Settings preserves the open frame at the same height, including at the screen cap")

    // No injected account list here: measurement must use the open view's data.
    REMOTE_ACCOUNT_VIEWS_PREVIEW = nil
    view.claude = LimitData(weekly: 47, asOf: now)
    refreshMachines(1)
    let measuredViewData: Bool = heightMatches(oneHeight + 36)
    controller.refreshContentLayout() // At the measured height, leave the prepared frame for the next draw.
    view.codex = LimitData(weekly: 39, asOf: now)
    let drewMeasured: Bool = drawFixture()
    let measuredRows: Set<String> = ["accountvisible:claude|l:legacy"]
    let firstRowsMatch: Bool = accountRows() == measuredRows
    let drewNew: Bool = drawFixture()
    let newRows: Set<String> = ["accountvisible:claude|l:legacy", "accountvisible:codex|l:legacy"]
    let secondRowsMatch: Bool = accountRows() == newRows
    check(measuredViewData && drewMeasured && firstRowsMatch && drewNew && secondRowsMatch,
          "K346-51 Settings draws the measured account frame once, then captures the changed accounts")

    let stalled = c3PreviewView(state: .syncStalled)
    REMOTE_ACCOUNT_VIEWS_PREVIEW = [stalled]
    var tallSync = k346SettingsSync(machineCount: 28, now: now)
    tallSync.lastSync = now.addingTimeInterval(-7200)
    SYNC_PREVIEW = tallSync
    let scrollHeight: CGFloat = k346SettingsHeight(views: [stalled], now: now)
    func githubHit() -> Hit? {
        view.hits.first { (hit: Hit) -> Bool in hit.id == "sync:logout" }
    }
    func openAndScroll() -> Bool {
        view.setMode(.main)
        guard drawFixture() else { return false }
        let buttons = view.subviews.compactMap { (subview: NSView) -> NSButton? in subview as? NSButton }
        guard let action = buttons.first(where: { (button: NSButton) -> Bool in
            button.identifier?.rawValue == "syncsettings:claude"
        }), action.isEnabled, !action.isHidden else { return false }
        action.performClick(nil)
        guard view.mode == .settings, drawFixture(), let beforeHit = githubHit() else { return false }
        let firstScroll: CGFloat = view.mainScroll
        let revealed: Bool = firstScroll > 0 && view.bounds.contains(beforeHit.rect)
        guard let cgEvent = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
            wheelCount: 1, wheel1: 32, wheel2: 0, wheel3: 0),
              let wheel = NSEvent(cgEvent: cgEvent) else { return false }
        view.scrollWheel(with: wheel)
        let scrolled: CGFloat = view.mainScroll
        guard drawFixture(), let afterHit = githubHit() else { return false }
        let moved: Bool = abs(scrolled - firstScroll) > 0.5
        let offsetDifference: CGFloat = afterHit.rect.minY - beforeHit.rect.minY
        let hitFollowedWheel: Bool = abs(offsetDifference - (scrolled - firstScroll)) <= 0.5
        return revealed && moved && hitFollowedWheel
    }
    let userPathWorks: Bool = openAndScroll()
    let expectedExcess: CGFloat = scrollHeight - screenCap
    view.mainScroll = scrollHeight
    let overflowDrawn: Bool = drawFixture()
    let overflowScrollMatches: Bool = view.mainScroll == expectedExcess && hasScroller()
    REMOTE_ACCOUNT_VIEWS_PREVIEW = []
    refreshMachines(1)
    // Simulate a drawing pass during a resize lag: the content still fits the screen.
    var undersized: CGRect = window.frame
    undersized.size.height = oneHeight - 8
    window.setFrame(undersized, display: false)
    view.mainScroll = 20
    let fitsScreen: Bool = oneHeight <= screenCap
    let isUndersized: Bool = view.bounds.height < oneHeight
    let fittingDrawn: Bool = drawFixture()
    let fittingScrollMatches: Bool = view.mainScroll == 0 && !hasScroller()
    let fittingState: Bool = fitsScreen && isUndersized && fittingDrawn && fittingScrollMatches
    check(userPathWorks && overflowDrawn && overflowScrollMatches && fittingState,
          "K346-52 the GitHub action reveals its Settings block, wheel input moves it and scroll respects the screen")
}

private func renderK346QuotaPreviews(previewDir: URL, k345Directory: URL, check: (Bool, String) -> Void) {
    let directory = previewDir.deletingLastPathComponent().appendingPathComponent("ccl-k346-previews", isDirectory: true)
    check(directory.deletingLastPathComponent().standardizedFileURL == k345Directory.deletingLastPathComponent().standardizedFileURL,
          "K346-38 K346 and K345 previews are siblings under the same output base")
    let directoryReady = (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }

    let now = C3_PREVIEW_NOW, empty = LimitData(present: false)
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    var claude = c3PreviewView()
    claude.data.session = 23; claude.data.weekly = 47; claude.data.scoped?.percent = 55
    claude.data.resetCredits = nil // K346 covers the unknown-credit, window-only Claude rows.
    var claudeWeekOnly = claude
    claudeWeekOnly.data.session = nil; claudeWeekOnly.data.sessionReset = nil
    var codex = c3PreviewView(product: "codex", identity: 2, machines: ["mac"])
    codex.isLocal = true; codex.caption = ""; codex.data.source = nil; codex.data.session = 23

    func render(_ name: String, language: String, advanced: Bool, views: [AccountView]) {
        AppKitSelfTestWatchdog.shared.begin("K346 " + name)
        var preferences = saved
        preferences["lang"] = language; preferences["advanced"] = advanced
        preferences["advHistExpanded"] = false; preferences["advHistProduct"] = "claude"
        preferences["monitor_claude"] = true; preferences["monitor_codex"] = views.count == 2
        preferences["autoPoll"] = true; preferences["interval"] = 1800
        preferences["productSubscriptionUSD"] = [String: Double]()
        preferences["accountSubscriptionUSD"] = [String: Double]()
        defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
        var frame = RemoteAccountFrame(now: now, sync: sync,
            allViews: views, visibleViews: views, displayedViews: views)
        frame.subscriptions = historySubscriptions(views: views, index: historyPreviewIndex(views), now: now, language: language)

        let ok = withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) { () -> Bool in
            let height = mainPanelHeight(empty, empty), width = Int(PANEL_W * 2)
            guard directoryReady, height.isFinite, height > 0 else { return false }
            let pixelsHigh = Int(ceil(height * 2))
            guard let ctx = bitmapContext(width, pixelsHigh) else { return false }
            ctx.scaleBy(x: 2, y: 2)
            let size = CGSize(width: PANEL_W, height: height)
            if advanced {
                let expectedUsage: [Double] = views[0].data.session.map { (session: Double) -> [Double] in
                    [session, 55, 47]
                } ?? [55, 47]
                let cards = advCards(empty, empty)
                guard cards.count == 1, let card = cards.first, card.product == "claude" else { return false }
                let drawnUsage = card.rows.compactMap { (row: AdvRow) -> Double? in row.limit?.used }
                let usageMatches: Bool = drawnUsage == expectedUsage
                let rowCountMatches: Bool = card.rows.count == expectedUsage.count
                guard usageMatches, rowCountMatches else { return false }
                var drawnCards: [AdvancedDrawElement] = []
                _ = drawAdvanced(ctx, size: size, claude: empty, codex: empty, interval: 1800, updated: now,
                    record: { if $0.id.hasPrefix("card:") { drawnCards.append($0) } })
                let drawnIDs = drawnCards.map { (element: AdvancedDrawElement) -> String in element.id }
                let heightMatches: Bool = drawnCards.first?.rect.height == card.height
                guard drawnIDs == ["card:0"], heightMatches else { return false }
            } else {
                let hits = drawPanel(ctx, size: size, claude: empty, codex: empty, interval: 1800, updated: now)
                let layout = remoteSimplePanelLayout(views: views, now: now)
                let expectedHeights = views.map { (view: AccountView) -> CGFloat in
                    view.data.session == nil ? 183 : 198
                }
                let cardHeights = layout.cards.map { (card: CGRect) -> CGFloat in card.height }
                guard cardHeights == expectedHeights else { return false }
                let hitsMatch: Bool = zip(views, layout.cards).allSatisfy { (pair: (AccountView, CGRect)) -> Bool in
                    let (view, slot) = pair
                    let rect = CGRect(x: slot.minX, y: height - slot.maxY, width: slot.width, height: slot.height)
                    let expectedID = "open:" + remoteCardActionURL(product: view.product)
                    return hits.contains { (hit: Hit) -> Bool in hit.id == expectedID && hit.rect == rect }
                }
                guard hitsMatch else { return false }
            }
            guard let image = ctx.makeImage(), image.width == width, image.height == pixelsHigh,
                  let destination = CGImageDestinationCreateWithURL(directory.appendingPathComponent(name) as CFURL,
                      "public.png" as CFString, 1, nil) else { return false }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination)
        }
        check(ok, "K346-PNG " + name)
    }
    for language in ["ru", "en"] {
        for mode in ["simple", "advanced"] {
            render("k346-claude-with-session-\(mode)-\(language).png", language: language, advanced: mode == "advanced", views: [claude])
            render("k346-claude-without-session-\(mode)-\(language).png", language: language, advanced: mode == "advanced", views: [claudeWeekOnly])
        }
    }
    render("k346-claude-without-session-codex-with-session-simple-ru.png", language: "ru", advanced: false, views: [claudeWeekOnly, codex])
}

// 3.4.7-Б: compare actual @2x Simple raster regions. The badge has no
// independent Hit/record hook, so use a render without credits as a control.
// Crops use top-origin image coordinates, the same coordinates as card slots.
private struct K347CreditsRender {
    let height: CGFloat
    let image: CGImage?
    let slots: [CGRect]
    let hits: [Hit]
    let advancedCards: [AdvCard]
    let cardHeights: [CGFloat]
    let elements: [AdvancedDrawElement]
}

private func k347CreditRegionEqual(_ first: K347CreditsRender, _ second: K347CreditsRender, _ rect: CGRect) -> Bool? {
    // Select only whole pixels contained in the requested region. Rounding
    // outward would include neighboring pixels at fractional badge edges.
    let left: CGFloat = ceil(rect.minX * 2)
    let top: CGFloat = ceil(rect.minY * 2)
    let right: CGFloat = floor(rect.maxX * 2)
    let bottom: CGFloat = floor(rect.maxY * 2)
    let nonemptyX: Bool = right > left
    let nonemptyY: Bool = bottom > top
    guard nonemptyX, nonemptyY else { return nil }
    let pixels = CGRect(x: left, y: top, width: right - left, height: bottom - top)
    guard let firstImage = first.image, let secondImage = second.image,
          let a = firstImage.cropping(to: pixels), let b = secondImage.cropping(to: pixels) else { return nil }
    let width: Int = Int(pixels.width)
    let height: Int = Int(pixels.height)
    let aSize: Bool = a.width == width && a.height == height
    let bSize: Bool = b.width == width && b.height == height
    guard aSize, bSize, let ca = bitmapContext(width, height), let cb = bitmapContext(width, height) else { return nil }
    let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
    ca.draw(a, in: bounds)
    cb.draw(b, in: bounds)
    guard let ad = ca.data, let bd = cb.data else { return nil }
    // Compare active pixel bytes only, never alignment padding in the bitmap.
    for row in 0..<height {
        let ar = ad.advanced(by: row * ca.bytesPerRow)
        let br = bd.advanced(by: row * cb.bytesPerRow)
        let av = Data(bytes: ar, count: width * 4)
        let bv = Data(bytes: br, count: width * 4)
        if av != bv { return false }
    }
    return true
}

private func k347CreditBadge(_ slot: CGRect, count: Int, header: Bool) -> CGRect {
    let label = ctAttr(String(count), ctFont(10, .semibold), cg(.white))
    let textWidth: CGFloat = ceil(lineWidth(CTLineCreateWithAttributedString(label)))
    let width: CGFloat = 6 + 9 + 2.5 + textWidth + 7
    let x: CGFloat = header ? slot.maxX - 27 - width : slot.midX - width / 2
    // card header extra is 13, ring centre is 84 below that, pill is 22 below centre.
    let top: CGFloat = header ? slot.minY + 13 : slot.minY + 13 + 84 + 22
    return CGRect(x: x, y: top, width: width, height: 16)
}

private func k347CreditBadgeMatches(_ actual: K347CreditsRender, _ control: K347CreditsRender,
                                    slot: CGRect, badge: CGRect, checkID: String) -> Bool {
    // Compare the changed interior strips and the unchanged exterior with
    // a 1pt (2px at @2x) safety gap around the antialiased capsule boundary.
    // A centred half-point-wide capsule can end inside a physical pixel.
    let gap: CGFloat = 1
    let band = CGRect(x: slot.minX + 10, y: badge.minY - 3, width: slot.width - 20, height: badge.height + 6)
    let outside = [
        CGRect(x: band.minX, y: band.minY, width: band.width, height: badge.minY - gap - band.minY),
        CGRect(x: band.minX, y: badge.maxY + gap, width: band.width, height: band.maxY - badge.maxY - gap),
        CGRect(x: band.minX, y: badge.minY, width: badge.minX - gap - band.minX, height: badge.height),
        CGRect(x: badge.maxX + gap, y: badge.minY, width: band.maxX - badge.maxX - gap, height: badge.height)
    ]
    let edges = [
        CGRect(x: badge.midX - 2, y: badge.minY, width: 4, height: 2),
        CGRect(x: badge.midX - 2, y: badge.maxY - 2, width: 4, height: 2),
        CGRect(x: badge.minX, y: badge.midY - 2, width: 2, height: 4),
        CGRect(x: badge.maxX - 2, y: badge.midY - 2, width: 2, height: 4)
    ]
    let outsideUnchanged: Bool = outside.allSatisfy { (rect: CGRect) -> Bool in
        k347CreditRegionEqual(actual, control, rect) == true
    }
    let edgesChanged: Bool = edges.allSatisfy { (rect: CGRect) -> Bool in
        k347CreditRegionEqual(actual, control, rect) == false
    }
    if !outsideUnchanged || !edgesChanged {
        print("DIAG \(checkID) badge=\(badge) outsideUnchanged=\(outsideUnchanged) edgesChanged=\(edgesChanged)")
    }
    return outsideUnchanged && edgesChanged
}

private func k347CreditCardChecks(previewDir: URL, check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K347 banked reset card rendering")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }

    let now = C3_PREVIEW_NOW
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    let empty = LimitData(present: false)
    var claude = c3PreviewView(product: "claude", machines: ["vps"])
    claude.caption = ""; claude.tier = nil
    claude.data.session = nil; claude.data.sessionReset = nil
    claude.data.weekly = 99; claude.data.scoped?.percent = 90
    claude.data.resetCredits = 2
    var codex = c3PreviewView(product: "codex", identity: 2, machines: ["mac"])
    codex.isLocal = true; codex.caption = ""; codex.data.source = nil
    codex.data.session = nil; codex.data.sessionReset = nil
    codex.data.weekly = 57; codex.data.resetCredits = 1

    func render(_ views: [AccountView], language: String = "ru", advanced: Bool = false,
                heightOverride: CGFloat? = nil) -> K347CreditsRender {
        var prefs = saved
        prefs["lang"] = language
        prefs["advanced"] = advanced
        prefs["advHistExpanded"] = false
        prefs["advHistProduct"] = "claude"
        prefs["monitor_claude"] = views.contains { (view: AccountView) -> Bool in view.product == "claude" }
        prefs["monitor_codex"] = views.contains { (view: AccountView) -> Bool in view.product == "codex" }
        prefs["hiddenAccounts"] = [String]()
        prefs["menuAccount"] = [String: String]()
        prefs["interval"] = 1800
        prefs["autoPoll"] = true
        prefs["accountSubscriptionUSD"] = [String: Double]()
        prefs["productSubscriptionUSD"] = [String: Double]()
        defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
        var frame = RemoteAccountFrame(now: now, sync: sync, allViews: views, visibleViews: views, displayedViews: views)
        frame.subscriptions = historySubscriptions(views: views, index: historyPreviewIndex(views),
            now: now, language: language)
        return withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) { () -> K347CreditsRender in
            let height: CGFloat = heightOverride ?? mainPanelHeight(empty, empty)
            let slots = remoteSimplePanelLayout(views: views, now: now).cards
            let cards: [AdvCard] = advanced ? advCards(empty, empty) : []
            let cardHeights = cards.map { (card: AdvCard) -> CGFloat in card.height }
            guard height.isFinite, height > 0,
                  let ctx = bitmapContext(Int(PANEL_W * 2), Int(ceil(height * 2))) else {
                return K347CreditsRender(height: height, image: nil, slots: slots, hits: [], advancedCards: cards, cardHeights: cardHeights, elements: [])
            }
            ctx.scaleBy(x: 2, y: 2)
            let size = CGSize(width: PANEL_W, height: height)
            var elements: [AdvancedDrawElement] = []
            let hits: [Hit]
            if advanced {
                hits = drawAdvanced(ctx, size: size, claude: empty, codex: empty, interval: 1800, updated: now,
                    record: { (element: AdvancedDrawElement) -> Void in elements.append(element) })
            } else {
                hits = drawPanel(ctx, size: size, claude: empty, codex: empty, interval: 1800, updated: now)
            }
            return K347CreditsRender(height: height, image: ctx.makeImage(), slots: slots, hits: hits,
                advancedCards: cards, cardHeights: cardHeights, elements: elements)
        }
    }
    func cardSlot(_ scene: K347CreditsRender, index: Int = 0) -> CGRect? {
        guard scene.slots.indices.contains(index) else { return nil }
        return scene.slots[index]
    }
    func equal(_ a: K347CreditsRender, _ b: K347CreditsRender, _ rect: CGRect) -> Bool {
        k347CreditRegionEqual(a, b, rect) == true
    }
    func header(_ slot: CGRect) -> CGRect {
        CGRect(x: slot.minX + 10, y: slot.minY + 10, width: slot.width - 20, height: 22)
    }
    func ring(_ slot: CGRect) -> CGRect {
        CGRect(x: slot.midX - 45, y: slot.minY + 13 + 84 + 22, width: 90, height: 16)
    }
    func withoutCredits(_ view: AccountView) -> AccountView {
        var result = view
        result.data.resetCredits = nil
        return result
    }

    let withModel = render([claude])
    let control = render([withoutCredits(claude)])
    guard let slot = cardSlot(withModel) else {
        print("DIAG K347-44 missing Claude card slot")
        check(false, "K347-44 Claude card slot unavailable")
        return
    }
    let headerBadge = k347CreditBadge(slot, count: 2, header: true)
    let bothGeometry: Bool = k347CreditBadgeMatches(withModel, control, slot: slot, badge: headerBadge, checkID: "K347-44")
    let modelUnchanged: Bool = equal(withModel, control, ring(slot))
    var noModel = claude
    noModel.data.scoped = nil
    // The no-model control has a 15pt shorter card. Keep the bitmap height
    // fixed for the differential ring comparison so the panel gradient agrees.
    let noModelControl = render([withoutCredits(noModel)], heightOverride: control.height)
    let noModelCredits = render([noModel], heightOverride: control.height)
    let modelDrawn: Bool = k347CreditRegionEqual(control, noModelControl, ring(slot)) == false
    let modelBoth: Bool = bothGeometry && modelUnchanged && modelDrawn
    if !modelBoth {
        print("DIAG K347-44 geometry=\(bothGeometry) modelUnchanged=\(modelUnchanged) modelDrawn=\(modelDrawn) badge=\(headerBadge) slot=\(slot)")
    }
    check(modelBoth, "K347-44 Claude draws the 16pt header badge at the specified edges and keeps the model pill in the ring")

    let emptyRingUnchanged: Bool = equal(noModelCredits, noModelControl, ring(slot))
    let noModelHeader: Bool = k347CreditBadgeMatches(noModelCredits, noModelControl, slot: slot, badge: headerBadge, checkID: "K347-45")
    if !emptyRingUnchanged || !noModelHeader {
        print("DIAG K347-45 ringUnchanged=\(emptyRingUnchanged) header=\(noModelHeader)")
    }
    check(emptyRingUnchanged && noModelHeader, "K347-45 without a scoped limit Claude still draws its badge only in the header")

    // Compare the long title against a control rendered from the exact fitted
    // string at the independently specified reduced title width.
    AppKitSelfTestWatchdog.shared.begin("K347-46 credit title fit")
    var long = claude
    let longName = String(repeating: "W", count: 32)
    long.caption = longName; long.customCaption = longName
    let longPlain = render([withoutCredits(long)])
    var zero = long
    zero.data.resetCredits = 0
    let longZero = render([zero])
    let longBanked = render([long])
    let titleWidth: CGFloat = slot.width - 64 - headerBadge.width - 6
    let fitted = fitAttr(longName, maxW: titleWidth) { (text: String) -> NSAttributedString in
        ctAttr(text, ctFont(12.5, .semibold), cg(gray(1, 0.9)))
    }.string
    var reference = withoutCredits(long)
    reference.caption = fitted; reference.customCaption = fitted
    let titleReference = render([reference])
    let titleX: CGFloat = slot.minX + 39
    let titleRect = CGRect(x: titleX, y: slot.minY + 14,
        width: headerBadge.minX - titleX - 2, height: 14)
    let titleMatches: Bool = equal(longBanked, titleReference, titleRect)
    let actuallyShortened: Bool = k347CreditRegionEqual(longPlain, titleReference, titleRect) == false
    let zeroHeader: Bool = equal(longZero, longPlain, header(slot))
    let zeroRing: Bool = equal(longZero, longPlain, ring(slot))
    let titleOK: Bool = titleMatches && actuallyShortened
    let zeroOK: Bool = zeroHeader && zeroRing
    if !titleOK || !zeroOK {
        print("DIAG K347-46 titleMatches=\(titleMatches) shortened=\(actuallyShortened) width=\(titleWidth) fitted=\(fitted) zeroHeader=\(zeroHeader) zeroRing=\(zeroRing)")
    }
    check(titleOK && zeroOK, "K347-46 Claude subtracts badge width plus 6 from the title budget; zero keeps the nil-credit title and ring")

    AppKitSelfTestWatchdog.shared.begin("K347-47 Codex ring badge")
    let codexBanked = render([codex])
    let codexPlain = render([withoutCredits(codex)])
    let codexBadge = k347CreditBadge(slot, count: 1, header: false)
    let codexRing: Bool = k347CreditBadgeMatches(codexBanked, codexPlain, slot: slot, badge: codexBadge, checkID: "K347-47")
    let codexHeader: Bool = equal(codexBanked, codexPlain, header(slot))
    if !codexRing || !codexHeader {
        print("DIAG K347-47 ring=\(codexRing) header=\(codexHeader) badge=\(codexBadge)")
    }
    check(codexRing && codexHeader, "K347-47 Codex keeps the reset badge centred in the lower ring opening")

    AppKitSelfTestWatchdog.shared.begin("K347-48 stale and signed-out cards")
    var stale = claude
    stale.isLocal = true; stale.data.source = nil
    stale.data.asOf = now.addingTimeInterval(-5 * 3600)
    let staleFixture: Bool = isStale(stale.data, now)
    let staleWith = render([stale])
    let staleWithout = render([withoutCredits(stale)])
    let staleHeader: Bool = equal(staleWith, staleWithout, header(slot))
    let staleRing: Bool = equal(staleWith, staleWithout, ring(slot))
    var loggedOut = stale
    loggedOut.data.auth = .loggedOut
    loggedOut.data.weekly = nil; loggedOut.data.weeklyReset = nil; loggedOut.data.scoped = nil
    let loginWith = render([loggedOut])
    let loginWithout = render([withoutCredits(loggedOut)])
    let loginHeader: Bool = equal(loginWith, loginWithout, header(slot))
    let loginRing: Bool = equal(loginWith, loginWithout, ring(slot))
    var expired = loggedOut
    expired.data.auth = .expired
    let expiredWith = render([expired])
    let expiredWithout = render([withoutCredits(expired)])
    let expiredHeader: Bool = equal(expiredWith, expiredWithout, header(slot))
    let expiredRing: Bool = equal(expiredWith, expiredWithout, ring(slot))
    var remoteStale = claude
    remoteStale.state = .stale
    remoteStale.data.asOf = stale.data.asOf
    remoteStale.data.source?.asOf = stale.data.asOf
    remoteStale.data.source?.freshUntil = now.addingTimeInterval(-3600)
    let remoteStaleFixture: Bool = isStale(remoteStale.data, now)
    let remoteWith = render([remoteStale])
    let remoteWithout = render([withoutCredits(remoteStale)])
    let remoteBadge: Bool = k347CreditBadgeMatches(remoteWith, remoteWithout, slot: slot, badge: headerBadge, checkID: "K347-48")
    let localOK: Bool = staleFixture && staleHeader && staleRing
    let loginOK: Bool = loginHeader && loginRing && expiredHeader && expiredRing
    let remoteOK: Bool = remoteStaleFixture && remoteBadge
    if !localOK || !loginOK || !remoteOK {
        print("DIAG K347-48 stale=\(staleFixture) staleHeader=\(staleHeader) staleRing=\(staleRing) loginHeader=\(loginHeader) loginRing=\(loginRing) expiredHeader=\(expiredHeader) expiredRing=\(expiredRing) remoteStale=\(remoteStaleFixture) remoteBadge=\(remoteBadge)")
    }
    check(localOK && loginOK && remoteOK, "K347-48 stale local and login problem cards suppress the badge; stale remote retains it")

    func creditsRows(_ result: K347CreditsRender) -> [AdvRow] {
        result.advancedCards.first?.rows.filter { (row: AdvRow) -> Bool in row.kind == .credits } ?? []
    }
    func creditRowMatches(_ result: K347CreditsRender, value: Int) -> Bool {
        let rows = creditsRows(result)
        let onlyOne: Bool = rows.count == 1
        let amount: Bool = rows.first?.credits == value
        let height: Bool = rows.first?.height == 24
        let last: Bool = result.advancedCards.first?.rows.last?.kind == .credits
        return onlyOne && amount && height && last
    }
    func drawnCardHeight(_ result: K347CreditsRender) -> CGFloat? {
        result.elements.first { (element: AdvancedDrawElement) -> Bool in element.id == "card:0" }?.rect.height
    }
    AppKitSelfTestWatchdog.shared.begin("K347-49 Claude Advanced credits")
    let claudeNil = render([withoutCredits(claude)], advanced: true)
    var claudeZero = claude
    claudeZero.data.resetCredits = 0
    let claude0 = render([claudeZero], advanced: true)
    let claude2 = render([claude], advanced: true)
    let nilRows: Bool = creditsRows(claudeNil).isEmpty
    let zeroRows: Bool = creditRowMatches(claude0, value: 0)
    let twoRows: Bool = creditRowMatches(claude2, value: 2)
    func grewBy25(_ result: K347CreditsRender) -> Bool {
        guard let base = claudeNil.cardHeights.first, let card = result.cardHeights.first,
              let drawnBase = drawnCardHeight(claudeNil), let drawn = drawnCardHeight(result) else { return false }
        let cardDelta: Bool = card - base == 25
        let drawnDelta: Bool = drawn - drawnBase == 25
        let windowDelta: Bool = result.height - claudeNil.height == 25
        let matches: Bool = cardDelta && drawnDelta && windowDelta
        if !matches {
            print("DIAG K347-49 modelBefore=\(base) modelAfter=\(card) drawnBefore=\(drawnBase) drawnAfter=\(drawn) cardDelta=\(cardDelta) drawnDelta=\(drawnDelta) windowDelta=\(windowDelta)")
        }
        return matches
    }
    let grows0: Bool = grewBy25(claude0)
    let grows2: Bool = grewBy25(claude2)
    let claudeRows: Bool = nilRows && zeroRows && twoRows
    let claudeGeometry: Bool = grows0 && grows2
    if !claudeRows || !claudeGeometry {
        print("DIAG K347-49 nil=\(nilRows) zero=\(zeroRows) two=\(twoRows) grows0=\(grows0) grows2=\(grows2) heights=\([claudeNil.height, claude0.height, claude2.height])")
    }
    check(claudeRows && claudeGeometry, "K347-49 known zero or two adds one 24pt Claude Advanced credit row and 25pt to card and panel")

    AppKitSelfTestWatchdog.shared.begin("K347-50 Codex Advanced credits")
    let codexNil = render([withoutCredits(codex)], advanced: true)
    var codexZero = codex
    codexZero.data.resetCredits = 0
    let codex0 = render([codexZero], advanced: true)
    let codex1 = render([codex], advanced: true)
    let codexNilRows: Bool = creditRowMatches(codexNil, value: 0)
    let codexZeroRows: Bool = creditRowMatches(codex0, value: 0)
    let codexOneRows: Bool = creditRowMatches(codex1, value: 1)
    let model0: Bool = codexNil.cardHeights.first == codex0.cardHeights.first
    let model1: Bool = codexNil.cardHeights.first == codex1.cardHeights.first
    let models: Bool = model0 && model1
    let drawnBase: CGFloat? = drawnCardHeight(codexNil)
    let drawnExists: Bool = drawnBase != nil
    let drawn0: Bool = drawnBase == drawnCardHeight(codex0)
    let drawn1: Bool = drawnBase == drawnCardHeight(codex1)
    let drawn: Bool = drawnExists && drawn0 && drawn1
    let window0: Bool = codexNil.height == codex0.height
    let window1: Bool = codexNil.height == codex1.height
    let codexRows: Bool = codexNilRows && codexZeroRows && codexOneRows
    let codexGeometry: Bool = models && drawn && window0 && window1
    if !codexRows || !codexGeometry {
        print("DIAG K347-50 nil=\(codexNilRows) zero=\(codexZeroRows) one=\(codexOneRows) model=\(models) drawnExists=\(drawnExists) drawn0=\(drawn0) drawn1=\(drawn1) window0=\(window0) window1=\(window1)")
    }
    check(codexRows && codexGeometry, "K347-50 Codex always has the same Advanced credit row including nil and zero")

    let directory = previewDir.deletingLastPathComponent().appendingPathComponent("ccl-k347-previews", isDirectory: true)
    let ready: Bool = (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
    for language in ["ru", "en"] {
        for advanced in [false, true] {
            let mode: String = advanced ? "advanced" : "simple"
            let name = "k347-reset-credits-\(mode)-\(language).png"
            AppKitSelfTestWatchdog.shared.begin("K347 " + name)
            let result = render([claude, codex], language: language, advanced: advanced)
            let layoutOK: Bool
            if advanced {
                let cards = result.advancedCards
                let hasTwo: Bool = cards.count == 2
                let claudeRow: Bool = cards.first?.rows.last?.credits == 2
                let codexRow: Bool = cards.last?.rows.last?.credits == 1
                let drawn = result.elements.filter { (element: AdvancedDrawElement) -> Bool in element.id.hasPrefix("card:") }
                let recordCount: Bool = drawn.count == 2
                let claudeKind: Bool = cards.first?.rows.last?.kind == .credits
                let codexKind: Bool = cards.last?.rows.last?.kind == .credits
                let rowKinds: Bool = claudeKind && codexKind
                layoutOK = hasTwo && claudeRow && codexRow && recordCount && rowKinds
            } else {
                let views = [claude, codex]
                let hasTwo: Bool = result.slots.count == 2
                let hitsMatch: Bool = zip(views, result.slots).allSatisfy { (pair: (AccountView, CGRect)) -> Bool in
                    let (view, slot) = pair
                    let rect = CGRect(x: slot.minX, y: result.height - slot.maxY, width: slot.width, height: slot.height)
                    let id = "open:" + remoteCardActionURL(product: view.product)
                    return result.hits.contains { (hit: Hit) -> Bool in
                        let correctID: Bool = hit.id == id
                        let correctRect: Bool = hit.rect == rect
                        return correctID && correctRect
                    }
                }
                let controlPair = render([withoutCredits(claude), withoutCredits(codex)], language: language)
                let rasterOK: Bool
                if let left = cardSlot(result), let right = cardSlot(result, index: 1) {
                    let cb = k347CreditBadge(left, count: 2, header: true)
                    let xb = k347CreditBadge(right, count: 1, header: false)
                    let claudeHeader: Bool = k347CreditBadgeMatches(result, controlPair,
                        slot: left, badge: cb, checkID: "K347-PNG " + name)
                    let codexRing: Bool = k347CreditBadgeMatches(result, controlPair,
                        slot: right, badge: xb, checkID: "K347-PNG " + name)
                    let modelRing: Bool = equal(result, controlPair, ring(left))
                    rasterOK = claudeHeader && codexRing && modelRing
                    if !rasterOK {
                        print("DIAG K347-PNG \(name) claudeHeader=\(claudeHeader) codexRing=\(codexRing) modelRing=\(modelRing)")
                    }
                } else { rasterOK = false }
                layoutOK = hasTwo && hitsMatch && rasterOK
            }
            let ok: Bool
            if ready, layoutOK, let image = result.image,
               image.width == Int(PANEL_W * 2), image.height == Int(ceil(result.height * 2)),
               let destination = CGImageDestinationCreateWithURL(directory.appendingPathComponent(name) as CFURL,
                   "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, nil)
                ok = CGImageDestinationFinalize(destination)
            } else { ok = false }
            if !ok { print("DIAG K347-PNG \(name) directory=\(ready) layout=\(layoutOK) height=\(result.height)") }
            check(ok, "K347-PNG " + name)
        }
    }
}

// Independent 3.4.6 hit geometry, expressed in top-origin coordinates.
private func k347ExpectedHits(showSession: Bool, height: CGFloat) -> [Hit] {
    let x: CGFloat = 16
    let width: CGFloat = PANEL_W - 32
    let right: CGFloat = x + width
    let firstTop: CGFloat = 50 + SET_CAP_H
    let toggleRows: CGFloat = showSession ? 2 : 1
    let togglesHeight: CGFloat = toggleRows * SET_ROW_H
    let resetTop: CGFloat = firstTop + togglesHeight + SET_GAP + SET_CAP_H
    let resetIDs = ["rise", "drop", "celebrate", "coin", "victory", "chime", "hop"]
    let reachedIDs = ["outage", "sunset", "fadeout"]
    let resetHeight: CGFloat = CGFloat(resetIDs.count) * SET_SOUND_ROW_H
    let reachedTop: CGFloat = resetTop + resetHeight + SET_GAP + SET_CAP_H
    func rect(_ left: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: left, y: height - top - h, width: w, height: h)
    }
    var result = [Hit(id: "backsettings", rect: rect(12, 12, 28, 28))]
    if showSession {
        result.append(Hit(id: "toggle:sound5h", rect: rect(x, firstTop, width, SET_ROW_H)))
    }
    let weekTop: CGFloat = showSession ? firstTop + SET_ROW_H : firstTop
    result.append(Hit(id: "toggle:sound7d", rect: rect(x, weekTop, width, SET_ROW_H)))
    let playCX: CGFloat = right - (showSession ? 86 : 52)
    let weekCX: CGFloat = right - 22
    for (index, id) in resetIDs.enumerated() {
        let top: CGFloat = resetTop + CGFloat(index) * SET_SOUND_ROW_H
        let center: CGFloat = top + SET_SOUND_ROW_H / 2
        result.append(Hit(id: "preview:" + id, rect: rect(x, top, playCX + 8 - x, SET_SOUND_ROW_H)))
        if showSession {
            result.append(Hit(id: "set5:" + id, rect: rect(right - 54 - 13, center - 13, 26, 26)))
        }
        result.append(Hit(id: "set7:" + id, rect: rect(weekCX - 13, center - 13, 26, 26)))
    }
    result.append(Hit(id: "toggle:reachedOn", rect: rect(x, reachedTop, width, SET_ROW_H)))
    for (index, id) in reachedIDs.enumerated() {
        let top: CGFloat = reachedTop + SET_ROW_H + CGFloat(index) * SET_SOUND_ROW_H
        let center: CGFloat = top + SET_SOUND_ROW_H / 2
        result.append(Hit(id: "preview:" + id, rect: rect(x, top, right - 52 + 8 - x, SET_SOUND_ROW_H)))
        result.append(Hit(id: "setR:" + id, rect: rect(weekCX - 13, center - 13, 26, 26)))
    }
    return result
}

private func k347HitsMatch(_ actual: [Hit], _ expected: [Hit]) -> Bool {
    guard actual.count == expected.count else { return false }
    return zip(actual, expected).allSatisfy { (pair: (Hit, Hit)) -> Bool in
        let sameID: Bool = pair.0.id == pair.1.id
        let sameRect: Bool = pair.0.rect == pair.1.rect
        return sameID && sameRect
    }
}

private func k347SoundFrame(showSession: Bool) -> RemoteAccountFrame {
    var claude = c3PreviewView()
    claude.isLocal = true
    claude.data.source = nil
    claude.data.session = showSession ? 23 : nil
    claude.data.sessionReset = showSession ? C3_PREVIEW_NOW.addingTimeInterval(7200) : nil
    var codex = c3PreviewView(product: "codex", identity: 2)
    codex.isLocal = true
    codex.data.source = nil
    codex.data.session = nil
    codex.data.sessionReset = nil
    let views = [claude, codex]
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW)
    var frame = RemoteAccountFrame(now: C3_PREVIEW_NOW, sync: sync,
        allViews: views, visibleViews: views, displayedViews: views)
    frame.subscriptions = historySubscriptions(views: views, index: historyPreviewIndex(views),
        now: C3_PREVIEW_NOW, language: appLang())
    return frame
}

private struct K347SoundRender {
    let height: CGFloat
    let hits: [Hit]
    let image: CGImage?
}

private func k347RenderSounds(frame: RemoteAccountFrame, soundsPage: Bool = true) -> K347SoundRender {
    withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) { () -> K347SoundRender in
        let about = AboutState()
        let height: CGFloat = soundsPage ? soundsPageHeight() : settingsTotalHeight(about)
        guard height.isFinite, height > 0,
              let ctx = bitmapContext(Int(PANEL_W * 2), Int(ceil(height * 2))) else {
            return K347SoundRender(height: height, hits: [], image: nil)
        }
        ctx.scaleBy(x: 2, y: 2)
        let size = CGSize(width: PANEL_W, height: height)
        let hits = drawSettings(ctx, size: size, about: about, soundsPage: soundsPage)
        return K347SoundRender(height: height, hits: hits, image: ctx.makeImage())
    }
}

private func k347SoundPageChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K347 Sounds layout")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    var prefs = saved
    prefs["lang"] = "ru"
    prefs["sound7d"] = false
    prefs["reachedOn"] = false
    prefs.removeValue(forKey: "sound5h")
    prefs.removeValue(forKey: "sound5hChoice")
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    let oldSound = defaults.object(forKey: "sound5h")
    let oldChoice = defaults.object(forKey: "sound5hChoice")
    defer {
        defaults.set(oldSound, forKey: "sound5h")
        defaults.set(oldChoice, forKey: "sound5hChoice")
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
    }
    // Store the two preferences outside the argument domain so a product write
    // during hiding or loss of the account's session cannot be masked by an override.
    defaults.set(true, forKey: "sound5h")
    defaults.set("drop", forKey: "sound5hChoice")
    func preserved() -> Bool {
        let enabled: Bool = defaults.bool(forKey: "sound5h")
        let choice: Bool = defaults.string(forKey: "sound5hChoice") == "drop"
        return enabled && choice
    }
    let fullFrame = k347SoundFrame(showSession: true)
    // Hiding the only session account leaves it in allViews. A compact
    // rendering requires the session to disappear from its data as well.
    let hiddenFrame = RemoteAccountFrame(now: fullFrame.now, sync: fullFrame.sync,
        allViews: fullFrame.allViews, visibleViews: [fullFrame.allViews[1]], displayedViews: [fullFrame.allViews[1]])
    let weeklyFrame = k347SoundFrame(showSession: false)
    let compactFrame = RemoteAccountFrame(now: weeklyFrame.now, sync: weeklyFrame.sync,
        allViews: weeklyFrame.allViews, visibleViews: [weeklyFrame.allViews[1]], displayedViews: [weeklyFrame.allViews[1]])
    let full = k347RenderSounds(frame: fullFrame)
    _ = soundsSummary(frame: fullFrame)
    let savedFull: Bool = preserved()
    let hidden = k347RenderSounds(frame: hiddenFrame)
    let hiddenSummary: String = soundsSummary(frame: hiddenFrame)
    let savedHidden: Bool = preserved()
    let compact = k347RenderSounds(frame: compactFrame)
    _ = soundsSummary(frame: compactFrame)
    let savedCompact: Bool = preserved()
    let returned = k347RenderSounds(frame: fullFrame)
    _ = soundsSummary(frame: fullFrame)
    let savedReturned: Bool = preserved()

    let compactExpected = k347ExpectedHits(showSession: false, height: 504)
    let fullExpected = k347ExpectedHits(showSession: true, height: 540)
    let hiddenRule: Bool = soundsShowSessionControls(frame: hiddenFrame)
    let hiddenHeight: Bool = hidden.height == 540
    let hiddenImage: Bool = hidden.image?.height == 1080
    let hiddenSummaryMatches: Bool = hiddenSummary == "сброс 5 ч"
    let hiddenToggle: Bool = hidden.hits.contains { (hit: Hit) -> Bool in hit.id == "toggle:sound5h" }
    let hiddenGeometry: Bool = k347HitsMatch(hidden.hits, fullExpected)
    let hiddenLayout: Bool = hiddenHeight && hiddenImage && hiddenGeometry
    let hiddenControls: Bool = hiddenRule && hiddenSummaryMatches && hiddenToggle
    let hiddenMatches: Bool = hiddenLayout && hiddenControls
    if !hiddenMatches {
        print("DIAG K347-51 rule=\(hiddenRule) height=\(hidden.height) image=\(hiddenImage) summary=\(hiddenSummary) toggle=\(hiddenToggle) geometry=\(hiddenGeometry)")
    }
    check(hiddenMatches, "K347-51 hidden session account retains full Sounds, 5 h summary and session toggle")

    let compactHeight: Bool = compact.height == 504
    let compactCount: Bool = compact.hits.count == 23
    let compactImage: Bool = compact.image?.height == 1008
    let resetToggles = compact.hits.filter { (hit: Hit) -> Bool in
        let isSession: Bool = hit.id == "toggle:sound5h"
        let isWeek: Bool = hit.id == "toggle:sound7d"
        return isSession || isWeek
    }
    let hasSessionHits: Bool = compact.hits.contains { (hit: Hit) -> Bool in
        let isToggle: Bool = hit.id == "toggle:sound5h"
        let isDot: Bool = hit.id.hasPrefix("set5:")
        return isToggle || isDot
    }
    let noSessionHits: Bool = !hasSessionHits
    let toggleID: Bool = resetToggles.first?.id == "toggle:sound7d"
    let toggleRect: Bool = resetToggles.first?.rect == compactExpected[1].rect
    let firstCard: Bool = resetToggles.count == 1 && toggleID && toggleRect
    let compactLayout: Bool = compactHeight && compactCount && compactImage && firstCard && noSessionHits
    check(compactLayout, "K347-05 compact Sounds is 504pt with one 36pt reset toggle and 23 hits")

    // The reset rows are every preview/set7 pair following back and week toggle.
    let compactReset = Array(compact.hits.dropFirst(2).prefix(14))
    let expectedReset = Array(compactExpected.dropFirst(2).prefix(14))
    let compactColumns: Bool = k347HitsMatch(compactReset, expectedReset)
    check(compactColumns, "K347-06 compact previews end at play center + 8; weekly dots and all reset rows retain their geometry")

    let fullHeight: Bool = full.height == 540
    let fullImage: Bool = full.image?.height == 1080
    let fullCount: Bool = full.hits.count == 31
    let fullGeometry: Bool = k347HitsMatch(full.hits, fullExpected)
    check(fullHeight && fullImage && fullCount && fullGeometry,
          "K347-07 full Sounds has 540pt, 31 hits and every 3.4.6 hit rectangle")

    let compactReached = Array(compact.hits.suffix(7))
    let fullReached = Array(full.hits.suffix(7))
    let expectedReached = Array(compactExpected.suffix(7))
    let reachedGeometry: Bool = k347HitsMatch(compactReached, expectedReached)
    // Both pages differ by 36pt; equal bottom-origin hits imply equal dimensions
    // and a 36pt upward shift in top-origin coordinates for the entire last card.
    let reachedShift: Bool = k347HitsMatch(compactReached, fullReached)
    let pageShift: Bool = full.height - compact.height == 36
    check(reachedGeometry && reachedShift && pageShift,
          "K347-08 reached card and its hits move up 36pt with unchanged dimensions")

    let returnedHeight: Bool = returned.height == 540
    let returnedGeometry: Bool = k347HitsMatch(returned.hits, fullExpected)
    let preferencesPreserved: Bool = savedFull && savedHidden && savedCompact && savedReturned
    check(preferencesPreserved && compactLayout && returnedHeight && returnedGeometry,
          "K347-10 hiding, losing and restoring the session preserves stored sound5h and sound5hChoice")
    let fullLayout: Bool = fullHeight && fullImage && fullCount && fullGeometry
    let reachedLayout: Bool = reachedGeometry && reachedShift && pageShift
    let restoredLayout: Bool = returnedHeight && returnedGeometry && preferencesPreserved
    let firstThree: Bool = compactLayout && compactColumns && fullLayout
    let allLayouts: Bool = firstThree && reachedLayout && restoredLayout
    if !allLayouts {
        print("DIAG K347-05 height=\(compact.height) count=\(compact.hits.count) image=\(compactImage) firstCard=\(firstCard) noSessionHits=\(noSessionHits)")
        print("DIAG K347-06 compactColumns=\(compactColumns) actual=\(compactReset)")
        print("DIAG K347-07 height=\(full.height) count=\(full.hits.count) geometry=\(fullGeometry) image=\(fullImage)")
        print("DIAG K347-08 geometry=\(reachedGeometry) shift=\(reachedShift) pageShift=\(pageShift)")
        print("DIAG K347-10 full=\(savedFull) hidden=\(savedHidden) compact=\(savedCompact) returned=\(savedReturned) returnedHeight=\(returnedHeight) geometry=\(returnedGeometry)")
    }
}

// Launch installs the real onChange but also loads user state and starts polling.
// As in K346-36, inspect the actual wiring and exercise its destination below.
private func k347ProductSource() -> String? {
    guard let fixtures = remoteLimitsFixturesDir() else { return nil }
    return try? String(contentsOfFile: fixtures + "/../../Sources/LimitsMonitor.swift", encoding: .utf8)
}

private func k347SyncWiringMatches() -> Bool {
    guard let source = k347ProductSource(),
          let start = source.range(of: "GitHubSync.shared.onChange ="),
          let end = source.range(of: "GitHubSync.shared.load()", range: start.upperBound..<source.endIndex) else {
        return false
    }
    let callback = String(source[start.upperBound..<end.lowerBound])
    let refresh = #"(?m)^\h*controller\.refreshContentLayout\(\)\h*$"#
    let controller = #"(?m)^\h*guard let self = self, let controller = self\.panelCtrl else \{ return \}\h*$"#
    let callsRefresh: Bool = callback.range(of: refresh, options: .regularExpression) != nil
    let obtainsController: Bool = callback.range(of: controller, options: .regularExpression) != nil
    return callsRefresh && obtainsController
}

private func k347DrawWiringCheck(_ check: (Bool, String) -> Void) {
    // These primitives do not generate hits. Check their guards/positions at the
    // draw site as well as the independently measured hit geometry and PNGs.
    guard let source = k347ProductSource(),
          let start = source.range(of: "func drawSettings("),
          let end = source.range(of: "let settings = accountSettingsLayout(frame: accountFrame)",
              range: start.upperBound..<source.endIndex) else {
        check(false, "K347-17 Sounds renderer source unavailable")
        print("DIAG K347-17 sourceRange=false")
        return
    }
    let page = String(source[start.upperBound..<end.lowerBound])
    func contains(_ pattern: String) -> Bool {
        page.range(of: pattern, options: .regularExpression) != nil
    }
    let toggleGuard: Bool = contains(#"if showSession\s*\{\s*toggleRow\(c1top, "clock", tr\("5-часовой лимит \(сессия\)", "5-hour limit \(session\)"\), "sound5h"\)\s*hdiv\(cardX \+ 42, cardX \+ cardW, weekTop\)\s*\}"#)
    let headingGuard: Bool = contains(#"if showSession\s*\{\s*text\(attr\(tr\("5ч", "5h"\)[^\n]*\n\s*text\(attr\(tr\("нед", "wk"\)[^\n]*\n\s*\}"#)
    let dotGuard: Bool = contains(#"if showSession\s*\{\s*let selected5: Bool = s\.id == cur5\s*dot\(dot5cx, cTop, selected5\)\s*hits\.append\(Hit\(id: "set5:[^\n]*\n\s*\}"#)
    let cardFill: Bool = page.contains("roundFill(rectTL(cardX, c1top, cardW, c1H)")
    let cardStroke: Bool = page.contains("roundStroke(rectTL(cardX, c1top, cardW, c1H)")
    let playDraw: Bool = page.contains(#"drawSF(ctx, "play.fill", in: CGRect(x: playcx - 6, y: H - cTop - 6, width: 12, height: 12)"#)
    let weekDraw: Bool = page.contains("dot(dot7cx, cTop, s.id == cur7)")
    let reachedFill: Bool = page.contains("roundFill(rectTL(cardX, c3top, cardW, c3H)")
    let reachedStroke: Bool = page.contains("roundStroke(rectTL(cardX, c3top, cardW, c3H)")
    let reachedHeight: Bool = page.contains("c3H = layout.reachedHeight")
    let summaryFrame: Bool = source.contains("let summary = soundsSummary(frame: accountFrame)")
    let summaryDraw: Bool = source.contains("text(attr(summary, 11, .regular, textMid)")
    let guardsMatch: Bool = toggleGuard && headingGuard && dotGuard
    let firstCardMatch: Bool = cardFill && cardStroke
    let resetDrawMatch: Bool = playDraw && weekDraw
    let reachedDrawMatch: Bool = reachedFill && reachedStroke && reachedHeight
    let summaryMatch: Bool = summaryFrame && summaryDraw
    let layoutMatch: Bool = firstCardMatch && resetDrawMatch && reachedDrawMatch
    let matches: Bool = guardsMatch && layoutMatch && summaryMatch
    if !matches {
        print("DIAG K347-17 toggle=\(toggleGuard) headings=\(headingGuard) dot=\(dotGuard) firstCard=\(firstCardMatch) play=\(playDraw) week=\(weekDraw) reached=\(reachedDrawMatch) summary=\(summaryMatch)")
    }
    check(matches, "K347-17 session divider/headings/dots are guarded, drawing follows hit geometry and Settings draws its frame summary")
}

private func k347OpenSoundsChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K347 open Sounds layout")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    defer {
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    var prefs = saved
    prefs["advanced"] = false
    prefs["monitor_claude"] = true
    prefs["monitor_codex"] = true
    prefs["hiddenAccounts"] = [String]()
    prefs["menuAccount"] = [String: String]()
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    let now = Date()
    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: now)
    REMOTE_ACCOUNT_VIEWS_PREVIEW = nil
    let controller = PanelController()
    let view = controller.view, window = controller.panel
    window.isReleasedWhenClosed = false
    defer { window.close() }
    // Same fixed visible work area and window-specific constraint as K346-49/52.
    guard let physicalScreen = NSScreen.main, let screenClass = object_getClass(physicalScreen) else {
        check(false, "K347-11 no screen for open Sounds")
        print("DIAG K347-11 screen=false")
        return
    }
    let visible = CGRect(origin: physicalScreen.visibleFrame.origin, size: CGSize(width: 1200, height: 897))
    let visibleSelector = NSSelectorFromString("visibleFrame")
    let constrainSelector = NSSelectorFromString("constrainFrameRect:toScreen:")
    guard let visibleMethod = class_getInstanceMethod(screenClass, visibleSelector),
          let constrainMethod = class_getInstanceMethod(LimitsPanelWindow.self, constrainSelector) else {
        check(false, "K347-11 fixed screen fixture unavailable")
        print("DIAG K347-11 screenMethods=false")
        return
    }
    typealias ConstrainFrame = @convention(c) (NSWindow, Selector, CGRect, NSScreen?) -> CGRect
    let originalConstrain = unsafeBitCast(method_getImplementation(constrainMethod), to: ConstrainFrame.self)
    let limitFrame: @convention(block) (NSScreen) -> CGRect = { (_: NSScreen) -> CGRect in visible }
    let constrain: @convention(block) (NSWindow, CGRect, NSScreen?) -> CGRect = {
        (candidate: NSWindow, frame: CGRect, screen: NSScreen?) -> CGRect in
        if candidate === window { return frame }
        return originalConstrain(candidate, constrainSelector, frame, screen)
    }
    let visibleIMP = imp_implementationWithBlock(limitFrame)
    let constrainIMP = imp_implementationWithBlock(constrain)
    let savedVisible = method_setImplementation(visibleMethod, visibleIMP)
    let savedConstrain = method_setImplementation(constrainMethod, constrainIMP)
    defer {
        method_setImplementation(constrainMethod, savedConstrain)
        method_setImplementation(visibleMethod, savedVisible)
        _ = imp_removeBlock(constrainIMP)
        _ = imp_removeBlock(visibleIMP)
    }

    let weekly = LimitData(weekly: 47, asOf: now)
    let session = LimitData(session: 23, weekly: 47, asOf: now)
    view.claude = session
    view.codex = weekly
    view.setMode(.sounds)
    var start = window.frame
    start.origin = CGPoint(x: visible.minX + 20, y: visible.minY + 100)
    window.setFrame(start, display: false)
    window.orderFrontRegardless()
    let visibleOK: Bool = window.isVisible
    let screenOK: Bool = window.screen?.visibleFrame == visible
    guard visibleOK, screenOK else {
        check(false, "K347-11 open Sounds did not see the fixed screen")
        print("DIAG K347-11 visible=\(visibleOK) screen=\(screenOK)")
        return
    }
    func heightMatches(_ height: CGFloat) -> Bool {
        abs(window.frame.height - height) <= 0.01
    }
    func drawFixture() -> Bool {
        let bounds = view.bounds
        guard let ctx = bitmapContext(Int(ceil(bounds.width)), Int(ceil(bounds.height))) else { return false }
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.current = previous }
        view.draw(bounds)
        return ctx.makeImage() != nil
    }
    func hitsMatch(_ showSession: Bool, height: CGFloat) -> Bool {
        k347HitsMatch(view.hits, k347ExpectedHits(showSession: showSession, height: height))
    }
    func keepsMatchingFrameAndCorrectsOnePoint(_ checkID: String) -> Bool {
        var positioned: CGRect = window.frame
        positioned.size.height = 504
        positioned.origin.y = visible.minY + 4
        window.setFrame(positioned, display: false)
        let before: CGRect = window.frame
        let matchingHeight: Bool = before.height == 504
        let positionedLow: Bool = before.minY < visible.minY + 8
        controller.refreshContentLayout()
        let after: CGRect = window.frame
        let stable: Bool = after == before

        positioned = after
        positioned.size.height = 505
        positioned.origin.y = visible.minY + 100
        window.setFrame(positioned, display: false)
        let tallerBefore: CGRect = window.frame
        let onePointHigher: Bool = tallerBefore.height - before.height == 1
        let positionedNormally: Bool = tallerBefore.minY >= visible.minY + 8
        controller.refreshContentLayout()
        let tallerAfter: CGRect = window.frame
        let corrected: Bool = tallerAfter.height == before.height

        let matchingOK: Bool = matchingHeight && positionedLow && stable
        let correctionOK: Bool = onePointHigher && positionedNormally && corrected
        let matches: Bool = matchingOK && correctionOK
        if !matches {
            print("DIAG \(checkID) matchingHeight=\(matchingHeight) positionedLow=\(positionedLow) stable=\(stable) before=\(before) after=\(after)")
            print("DIAG \(checkID) onePointHigher=\(onePointHigher) positionedNormally=\(positionedNormally) corrected=\(corrected) before=\(tallerBefore) after=\(tallerAfter)")
        }
        return matches
    }
    let full: Bool = heightMatches(540)
    controller.update(claude: weekly, codex: weekly, interval: 1800, updated: now)
    let shrunk: Bool = heightMatches(504)
    controller.update(claude: session, codex: weekly, interval: 1800, updated: now)
    let grew: Bool = heightMatches(540)

    // A change to the remote account's quota data uses the same refresh path.
    let remote = c3PreviewView()
    REMOTE_ACCOUNT_VIEWS_PREVIEW = [remote]
    controller.refreshContentLayout()
    let remoteFull: Bool = heightMatches(540)
    var remoteWeek = remote
    remoteWeek.data.session = nil
    remoteWeek.data.sessionReset = nil
    REMOTE_ACCOUNT_VIEWS_PREVIEW = [remoteWeek]
    controller.refreshContentLayout()
    let syncShrunk: Bool = heightMatches(504)
    let syncFrameOK: Bool = keepsMatchingFrameAndCorrectsOnePoint("K347-12")
    REMOTE_ACCOUNT_VIEWS_PREVIEW = [remote]
    controller.refreshContentLayout()
    let syncGrew: Bool = heightMatches(540)
    let wiring: Bool = k347SyncWiringMatches()
    let syncResizes: Bool = remoteFull && syncShrunk && syncGrew && syncFrameOK && wiring
    if !syncResizes {
        print("DIAG K347-12 remoteFull=\(remoteFull) shrunk=\(syncShrunk) grew=\(syncGrew) frameRefresh=\(syncFrameOK) wiring=\(wiring)")
    }
    check(syncResizes, "K347-12 sync onChange refreshes open Sounds; matching height leaves the frame unchanged and a 1pt difference is corrected")
    prefs["hiddenAccounts"] = [remote.label!]
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    controller.refreshContentLayout()
    let remoteHidden: Bool = heightMatches(540)
    let hiddenDrew: Bool = drawFixture()
    let hiddenHits: Bool = hitsMatch(true, height: 540)
    REMOTE_ACCOUNT_VIEWS_PREVIEW = [remoteWeek]
    controller.refreshContentLayout()
    let hiddenSessionLost: Bool = heightMatches(504)
    REMOTE_ACCOUNT_VIEWS_PREVIEW = [remote]
    controller.refreshContentLayout()
    let hiddenSessionReturned: Bool = heightMatches(540)
    let returnedHiddenDrew: Bool = drawFixture()
    let returnedHiddenHits: Bool = hitsMatch(true, height: 540)

    // Departure must shrink a full page, rather than preserve a compact one.
    REMOTE_ACCOUNT_VIEWS_PREVIEW = []
    controller.refreshContentLayout()
    let hiddenAccountDeparted: Bool = heightMatches(504)
    let departedDrew: Bool = drawFixture()
    let departedHits: Bool = hitsMatch(false, height: 504)
    let departedToggle: Bool = view.hits.contains { (hit: Hit) -> Bool in hit.id == "toggle:sound5h" }
    let departedNoToggle: Bool = !departedToggle
    REMOTE_ACCOUNT_VIEWS_PREVIEW = [remote]
    controller.refreshContentLayout()
    let returnedAfterDeparture: Bool = heightMatches(540)
    prefs["hiddenAccounts"] = [String]()
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    controller.refreshContentLayout()
    let remoteReturned: Bool = heightMatches(540)
    REMOTE_ACCOUNT_VIEWS_PREVIEW = nil
    view.claude = weekly
    controller.refreshContentLayout()
    let frameRefreshOK: Bool = keepsMatchingFrameAndCorrectsOnePoint("K347-11")
    let dataResizes: Bool = full && shrunk && grew
    let visibilityStable: Bool = remoteFull && remoteHidden && hiddenDrew && hiddenHits && remoteReturned
    let hiddenDataResizes: Bool = hiddenSessionLost && hiddenSessionReturned && returnedHiddenDrew && returnedHiddenHits
    let departureLayout: Bool = hiddenAccountDeparted && departedDrew && departedHits && departedNoToggle
    let departureResizes: Bool = departureLayout && returnedAfterDeparture
    let resizes: Bool = dataResizes && visibilityStable && hiddenDataResizes && departureResizes && frameRefreshOK
    if !resizes {
        print("DIAG K347-11 full=\(full) shrunk=\(shrunk) grew=\(grew) remoteFull=\(remoteFull) hidden=\(remoteHidden) drew=\(hiddenDrew) hits=\(hiddenHits) lost=\(hiddenSessionLost) restoredHidden=\(hiddenSessionReturned) restoredDrew=\(returnedHiddenDrew) restoredHits=\(returnedHiddenHits) returned=\(remoteReturned) frameRefresh=\(frameRefreshOK)")
        print("DIAG K347-11 departed=\(hiddenAccountDeparted) drew=\(departedDrew) compactHits=\(departedHits) noSessionToggle=\(departedNoToggle) returnedAfterDeparture=\(returnedAfterDeparture)")
    }
    check(resizes, "K347-11 open Sounds follows quota changes including hidden accounts; matching height leaves the frame unchanged and a 1pt difference is corrected")

    // Stable-height refresh prepares the account frame without resizing/drawing.
    // Change data before the explicit draw, then measure and draw the new frame.
    view.claude = session
    controller.refreshContentLayout()
    controller.refreshContentLayout()
    let measuredFull: Bool = heightMatches(540)
    view.claude = weekly
    let drewFull: Bool = drawFixture()
    let fullHits: Bool = hitsMatch(true, height: 540)
    let fullDrawHeight: Bool = heightMatches(540)
    // The measured snapshot is consumed, not held across unrelated draws.
    // Before resizing, the next draw uses the new compact layout in the old bounds.
    let drewAgain: Bool = drawFixture()
    let consumedFrame: Bool = hitsMatch(false, height: 540)
    let againHeight: Bool = heightMatches(540)
    controller.refreshContentLayout()
    let measuredCompact: Bool = heightMatches(504)
    controller.refreshContentLayout()
    view.claude = session
    let drewCompact: Bool = drawFixture()
    let compactHits: Bool = hitsMatch(false, height: 504)
    let compactDrawHeight: Bool = heightMatches(504)
    controller.refreshContentLayout()
    let measuredNew: Bool = heightMatches(540)
    let drewNew: Bool = drawFixture()
    let newHits: Bool = hitsMatch(true, height: 540)
    let newDrawHeight: Bool = heightMatches(540)
    let fullPass: Bool = measuredFull && drewFull && fullHits && fullDrawHeight
    let consumedPass: Bool = drewAgain && consumedFrame && againHeight
    let compactPass: Bool = measuredCompact && drewCompact && compactHits && compactDrawHeight
    let newPass: Bool = measuredNew && drewNew && newHits && newDrawHeight
    let framesMatch: Bool = fullPass && consumedPass && compactPass && newPass
    if !framesMatch {
        print("DIAG K347-14 measuredFull=\(measuredFull) drewFull=\(drewFull) fullHits=\(fullHits) fullDrawHeight=\(fullDrawHeight) drewAgain=\(drewAgain) consumedFrame=\(consumedFrame) againHeight=\(againHeight) measuredCompact=\(measuredCompact) drewCompact=\(drewCompact) compactHits=\(compactHits) compactDrawHeight=\(compactDrawHeight) measuredNew=\(measuredNew) drewNew=\(drewNew) newHits=\(newHits) newDrawHeight=\(newDrawHeight)")
    }
    check(framesMatch, "K347-14 each measured Sounds frame is drawn once before accepting new quota data")

    let modes: [PanelMode] = [.whatsnew, .claudeFix,
        .remoteSignIn(remoteSignInStrings(product: "claude", machine: "fixture", status: "expired", expiredReason: nil))]
    var modesStable: Bool = true
    for mode in modes {
        view.setMode(mode)
        var positioned = window.frame
        positioned.origin.y = visible.minY + 4
        window.setFrame(positioned, display: false)
        let modeFrame: CGRect = window.frame
        let positionOK: Bool = modeFrame.minY < visible.minY + 8
        controller.update(claude: weekly, codex: weekly, interval: 1800, updated: now)
        let afterLoss: Bool = window.frame == modeFrame
        controller.update(claude: session, codex: weekly, interval: 1800, updated: now)
        let afterReturn: Bool = window.frame == modeFrame
        let sameMode: Bool = view.mode == mode
        let modeOK: Bool = positionOK && afterLoss && afterReturn && sameMode
        if !modeOK {
            print("DIAG K347-13 mode=\(mode) positioned=\(positionOK) afterLoss=\(afterLoss) afterReturn=\(afterReturn) sameMode=\(sameMode) before=\(modeFrame) after=\(window.frame)")
        }
        modesStable = modesStable && modeOK
    }
    check(modesStable, "K347-13 quota refresh leaves What's New, Claude Fix and remote sign-in frames alone")
}

private func renderK347SoundsPreviews(previewDir: URL, check: (Bool, String) -> Void) {
    let directory = previewDir.deletingLastPathComponent().appendingPathComponent("ccl-k347-previews", isDirectory: true)
    let directoryReady: Bool = (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW
    let soundKeys = ["sound5h", "sound7d", "reachedOn", "sound5hChoice", "sound7dChoice", "reachedChoice"]
    var base = saved
    for key in soundKeys { base.removeValue(forKey: key) }
    defaults.setVolatileDomain(base, forName: UserDefaults.argumentDomain)
    let priorSounds = soundKeys.map { (key: String) -> (String, Any?) in
        (key, defaults.object(forKey: key))
    }
    defer {
        for (key, value) in priorSounds { defaults.set(value, forKey: key) }
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
    }
    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: C3_PREVIEW_NOW)
    func render(_ name: String, language: String, showSession: Bool, soundsPage: Bool) {
        AppKitSelfTestWatchdog.shared.begin("K347 " + name)
        var prefs = saved
        prefs["lang"] = language
        prefs["advanced"] = false
        prefs["monitor_claude"] = true
        prefs["monitor_codex"] = true
        prefs["hiddenAccounts"] = [String]()
        prefs["menuAccount"] = [String: String]()
        prefs["sound5h"] = true
        prefs["sound7d"] = true
        prefs["reachedOn"] = true
        prefs["sound5hChoice"] = "drop"
        prefs["sound7dChoice"] = "celebrate"
        prefs["reachedChoice"] = "outage"
        defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
        let frame = k347SoundFrame(showSession: showSession)
        let result = k347RenderSounds(frame: frame, soundsPage: soundsPage)
        let expectedHeight: CGFloat = showSession ? 540 : 504
        let openHit: Bool = result.hits.contains { (hit: Hit) -> Bool in hit.id == "sounds:open" }
        let summaryRU: String = showSession ? "сброс 5 ч и недели · лимит" : "сброс недели · лимит"
        let summaryEN: String = showSession ? "5 h & week reset · limit reached" : "week reset · limit reached"
        let expectedSummary: String = language == "ru" ? summaryRU : summaryEN
        let summaryOK: Bool = soundsSummary(frame: frame) == expectedSummary
        let pageHeightOK: Bool = result.height == expectedHeight
        let hitGeometryOK: Bool = k347HitsMatch(result.hits, k347ExpectedHits(showSession: showSession, height: expectedHeight))
        let pageOK: Bool = pageHeightOK && hitGeometryOK && summaryOK
        let settingsOK: Bool = openHit && summaryOK
        let layoutOK: Bool = soundsPage ? pageOK : settingsOK
        guard directoryReady, layoutOK, let image = result.image,
              image.width == Int(PANEL_W * 2), image.height == Int(ceil(result.height * 2)),
              let destination = CGImageDestinationCreateWithURL(directory.appendingPathComponent(name) as CFURL,
                  "public.png" as CFString, 1, nil) else {
            print("DIAG K347-PNG \(name) directory=\(directoryReady) layout=\(layoutOK) height=\(result.height) hits=\(result.hits.count) summary=\(summaryOK)")
            check(false, "K347-PNG " + name)
            return
        }
        CGImageDestinationAddImage(destination, image, nil)
        let ok: Bool = CGImageDestinationFinalize(destination)
        if !ok { print("DIAG K347-PNG \(name) finalize=false") }
        check(ok, "K347-PNG " + name)
    }
    for language in ["ru", "en"] {
        render("k347-sounds-without-session-\(language).png", language: language, showSession: false, soundsPage: true)
        render("k347-sounds-with-session-\(language).png", language: language, showSession: true, soundsPage: true)
    }
    render("k347-settings-without-session-ru.png", language: "ru", showSession: false, soundsPage: false)
    render("k347-settings-with-session-ru.png", language: "ru", showSession: true, soundsPage: false)
}

// 3.4.8, part 1: the panel picture on the clipboard. Every check uses a uniquely
// named pasteboard and synthetic accounts; NSPasteboard.general is never touched.
// A click on the "snapshot" button writes to the view's snapshotPasteboard, which is
// the owner's clipboard by default. Only click it after replacing that pasteboard
// with a named one, right after creating the view, as k348ClickChecks does.
private struct K348Pixels {
    let width: Int
    let height: Int
    let bytes: [UInt8]   // tightly packed RGBA, the top row first

    func alpha(_ x: Int, _ y: Int) -> Int {
        let insideX: Bool = x >= 0 && x < width
        let insideY: Bool = y >= 0 && y < height
        guard insideX, insideY else { return -1 }
        let offset: Int = (y * width + x) * 4 + 3
        return Int(bytes[offset])
    }
    func same(as other: K348Pixels) -> Bool {
        let sameWidth: Bool = width == other.width
        let sameHeight: Bool = height == other.height
        guard sameWidth, sameHeight else { return false }
        return bytes == other.bytes
    }
}

private struct K348Inputs {
    var interval: TimeInterval = 3600
    var updated: Date? = C3_PREVIEW_NOW
    var about = AboutState()
    var autoIntervals: [String: TimeInterval] = ["claude": 900, "codex": 14400]
}

private func k348Context(_ width: Int, _ height: Int) -> CGContext? {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let alphaInfo: UInt32 = CGImageAlphaInfo.premultipliedLast.rawValue
    return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                     bytesPerRow: width * 4, space: space, bitmapInfo: alphaInfo)
}

private func k348Pixels(_ image: CGImage?) -> K348Pixels? {
    guard let image = image, let ctx = k348Context(image.width, image.height) else { return nil }
    let width: Int = image.width
    let height: Int = image.height
    ctx.setBlendMode(.copy)
    ctx.interpolationQuality = .none
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
    return withExtendedLifetime(ctx) { () -> K348Pixels? in
        guard let data = ctx.data else { return nil }
        let count: Int = width * height * 4
        let start = data.assumingMemoryBound(to: UInt8.self)
        let bytes: [UInt8] = Array(UnsafeBufferPointer(start: start, count: count))
        return K348Pixels(width: width, height: height, bytes: bytes)
    }
}

/// Both corners of one horizontal edge are clear; points just inside the panel are opaque.
private func k348EdgeIsCut(_ pixels: K348Pixels, bottom: Bool, checkID: String) -> Bool {
    func row(_ distance: Int) -> Int { bottom ? pixels.height - 1 - distance : distance }
    var largestCornerAlpha: Int = 0
    for distance in 0..<4 {
        for x in 0..<4 {
            let left: Int = pixels.alpha(x, row(distance))
            let right: Int = pixels.alpha(pixels.width - 1 - x, row(distance))
            // -1 means a missing pixel: it must fail the check as well.
            largestCornerAlpha = max(largestCornerAlpha, abs(left), abs(right))
        }
    }
    let clear: Bool = largestCornerAlpha == 0
    let middle: Int = pixels.alpha(pixels.width / 2, row(6))
    let nearLeft: Int = pixels.alpha(48, row(48))
    let nearRight: Int = pixels.alpha(pixels.width - 49, row(48))
    let middleOpaque: Bool = middle == 255
    let nearLeftOpaque: Bool = nearLeft == 255
    let nearRightOpaque: Bool = nearRight == 255
    let opaque: Bool = middleOpaque && nearLeftOpaque && nearRightOpaque
    let matches: Bool = clear && opaque
    if !matches {
        print("DIAG \(checkID) bottom=\(bottom) cornerAlpha=\(largestCornerAlpha) middle=\(middle) left=\(nearLeft) right=\(nearRight) size=\(pixels.width)x\(pixels.height)")
    }
    return matches
}

private func k348Pasteboard() -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("ccl-k348-" + UUID().uuidString))
}

/// PNG stores straight alpha, so half-transparent edge pixels may come back slightly rounded.
private let K348_CODEC_TOLERANCE: Int = 3

/// The format found in the bytes themselves, whatever pasteboard type they are filed under.
private func k348Decode(_ data: Data) -> (format: String, pixels: K348Pixels)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let type = CGImageSourceGetType(source),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let pixels = k348Pixels(image) else { return nil }
    return (format: type as String, pixels: pixels)
}

/// One pasteboard item with a real PNG and a real TIFF at 144 dpi, both with clear corners
/// and, when the source picture is known, with its pixels.
private func k348PasteboardHoldsPicture(_ pasteboard: NSPasteboard, width: Int, height: Int,
                                        source: K348Pixels? = nil, checkID: String) -> Bool {
    let items: [NSPasteboardItem] = pasteboard.pasteboardItems ?? []
    let types: [NSPasteboard.PasteboardType] = items.first?.types ?? []
    let oneItem: Bool = items.count == 1
    let hasPNG: Bool = types.contains(.png)
    let hasTIFF: Bool = types.contains(.tiff)
    let oldTextGone: Bool = pasteboard.string(forType: .string) == nil
    guard let item = items.first,
          let png = item.data(forType: .png), let tiff = item.data(forType: .tiff),
          let pngRep = NSBitmapImageRep(data: png), let tiffRep = NSBitmapImageRep(data: tiff),
          let pngPicture = k348Decode(png), let tiffPicture = k348Decode(tiff) else {
        let typeNames: [String] = types.map { (kind: NSPasteboard.PasteboardType) -> String in kind.rawValue }
        print("DIAG \(checkID) items=\(items.count) types=\(typeNames) undecodable")
        return false
    }
    let isPNG: Bool = pngPicture.format == "public.png"
    let isTIFF: Bool = tiffPicture.format == "public.tiff"
    // Without a known source the two pictures are still compared with each other.
    let reference: K348Pixels = source ?? tiffPicture.pixels
    let pngDifference: Int = pngPicture.pixels.largestDifference(from: reference) ?? -1
    let tiffDifference: Int = tiffPicture.pixels.largestDifference(from: reference) ?? -1
    let pngSame: Bool = pngDifference >= 0 && pngDifference <= K348_CODEC_TOLERANCE
    let tiffSame: Bool = tiffDifference >= 0 && tiffDifference <= K348_CODEC_TOLERANCE
    let pngPixels: Bool = pngRep.pixelsWide == width && pngRep.pixelsHigh == height
    let tiffPixels: Bool = tiffRep.pixelsWide == width && tiffRep.pixelsHigh == height
    // PNG stores whole pixels per metre, so its point size is not exact.
    let pointWidth: CGFloat = CGFloat(width) / 2
    let pointHeight: CGFloat = CGFloat(height) / 2
    let pngWidth: Bool = abs(pngRep.size.width - pointWidth) <= 0.25
    let pngHeight: Bool = abs(pngRep.size.height - pointHeight) <= 0.25
    let tiffWidth: Bool = abs(tiffRep.size.width - pointWidth) <= 0.25
    let tiffHeight: Bool = abs(tiffRep.size.height - pointHeight) <= 0.25
    let topCut: Bool = k348EdgeIsCut(pngPicture.pixels, bottom: false, checkID: checkID)
    let bottomCut: Bool = k348EdgeIsCut(pngPicture.pixels, bottom: true, checkID: checkID)
    let contents: Bool = oneItem && hasPNG && hasTIFF && oldTextGone
    let pictures: Bool = isPNG && isTIFF && pngSame && tiffSame
    let sizes: Bool = pngPixels && tiffPixels
    let points: Bool = pngWidth && pngHeight && tiffWidth && tiffHeight
    let corners: Bool = topCut && bottomCut
    let layout: Bool = sizes && points && corners
    let matches: Bool = contents && pictures && layout
    if !matches {
        print("DIAG \(checkID) oneItem=\(oneItem) png=\(hasPNG) tiff=\(hasTIFF) oldTextGone=\(oldTextGone) pngPixels=\(pngPixels) tiffPixels=\(tiffPixels)")
        print("DIAG \(checkID) formats=\(pngPicture.format),\(tiffPicture.format) differences=\(pngDifference),\(tiffDifference) knownSource=\(source != nil)")
        print("DIAG \(checkID) pixels=\(width)x\(height) pngSize=\(pngRep.size) tiffSize=\(tiffRep.size) topCut=\(topCut) bottomCut=\(bottomCut)")
    }
    return matches
}

private func k348Preferences(_ saved: [String: Any], language: String, advanced: Bool, auto: Bool = false,
                             expanded: Bool = false) -> [String: Any] {
    var prefs = saved
    prefs["lang"] = language
    prefs["advanced"] = advanced
    prefs["autoPoll"] = auto
    prefs["advHistExpanded"] = expanded
    prefs["advHistProduct"] = "claude"
    prefs["monitor_claude"] = true
    prefs["monitor_codex"] = true
    prefs["hiddenAccounts"] = [String]()
    prefs["menuAccount"] = [String: String]()
    prefs["interval"] = 1800
    prefs["accountSubscriptionUSD"] = [String: Double]()
    prefs["productSubscriptionUSD"] = [String: Double]()
    return prefs
}

/// Claude from another computer and Codex from this one: the footer has a local product to select.
private func k348Pair() -> [AccountView] {
    var claude = c3PreviewView(product: "claude", machines: ["vps"])
    claude.caption = ""
    claude.data.resetCredits = 2
    var codex = c3PreviewView(product: "codex", identity: 2, machines: ["mac"])
    codex.isLocal = true
    codex.caption = ""
    codex.data.source = nil
    codex.data.resetCredits = 1
    return [claude, codex]
}

/// Four accounts: a second row of cards in Simple and four cards in Advanced.
private func k348Tall() -> [AccountView] {
    var views: [AccountView] = k348Pair()
    views.append(c3PreviewView(product: "claude", identity: 3, machines: ["vps-2"]))
    views.append(c3PreviewView(product: "codex", identity: 4, machines: ["vps-2"]))
    return views
}

private func k348Frame(_ views: [AccountView], now: Date, language: String) -> RemoteAccountFrame {
    let sync = ReaderSyncState(phase: .on, lastReadOkAt: now)
    var frame = RemoteAccountFrame(now: now, sync: sync, allViews: views, visibleViews: views, displayedViews: views)
    frame.subscriptions = historySubscriptions(views: views, index: historyPreviewIndex(views), now: now, language: language)
    return frame
}

private func k348Height(_ frame: RemoteAccountFrame, advanced: Bool) -> CGFloat {
    let empty = LimitData(present: false)
    return withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) { () -> CGFloat in
        advanced ? advancedHeight(empty, empty) : panelMainHeight(empty, empty)
    }
}

/// The control picture: the panel renderer called directly, without the snapshot code.
private func k348Reference(_ frame: RemoteAccountFrame, advanced: Bool, inputs: K348Inputs) -> K348Pixels? {
    let empty = LimitData(present: false)
    let height: CGFloat = k348Height(frame, advanced: advanced)
    guard height.isFinite, height > 0 else { return nil }
    return withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) { () -> K348Pixels? in
        let pixelHeight: Int = Int(ceil(height * 2))
        guard let ctx = k348Context(720, pixelHeight) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(pixelHeight) - height * 2)
        ctx.scaleBy(x: 2, y: 2)
        let size = CGSize(width: PANEL_W, height: height)
        if advanced {
            _ = drawAdvanced(ctx, size: size, claude: empty, codex: empty, interval: inputs.interval,
                             updated: inputs.updated, about: inputs.about, autoIntervals: inputs.autoIntervals)
        } else {
            _ = drawPanel(ctx, size: size, claude: empty, codex: empty, interval: inputs.interval,
                          updated: inputs.updated, about: inputs.about, autoIntervals: inputs.autoIntervals)
        }
        return k348Pixels(ctx.makeImage())
    }
}

private func k348Render(_ frame: RemoteAccountFrame, inputs: K348Inputs) -> CGImage? {
    let empty = LimitData(present: false)
    return renderPanelSnapshot(claude: empty, codex: empty, interval: inputs.interval, updated: inputs.updated,
                               about: inputs.about, autoIntervals: inputs.autoIntervals, frame: frame)
}

/// The surrounding scene fixes the time zone and isolates history.
private func k348Snapshot(_ frame: RemoteAccountFrame, inputs: K348Inputs) -> CGImage? {
    withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) { () -> CGImage? in
        k348Render(frame, inputs: inputs)
    }
}

/// The body of a product function without comments and whitespace.
private func k348ProductBody(_ signature: String, end: String) -> String? {
    guard let source = k347ProductSource(),
          let start = source.range(of: signature),
          let stop = source.range(of: end, range: start.upperBound..<source.endIndex) else { return nil }
    let lines: [String] = String(source[start.upperBound..<stop.lowerBound]).components(separatedBy: "\n")
    let code: [String] = lines.map { (line: String) -> String in
        guard let comment = line.range(of: "//") else { return line }
        return String(line[..<comment.lowerBound])
    }
    let text: String = code.joined(separator: "")
    let compact: String = text.filter { (character: Character) -> Bool in !character.isWhitespace }
    return compact
}

private func k348RasterChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K348 snapshot raster")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
    let pair = k348Frame(k348Pair(), now: C3_PREVIEW_NOW, language: "ru")
    let inputs = K348Inputs()

    for advanced in [false, true] {
        let mode: String = advanced ? "Advanced" : "Simple"
        defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: advanced), forName: UserDefaults.argumentDomain)
        let height: CGFloat = k348Height(pair, advanced: advanced)
        let expectedHeight: Int = Int(ceil(height * 2))
        let image: CGImage? = k348Snapshot(pair, inputs: inputs)
        let spaceName: CFString? = image?.colorSpace?.name
        let actualSpace: String = (spaceName as String?) ?? "none"
        let expectedSpace: String = CGColorSpace.sRGB as String
        let widthOK: Bool = image?.width == 720
        let heightOK: Bool = image?.height == expectedHeight
        let spaceOK: Bool = actualSpace == expectedSpace
        let depthOK: Bool = image?.bitsPerComponent == 8
        let alphaOK: Bool = image?.alphaInfo == .premultipliedLast
        let sizeOK: Bool = widthOK && heightOK
        let formatOK: Bool = spaceOK && depthOK && alphaOK
        if !sizeOK || !formatOK {
            print("DIAG K348-01 \(mode) image=\(image != nil) width=\(image?.width ?? -1) height=\(image?.height ?? -1) expected=\(expectedHeight) space=\(actualSpace) depth=\(depthOK) alpha=\(alphaOK)")
        }
        check(sizeOK && formatOK, "K348-01 \(mode): the picture is 720px by twice the panel height, 8-bit sRGB with premultiplied alpha")

        var topCut: Bool = false
        var bottomCut: Bool = false
        var edgesOK: Bool = false
        if let pixels = k348Pixels(image) {
            topCut = k348EdgeIsCut(pixels, bottom: false, checkID: "K348-02 " + mode)
            bottomCut = k348EdgeIsCut(pixels, bottom: true, checkID: "K348-02 " + mode)
            // The hairline border alone covers the outermost half-point row at each
            // edge. A shift of a single pixel makes that row clear or opaque.
            let middle: Int = pixels.width / 2
            let firstRow: Int = pixels.alpha(middle, 0)
            let thirdRow: Int = pixels.alpha(middle, 2)
            let lastRow: Int = pixels.alpha(middle, pixels.height - 1)
            let nearLastRow: Int = pixels.alpha(middle, pixels.height - 3)
            let firstIsBorder: Bool = firstRow > 0 && firstRow < 255
            let lastIsBorder: Bool = lastRow > 0 && lastRow < 255
            let wholePixels: Bool = height * 2 == ceil(height * 2)
            let bottomOK: Bool = wholePixels ? lastIsBorder : lastRow < 255
            let insideOK: Bool = thirdRow == 255 && nearLastRow == 255
            edgesOK = firstIsBorder && bottomOK && insideOK
            if !edgesOK {
                print("DIAG K348-03 \(mode) height=\(height) first=\(firstRow) third=\(thirdRow) nearLast=\(nearLastRow) last=\(lastRow)")
            }
        } else { print("DIAG K348-02 \(mode) pixels unavailable") }
        check(topCut, "K348-02 \(mode): both top corners are transparent and the panel inside them is opaque")
        check(bottomCut, "K348-02 \(mode): both bottom corners are transparent and the panel inside them is opaque")
        check(edgesOK, "K348-03 \(mode): the panel starts at the first pixel row and ends at the last one")
    }

    // Every row height of the current layout is a whole number of points, so no
    // account data can produce a fractional pixel. Inspect the drawing code instead.
    var shiftedUp: Bool = false
    if let body = k348ProductBody("func renderPanelSnapshot(", end: "\n}\n") {
        let roundedUp: Bool = body.contains("letpixelHeight:Int=Int(ceil(size.height*scale))")
        let spareDefined: Bool = body.contains("letspare:CGFloat=CGFloat(pixelHeight)-size.height*scale")
        let shift = body.range(of: "ctx.translateBy(x:0,y:spare)")
        let scaling = body.range(of: "ctx.scaleBy(x:scale,y:scale)")
        var ordered: Bool = false
        if let shift = shift, let scaling = scaling { ordered = shift.upperBound <= scaling.lowerBound }
        let shifts: Int = body.components(separatedBy: "translateBy(").count - 1
        let oneShift: Bool = shifts == 1
        shiftedUp = roundedUp && spareDefined && ordered && oneShift
        if !shiftedUp {
            print("DIAG K348-03 source roundedUp=\(roundedUp) spare=\(spareDefined) ordered=\(ordered) shifts=\(shifts)")
        }
    } else { print("DIAG K348-03 source unavailable") }
    check(shiftedUp, "K348-03 source: a fractional height is rounded up and the spare part of a pixel stays below the panel")
}

private func k348FrameChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K348 snapshot frame and renderer")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    defer {
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    let empty = LimitData(present: false)
    func visibleKeys() -> [String] {
        displayAccountViews(empty, empty).map { (view: AccountView) -> String in view.historyKey }
    }
    let markerView: AccountView = c3PreviewView(product: "claude", identity: 9, machines: ["marker"])
    let markerKeys: [String] = [markerView.historyKey]
    let outer = k348Frame([markerView], now: C3_PREVIEW_NOW.addingTimeInterval(-3600), language: "ru")
    let passed = k348Frame(k348Tall(), now: C3_PREVIEW_NOW, language: "ru")
    let inputs = K348Inputs()
    defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: false), forName: UserDefaults.argumentDomain)

    // REMOTE_ACCOUNT_FRAME is private. Its clock and accounts are visible through
    // remoteRenderNow() and displayAccountViews(); without a frame they return the
    // current time and the preview accounts.
    let expected: K348Pixels? = k348Reference(passed, advanced: false, inputs: inputs)
    let outerPicture: K348Pixels? = k348Reference(outer, advanced: false, inputs: inputs)
    var insideNow: Date? = nil
    var insideKeys: [String] = []
    let nested: CGImage? = withRemoteRenderScene(frame: outer, timeZone: C3_PREVIEW_ZONE, manual: .idle) { () -> CGImage? in
        let result: CGImage? = k348Render(passed, inputs: inputs)
        insideNow = remoteRenderNow()
        insideKeys = visibleKeys()
        return result
    }
    var drewPassed: Bool = false
    var framesDiffer: Bool = false
    if let actual = k348Pixels(nested), let expected = expected, let outerPicture = outerPicture {
        drewPassed = actual.same(as: expected)
        framesDiffer = !expected.same(as: outerPicture)
    }
    let clockKept: Bool = insideNow == outer.now
    let accountsKept: Bool = insideKeys == markerKeys
    let nestedOK: Bool = drewPassed && framesDiffer && clockKept && accountsKept
    if !nestedOK {
        print("DIAG K348-05 nested drewPassed=\(drewPassed) framesDiffer=\(framesDiffer) clockKept=\(clockKept) accountsKept=\(accountsKept) keys=\(insideKeys)")
    }
    check(nestedOK, "K348-05 the picture shows the passed frame; the frame that was current before the call is back after it")

    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: Date())
    REMOTE_ACCOUNT_VIEWS_PREVIEW = [markerView]
    func noFrame() -> Bool {
        let offset: TimeInterval = abs(remoteRenderNow().timeIntervalSinceNow)
        let liveClock: Bool = offset < 60
        let liveAccounts: Bool = visibleKeys() == markerKeys
        return liveClock && liveAccounts
    }
    let emptyBefore: Bool = noFrame()
    let alone: CGImage? = k348Render(passed, inputs: inputs)
    let emptyAfter: Bool = noFrame()
    let passedRows: Int = Int(ceil(k348Height(passed, advanced: false) * 2))
    let outerRows: Int = Int(ceil(k348Height(outer, advanced: false) * 2))
    let aloneRows: Bool = alone?.height == passedRows
    let rowsDiffer: Bool = passedRows != outerRows
    let aloneOK: Bool = emptyBefore && emptyAfter && aloneRows && rowsDiffer
    if !aloneOK {
        print("DIAG K348-05 nil before=\(emptyBefore) after=\(emptyAfter) height=\(alone?.height ?? -1) passed=\(passedRows) marker=\(outerRows)")
    }
    check(aloneOK, "K348-05 without a current frame the picture still uses the passed one and leaves no frame behind")

    let pair = k348Frame(k348Pair(), now: C3_PREVIEW_NOW, language: "ru")
    var detailed = K348Inputs()
    detailed.about.availVersion = "9.9.9"
    for advanced in [false, true] {
        let mode: String = advanced ? "Advanced" : "Simple"
        let renderer: String = advanced ? "drawAdvanced" : "drawPanel"
        AppKitSelfTestWatchdog.shared.begin("K348-06 " + mode)
        var allMatch: Bool = true
        for auto in [false, true] {
            defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: advanced, auto: auto),
                forName: UserDefaults.argumentDomain)
            // Controls prove that the interval, the Auto intervals and the update
            // badge reach the drawing: a dropped argument changes the picture.
            var otherInterval = detailed
            if auto { otherInterval.autoIntervals = [:] } else { otherInterval.interval = 900 }
            var otherAbout = detailed
            otherAbout.about = AboutState()
            guard let actual = k348Pixels(k348Snapshot(pair, inputs: detailed)),
                  let direct = k348Reference(pair, advanced: advanced, inputs: detailed),
                  let intervalControl = k348Reference(pair, advanced: advanced, inputs: otherInterval),
                  let aboutControl = k348Reference(pair, advanced: advanced, inputs: otherAbout) else {
                print("DIAG K348-06 \(mode) auto=\(auto) pixels unavailable")
                allMatch = false
                continue
            }
            let equal: Bool = actual.same(as: direct)
            let intervalMatters: Bool = !direct.same(as: intervalControl)
            let aboutMatters: Bool = !direct.same(as: aboutControl)
            let matches: Bool = equal && intervalMatters && aboutMatters
            if !matches {
                print("DIAG K348-06 \(mode) auto=\(auto) equal=\(equal) intervalMatters=\(intervalMatters) aboutMatters=\(aboutMatters) actual=\(actual.width)x\(actual.height) direct=\(direct.width)x\(direct.height)")
            }
            allMatch = allMatch && matches
        }
        check(allMatch, "K348-06 \(mode): the picture is pixel for pixel what \(renderer) draws, including the interval and the update badge")
    }
}

private func k348DrawView(_ view: LimitsPanelView) -> Bool {
    let bounds = view.bounds
    guard let ctx = bitmapContext(Int(ceil(bounds.width)), Int(ceil(bounds.height))) else { return false }
    let previous = NSGraphicsContext.current
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    defer { NSGraphicsContext.current = previous }
    view.draw(bounds)
    return ctx.makeImage() != nil
}

private func k348ScrolledPanelChecks(_ check: (Bool, String) -> Void) {
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    let pasteboard = k348Pasteboard()
    defer {
        pasteboard.releaseGlobally()
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    let empty = LimitData(present: false)
    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: Date())
    REMOTE_ACCOUNT_VIEWS_PREVIEW = k348Tall()
    func copied(_ view: LimitsPanelView) -> K348Pixels? {
        pasteboard.clearContents()
        view.copyPanelSnapshot(to: pasteboard)
        guard view.snapshotCopied, let png = pasteboard.data(forType: .png),
              let rep = NSBitmapImageRep(data: png) else { return nil }
        return k348Pixels(rep.cgImage)
    }
    for advanced in [false, true] {
        let mode: String = advanced ? "Advanced" : "Simple"
        AppKitSelfTestWatchdog.shared.begin("K348-04 " + mode)
        defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: advanced), forName: UserDefaults.argumentDomain)
        let contentHeight: CGFloat = mainPanelHeight(empty, empty)
        let full = LimitsPanelView(frame: CGRect(x: 0, y: 0, width: PANEL_W, height: ceil(contentHeight)))
        let small = LimitsPanelView(frame: CGRect(x: 0, y: 0, width: PANEL_W, height: 240))
        for view in [full, small] {
            view.claude = empty
            view.codex = empty
        }
        let window = NSWindow(contentRect: small.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = small
        small.mainScroll = 60
        let drew: Bool = k348DrawView(small)
        let scrollBefore: CGFloat = small.mainScroll
        let overflow: Bool = small.bounds.height + 60 <= contentHeight
        let windowIsSmall: Bool = window.frame.height == small.bounds.height
        let scrolled: Bool = scrollBefore > 0

        // Each copy captures its own clock. Accept the comparison only between two
        // equal pictures of the full panel, so a minute boundary cannot decide it.
        var stable: Bool = false
        var same: Bool = false
        var rowsOK: Bool = false
        let expectedRows: Int = Int(ceil(contentHeight * 2))
        for _ in 0..<3 {
            guard !stable, let before = copied(full), let actual = copied(small), let after = copied(full) else { break }
            stable = before.same(as: after)
            same = actual.same(as: before)
            rowsOK = actual.width == 720 && actual.height == expectedRows
        }
        let scrollKept: Bool = small.mainScroll == scrollBefore
        let fixtureOK: Bool = drew && overflow && windowIsSmall && scrolled
        let pictureOK: Bool = stable && same && rowsOK
        let matches: Bool = fixtureOK && pictureOK && scrollKept
        if !matches {
            print("DIAG K348-04 \(mode) drew=\(drew) overflow=\(overflow) window=\(window.frame) bounds=\(small.bounds) content=\(contentHeight) scroll=\(scrollBefore) scrollKept=\(scrollKept)")
            print("DIAG K348-04 \(mode) stable=\(stable) same=\(same) rows=\(rowsOK) expectedRows=\(expectedRows)")
        }
        check(matches, "K348-04 \(mode): a panel taller than its scrolled window is copied whole, exactly as from a full window")
        full.mode = .settings    // ends the pending ticks
        small.mode = .settings
        window.close()
    }
}

private func k348PasteboardChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K348 snapshot pasteboard")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    let pasteboard = k348Pasteboard()
    defer {
        pasteboard.releaseGlobally()
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    func putText(_ text: String) -> Int {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return pasteboard.changeCount
    }
    defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: false), forName: UserDefaults.argumentDomain)
    let frame = k348Frame(k348Pair(), now: C3_PREVIEW_NOW, language: "ru")
    guard let image = k348Snapshot(frame, inputs: K348Inputs()) else {
        print("DIAG K348-07 snapshot unavailable")
        check(false, "K348-07 no picture to write")
        return
    }
    let points = NSSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2)
    _ = putText("k348 previous text")
    let written: Bool = writePanelSnapshot(image, size: points, to: pasteboard)
    let source: K348Pixels? = k348Pixels(image)
    let holdsPicture: Bool = k348PasteboardHoldsPicture(pasteboard, width: image.width, height: image.height, source: source, checkID: "K348-07 write")
    let holdsWritten: Bool = source != nil && holdsPicture
    if !written { print("DIAG K348-07 write returned false") }
    check(written && holdsWritten, "K348-07 one item replaces the previous contents with a real PNG and a real TIFF at 144 dpi; both decode to the picture with transparent corners")

    let previous: String = "k348 kept text"
    let count: Int = putText(previous)
    let zeroRefused: Bool = !writePanelSnapshot(image, size: .zero, to: pasteboard)
    let noHeightRefused: Bool = !writePanelSnapshot(image, size: NSSize(width: 360, height: 0), to: pasteboard)
    let noWidthRefused: Bool = !writePanelSnapshot(image, size: NSSize(width: 0, height: 300), to: pasteboard)
    let sameCount: Bool = pasteboard.changeCount == count
    let sameText: Bool = pasteboard.string(forType: .string) == previous
    let refused: Bool = zeroRefused && noHeightRefused && noWidthRefused
    let intact: Bool = sameCount && sameText
    if !refused || !intact {
        print("DIAG K348-08 zero=\(zeroRefused) noHeight=\(noHeightRefused) noWidth=\(noWidthRefused) sameCount=\(sameCount) sameText=\(sameText)")
    }
    check(refused && intact, "K348-08 an empty size is refused and the previous pasteboard contents stay")

    // The complete path from the panel: the size in points comes from the pixels.
    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: Date())
    REMOTE_ACCOUNT_VIEWS_PREVIEW = k348Pair()
    let empty = LimitData(present: false)
    let view = LimitsPanelView(frame: CGRect(x: 0, y: 0, width: PANEL_W, height: 300))
    view.claude = empty
    view.codex = empty
    let rows: Int = Int(ceil(mainPanelHeight(empty, empty) * 2))
    _ = putText("k348 previous text")
    view.copyPanelSnapshot(to: pasteboard)
    let panelCopy: Bool = k348PasteboardHoldsPicture(pasteboard, width: 720, height: rows, checkID: "K348-07 panel")
    view.mode = .settings
    check(panelCopy, "K348-07 a copy from the panel has the same contents: PNG and TIFF, half as many points as pixels")
}

/// Runs the main run loop in one mode, in short steps, until `done` or the deadline.
private func k348RunLoop(until deadline: TimeInterval, mode: RunLoop.Mode = .default, done: () -> Bool) {
    func step() {
        let ran: Bool = RunLoop.current.run(mode: mode, before: Date().addingTimeInterval(0.01))
        // A mode with nothing to serve returns at once: do not spin.
        if !ran { Thread.sleep(forTimeInterval: 0.005) }
    }
    while !done() && ProcessInfo.processInfo.systemUptime < deadline { step() }
    // A Mac stalled past the deadline still gets a short turn to serve an overdue timer.
    let graceEnd: TimeInterval = ProcessInfo.processInfo.systemUptime + 0.05
    repeat { step() } while !done() && ProcessInfo.processInfo.systemUptime < graceEnd
}

private func k348TickChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K348 copied tick")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    let pasteboard = k348Pasteboard()
    defer {
        pasteboard.releaseGlobally()
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: false), forName: UserDefaults.argumentDomain)
    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: Date())
    REMOTE_ACCOUNT_VIEWS_PREVIEW = k348Pair()
    let empty = LimitData(present: false)
    let view = LimitsPanelView(frame: CGRect(x: 0, y: 0, width: PANEL_W, height: 300))
    view.claude = empty
    view.codex = empty

    let startsLow: Bool = !view.snapshotCopied
    let countBefore: Int = pasteboard.changeCount
    view.copyPanelSnapshot(to: pasteboard)
    let raised: Bool = view.snapshotCopied
    let countFirst: Int = pasteboard.changeCount
    view.copyPanelSnapshot(to: pasteboard)
    let stillRaised: Bool = view.snapshotCopied
    let countSecond: Int = pasteboard.changeCount
    let bothWrote: Bool = countFirst != countBefore && countSecond != countFirst
    let raises: Bool = startsLow && raised && stillRaised && bothWrote
    if !raises {
        print("DIAG K348-09 startsLow=\(startsLow) raised=\(raised) stillRaised=\(stillRaised) counts=\(countBefore),\(countFirst),\(countSecond)")
    }
    check(raises, "K348-09 a copy from the main screen raises the tick and a repeated copy keeps it raised")

    let signIn = remoteSignInStrings(product: "claude", machine: "fixture", status: "expired", expiredReason: nil)
    let modes: [PanelMode] = [.settings, .sounds, .whatsnew, .claudeFix, .remoteSignIn(signIn)]
    let names: [String] = ["settings", "sounds", "whatsnew", "claudeFix", "remoteSignIn"]
    var allCleared: Bool = true
    var allIgnored: Bool = true
    for (index, mode) in modes.enumerated() {
        view.setMode(.main)
        view.copyPanelSnapshot(to: pasteboard)
        let raisedHere: Bool = view.snapshotCopied
        view.setMode(mode)
        let clearedNow: Bool = !view.snapshotCopied
        view.setMode(.main)
        let lowOnReturn: Bool = !view.snapshotCopied
        let cleared: Bool = raisedHere && clearedNow && lowOnReturn
        if !cleared {
            print("DIAG K348-09 leave mode=\(names[index]) raised=\(raisedHere) cleared=\(clearedNow) lowOnReturn=\(lowOnReturn)")
        }
        allCleared = allCleared && cleared

        view.setMode(mode)
        let marker: String = "k348 " + names[index]
        pasteboard.clearContents()
        pasteboard.setString(marker, forType: .string)
        let count: Int = pasteboard.changeCount
        view.copyPanelSnapshot(to: pasteboard)
        let sameCount: Bool = pasteboard.changeCount == count
        let sameText: Bool = pasteboard.string(forType: .string) == marker
        let staysLow: Bool = !view.snapshotCopied
        let ignored: Bool = sameCount && sameText && staysLow
        if !ignored {
            print("DIAG K348-09 outside mode=\(names[index]) sameCount=\(sameCount) sameText=\(sameText) staysLow=\(staysLow)")
        }
        allIgnored = allIgnored && ignored
    }
    check(allCleared, "K348-09 leaving the main screen for any other one drops the tick at once")
    check(allIgnored, "K348-09 outside the main screen a copy changes neither the pasteboard nor the tick")

    // One wait covers the expiry, the restart and the independence from copiedCmd.
    // Times count from the return of the copy, so a slow copy does not matter.
    AppKitSelfTestWatchdog.shared.begin("K348-10 tick expiry")
    view.setMode(.main)
    let command: String = "k348 fixture command"
    let commandTimer = Timer(timeInterval: 60, repeats: false) { (_: Timer) -> Void in }
    view.copiedCmd = command
    view.copiedTimer = commandTimer
    view.copyPanelSnapshot(to: pasteboard)
    let firstRaised: Bool = view.snapshotCopied
    let firstPress: TimeInterval = ProcessInfo.processInfo.systemUptime
    k348RunLoop(until: firstPress + 0.7) { () -> Bool in false }
    let waited: TimeInterval = ProcessInfo.processInfo.systemUptime - firstPress
    let mayHaveExpired: Bool = waited >= 1.5
    let firstKept: Bool = view.snapshotCopied || mayHaveExpired
    view.copyPanelSnapshot(to: pasteboard)
    let secondRaised: Bool = view.snapshotCopied
    let secondPress: TimeInterval = ProcessInfo.processInfo.systemUptime
    let commandWhileRaised: Bool = view.copiedCmd == command
    k348RunLoop(until: secondPress + 1.3) { () -> Bool in false }
    let checkedAt: TimeInterval = ProcessInfo.processInfo.systemUptime - secondPress
    // A stalled Mac may wake only after the proper expiry: then being down is correct.
    let mayHaveEnded: Bool = checkedAt >= 1.55
    let stillUp: Bool = view.snapshotCopied || mayHaveEnded
    k348RunLoop(until: secondPress + 2.2) { () -> Bool in !view.snapshotCopied }
    let endedAt: TimeInterval = ProcessInfo.processInfo.systemUptime - secondPress
    let expired: Bool = !view.snapshotCopied
    let bothRaised: Bool = firstRaised && secondRaised
    if !bothRaised || !firstKept || !stillUp || !expired {
        print("DIAG K348-10 firstRaised=\(firstRaised) firstKept=\(firstKept) waited=\(waited) secondRaised=\(secondRaised) stillUp=\(stillUp) at=\(checkedAt) expired=\(expired) at=\(endedAt)")
    }
    check(bothRaised && firstKept && expired, "K348-10 the tick stays up at first and is out 2.2 s after the last copy")
    check(secondRaised && stillUp, "K348-10 a repeated copy restarts the tick: it is still up 1.3 s later")

    // Holding a control or the scroller runs the loop in the tracking mode only. The
    // test's own repeating .common timer shows whether that mode serves timers here at all.
    AppKitSelfTestWatchdog.shared.begin("K348-25 tick while tracking")
    let probe = Timer(timeInterval: 0.05, repeats: true) { (_: Timer) -> Void in }
    RunLoop.main.add(probe, forMode: .common)
    view.copyPanelSnapshot(to: pasteboard)
    let trackingRaised: Bool = view.snapshotCopied
    let probeDue: Date = probe.fireDate
    let trackingStart: TimeInterval = ProcessInfo.processInfo.systemUptime
    k348RunLoop(until: trackingStart + 2.1, mode: .eventTracking) { () -> Bool in !view.snapshotCopied }
    let trackingEnded: TimeInterval = ProcessInfo.processInfo.systemUptime - trackingStart
    let trackingExpired: Bool = !view.snapshotCopied
    let modeServed: Bool = probe.fireDate > probeDue   // a repeating timer moves its date when it fires
    probe.invalidate()
    if !modeServed {
        print("DIAG K348-25 not verified: .eventTracking serves no .common timers in this run")
    }
    if !trackingRaised || !trackingExpired {
        print("DIAG K348-25 raised=\(trackingRaised) expired=\(trackingExpired) at=\(trackingEnded) modeServed=\(modeServed)")
    }
    let trackingOK: Bool = trackingExpired || !modeServed
    check(trackingRaised && trackingOK, "K348-25 the tick also expires while a control is tracking the mouse")

    let commandAfterExpiry: Bool = view.copiedCmd == command
    let timerUntouched: Bool = view.copiedTimer === commandTimer && commandTimer.isValid
    view.copyPanelSnapshot(to: pasteboard)
    view.copiedCmd = nil
    let snapshotKept: Bool = view.snapshotCopied
    view.copiedCmd = command
    view.setMode(.claudeFix)
    let commandAfterLeaving: Bool = view.copiedCmd == command
    // copyToClipboard writes to the general pasteboard, so only its code is inspected.
    let commandCode: String = k348ProductBody("func copyToClipboard(", end: "\n    }\n") ?? "snapshot source unavailable"
    let commandIgnoresSnapshot: Bool = !commandCode.lowercased().contains("snapshot")
    commandTimer.invalidate()
    view.copiedTimer = nil
    let commandKept: Bool = commandWhileRaised && commandAfterExpiry && commandAfterLeaving
    let snapshotIndependent: Bool = snapshotKept && commandIgnoresSnapshot
    let independent: Bool = commandKept && timerUntouched && snapshotIndependent
    if !independent {
        print("DIAG K348-11 whileRaised=\(commandWhileRaised) afterExpiry=\(commandAfterExpiry) afterLeaving=\(commandAfterLeaving) timer=\(timerUntouched) snapshotKept=\(snapshotKept) source=\(commandIgnoresSnapshot)")
    }
    check(independent, "K348-11 the copied-command tick and the snapshot tick do not affect each other")
}

private func renderK348SnapshotPreviews(previewDir: URL, check: (Bool, String) -> Void) {
    let directory = previewDir.deletingLastPathComponent().appendingPathComponent("ccl-k348-previews", isDirectory: true)
    let ready: Bool = (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let pasteboard = k348Pasteboard()
    defer {
        pasteboard.releaseGlobally()
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
    }
    var inputs = K348Inputs()
    inputs.interval = 1800
    func render(_ name: String, language: String, advanced: Bool, expanded: Bool = false, views: [AccountView]) {
        AppKitSelfTestWatchdog.shared.begin("K348 " + name)
        defaults.setVolatileDomain(k348Preferences(saved, language: language, advanced: advanced, expanded: expanded),
            forName: UserDefaults.argumentDomain)
        let frame = k348Frame(views, now: C3_PREVIEW_NOW, language: language)
        let rows: Int = Int(ceil(k348Height(frame, advanced: advanced) * 2))
        pasteboard.clearContents()
        var copied: Bool = false
        var source: K348Pixels? = nil
        if let image = k348Snapshot(frame, inputs: inputs) {
            let points = NSSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2)
            source = k348Pixels(image)
            copied = writePanelSnapshot(image, size: points, to: pasteboard)
        }
        let known: Bool = copied && source != nil
        let holds: Bool = known && k348PasteboardHoldsPicture(pasteboard, width: 720, height: rows, source: source, checkID: "K348-PNG " + name)
        // The file is exactly the PNG that a paste would receive.
        var stored: Bool = false
        if ready, holds, let png = pasteboard.data(forType: .png) {
            let file = directory.appendingPathComponent(name)
            let wrote: Bool = (try? png.write(to: file, options: .atomic)) != nil
            let readBack: Data? = try? Data(contentsOf: file)
            let sameBytes: Bool = readBack == png
            stored = wrote && sameBytes
        }
        if !stored { print("DIAG K348-PNG \(name) directory=\(ready) copied=\(copied) holds=\(holds) rows=\(rows)") }
        check(stored, "K348-PNG " + name)
    }
    for advanced in [false, true] {
        for language in ["ru", "en"] {
            let mode: String = advanced ? "advanced" : "simple"
            render("k348-snapshot-\(mode)-\(language).png", language: language, advanced: advanced, views: k348Pair())
        }
    }
    var sceneCalendar = Calendar(identifier: .gregorian)   // the calendar of a fixed render scene
    sceneCalendar.timeZone = C3_PREVIEW_ZONE
    render("k348-snapshot-history-ru.png", language: "ru", advanced: true, expanded: true,
           views: k348HistoryViews(now: C3_PREVIEW_NOW, calendar: sceneCalendar))
}

// 3.4.8, part 2: the snapshot button in the header. Slots are in top-origin points.
private func k348Slot(_ x: CGFloat, advanced: Bool) -> CGRect {
    CGRect(x: x, y: advanced ? 21 : 14, width: 24, height: 24)
}
private func k348SnapshotSlot(advanced: Bool) -> CGRect { k348Slot(advanced ? 272 : 268, advanced: advanced) }

private struct K348Drawing {
    let height: CGFloat
    let hits: [Hit]
    let image: CGImage
    let pixels: K348Pixels

    /// A top-origin slot in the coordinates of hits, whose origin is at the bottom.
    func hitRect(_ slot: CGRect) -> CGRect {
        CGRect(x: slot.minX, y: height - slot.maxY, width: slot.width, height: slot.height)
    }
    func found(_ id: String) -> [Hit] {
        hits.filter { (hit: Hit) -> Bool in hit.id == id }
    }
}

private func k348Draw(_ frame: RemoteAccountFrame, advanced: Bool, copied: Bool) -> K348Drawing? {
    let empty = LimitData(present: false)
    let height: CGFloat = k348Height(frame, advanced: advanced)
    guard height.isFinite, height > 0, let ctx = k348Context(720, Int(ceil(height * 2))) else { return nil }
    ctx.scaleBy(x: 2, y: 2)
    let size = CGSize(width: PANEL_W, height: height)
    let hits: [Hit] = withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) { () -> [Hit] in
        if advanced {
            return drawAdvanced(ctx, size: size, claude: empty, codex: empty, interval: 1800,
                                updated: C3_PREVIEW_NOW, snapshotCopied: copied)
        }
        return drawPanel(ctx, size: size, claude: empty, codex: empty, interval: 1800,
                         updated: C3_PREVIEW_NOW, snapshotCopied: copied)
    }
    guard let image = ctx.makeImage(), let pixels = k348Pixels(image) else { return nil }
    return K348Drawing(height: height, hits: hits, image: image, pixels: pixels)
}

private struct K348PixelRange {
    let columns: Range<Int>
    let rows: Range<Int>

    init(_ rect: CGRect) {
        columns = Int(rect.minX * 2)..<Int(rect.maxX * 2)
        rows = Int(rect.minY * 2)..<Int(rect.maxY * 2)
    }
    func contains(_ x: Int, _ y: Int) -> Bool {
        let inColumns: Bool = columns.contains(x)
        let inRows: Bool = rows.contains(y)
        return inColumns && inRows
    }
}

private extension K348Pixels {
    func channel(_ x: Int, _ y: Int, _ index: Int) -> Int {
        let insideX: Bool = x >= 0 && x < width
        let insideY: Bool = y >= 0 && y < height
        guard insideX, insideY else { return 0 }
        let offset: Int = (y * width + x) * 4 + index
        return Int(bytes[offset])
    }
    /// The largest difference between the colour channels of two pixels.
    func distance(_ x: Int, _ y: Int, fromX otherX: Int, y otherY: Int) -> Int {
        var largest: Int = 0
        for index in 0..<3 {
            let first: Int = channel(x, y, index)
            let second: Int = channel(otherX, otherY, index)
            largest = max(largest, abs(first - second))
        }
        return largest
    }
    /// The largest difference of any byte; nil when the sizes differ.
    func largestDifference(from other: K348Pixels) -> Int? {
        let sameWidth: Bool = width == other.width
        let sameHeight: Bool = height == other.height
        guard sameWidth, sameHeight else { return nil }
        var largest: Int = 0
        for index in bytes.indices {
            let difference: Int = abs(Int(bytes[index]) - Int(other.bytes[index]))
            if difference > largest { largest = difference }
        }
        return largest
    }
    /// Pixels with any byte further off than `tolerance`; nil when the sizes differ.
    func pixelsBeyond(_ tolerance: Int, from other: K348Pixels) -> Int? {
        let sameWidth: Bool = width == other.width
        let sameHeight: Bool = height == other.height
        guard sameWidth, sameHeight else { return nil }
        var count: Int = 0
        for pixel in 0..<(width * height) {
            var largest: Int = 0
            for index in (pixel * 4)..<(pixel * 4 + 4) {
                let difference: Int = abs(Int(bytes[index]) - Int(other.bytes[index]))
                if difference > largest { largest = difference }
            }
            if largest > tolerance { count += 1 }
        }
        return count
    }
    func greenCount(_ rect: CGRect) -> Int {
        let range = K348PixelRange(rect)
        var count: Int = 0
        for y in range.rows {
            for x in range.columns {
                let red: Int = channel(x, y, 0)
                let green: Int = channel(x, y, 1)
                let blue: Int = channel(x, y, 2)
                let bright: Bool = green >= 120
                let overRed: Bool = green - red >= 50
                let overBlue: Bool = green - blue >= 40
                if bright && overRed && overBlue { count += 1 }
            }
        }
        return count
    }
    /// Pixels that differ from the slot's own corner, where no symbol reaches.
    func inkCount(_ rect: CGRect) -> Int {
        let range = K348PixelRange(rect)
        var count: Int = 0
        for y in range.rows {
            for x in range.columns {
                let difference: Int = distance(x, y, fromX: range.columns.lowerBound, y: range.rows.lowerBound)
                if difference >= 25 { count += 1 }
            }
        }
        return count
    }
    /// Differing pixels outside (or inside) a rectangle; nil when the sizes differ.
    func differences(from other: K348Pixels, in rect: CGRect, inside: Bool) -> Int? {
        let sameWidth: Bool = width == other.width
        let sameHeight: Bool = height == other.height
        guard sameWidth, sameHeight else { return nil }
        let range = K348PixelRange(rect)
        var count: Int = 0
        for y in 0..<height {
            for x in 0..<width {
                if range.contains(x, y) != inside { continue }
                let offset: Int = (y * width + x) * 4
                var equal: Bool = true
                for index in offset..<(offset + 4) where bytes[index] != other.bytes[index] { equal = false }
                if !equal { count += 1 }
            }
        }
        return count
    }
}

private func k348SameHits(_ first: [Hit], _ second: [Hit]) -> Bool {
    guard first.count == second.count else { return false }
    return zip(first, second).allSatisfy { (pair: (Hit, Hit)) -> Bool in
        let sameID: Bool = pair.0.id == pair.1.id
        let sameRect: Bool = pair.0.rect == pair.1.rect
        return sameID && sameRect
    }
}

/// Camera, gear and refresh are each in their slot, apart, and win the click at their centres.
private func k348HeaderMatches(_ drawing: K348Drawing, advancedHeader: Bool, checkID: String) -> Bool {
    let ids: [String] = ["snapshot", "settings", "refresh"]
    let columns: [CGFloat] = advancedHeader ? [272, 298, 324] : [268, 294, 320]
    var rects: [CGRect] = []
    var allPlaced: Bool = true
    for (index, id) in ids.enumerated() {
        let expected: CGRect = drawing.hitRect(k348Slot(columns[index], advanced: advancedHeader))
        let found: [Hit] = drawing.found(id)
        // Setup cards share the "settings" id with the gear, which is drawn first.
        let countOK: Bool = id == "settings" ? !found.isEmpty : found.count == 1
        let rectOK: Bool = found.first?.rect == expected
        let center = CGPoint(x: expected.midX, y: expected.midY)
        let clicked: String = panelHit(at: center, hits: drawing.hits)?.id ?? "none"
        let clickOK: Bool = clicked == id
        let placed: Bool = countOK && rectOK && clickOK
        if !placed {
            print("DIAG \(checkID) \(id) count=\(found.count) rect=\(String(describing: found.first?.rect)) expected=\(expected) clicked=\(clicked)")
        }
        allPlaced = allPlaced && placed
        if let rect = found.first?.rect { rects.append(rect) }
    }
    var apart: Bool = rects.count == 3
    for first in rects.indices {
        for second in rects.indices where second > first {
            if rects[first].intersects(rects[second]) { apart = false }
        }
    }
    if !apart { print("DIAG \(checkID) header rects=\(rects)") }
    return allPlaced && apart
}

private func k348HeaderChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K348 header buttons")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
    func configure(_ language: String, advanced: Bool, paused: Bool = false) {
        var prefs = k348Preferences(saved, language: language, advanced: advanced)
        prefs["monitor_claude"] = !paused
        prefs["monitor_codex"] = !paused
        defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    }
    for advanced in [false, true] {
        let mode: String = advanced ? "Advanced" : "Simple"
        for language in ["ru", "en"] {
            configure(language, advanced: advanced)
            let label: String = "K348-12 \(mode) \(language)"
            var matches: Bool = false
            if let drawing = k348Draw(k348Frame(k348Pair(), now: C3_PREVIEW_NOW, language: language), advanced: advanced, copied: false) {
                matches = k348HeaderMatches(drawing, advancedHeader: advanced, checkID: label)
            } else { print("DIAG \(label) drawing unavailable") }
            check(matches, label + ": camera, gear and refresh have their own 24pt slots and win the click at their centres")
        }

        // With no accounts Advanced falls back to the Simple screen and its header.
        let none = k348Frame([], now: C3_PREVIEW_NOW, language: "ru")
        configure("ru", advanced: advanced)
        var emptyOK: Bool = false
        if let drawing = k348Draw(none, advanced: advanced, copied: false) {
            emptyOK = k348HeaderMatches(drawing, advancedHeader: false, checkID: "K348-13 \(mode) empty")
        } else { print("DIAG K348-13 \(mode) empty drawing unavailable") }
        check(emptyOK, "K348-13 \(mode): the snapshot button is there without accounts")

        configure("ru", advanced: advanced, paused: true)
        let isPaused: Bool = monitoringPaused()
        var pausedEmptyOK: Bool = false
        var pausedRemoteOK: Bool = false
        let remote: [AccountView] = [c3PreviewView(product: "claude", machines: ["vps"])]
        if let drawing = k348Draw(none, advanced: advanced, copied: false) {
            pausedEmptyOK = k348HeaderMatches(drawing, advancedHeader: false, checkID: "K348-13 \(mode) paused empty")
        }
        if let drawing = k348Draw(k348Frame(remote, now: C3_PREVIEW_NOW, language: "ru"), advanced: advanced, copied: false) {
            pausedRemoteOK = k348HeaderMatches(drawing, advancedHeader: advanced, checkID: "K348-13 \(mode) paused remote")
        }
        let pausedOK: Bool = isPaused && pausedEmptyOK && pausedRemoteOK
        if !pausedOK {
            print("DIAG K348-13 \(mode) paused=\(isPaused) empty=\(pausedEmptyOK) remote=\(pausedRemoteOK)")
        }
        check(pausedOK, "K348-13 \(mode): the snapshot button is there while polling is paused, with and without accounts")
    }

    // The tick replaces the camera and touches nothing else.
    let scenes: [(name: String, advanced: Bool, views: [AccountView])] = [
        ("Simple", false, k348Pair()), ("Advanced", true, k348Pair()), ("Advanced without accounts", true, [])
    ]
    for scene in scenes {
        AppKitSelfTestWatchdog.shared.begin("K348-14 " + scene.name)
        configure("ru", advanced: scene.advanced)
        let frame = k348Frame(scene.views, now: C3_PREVIEW_NOW, language: "ru")
        let advancedHeader: Bool = scene.advanced && !scene.views.isEmpty
        let slot: CGRect = k348SnapshotSlot(advanced: advancedHeader)
        var matches: Bool = false
        if let camera = k348Draw(frame, advanced: scene.advanced, copied: false),
           let tick = k348Draw(frame, advanced: scene.advanced, copied: true) {
            let cameraGreen: Int = camera.pixels.greenCount(slot)
            let tickGreen: Int = tick.pixels.greenCount(slot)
            let cameraInk: Int = camera.pixels.inkCount(slot)
            let outside: Int = tick.pixels.differences(from: camera.pixels, in: slot, inside: false) ?? -1
            let noGreen: Bool = cameraGreen == 0
            let hasGreen: Bool = tickGreen >= 8
            let hasCamera: Bool = cameraInk >= 20
            let restSame: Bool = outside == 0
            let sameHits: Bool = k348SameHits(camera.hits, tick.hits)
            let symbols: Bool = noGreen && hasGreen && hasCamera
            matches = symbols && restSame && sameHits
            if !matches {
                print("DIAG K348-14 \(scene.name) cameraGreen=\(cameraGreen) tickGreen=\(tickGreen) cameraInk=\(cameraInk) outside=\(outside) sameHits=\(sameHits)")
            }
        } else { print("DIAG K348-14 \(scene.name) drawing unavailable") }
        check(matches, "K348-14 \(scene.name): a green tick replaces the camera; size, hits and every pixel outside the slot stay the same")
    }

    // Right of x = 200 the panel has only its vertical gradient, so the empty
    // column at x = 352 is the background of the same row.
    AppKitSelfTestWatchdog.shared.begin("K348-15 Advanced legend gap")
    configure("ru", advanced: true)
    let pair = k348Frame(k348Pair(), now: C3_PREVIEW_NOW, language: "ru")
    var gapOK: Bool = false
    if let camera = k348Draw(pair, advanced: true, copied: false), let tick = k348Draw(pair, advanced: true, copied: true) {
        let rows: Range<Int> = 42..<102
        let slotColumns: Range<Int> = 544..<592
        // The camera is wider than the tick: its left edge is the first changed column.
        let cameraLeft: Int? = slotColumns.first(where: { (x: Int) -> Bool in
            rows.contains(where: { (y: Int) -> Bool in
                let offset: Int = (y * 720 + x) * 4
                return camera.pixels.bytes[offset + 1] != tick.pixels.bytes[offset + 1]
            })
        })
        func hasInk(_ x: Int) -> Bool {
            rows.contains(where: { (y: Int) -> Bool in camera.pixels.distance(x, y, fromX: 704, y: y) > 8 })
        }
        if let left = cameraLeft {
            var labelRight: Int = left - 1
            while labelRight >= 400 && !hasInk(labelRight) { labelRight -= 1 }
            let labelFound: Bool = labelRight >= 400
            let gap: Int = left - labelRight - 1
            gapOK = labelFound && gap >= 12
            if !gapOK { print("DIAG K348-15 cameraLeft=\(left)px labelRight=\(labelRight)px gap=\(gap)px") }
        } else { print("DIAG K348-15 camera not found") }
    } else { print("DIAG K348-15 drawing unavailable") }
    check(gapOK, "K348-15 Advanced ru: at least 6pt of empty background separate the forecast legend from the camera")

    AppKitSelfTestWatchdog.shared.begin("K348-16 Simple subtitle")
    configure("ru", advanced: false)
    var longViews: [AccountView] = k348Pair()
    let longName: String = String(repeating: "W", count: 32)
    longViews[0].caption = longName
    longViews[0].customCaption = longName
    var subtitleOK: Bool = false
    if let short = k348Draw(pair, advanced: false, copied: false),
       let long = k348Draw(k348Frame(longViews, now: C3_PREVIEW_NOW, language: "ru"), advanced: false, copied: false) {
        // The subtitle starts at 56pt and may take 202pt.
        let limit: CGFloat = 259
        let beyond = CGRect(x: limit, y: 10, width: 293 - limit, height: 44)
        let lastLetters = CGRect(x: 230, y: 32, width: 28, height: 16)
        let past: Int = long.pixels.differences(from: short.pixels, in: beyond, inside: true) ?? -1
        let reached: Int = long.pixels.differences(from: short.pixels, in: lastLetters, inside: true) ?? -1
        let staysOut: Bool = past == 0
        let isLong: Bool = reached > 0
        subtitleOK = staysOut && isLong
        if !subtitleOK {
            print("DIAG K348-16 past=\(past) reached=\(reached) heights=\(short.height),\(long.height)")
        }
    } else { print("DIAG K348-16 drawing unavailable") }
    check(subtitleOK, "K348-16 a long Simple subtitle is shortened before the camera slot")
}

/// The view's own drawing at 2x, without its subviews.
private func k348DrawnView(_ view: LimitsPanelView) -> K348Pixels? {
    let bounds = view.bounds
    guard let ctx = k348Context(Int(ceil(bounds.width * 2)), Int(ceil(bounds.height * 2))) else { return nil }
    ctx.scaleBy(x: 2, y: 2)
    let previous = NSGraphicsContext.current
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    defer { NSGraphicsContext.current = previous }
    view.draw(bounds)
    return k348Pixels(ctx.makeImage())
}

private func k348SnapshotButtons(_ view: LimitsPanelView) -> [NSButton] {
    let buttons: [NSButton] = view.subviews.compactMap { (subview: NSView) -> NSButton? in subview as? NSButton }
    return buttons.filter { (button: NSButton) -> Bool in button.identifier?.rawValue == "snapshot" }
}

private func k348ButtonChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K348 native snapshot button")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    let pasteboard = k348Pasteboard()
    defer {
        pasteboard.releaseGlobally()
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: Date())
    REMOTE_ACCOUNT_VIEWS_PREVIEW = k348Pair()
    let empty = LimitData(present: false)
    func makeView() -> LimitsPanelView {
        let height: CGFloat = ceil(mainPanelHeight(empty, empty))
        let view = LimitsPanelView(frame: CGRect(x: 0, y: 0, width: PANEL_W, height: height))
        view.claude = empty
        view.codex = empty
        return view
    }
    /// Drops the tick without a redraw, so the next draw reuses the same button.
    func dropTick(_ view: LimitsPanelView) {
        view.mode = .settings
        view.mode = .main
    }
    func buttonMatches(_ view: LimitsPanelView, title: String, advancedHeader: Bool, checkID: String) -> Bool {
        let buttons: [NSButton] = k348SnapshotButtons(view)
        guard buttons.count == 1, let button = buttons.first else {
            print("DIAG \(checkID) buttons=\(buttons.count)")
            return false
        }
        let slot: CGRect = k348SnapshotSlot(advanced: advancedHeader)
        let expected = CGRect(x: slot.minX, y: view.bounds.height - slot.maxY, width: 24, height: 24)
        let label: String = button.accessibilityLabel() ?? "none"
        let tip: String = button.toolTip ?? "none"
        let labelOK: Bool = label == title
        let tipOK: Bool = tip == title
        let frameOK: Bool = button.frame == expected
        let usable: Bool = button.isEnabled && !button.isHidden
        let matches: Bool = labelOK && tipOK && frameOK && usable
        if !matches {
            print("DIAG \(checkID) label=\(label) tip=\(tip) frame=\(button.frame) expected=\(expected) usable=\(usable)")
        }
        return matches
    }
    let titles: [(language: String, idle: String, copied: String)] = [
        ("ru", "Скопировать снимок панели", "Скопировано"), ("en", "Copy panel snapshot", "Copied")
    ]
    for item in titles {
        var languageOK: Bool = true
        for advanced in [false, true] {
            let label: String = "K348-17 \(item.language) advanced=\(advanced)"
            defaults.setVolatileDomain(k348Preferences(saved, language: item.language, advanced: advanced), forName: UserDefaults.argumentDomain)
            let view = makeView()
            let firstDraw: Bool = k348DrawView(view)
            let idleOK: Bool = buttonMatches(view, title: item.idle, advancedHeader: advanced, checkID: label + " idle")
            view.copyPanelSnapshot(to: pasteboard)
            let raised: Bool = view.snapshotCopied
            let secondDraw: Bool = k348DrawView(view)
            let copiedOK: Bool = buttonMatches(view, title: item.copied, advancedHeader: advanced, checkID: label + " copied")
            dropTick(view)
            let thirdDraw: Bool = k348DrawView(view)
            let resetOK: Bool = buttonMatches(view, title: item.idle, advancedHeader: advanced, checkID: label + " reset")
            let drew: Bool = firstDraw && secondDraw && thirdDraw
            let namesOK: Bool = idleOK && copiedOK && resetOK
            let modeOK: Bool = drew && raised && namesOK
            if !modeOK {
                print("DIAG \(label) drew=\(drew) raised=\(raised) idle=\(idleOK) copied=\(copiedOK) reset=\(resetOK)")
            }
            languageOK = languageOK && modeOK
        }
        check(languageOK, "K348-17 \(item.language): the native button is enabled, and its name and one-line tooltip follow the tick and return after it")
    }

    var pausedPrefs = k348Preferences(saved, language: "ru", advanced: false)
    pausedPrefs["monitor_claude"] = false
    pausedPrefs["monitor_codex"] = false
    defaults.setVolatileDomain(pausedPrefs, forName: UserDefaults.argumentDomain)
    REMOTE_ACCOUNT_VIEWS_PREVIEW = []
    let pausedView = makeView()
    let pausedDrew: Bool = k348DrawView(pausedView)
    let pausedButton: Bool = buttonMatches(pausedView, title: titles[0].idle, advancedHeader: false, checkID: "K348-17 paused")
    let pausedState: Bool = monitoringPaused()
    if !pausedDrew || !pausedState { print("DIAG K348-17 paused drew=\(pausedDrew) paused=\(pausedState)") }
    check(pausedDrew && pausedState && pausedButton, "K348-17 the native button stays enabled while polling is paused and there are no accounts")
    REMOTE_ACCOUNT_VIEWS_PREVIEW = k348Pair()

    func copiedPicture(_ view: LimitsPanelView) -> K348Pixels? {
        pasteboard.clearContents()
        view.copyPanelSnapshot(to: pasteboard)
        guard view.snapshotCopied, let png = pasteboard.data(forType: .png),
              let rep = NSBitmapImageRep(data: png) else { return nil }
        return k348Pixels(rep.cgImage)
    }
    for advanced in [false, true] {
        let mode: String = advanced ? "Advanced" : "Simple"
        AppKitSelfTestWatchdog.shared.begin("K348-18 " + mode)
        defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: advanced), forName: UserDefaults.argumentDomain)
        let slot: CGRect = k348SnapshotSlot(advanced: advanced)
        let view = makeView()
        let idleGreen: Int = k348DrawnView(view)?.greenCount(slot) ?? -1
        let idleHits: [Hit] = view.hits
        let idleHeight: CGFloat = mainPanelHeight(empty, empty)
        view.copyPanelSnapshot(to: pasteboard)
        let tickGreen: Int = k348DrawnView(view)?.greenCount(slot) ?? -1
        let tickHeight: CGFloat = mainPanelHeight(empty, empty)
        let sameHits: Bool = k348SameHits(idleHits, view.hits)
        dropTick(view)
        let resetGreen: Int = k348DrawnView(view)?.greenCount(slot) ?? -1
        let idleOK: Bool = idleGreen == 0
        let tickOK: Bool = tickGreen >= 8
        let resetOK: Bool = resetGreen == 0
        let sameHeight: Bool = idleHeight == tickHeight
        let shows: Bool = idleOK && tickOK && resetOK
        let steady: Bool = sameHits && sameHeight && !idleHits.isEmpty
        if !shows || !steady {
            print("DIAG K348-18 \(mode) green=\(idleGreen),\(tickGreen),\(resetGreen) sameHits=\(sameHits) hits=\(idleHits.count) heights=\(idleHeight),\(tickHeight)")
        }
        check(shows && steady, "K348-18 \(mode): the panel shows the tick only while it is raised and keeps its height and hits")

        // As in K348-04, two equal pictures without the tick rule out a minute boundary.
        var stable: Bool = false
        var same: Bool = false
        var pictureGreen: Int = -1
        for _ in 0..<3 {
            guard !stable, let before = copiedPicture(view), let raised = copiedPicture(view) else { break }
            dropTick(view)
            guard let after = copiedPicture(view) else { break }
            dropTick(view)
            stable = before.same(as: after)
            same = raised.same(as: before)
            pictureGreen = raised.greenCount(slot)
        }
        let noTick: Bool = pictureGreen == 0
        let pictureOK: Bool = stable && same && noTick
        if !pictureOK { print("DIAG K348-19 \(mode) stable=\(stable) same=\(same) green=\(pictureGreen)") }
        check(pictureOK, "K348-19 \(mode): a picture copied while the tick is raised still shows the camera")
        view.mode = .settings
    }

    // Count the real assignments: the same text set again would restart the hover delay.
    AppKitSelfTestWatchdog.shared.begin("K348-20 tooltip assignments")
    defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: false), forName: UserDefaults.argumentDomain)
    let selector = NSSelectorFromString("setToolTip:")
    guard let method = class_getInstanceMethod(NSButton.self, selector) else {
        print("DIAG K348-20 method=false")
        check(false, "K348-20 tooltip setter unavailable")
        return
    }
    typealias SetToolTip = @convention(c) (NSView, Selector, NSString?) -> Void
    let original = unsafeBitCast(method_getImplementation(method), to: SetToolTip.self)
    var assignments: Int = 0
    let counting: @convention(block) (NSView, NSString?) -> Void = { (target: NSView, value: NSString?) -> Void in
        if target.identifier?.rawValue == "snapshot" { assignments += 1 }
        original(target, selector, value)
    }
    let countingIMP = imp_implementationWithBlock(counting)
    let savedIMP = method_setImplementation(method, countingIMP)
    defer {
        method_setImplementation(method, savedIMP)
        _ = imp_removeBlock(countingIMP)
    }
    let view = makeView()
    _ = k348DrawView(view)
    let afterFirst: Int = assignments
    _ = k348DrawView(view)
    let afterRepeat: Int = assignments
    view.copyPanelSnapshot(to: pasteboard)
    _ = k348DrawView(view)
    let afterTick: Int = assignments
    _ = k348DrawView(view)
    let afterTickRepeat: Int = assignments
    view.mode = .settings
    let setAtFirst: Bool = afterFirst > 0
    let setOnTick: Bool = afterTick > afterRepeat
    let idleQuiet: Bool = afterRepeat == afterFirst
    let tickQuiet: Bool = afterTickRepeat == afterTick
    let assignsOnChange: Bool = setAtFirst && setOnTick
    let quiet: Bool = idleQuiet && tickQuiet
    if !assignsOnChange || !quiet {
        print("DIAG K348-20 assignments=\(afterFirst),\(afterRepeat),\(afterTick),\(afterTickRepeat)")
    }
    check(assignsOnChange && quiet, "K348-20 the button's tooltip is assigned only when its text changes")
}

/// A press and its release, delivered to the button itself: an inactive panel may
/// swallow a first click sent through NSApplication. The release is queued first,
/// because a press alone leaves the button's tracking loop waiting forever.
private func k348SendClick(to button: NSButton, in window: NSWindow, number: Int) -> Bool {
    let center = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
    let point: CGPoint = button.convert(center, to: nil)
    let timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    guard let press = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
              timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
              eventNumber: number, clickCount: 1, pressure: 1),
          let release = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
              timestamp: timestamp + 0.01, windowNumber: window.windowNumber, context: nil,
              eventNumber: number, clickCount: 1, pressure: 0) else { return false }
    /// Looks at the next release without taking it from the queue.
    func ownReleaseIsNext() -> Bool {
        guard let next = NSApp.nextEvent(matching: .leftMouseUp, until: Date.distantPast,
                                         inMode: .default, dequeue: false) else { return false }
        let sameWindow: Bool = next.windowNumber == release.windowNumber
        let sameNumber: Bool = next.eventNumber == release.eventNumber
        return sameWindow && sameNumber
    }
    NSApp.postEvent(release, atStart: true)
    guard ownReleaseIsNext() else {
        print("DIAG K348-22 the test release is not next in the queue: no press sent")
        return false
    }
    button.mouseDown(with: press)
    // Drop the release if the button returned without tracking; other events stay queued.
    if ownReleaseIsNext() {
        _ = NSApp.nextEvent(matching: .leftMouseUp, until: Date.distantPast, inMode: .default, dequeue: true)
    }
    return true
}

private func k348ClickChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K348 open panel for clicks")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    let policy = NSApp.activationPolicy()
    let pasteboard = k348Pasteboard()
    let controller = PanelController()
    let view = controller.view, window = controller.panel
    view.snapshotPasteboard = pasteboard   // before anything can click the button
    window.isReleasedWhenClosed = false
    _ = NSApp.setActivationPolicy(.accessory)
    defer {
        view.mode = .settings
        window.close()
        pasteboard.releaseGlobally()
        _ = NSApp.setActivationPolicy(policy)
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: Date())
    REMOTE_ACCOUNT_VIEWS_PREVIEW = k348Pair()
    let empty = LimitData(present: false)
    view.claude = empty
    view.codex = empty
    /// Both handlers write to snapshotPasteboard. No click is sent unless it is the test's own.
    func isIsolated() -> Bool {
        let own: Bool = view.snapshotPasteboard.name == pasteboard.name
        let notGeneral: Bool = view.snapshotPasteboard.name != NSPasteboard.Name.general
        return own && notGeneral
    }

    var actionOK: Bool = true
    var mouseOK: Bool = true
    var number: Int = 0
    for advanced in [false, true] {
        let mode: String = advanced ? "Advanced" : "Simple"
        AppKitSelfTestWatchdog.shared.begin("K348-21 performClick " + mode)
        defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: advanced), forName: UserDefaults.argumentDomain)
        view.setMode(.main)
        window.orderFrontRegardless()
        let drew: Bool = k348DrawView(view)
        let rows: Int = Int(ceil(mainPanelHeight(empty, empty) * 2))
        guard drew, window.isVisible, isIsolated(), let button = k348SnapshotButtons(view).first else {
            print("DIAG K348-21 \(mode) drew=\(drew) visible=\(window.isVisible) isolated=\(isIsolated()) buttons=\(k348SnapshotButtons(view).count)")
            actionOK = false
            mouseOK = false
            continue
        }
        // AppKit does not document how far one write moves changeCount: measure it.
        let countBefore: Int = pasteboard.changeCount
        view.copyPanelSnapshot(to: pasteboard)
        let oneWrite: Int = pasteboard.changeCount - countBefore
        view.clearSnapshotCopied()

        pasteboard.clearContents()
        pasteboard.setString("k348 previous text", forType: .string)
        let actionBefore: Int = pasteboard.changeCount
        button.performClick(nil)
        let actionWrites: Int = pasteboard.changeCount - actionBefore
        let actionRaised: Bool = view.snapshotCopied
        let actionOnce: Bool = oneWrite > 0 && actionWrites == oneWrite
        let actionPicture: Bool = k348PasteboardHoldsPicture(pasteboard, width: 720, height: rows, checkID: "K348-21 " + mode)
        let actionMatches: Bool = actionRaised && actionOnce && actionPicture
        if !actionMatches {
            print("DIAG K348-21 \(mode) raised=\(actionRaised) writes=\(actionWrites) oneWrite=\(oneWrite) picture=\(actionPicture)")
        }
        actionOK = actionOK && actionMatches
        view.clearSnapshotCopied()

        AppKitSelfTestWatchdog.shared.begin("K348-22 mouse click " + mode)
        pasteboard.clearContents()
        pasteboard.setString("k348 previous text", forType: .string)
        let center = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
        let receiver: NSView? = view.hitTest(button.convert(center, to: view.superview))
        let hitsButton: Bool = receiver === button
        let mouseBefore: Int = pasteboard.changeCount
        number += 1
        let ready: Bool = hitsButton && isIsolated()
        let sent: Bool = ready && k348SendClick(to: button, in: window, number: number)
        let mouseWrites: Int = pasteboard.changeCount - mouseBefore
        let mouseRaised: Bool = view.snapshotCopied
        let mouseOnce: Bool = oneWrite > 0 && mouseWrites == oneWrite
        let mousePicture: Bool = k348PasteboardHoldsPicture(pasteboard, width: 720, height: rows, checkID: "K348-22 " + mode)
        let delivered: Bool = sent && mouseRaised
        let mouseMatches: Bool = delivered && mouseOnce && mousePicture
        if !mouseMatches {
            print("DIAG K348-22 \(mode) hitsButton=\(hitsButton) receiver=\(String(describing: receiver)) sent=\(sent) raised=\(mouseRaised) writes=\(mouseWrites) oneWrite=\(oneWrite) picture=\(mousePicture)")
        }
        mouseOK = mouseOK && mouseMatches
        view.clearSnapshotCopied()
    }
    check(actionOK, "K348-21 the native button's action copies one picture and raises the tick in both views")
    check(mouseOK, "K348-22 the button is on top at its centre, and a press with a release on it writes the picture exactly once in both views")

    // The run loop does not turn between the copy and the reopening, so the
    // tick's own timer cannot be what clears it.
    AppKitSelfTestWatchdog.shared.begin("K348-24 quick reopen")
    defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: false), forName: UserDefaults.argumentDomain)
    view.setMode(.main)
    window.orderFrontRegardless()
    view.copyPanelSnapshot(to: pasteboard)
    let raised: Bool = view.snapshotCopied
    controller.hide()
    let hidden: Bool = !window.isVisible
    let clearedByHide: Bool = !view.snapshotCopied
    view.setMode(.main)
    window.orderFrontRegardless()
    let reopened: Bool = window.isVisible
    let lowAfterReopen: Bool = !view.snapshotCopied
    let named: Bool = k348DrawView(view) && k348SnapshotButtons(view).first?.toolTip == "Скопировать снимок панели"
    let cycle: Bool = raised && hidden && reopened
    let cleared: Bool = clearedByHide && lowAfterReopen && named
    if !cycle || !cleared {
        print("DIAG K348-24 raised=\(raised) hidden=\(hidden) reopened=\(reopened) clearedByHide=\(clearedByHide) low=\(lowAfterReopen) named=\(named)")
    }
    check(cycle && cleared, "K348-24 a panel closed and opened again before the tick expires shows the camera")
}

/// The pair with 35 days of synthetic usage that ends on the day of `now`. The keys
/// are built exactly as dailyUsage reads them: its calendar's days through dayKey.
private func k348HistoryViews(now: Date, calendar: Calendar) -> [AccountView] {
    let today: Date = calendar.startOfDay(for: now)
    var views: [AccountView] = k348Pair()
    for back in 0..<35 {
        guard let date = calendar.date(byAdding: .day, value: -back, to: today) else { continue }
        let key: String = dayKey(date)
        let step: Int = back % 7 + 1
        views[0].usageDays[key] = ["claude-opus": DayModelUsage(input: 900_000 * step, output: 90_000 * step, turns: step)]
        views[1].usageDays[key] = ["gpt-6.1-sol": DayModelUsage(input: 700_000 * step, output: 50_000 * step, turns: step)]
    }
    return views
}

private func k348HistoryChecks(_ check: (Bool, String) -> Void) {
    AppKitSelfTestWatchdog.shared.begin("K348-23 expanded history")
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW, savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    let pasteboard = k348Pasteboard()
    defer {
        pasteboard.releaseGlobally()
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    let views: [AccountView] = k348HistoryViews(now: Date(), calendar: remoteRenderCalendar())
    SYNC_PREVIEW = k346SettingsSync(machineCount: 1, now: Date())
    REMOTE_ACCOUNT_VIEWS_PREVIEW = views
    let empty = LimitData(present: false)
    defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: true), forName: UserDefaults.argumentDomain)
    let collapsedHeight: CGFloat = mainPanelHeight(empty, empty)
    defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: true, expanded: true), forName: UserDefaults.argumentDomain)
    let expandedHeight: CGFloat = mainPanelHeight(empty, empty)
    let taller: Bool = expandedHeight >= collapsedHeight + 60
    let index: UsageIndex = historyPreviewIndex(views)
    let usedDays: Int = dailyUsage("claude", days: 35, index: index).filter { (day: DayUsage) -> Bool in day.tokens > 0 }.count
    let hasUsage: Bool = usedDays >= 30

    let full = LimitsPanelView(frame: CGRect(x: 0, y: 0, width: PANEL_W, height: ceil(expandedHeight)))
    let small = LimitsPanelView(frame: CGRect(x: 0, y: 0, width: PANEL_W, height: 300))
    for view in [full, small] {
        view.snapshotPasteboard = pasteboard
        view.claude = empty
        view.codex = empty
    }
    let overflow: Bool = small.bounds.height + 60 <= expandedHeight
    let expectedRows: Int = Int(ceil(expandedHeight * 2))
    // The full-height view draws the panel on the screen's own path. Two equal
    // drawings around the copy rule out a minute boundary, as in K348-04. The two paths
    // may smooth a few symbol edges differently: up to 0.2% of the pixels may be off.
    var stable: Bool = false
    var columns: Int = -1
    var rows: Int = -1
    var difference: Int = -1
    var offPixels: Int = -1
    for _ in 0..<3 {
        guard !stable, let before = k348DrawnView(full) else { break }
        pasteboard.clearContents()
        small.copyPanelSnapshot(to: pasteboard)
        guard small.snapshotCopied, let png = pasteboard.data(forType: .png),
              let picture = k348Decode(png)?.pixels, let after = k348DrawnView(full) else { break }
        stable = before.same(as: after)
        columns = picture.width
        rows = picture.height
        difference = picture.largestDifference(from: before) ?? -1
        offPixels = picture.pixelsBeyond(K348_CODEC_TOLERANCE, from: before) ?? -1
    }
    small.clearSnapshotCopied()
    let sizeOK: Bool = columns == 720 && rows == expectedRows
    let allowedOff: Int = 720 * expectedRows / 500
    let sameOK: Bool = offPixels >= 0 && offPixels <= allowedOff
    let fixtureOK: Bool = taller && hasUsage && overflow
    let pictureOK: Bool = stable && sizeOK && sameOK
    if !fixtureOK || !pictureOK {
        print("DIAG K348-23 collapsed=\(collapsedHeight) expanded=\(expandedHeight) usedDays=\(usedDays) overflow=\(overflow) stable=\(stable)")
        print("DIAG K348-23 size=\(columns)x\(rows) expectedRows=\(expectedRows) offPixels=\(offPixels) allowed=\(allowedOff) largestDifference=\(difference)")
    }
    check(fixtureOK && pictureOK, "K348-23 with the history open the picture is the whole expanded panel, as drawn at full height")
}

private func renderK348HeaderPreviews(previewDir: URL, check: (Bool, String) -> Void) {
    let directory = previewDir.deletingLastPathComponent().appendingPathComponent("ccl-k348-previews", isDirectory: true)
    let ready: Bool = (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
    for advanced in [false, true] {
        let mode: String = advanced ? "advanced" : "simple"
        let name: String = "k348-header-copied-\(mode)-ru.png"
        AppKitSelfTestWatchdog.shared.begin("K348 " + name)
        defaults.setVolatileDomain(k348Preferences(saved, language: "ru", advanced: advanced), forName: UserDefaults.argumentDomain)
        let drawing = k348Draw(k348Frame(k348Pair(), now: C3_PREVIEW_NOW, language: "ru"), advanced: advanced, copied: true)
        let green: Int = drawing?.pixels.greenCount(k348SnapshotSlot(advanced: advanced)) ?? -1
        let hasTick: Bool = green >= 8
        var stored: Bool = false
        if ready, hasTick, let image = drawing?.image,
           let destination = CGImageDestinationCreateWithURL(directory.appendingPathComponent(name) as CFURL,
               "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            stored = CGImageDestinationFinalize(destination)
        }
        if !stored { print("DIAG K348-PNG \(name) directory=\(ready) drawing=\(drawing != nil) green=\(green)") }
        check(stored, "K348-PNG " + name)
    }
}

private func k348SnapshotChecks(previewDir: URL, check: (Bool, String) -> Void) {
    k348RasterChecks(check)
    k348FrameChecks(check)
    k348ScrolledPanelChecks(check)
    k348PasteboardChecks(check)
    k348TickChecks(check)
    renderK348SnapshotPreviews(previewDir: previewDir, check: check)
    k348HeaderChecks(check)
    k348ButtonChecks(check)
    k348ClickChecks(check)
    k348HistoryChecks(check)
    renderK348HeaderPreviews(previewDir: previewDir, check: check)
}

private func renderK345AdvancedPreviews(directory: URL, check: (Bool, String) -> Void) {
    let directoryReady = (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }

    let week = k345CodexWeek()
    let empty = LimitData(present: false)
    let pixelsWide = Int(PANEL_W * 2)

    func render(_ index: UsageIndex, language: String) -> (bitmap: CGContext?, bars: [AdvancedDrawElement]) {
        var codex = c3PreviewView(product: "codex")
        codex.isLocal = true
        codex.caption = ""
        codex.data = LimitData(weekly: 57, weeklyReset: k345Now.addingTimeInterval(2 * 86_400), plan: "pro", asOf: k345Now)
        codex.usageDays = index.days["codex"] ?? [:]
        let views = [codex]

        var preferences = saved
        preferences["lang"] = language
        preferences["advanced"] = true
        preferences["advHistExpanded"] = true
        preferences["advHistProduct"] = "codex"
        preferences["monitor_claude"] = false
        preferences["monitor_codex"] = true
        preferences["autoPoll"] = true
        preferences["interval"] = 1800
        preferences["subCodex"] = 200.0
        preferences["productSubscriptionUSD"] = [String: Double]()
        preferences["accountSubscriptionUSD"] = [String: Double]()
        defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)

        var frame = RemoteAccountFrame(now: k345Now, sync: ReaderSyncState(phase: .on, lastReadOkAt: k345Now),
            allViews: views, visibleViews: views, displayedViews: views)
        frame.subscriptions = withRemoteRenderScene(frame: frame, timeZone: k345TimeZone, manual: .idle) {
            historySubscriptions(views: views, index: index, now: k345Now, language: language)
        }
        return withRemoteRenderScene(frame: frame, timeZone: k345TimeZone, manual: .idle) {
            let height = advancedHeight(empty, empty)
            guard height.isFinite, height > 0, let ctx = bitmapContext(pixelsWide, Int(ceil(height * 2))) else { return (nil, []) }
            ctx.scaleBy(x: 2, y: 2)
            var bars: [AdvancedDrawElement] = []
            let hits = drawAdvanced(ctx, size: CGSize(width: PANEL_W, height: height), claude: empty, codex: empty,
                interval: 1800, updated: k345Now, record: { element in
                    if element.id.hasPrefix("bar:") { bars.append(element) }
                })
            guard hits.contains(where: { $0.id == "moneysubscription:codex" }) else { return (nil, []) }
            return (ctx, bars)
        }
    }

    var weeklyBars: [[AdvancedDrawElement]] = []
    for language in ["ru", "en"] {
        let name = "k345-advanced-codex-\(language).png"
        AppKitSelfTestWatchdog.shared.begin("K345 " + name)
        let rendered = render(week.index, language: language)
        weeklyBars.append(rendered.bars)
        let ok: Bool
        if directoryReady, let image = rendered.bitmap?.makeImage(),
           let destination = CGImageDestinationCreateWithURL(directory.appendingPathComponent(name) as CFURL,
               "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            ok = CGImageDestinationFinalize(destination)
        } else {
            ok = false
        }
        check(ok, "K345-PNG " + name)
    }

    let expectedIDs = week.dates.flatMap { ["bar:codex:\($0):Astra", "bar:codex:\($0):Sol"] }.sorted()
    check(weeklyBars.allSatisfy { $0.map { $0.id }.sorted() == expectedIDs },
          "K345-37 each of the seven Codex bars draws Astra and Sol exactly once in both locales")

    // The first day is $46 Astra and $92 Sol, scaled by the $198 peak day.
    let expectedAstraHeight = max(0.6, CGFloat(28) * 46 / 198)
    let expectedSolHeight = max(0.6, CGFloat(28) * 92 / 198)
    let firstDay = week.dates[0]
    check(weeklyBars.allSatisfy { bars in
        guard let astra = bars.first(where: { $0.id == "bar:codex:\(firstDay):Astra" })?.rect.size.height,
              let sol = bars.first(where: { $0.id == "bar:codex:\(firstDay):Sol" })?.rect.size.height,
              astra > 0, sol > 0 else { return false }
        return abs(astra / sol - expectedAstraHeight / expectedSolHeight) < 1e-6
            && abs(astra - expectedAstraHeight) < 1e-6 && abs(sol - expectedSolHeight) < 1e-6
    }, "K345-38 the first day has the expected unclipped heights and Astra-to-Sol ratio")

    AppKitSelfTestWatchdog.shared.begin("K345 signed Codex day")
    let signed = k345SignedCodexDay()
    let signedBars = render(signed.index, language: "en").bars
    check(signedBars.map { $0.id } == ["bar:codex:\(signed.date):Sol"] && signedBars.allSatisfy { bar in
        let height = bar.rect.size.height
        return height.isFinite && height > 0
    }, "K345-39 the signed day draws only its positive Sol segment")
}

/// C5-25/26 run only after NSApplication registration. Every rectangle/text width
/// below is reported by the real drawAdvanced bitmap pass, never a layout replica.
@discardableResult
func runRemoteLimitsC5AppKitTests(previewDir: URL, files: inout [String], check: (Bool, String) -> Void) -> Int {
    guard CommandLine.arguments.contains("--subscriptions-selftest"), UserDefaults.standard is MemorySelfTestDefaults else {
        check(false, "C5-25/26 require isolated AppKit selftest defaults"); return 0
    }
    let defaults = UserDefaults.standard, saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedProductPrice = defaults.object(forKey: "productSubscriptionUSD")
    defer {
        defaults.set(savedProductPrice, forKey: "productSubscriptionUSD")
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
    }
    // These pictures are for visual review and have their own output directory.
    let k344Directory = previewDir.deletingLastPathComponent()
        .appendingPathComponent("ccl-k344-previews", isDirectory: true)
    let k344DirectoryReady: Bool
    do {
        try FileManager.default.createDirectory(at: k344Directory, withIntermediateDirectories: true)
        k344DirectoryReady = true
    } catch {
        k344DirectoryReady = false
    }
    func k344Bitmap(height: CGFloat) -> CGContext? {
        guard height.isFinite, height > 0, let ctx = bitmapContext(720, Int(ceil(height * 2))) else { return nil }
        ctx.scaleBy(x: 2, y: 2)
        return ctx
    }
    func saveK344PNG(_ ctx: CGContext?, name: String) {
        let ok: Bool
        if k344DirectoryReady, let image = ctx?.makeImage(),
           let destination = CGImageDestinationCreateWithURL(k344Directory.appendingPathComponent(name) as CFURL,
               "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            ok = CGImageDestinationFinalize(destination)
        } else {
            ok = false
        }
        check(ok, "K344-PNG " + name)
    }
    let now = c3PreviewDate("2026-11-01T09:34:00Z"), zone = TimeZone(secondsFromGMT: 3 * 3600)!
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
    func fixture() -> [AccountView] {
        // Limits and the final seven bars come from the accepted mockup. The
        // preceding days complete its monthly totals ($7000 / $6270) and active-day amounts.
        var claude = c3PreviewView(product: "claude", identity: 94, machines: ["vps"])
        claude.caption = ""; claude.tier = nil; claude.data.plan = "max"
        claude.data.session = 2; claude.data.weekly = 29
        claude.data.sessionReset = now.addingTimeInterval(5 * 3600 * (1 - 0.203))
        claude.data.weeklyReset = now.addingTimeInterval(168 * 3600 * (1 - 0.285))
        claude.data.scoped = ScopedLimit(name: "Fable", percent: 43, reset: claude.data.weeklyReset, severity: nil)
        var codex = c3PreviewView(product: "codex", identity: 95, machines: ["macbook", "vps"])
        codex.caption = ""; codex.data.session = nil; codex.data.sessionReset = nil
        codex.data.weekly = 77; codex.data.resetCredits = 1
        codex.data.weeklyReset = now.addingTimeInterval(168 * 3600 * (1 - 0.613))
        let last7: [Double] = [26, 23, 213, 152, 113, 317, 153]
        let astra7: [Double] = [25, 22, 180, 120, 85, 210, 108]
        func usage(_ usd: Double, model: String, turns: Int = 1) -> DayModelUsage {
            var unit = DayModelUsage(); unit.input = 1_000_000
            var value = DayModelUsage(); value.input = Int((usd / (apiCost(model, unit) ?? 1) * 1_000_000).rounded())
            value.turns = turns; return value
        }
        for i in 0..<35 {
            let date = calendar.date(byAdding: .day, value: i - 34, to: now)!
            let f = DateFormatter(); f.timeZone = zone; f.dateFormat = "yyyy-MM-dd"
            let key = f.string(from: date)
            if i >= 15 { claude.usageDays[key] = ["claude-opus": usage(350, model: "claude-opus")] }
            if i >= 28 {
                codex.usageDays[key] = ["gpt-6-astra": usage(astra7[i - 28], model: "gpt-6-astra"),
                    "gpt-6.1-sol": usage(last7[i - 28] - astra7[i - 28], model: "gpt-6.1-sol", turns: 0)]
            } else if i != 5 && i != 24 {
                codex.usageDays[key] = ["gpt-6.1-sol": usage((6270 - last7.reduce(0, +)) / 26, model: "gpt-6.1-sol")]
            }
        }
        for view in [claude, codex] { check(view.usageDays.count > 0, "C5-26 mockup has actual usage") }
        for viewIndex in 0..<2 {
            if viewIndex == 0 {
                claude.data.asOf = now; claude.data.source?.asOf = now; claude.data.source?.attemptAt = now
                claude.data.source?.lastSeenAt = now; claude.data.source?.freshUntil = now.addingTimeInterval(3600)
            } else {
                codex.data.asOf = now; codex.data.source?.asOf = now; codex.data.source?.attemptAt = now
                codex.data.source?.lastSeenAt = now; codex.data.source?.freshUntil = now.addingTimeInterval(3600)
            }
        }
        claude.data.source?.nextAt = now.addingTimeInterval(1800); claude.data.source?.interval = 1800
        claude.sourceReadings = [RemoteMachineReading(machineId: "c5-vps", name: "vps", asOf: now, interval: 1800, isLocal: false)]
        codex.isLocal = true; codex.data.source = nil
        codex.sourceReadings = [RemoteMachineReading(machineId: "c5-macbook", name: "macbook", asOf: now, interval: 1800, isLocal: true),
            RemoteMachineReading(machineId: "c5-vps", name: "vps", asOf: now.addingTimeInterval(-2701), interval: 1800, isLocal: false)]
        return [claude, codex]
    }
    var written = 0
    struct Rendered {
        var height: CGFloat
        var elements: [AdvancedDrawElement]
        var hits: [Hit]
        func element(_ id: String) -> AdvancedDrawElement? { elements.first { $0.id == id } }
    }
    func render(_ views: [AccountView], language: String, expanded: Bool = true, name: String? = nil,
                extra: [String: Any] = [:]) -> Rendered? {
        AppKitSelfTestWatchdog.shared.begin("C5-25/26 " + (name ?? language))
        var preferences = saved
        preferences["lang"] = language; preferences["advanced"] = true
        preferences["advHistExpanded"] = expanded; preferences["advHistProduct"] = "codex"
        preferences["autoPoll"] = true; preferences["interval"] = 1800
        preferences["subClaude"] = 200.0; preferences["subCodex"] = 200.0
        preferences["monitor_claude"] = views.contains { $0.product == "claude" }
        preferences["monitor_codex"] = views.contains { $0.product == "codex" }
        preferences["productSubscriptionUSD"] = [String: Double](); preferences["accountSubscriptionUSD"] = [String: Double]()
        preferences["hiddenAccounts"] = [String](); preferences["localAccountCaptions"] = [String: String]()
        for (key, value) in extra { preferences[key] = value }
        defaults.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
        var frame = RemoteAccountFrame(now: now, sync: ReaderSyncState(phase: .on, lastReadOkAt: now),
            allViews: views, visibleViews: views, displayedViews: views)
        frame.subscriptions = historySubscriptions(views: views, index: historyPreviewIndex(views), now: now, language: language)
        return withRemoteRenderScene(frame: frame, timeZone: zone, manual: .idle) {
            let empty = LimitData(present: false), height = advancedHeight(empty, empty)
            guard let ctx = bitmapContext(720, Int(ceil(height * 2))) else {
                check(false, "C5-26 bitmap allocation"); return nil
            }
            ctx.scaleBy(x: 2, y: 2)
            var elements: [AdvancedDrawElement] = []
            let hits = drawAdvanced(ctx, size: CGSize(width: 360, height: height), claude: empty, codex: empty,
                interval: 1800, updated: now, record: { elements.append($0) })
            check(hits.allSatisfy { $0.rect.minY >= 0 && $0.rect.maxY <= height }, "C5-26 actual hits inside bitmap \(language)")
            if let name = name, let image = ctx.makeImage(),
               let destination = CGImageDestinationCreateWithURL(previewDir.appendingPathComponent(name) as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, nil)
                let ok = CGImageDestinationFinalize(destination)
                check(ok && image.width == 720 && image.height == Int(ceil(height * 2)), "C5-26 @2x PNG " + name)
                if ok { files.append(name); written += 1 }
            } else if name != nil { check(false, "C5-26 cannot save preview") }
            return Rendered(height: height, elements: elements, hits: hits)
        }
    }
    func close(_ a: CGFloat?, _ b: CGFloat) -> Bool { a.map { abs($0 - b) <= 0.5 } ?? false }
    // Independent note text/geometry oracle for the accepted mockup amounts.
    // Measure the literal complete equation, then its literal short form, with
    // the same 9.5pt CoreText font used for drawing. The expected height comes
    // from those strings, never from the drawn count or product note layout.
    func notePrefix(_ language: String) -> String {
        language == "en" ? "on an active day at API price: " : "в активный день по API: "
    }
    func noteFits(_ text: String) -> Bool {
        let attr = ctAttr(text, ctFont(9.5, .regular), cg(.white))
        let width: CGFloat = lineWidth(CTLineCreateWithAttributedString(attr))
        return width <= 308
    }
    func expectedNotes(language: String, long: Bool = false, one: Bool = false) -> [String] {
        let prefix = notePrefix(language)
        let claudeTitle: String = long ? String(repeating: "Ж", count: 32) : "Claude Max"
        let codexTitle: String = long ? String(repeating: "Ж", count: 32) : "Codex Pro"
        if one {
            let full = prefix + codexTitle + " ≈ $190"
            if noteFits(full) { return [full] }
            let short = prefix + "Codex ≈ $190"
            if noteFits(short) { return [short] }
            return [String(prefix.dropLast()), "Codex ≈ $190"]
        }
        let full = "\(prefix)\(claudeTitle) ≈ $350 + \(codexTitle) ≈ $190 = $540"
        if noteFits(full) { return [full] }
        let short = prefix + "Claude ≈ $350 + Codex ≈ $190 = $540"
        if noteFits(short) { return [short] }
        let beforeResult = prefix + "Claude ≈ $350 + Codex ≈ $190"
        if noteFits(beforeResult) { return [beforeResult, "= $540"] }
        let first = prefix + "Claude ≈ $350"
        let remaining = "+ Codex ≈ $190 = $540"
        if noteFits(remaining) { return [first, remaining] }
        return [first, "+ Codex ≈ $190", "= $540"]
    }
    func noteStepsMatch(_ notes: [AdvancedDrawElement]) -> Bool {
        zip(notes, notes.dropFirst()).allSatisfy { (pair: (AdvancedDrawElement, AdvancedDrawElement)) -> Bool in
            close(pair.0.rect.maxY - pair.1.rect.maxY, 12)
        }
    }
    func noteBoundsMatch(_ notes: [AdvancedDrawElement], height: CGFloat) -> Bool {
        notes.allSatisfy { (element: AdvancedDrawElement) -> Bool in
            let right: Bool = element.rect.maxX <= 334.5
            let bottom: Bool = element.rect.minY >= 0
            let top: Bool = element.rect.maxY <= height
            let complete: Bool = !(element.text ?? "").contains("…")
            return right && bottom && top && complete
        }
    }
    func validate(_ result: Rendered, language: String, long: Bool = false, one: Bool = false) {
        let rows = one ? ["codex"] : ["claude", "codex"]
        let history = result.element("history"), selector = result.element("selector"), heading = result.element("history:heading")
        let expected = expectedNotes(language: language, long: long, one: one)
        let baseHistoryHeight: CGFloat = one ? 172 : 187
        let selectorExtra: CGFloat = long ? 22 : 0
        let notesExtra: CGFloat = CGFloat(expected.count - 1) * 12
        let expectedHistoryHeight: CGFloat = baseHistoryHeight + selectorExtra + notesExtra
        check(close(history?.rect.height, expectedHistoryHeight), "C5-26 \(language): actual history height")
        check(close(selector?.rect.maxY, (heading?.rect.maxY ?? 0) - (long ? 22 : 0)), "C5-26 \(language): actual selector top == hy (+22 for long L)")
        let segments = result.hits.filter { $0.id.hasPrefix("histsubscription:") }
        check(segments.count == rows.count && Set(segments.map { $0.rect.minY }).count == 1,
              "C5-26 \(language): actual selector has exactly one row of product tabs")
        for product in rows {
            let segment = result.element("segment:" + product)
            check(segment?.fontSize == 10.5 && (long ? segment?.text?.hasSuffix("…") == true : segment?.text == (product == "claude" ? "Claude Max" : "Codex Pro")),
                  "C5-26 \(language): actual segment text, fixed 10.5pt font and ellipsis")
            if long { check(segments.first { $0.id == "histsubscription:" + product }?.tooltip?.count == 32, "C5-26 full L in real tooltip/AX hit") }
            for (column, edge) in [CGFloat(190), 283, 334].enumerated() {
                check(close(result.element("money:\(product):\(column)")?.rect.maxX, edge), "C5-26 \(language): actual table right edge \(edge)")
            }
            check(result.element("moneytitle:" + product)?.fontSize == 10.5, "C5-26 actual table title font")
        }
        if !one {
            let a = result.element("money:claude:0"), b = result.element("money:codex:0")
            check(close(a.map { $0.rect.maxY - (b?.rect.maxY ?? 0) }, 15), "C5-26 \(language): drawn table rows are 15pt apart")
        }
        let notes = result.elements.filter { (element: AdvancedDrawElement) -> Bool in element.id.hasPrefix("note:") }
        let countMatches: Bool = notes.count == expected.count
        let boundsMatch: Bool = noteBoundsMatch(notes, height: result.height)
        let stepsMatch: Bool = noteStepsMatch(notes)
        let fits: Bool = countMatches && boundsMatch && stepsMatch
        check(fits, "C5-26 \(language): actual active-day note fits fully, with the expected line count and spacing")
        let actual = notes.map { (element: AdvancedDrawElement) -> String in element.text ?? "" }
        let textMatches: Bool = actual == expected
        if !fits || !textMatches {
            print("DIAG C5-26 \(language) one=\(one) long=\(long) count=\(countMatches) bounds=\(boundsMatch) steps=\(stepsMatch) expected=\(expected) actual=\(actual)")
        }
        check(textMatches, "C5-26 \(language): exact note with full names before product-name compression and rounded sum")
        for id in ["footer", "credit"] {
            check(result.element(id).map { $0.rect.minY >= 0 && $0.rect.maxY <= result.height } == true,
                  "C5-26 \(language): actual \(id) entirely inside window")
        }
        check(result.element("segment:codex")?.selected == true, "C5-26 actual draw selects Codex Pro")
    }
    for language in ["ru", "en"] {
        let views = fixture()
        if let main = render(views, language: language, name: "c5-26-advanced-\(language).png") {
            // 3.4.1: the Codex mockup has no session value, so its 50pt inactive row and
            // 1pt divider are gone: card 176 → 125, window 722 → 671 (owner 2026-11-02).
            let expected = expectedNotes(language: language)
            let expectedHeight: CGFloat = 671 + CGFloat(expected.count - 1) * 12
            check(close(main.height, expectedHeight), "C5-26 \(language): advancedHeight → drawAdvanced window includes the expected note lines")
            check(close(main.element("card:0")?.rect.height, 226) && close(main.element("card:1")?.rect.height, 125),
                  "C5-25 \(language): actual drawn cards are 226/125 without blank footer or empty Codex session")
            validate(main, language: language)
            var long = views
            for i in long.indices { long[i].customCaption = String(repeating: "Ж", count: 32); long[i].caption = long[i].customCaption! }
            if let drawn = render(long, language: language, name: language == "ru" ? "c5-26-long-labels-ru.png" : nil) {
                let expectedLong = expectedNotes(language: language, long: true)
                let noteDelta: CGFloat = CGFloat(expectedLong.count - expected.count) * 12
                let expectedDelta: CGFloat = 22 + noteDelta
                check(close(drawn.height - main.height, expectedDelta), "C5-26 \(language): real long selector grows whole window by22 plus note line delta")
                validate(drawn, language: language, long: true)
            }
        }
        if let one = render([views[1]], language: language, name: language == "ru" ? "c5-26-one-subscription-ru.png" : nil) {
            validate(one, language: language, one: true)
        }
        var costly = views
        for i in costly.indices {
            costly[i].customCaption = String(repeating: "Ж", count: 32)
            for day in Array(costly[i].usageDays.keys) {
                for model in Array(costly[i].usageDays[day]!.keys) { costly[i].usageDays[day]![model]!.input *= 1_000_000_000 }
            }
        }
        if let drawn = render(costly, language: language) {
            let notes = drawn.elements.filter { (element: AdvancedDrawElement) -> Bool in element.id.hasPrefix("note:") }
            // The index caps each scaled day/model at 10^15 input tokens.
            // Claude: $5e9/day. Codex: 31 Sol days at $2e9, two at $1e9,
            // plus seven Astra days at $10e9, over 33 active days.
            // The rounded terms sum to $9060606061.
            let first = notePrefix(language) + "Claude ≈ $5000000000"
            let expected = [first, "+ Codex ≈ $4060606061 = $9060606061"]
            let actual = notes.map { (element: AdvancedDrawElement) -> String in element.text ?? "" }
            let textMatches: Bool = actual == expected
            let boundsMatch: Bool = noteBoundsMatch(notes, height: drawn.height)
            let movesCodex: Bool = notes.contains { (element: AdvancedDrawElement) -> Bool in
                (element.text ?? "").hasPrefix("+ Codex ≈ $")
            }
            let fits: Bool = textMatches && boundsMatch && movesCodex
            let stepsMatch: Bool = notes.count == expected.count && noteStepsMatch(notes)
            check(fits, "C5-26 actual CoreText overflow moves the whole product item with its leading plus and exact sum")
            check(stepsMatch, "C5-26 actual wrapped note step12")
            let expectedHeight: CGFloat = 671 + 22 + CGFloat(expected.count - 1) * 12
            let heightMatches: Bool = close(drawn.height, expectedHeight)
            let creditFits: Bool = (drawn.element("credit")?.rect.minY ?? -1) >= 0
            check(heightMatches && creditFits, "C5-26 wrapped text grows real window with footer")
            if !fits || !stepsMatch || !heightMatches || !creditFits {
                print("DIAG C5-26 \(language) costly bounds=\(boundsMatch) steps=\(stepsMatch) height=\(drawn.height) expectedHeight=\(expectedHeight) credit=\(creditFits) expected=\(expected) actual=\(actual)")
            }
        }
        var offline = views
        for i in offline.indices {
            offline[i].isLocal = false; offline[i].state = .offline
            var source = RemoteSource(machineId: "c5-vps", machineName: "vps")
            source.asOf = now; source.lastSeenAt = now.addingTimeInterval(-3600); source.freshUntil = now.addingTimeInterval(3600)
            offline[i].data.source = source
        }
        if let drawn = render(offline, language: language) {
            check(close(drawn.element("card:0")?.rect.height, 244) && close(drawn.element("card:1")?.rect.height, 143)
                  && drawn.hits.filter { $0.id.hasPrefix("quotafeedback:") }.count == 2,
                  "C5-25 \(language): real status footer adds exactly18pt")
        }
        for count in 2...4 {
            var stack = views
            while stack.count < count {
                var other = views[1]; other.historyKey += "-\(stack.count)"; other.label = other.historyKey; other.usageDays = [:]
                stack.append(other)
            }
            if let drawn = render(stack, language: language, expanded: false) {
                let cards = drawn.elements.filter { $0.id.hasPrefix("card:") }
                check(cards.count == count && cards.allSatisfy { $0.rect.minX == 15 && $0.rect.width == 330 }, "C3-06 actual Advanced stack count/width")
                for i in cards.indices.dropFirst() { check(close(cards[i - 1].rect.minY - cards[i].rect.maxY, 5), "C3-06 actual5pt gap") }
                check(!drawn.hits.contains { $0.id.hasPrefix("histsubscription:") || $0.id.hasPrefix("moneysubscription:") }
                      && drawn.element("history")?.rect.height == 35, "C3-20 actual collapsed history has no tabs/table")
            }
        }
    }
    func renderK344SignInPreviews() {
        AppKitSelfTestWatchdog.shared.begin("K344 sign-in previews")
        let beforeArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(beforeArguments, forName: UserDefaults.argumentDomain) }
        var arguments = beforeArguments
        let walkthroughs: [(name: String, language: String, product: String, machine: String, reason: String, copiedCmd: String?)] = [
            ("k344-signin-claude-A-ru.png", "ru", "claude", "vps", "signin_required", nil),
            ("k344-signin-claude-B-ru.png", "ru", "claude", "vps", "cli_refresh_pending", nil),
            ("k344-signin-codex-A-en.png", "en", "codex", "alse-thinkpad", "signin_required", nil),
            ("k344-signin-codex-B-ru.png", "ru", "codex", "vps", "cli_refresh_pending", nil),
            ("k344-signin-claude-A-ru-copied.png", "ru", "claude", "vps", "signin_required", "claude auth login")
        ]
        for preview in walkthroughs {
            arguments["lang"] = preview.language
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            let copy = remoteSignInStrings(product: preview.product, machine: preview.machine,
                status: "expired", expiredReason: preview.reason)
            let height = claudeFixHeight(copy)
            let ctx = k344Bitmap(height: height)
            if let ctx = ctx {
                drawClaudeFix(ctx, size: CGSize(width: PANEL_W, height: height), copiedCmd: preview.copiedCmd, copy: copy)
            }
            saveK344PNG(ctx, name: preview.name)
        }

        arguments["lang"] = "ru"; arguments["advanced"] = false
        arguments["monitor_claude"] = true; arguments["monitor_codex"] = false
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        var claude = c3PreviewView(state: .signInRequired, status: "expired", machines: ["vps"])
        claude.data.source?.expiredReason = "signin_required"
        let frame = RemoteAccountFrame(now: C3_PREVIEW_NOW, sync: ReaderSyncState(phase: .on, lastReadOkAt: C3_PREVIEW_NOW),
            allViews: [claude], visibleViews: [claude], displayedViews: [claude])
        withRemoteRenderScene(frame: frame, timeZone: C3_PREVIEW_ZONE, manual: .idle) {
            let empty = LimitData(present: false)
            let height = panelMainHeight(empty, empty)
            let ctx = k344Bitmap(height: height)
            if let ctx = ctx {
                _ = drawPanel(ctx, size: CGSize(width: PANEL_W, height: height), claude: empty, codex: empty,
                    interval: 1800, updated: nil)
            }
            saveK344PNG(ctx, name: "k344-simple-signin-card-ru.png")
        }
    }
    func k344PriceButtons(_ views: [AccountView], language: String) {
        AppKitSelfTestWatchdog.shared.begin("K344 price buttons " + language)
        let beforeArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        let beforeSync = SYNC_PREVIEW
        var arguments = beforeArguments
        arguments["lang"] = language; arguments["advanced"] = true; arguments["advHistExpanded"] = true
        arguments["advHistProduct"] = "codex"
        arguments["monitor_claude"] = true; arguments["monitor_codex"] = true
        arguments["hiddenAccounts"] = [String](); arguments["accountSubscriptionUSD"] = [String: Double]()
        // The argument domain would mask the price written by mouseDown.
        arguments.removeValue(forKey: "productSubscriptionUSD")
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let beforePrices = defaults.object(forKey: "productSubscriptionUSD")
        defer {
            defaults.set(beforePrices, forKey: "productSubscriptionUSD")
            defaults.setVolatileDomain(beforeArguments, forName: UserDefaults.argumentDomain)
            SYNC_PREVIEW = beforeSync
        }
        let initialPrices = ["claude": 100.0, "codex": 200.0]
        let selectedPrices = ["claude": 100.0, "codex": 500.0]
        defaults.set(initialPrices, forKey: "productSubscriptionUSD")
        let syncUI = SyncUIState(phase: .on, lastSync: now)
        SYNC_PREVIEW = syncUI
        var frame = RemoteAccountFrame(now: now, sync: ReaderSyncState(phase: .on, lastReadOkAt: now),
            allViews: views, visibleViews: views, displayedViews: views)
        frame.subscriptions = historySubscriptions(views: views, index: historyPreviewIndex(views), now: now, language: language)

        withRemoteRenderScene(frame: frame, timeZone: zone, manual: .idle) {
            let about = AboutState(), empty = LimitData(present: false)
            let height = settingsTotalHeight(about)
            let previewName = "k344-settings-prices-\(language).png"
            guard let ctx = k344Bitmap(height: height) else {
                saveK344PNG(nil, name: previewName)
                check(false, "K344-P0 \(language): Settings bitmap allocation"); return
            }
            let size = CGSize(width: PANEL_W, height: height)
            let hits = drawSettings(ctx, size: size, about: about)
            saveK344PNG(ctx, name: previewName)
            let priceHits = hits.filter { $0.id.hasPrefix("productsub:") }
            check(!priceHits.contains { $0.id.hasSuffix(":8") }, "K344-P1 \(language): no $8 price hit")
            // Anchor the subscription rows to the drawn Sounds card below the
            // GitHub section. Use the shared Settings card width and section gaps.
            let sounds = hits.first { $0.id == "sounds:open" }?.rect
            let expected = [("claude", [20, 100, 200]), ("codex", [20, 100, 200, 500])]
            for (index, entry) in expected.enumerated() {
                let (product, prices) = entry
                let prefix = "productsub:" + product + ":"
                let buttons = priceHits.filter { $0.id.hasPrefix(prefix) }.sorted { $0.rect.minX < $1.rect.minX }
                check(buttons.map { $0.id } == prices.map { prefix + String($0) },
                      "K344-P1 \(language)/\(product): exact price buttons from left to right")
                let fitsRow = sounds.map { card -> Bool in
                    let bottom = card.maxY + 2 * SET_GAP + remoteSyncCardHeight(syncUI) + SET_CAP_H
                        + CGFloat(expected.count - 1 - index) * SET_ROW_H
                    let row = CGRect(x: card.minX + 14 + 113, y: bottom,
                        width: card.width - 14 - 113, height: SET_ROW_H)
                    return Set(buttons.map { $0.rect.minY }).count == 1
                        && buttons.allSatisfy { !$0.rect.isEmpty && row.contains($0.rect) }
                        && zip(buttons, buttons.dropFirst()).allSatisfy { pair in pair.0.rect.maxX <= pair.1.rect.minX }
                } ?? false
                check(fitsRow, "K344-P2 \(language)/\(product): one row, clear of the label and inside the card")
            }

            func drawnHistoryPrices() -> [String: String] {
                let height = advancedHeight(empty, empty)
                guard let ctx = bitmapContext(Int(PANEL_W), Int(ceil(height))) else { return [:] }
                var prices: [String: String] = [:]
                _ = drawAdvanced(ctx, size: CGSize(width: PANEL_W, height: height), claude: empty, codex: empty,
                    interval: 1800, updated: now) { element in
                    if element.id == "money:claude:0" || element.id == "money:codex:0" {
                        prices[element.id] = element.text
                    }
                }
                return prices
            }
            func clickCodex500() -> Bool {
                let id = "productsub:codex:500"
                guard let hit = priceHits.first(where: { $0.id == id }) else { return false }
                let center = CGPoint(x: hit.rect.midX, y: hit.rect.midY)
                guard panelHit(at: center, hits: hits)?.id == id else { return false }
                let bounds = CGRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let view = LimitsPanelView(frame: bounds)
                view.claude = empty; view.codex = empty
                view.mode = .settings
                window.contentView = view
                view.hits = hits
                let point = view.convert(center, to: nil), timestamp = ProcessInfo.processInfo.systemUptime
                guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                    timestamp: timestamp, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                      let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                    timestamp: timestamp + 0.01, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)
                else { return false }
                view.mouseDown(with: down)
                view.mouseUp(with: up)
                return true
            }
            let before = drawnHistoryPrices()
            let clicked = clickCodex500()
            let stored = defaults.object(forKey: "productSubscriptionUSD") as? [String: Double]
            check(clicked && stored == selectedPrices, "K344-P3 \(language): $500 hit saves Codex price and keeps Claude price")
            let suffix = language == "en" ? "/mo" : "/мес"
            let claude = "$100" + suffix
            check(before == ["money:claude:0": claude, "money:codex:0": "$200" + suffix]
                  && drawnHistoryPrices() == ["money:claude:0": claude, "money:codex:0": "$500" + suffix],
                  "K344-P3 \(language): actual History changes Codex from $200 to $500 immediately")
        }
    }
    renderK344SignInPreviews()
    // P1: two saved account prices are exposed as one product price/settings row.
    for language in ["ru", "en"] {
        let views = fixture()
        k344PriceButtons(views, language: language)
        var local = views[1]; local.isLocal = true; local.data.source = nil
        local.customCaption = language == "ru" ? "Работа" : "Work"; local.caption = local.customCaption!
        var older = local; older.isLocal = false; older.historyKey += "-old"; older.label = older.historyKey
        older.data.asOf = now.addingTimeInterval(-60); older.customCaption = nil; older.caption = ""
        let accounts = [older, local], legacy = [remoteAccountID(older): 200.0, remoteAccountID(local): 100.0]
        _ = render(accounts, language: language, extra: ["accountSubscriptionUSD": legacy])
        // Allow the real setter to change the RAM value rather than shadowing it
        // with the renderer fixture's argument-domain reset.
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments.removeValue(forKey: "productSubscriptionUSD")
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        defaults.removeObject(forKey: "productSubscriptionUSD")
        var frame = RemoteAccountFrame(now: now, sync: ReaderSyncState(phase: .on, lastReadOkAt: now),
            allViews: accounts, visibleViews: accounts, displayedViews: accounts)
        frame.subscriptions = historySubscriptions(views: accounts, index: historyPreviewIndex(accounts), now: now, language: language)
        withRemoteRenderScene(frame: frame, timeZone: zone, manual: .idle) {
            guard let subscriptions = frame.subscriptions else {
                check(false, "C5-24 P1 product subscriptions exist for settings/price checks"); return
            }
            migrateProductSubscriptionPrices(subscriptions)
            guard let row = historyMoneyRows(subscriptions).first else {
                check(false, "C5-24 P1 product subscription row exists for settings/price checks"); return
            }
            let height = settingsTotalHeight(AboutState())
            guard let ctx = bitmapContext(720, Int(ceil(height * 2))) else { check(false, "C5-24 settings bitmap"); return }
            ctx.scaleBy(x: 2, y: 2)
            let hits = drawSettings(ctx, size: CGSize(width: 360, height: height), about: AboutState())
                .filter { $0.id.hasPrefix("productsub:") }
            check(hits.count == 4 && Set(hits.map { $0.rect.minY }).count == 1
                  && hits.allSatisfy { ($0.tooltip ?? "").hasPrefix(row.title + " · " + row.monthly)
                      && !($0.tooltip ?? "").contains("unlabelled") && !($0.tooltip ?? "").contains("не указан") },
                  "C5-24 P1 actual settings: one product row has history's complete title and price")
            check(row.monthly.contains("$100") && hits.allSatisfy { ($0.tooltip ?? "").contains("$200") },
                  "C5-24 P1 migrated price wins and retained conflicting price is disclosed")
            setProductSubscriptionPrice("codex", usd: 200)
            check(historyMoneyRows(subscriptions).first?.monthly.contains("$200") == true, "C5-24 P1 settings selection immediately changes history")
        }
    }
    let k345Directory = previewDir.deletingLastPathComponent().appendingPathComponent("ccl-k345-previews", isDirectory: true)
    renderK345AdvancedPreviews(directory: k345Directory, check: check)
    renderK346QuotaPreviews(previewDir: previewDir, k345Directory: k345Directory, check: check)
    k346OpenPanelChecks(check)
    k346OpenSettingsChecks(check)
    k347SoundPageChecks(check)
    k347DrawWiringCheck(check)
    k347OpenSoundsChecks(check)
    renderK347SoundsPreviews(previewDir: previewDir, check: check)
    k347CreditCardChecks(previewDir: previewDir, check: check)
    k348SnapshotChecks(previewDir: previewDir, check: check)
    check(written == 4, "C5-26 four actual Advanced @2x PNGs saved")
    return written
}

// A drawn production refresh control with both local monitors paused. Dispatch
// the control action with an explicit target, without requiring keyboard focus.
func k349PanelRefresh(_ check: (Bool, String) -> Void) {
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    let savedSync = SYNC_PREVIEW
    let savedViews = REMOTE_ACCOUNT_VIEWS_PREVIEW
    defer {
        defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        SYNC_PREVIEW = savedSync
        REMOTE_ACCOUNT_VIEWS_PREVIEW = savedViews
    }
    let empty = LimitData(present: false)
    var prefs = k348Preferences(saved, language: "ru", advanced: false)
    prefs["monitor_claude"] = false
    prefs["monitor_codex"] = false
    defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
    SYNC_PREVIEW = SyncUIState(phase: .on)
    REMOTE_ACCOUNT_VIEWS_PREVIEW = []
    let height: CGFloat = ceil(mainPanelHeight(empty, empty))
    let bounds = CGRect(x: 0, y: 0, width: PANEL_W, height: height)
    let view = LimitsPanelView(frame: bounds)
    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    defer { window.close() }
    view.claude = empty
    view.codex = empty
    let pasteboard = k348Pasteboard()
    view.snapshotPasteboard = pasteboard
    defer { pasteboard.releaseGlobally() }
    var presses = 0
    view.onRefresh = { () -> Void in presses += 1 }
    let drew: Bool = k348DrawView(view)
    let control = view.subviews.first { (child: NSView) -> Bool in child.identifier?.rawValue == "refresh" } as? NSButton
    let enabled: Bool = control?.isEnabled == true && control?.isHidden == false
    if drew, enabled, let button = control {
        button.performClick(nil)
    }
    check(drew && enabled && presses == 1, "K349-45 actual Refresh button delivers onRefresh exactly once with no cards")
}

// CoreText fitting uses fonts and an attributed string, no NSApplication or window.
func k349NoticeWidths(_ check: (Bool, String) -> Void) {
    let defaults = UserDefaults.standard
    let saved = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
    var prefs = saved
    for language in ["ru", "en"] {
        prefs["lang"] = language
        defaults.setVolatileDomain(prefs, forName: UserDefaults.argumentDomain)
        let state = SyncUIState(phase: .on, authReason: "renewing", lastError: "old error", lastErrorAt: Date(timeIntervalSince1970: 0))
        let expected: String = language == "ru" ? "Подключаемся к GitHub…" : "Connecting to GitHub…"
        let settings: RemoteSettingsErrorPresentation = remoteSyncErrorPresentation(state)
        let line: Bool = settings.lines == [expected]
        check(line && settings.text == expected, "K349-46 Settings renders only the connecting message in " + language)

        let unknown = SyncUIState(phase: .on, authReason: "response_unknown")
        let full: String = syncWarning(unknown) ?? ""
        // Same Advanced history slot, font and fitter as drawAdvanced's notice.
        let fitted: NSAttributedString = fitAttr(full, maxW: ADV_IW) { (value: String) -> NSAttributedString in
            ctAttr(value, ctFont(10.5, .regular), cg(ADV_WARN))
        }
        let copy: String = githubAuthMessage("response_unknown", language: language)
        check(full == copy && fitted.string == copy, "K349-47 full response_unknown fits the history warning line in " + language)
    }
}
