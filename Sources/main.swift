import AppKit
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var timer: Timer?
    private var menuIsOpen = false
    private var menuNeedsRebuild = false

    // Claude
    private var claude: UsageResponse?
    private var claudeError: String?
    private var claudeAt: Date?
    private var ownSignedIn = OwnLogin.isSignedIn
    private var signingIn = false
    private var claudePlan: String?

    // Codex / ChatGPT
    private var codex: CodexUsageResponse?
    private var codexError: String?
    private var codexAt: Date?
    private var codexPlan: String?
    private var codexLoggedIn = true

    private var lastUpdated: Date?
    private var refreshing = false
    private let history = UsageHistory()
    private let pace = PaceTracker()

    /// Both usage endpoints rate‑limit aggressively; poll conservatively and
    /// back off further after a 429.
    private let normalInterval: TimeInterval = 5 * 60
    private var currentInterval: TimeInterval = 5 * 60

    /// Alert thresholds (percent used). Each fires once per reset window.
    private let thresholds: [Double] = [80, 95]
    private var notified = Set<String>()      // "window-key|resetAt|threshold"
    private var notificationsAllowed = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.image = stackedImage(top: nil, bottom: nil, twoLines: true)
        menu.delegate = self
        menu.showsStateColumn = false   // no checkmark column: everything sits closer to the edge
        statusItem.menu = menu
        rebuildMenu()

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] ok, _ in
            DispatchQueue.main.async { self?.notificationsAllowed = ok }
        }

        // Refresh right after the Mac wakes up instead of waiting for the next tick.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.refresh() }
        }

        refresh()
    }

    // Show banners even while the app is "active" (it's always a background app anyway).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler handler: @escaping (UNNotificationPresentationOptions) -> Void) {
        handler([.banner, .sound])
    }

    // MARK: - Data

    @objc func refresh() {
        guard !refreshing else { return }
        refreshing = true
        timer?.invalidate()
        let group = DispatchGroup()
        var hitRateLimit = false

        // Claude — refresh the token first if it has expired, then fetch; a 401 also triggers one refresh.
        group.enter()
        fetchClaude(allowRefresh: true) { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let u): self?.claude = u; self?.claudeError = nil; self?.claudeAt = Date()
                case .failure(let e):
                    if case UsageError.rateLimited = e { hitRateLimit = true }
                    self?.claudeError = e.localizedDescription
                }
                group.leave()
            }
        }

        // Codex (ChatGPT plan)
        group.enter()
        fetchCodex(allowRefresh: true) { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let u):
                    self?.codex = u; self?.codexError = nil; self?.codexLoggedIn = true; self?.codexAt = Date()
                    if let p = u.planType { self?.codexPlan = p }
                case .failure(let e):
                    if case UsageError.rateLimited = e { hitRateLimit = true }
                    if case CodexCredentialsError.notFound = e { self?.codexLoggedIn = false } else { self?.codexLoggedIn = true }
                    self?.codexError = e.localizedDescription
                }
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.refreshing = false
            self.lastUpdated = Date()
            self.currentInterval = hitRateLimit ? min(self.currentInterval * 2, 30 * 60) : self.normalInterval
            self.recordHistory()
            self.recordPace()
            self.updateButton()
            self.rebuildMenuIfPossible()
            self.checkThresholds()
            self.schedule()
        }
    }

    /// Claude: Tank Tick's own sign‑in first (OwnLogin — its own token pair,
    /// refreshed by the app), Claude Code's login as a fallback. Claude Code's
    /// credential is only ever read, never refreshed or rewritten: refresh
    /// tokens rotate, so refreshing it here would sign Claude Code out.
    private func fetchClaude(allowRefresh: Bool, completion: @escaping (Result<UsageResponse, Error>) -> Void) {
        // Plan label comes from Claude Code's record when it's readable (even if expired).
        if let p = (try? CredentialsReader.load())?.subscriptionType { claudePlan = p }

        guard ownSignedIn else { fetchWithClaudeCode(completion); return }
        OwnLogin.validToken { [weak self] r in
            switch r {
            case .failure(let e): self?.fallback(ownError: e, completion)
            case .success(let token):
                UsageAPI.fetch(token: token) { result in
                    guard case .failure(let e) = result, case UsageError.tokenExpired = e else {
                        completion(result); return
                    }
                    // 401 with a token we thought valid: force one refresh, retry once.
                    OwnLogin.validToken(force: true) { r2 in
                        switch r2 {
                        case .success(let t2): UsageAPI.fetch(token: t2, completion: completion)
                        case .failure(let e2): self?.fallback(ownError: e2, completion)
                        }
                    }
                }
            }
        }
    }

    /// Own sign‑in failed: use Claude Code's login if it still works, otherwise
    /// report the own sign‑in problem (that's the one the user can fix in the menu).
    private func fallback(ownError: Error, _ completion: @escaping (Result<UsageResponse, Error>) -> Void) {
        fetchWithClaudeCode { r in
            if case .failure = r { completion(.failure(ownError)) } else { completion(r) }
        }
    }

    private func fetchWithClaudeCode(_ completion: @escaping (Result<UsageResponse, Error>) -> Void) {
        let creds: Credentials
        do { creds = try CredentialsReader.load() } catch { completion(.failure(error)); return }
        if creds.isExpired { completion(.failure(UsageError.claudeTokenExpired)); return }
        UsageAPI.fetch(creds: creds) { result in
            if case .failure(let e) = result, case UsageError.tokenExpired = e {
                completion(.failure(UsageError.claudeTokenExpired))
            } else { completion(result) }
        }
    }

    private func fetchCodex(allowRefresh: Bool, completion: @escaping (Result<CodexUsageResponse, Error>) -> Void) {
        let creds: CodexCredentials
        do { creds = try CodexCredentialsReader.load() } catch { completion(.failure(error)); return }
        if let p = creds.planType { codexPlan = p }

        func run(_ c: CodexCredentials, retryOn401: Bool) {
            CodexAPI.fetch(creds: c) { result in
                if retryOn401, case .failure(let e) = result, case UsageError.tokenExpired = e {
                    CodexOAuth.refresh(c) { r in
                        switch r {
                        case .success(let fresh): run(fresh, retryOn401: false)
                        case .failure(let err): completion(.failure(err))
                        }
                    }
                } else { completion(result) }
            }
        }

        if creds.isExpired && allowRefresh {
            CodexOAuth.refresh(creds) { r in
                switch r {
                case .success(let fresh): run(fresh, retryOn401: false)
                case .failure(let err): completion(.failure(err))
                }
            }
        } else {
            run(creds, retryOn401: allowRefresh)
        }
    }

    private func schedule() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(timeInterval: currentInterval, target: self,
                                     selector: #selector(refresh), userInfo: nil, repeats: false)
        timer?.tolerance = 30
    }

    // MARK: - Notifications

    private func checkThresholds() {
        guard notificationsAllowed else { return }
        var windows: [(key: String, title: String, pct: Double?, reset: Date?)] = [
            ("claude5h", "Claude · session (5h)", claude?.fiveHour?.utilization, claude?.fiveHour?.resetDate),
            ("claude7d", "Claude · week", claude?.sevenDay?.utilization, claude?.sevenDay?.resetDate),
        ]
        for scoped in claude?.weeklyScoped ?? [] {
            windows.append(("claude7d\(scoped.model)", "Claude · week · \(scoped.model)",
                            scoped.window.utilization, scoped.window.resetDate))
        }
        if let r = codex?.rateLimit {
            windows.append(("gpt5h", "ChatGPT · session (5h)", r.primaryWindow?.usedPercent, r.primaryWindow?.resetDate))
            windows.append(("gpt7d", "ChatGPT · week", r.secondaryWindow?.usedPercent, r.secondaryWindow?.resetDate))
        }
        for w in windows {
            guard let pct = w.pct else { continue }
            let resetKey = w.reset.map { String(Int($0.timeIntervalSince1970)) } ?? "none"
            // Only the highest crossed threshold fires, once per reset window.
            guard let t = thresholds.filter({ pct >= $0 }).max() else { continue }
            let id = "\(w.key)|\(resetKey)|\(Int(t))"
            guard !notified.contains(id) else { continue }
            // Mark lower thresholds as done too, so 80% doesn't fire after 95%.
            for lower in thresholds where lower <= t { notified.insert("\(w.key)|\(resetKey)|\(Int(lower))") }
            notify(title: "\(w.title): \(Int(pct.rounded()))% used",
                   body: w.reset.map { "Resets \(relative($0)) · \(absolute($0))" } ?? "")
        }
        // Keep the set small: drop entries for windows that have already reset.
        let now = Int(Date().timeIntervalSince1970)
        notified = notified.filter { id in
            let parts = id.split(separator: "|")
            guard parts.count == 3, let reset = Int(parts[1]) else { return true }
            return reset > now
        }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    // MARK: - Menubar

    /// Muted palette; slightly lighter variants in dark mode for legibility.
    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0/255, green: c.1/255, blue: c.2/255, alpha: 1)
        }
    }
    private static let mutedGreen = dynamic(light: (96, 150, 112), dark: (128, 178, 142))
    private static let mutedAmber = dynamic(light: (190, 146, 70),  dark: (212, 170, 96))
    private static let mutedRed   = dynamic(light: (180, 92, 84),   dark: (208, 120, 112))

    private func color(for pct: Double) -> NSColor {
        switch pct {
        case ..<50: return Self.mutedGreen
        case ..<80: return Self.mutedAmber
        default:    return Self.mutedRed
        }
    }

    /// Claude weekly (all models) on top, Claude weekly · Fable below. Accounts
    /// without a Fable cap get the weekly number alone (centred, larger).
    /// ChatGPT is shown only in the dropdown.
    private func stackedImage(top: Double?, bottom: Double?, twoLines: Bool = true) -> NSImage {
        func line(_ v: Double?, size: CGFloat) -> NSAttributedString {
            let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            let text = v.map { "\(Int($0.rounded()))%" } ?? "—"
            let col: NSColor = v.map { color(for: $0) } ?? .secondaryLabelColor
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: col])
        }
        let img: NSImage
        if twoLines {
            let a = line(top, size: 9), b = line(bottom, size: 9)
            let w = max(a.size().width, b.size().width, 20)
            img = NSImage(size: NSSize(width: w, height: 22), flipped: false) { rect in
                a.draw(at: NSPoint(x: (rect.width - a.size().width) / 2, y: 11))
                b.draw(at: NSPoint(x: (rect.width - b.size().width) / 2, y: 0.5))
                return true
            }
        } else {
            let a = line(top, size: 12)
            let w = max(a.size().width, 20)
            img = NSImage(size: NSSize(width: w, height: 22), flipped: false) { rect in
                a.draw(at: NSPoint(x: (rect.width - a.size().width) / 2, y: (rect.height - a.size().height) / 2))
                return true
            }
        }
        img.isTemplate = false
        return img
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        let fresh = !isStale(claudeAt)
        let week = fresh ? live(claude?.sevenDay?.utilization, claude?.sevenDay?.resetDate) : nil
        let fableWin = claude?.fableWeekly
        let fable = fresh ? live(fableWin?.utilization, fableWin?.resetDate) : nil
        // Keep the two‑line layout while data is missing/stale so the item doesn't jump.
        let twoLines = fableWin != nil || claude == nil || !fresh
        button.image = stackedImage(top: week, bottom: fable, twoLines: twoLines)

        func describe(_ pct: Double?, _ reset: Date?) -> String {
            guard let pct else { return "—" }
            var s = "\(Int(pct.rounded()))%"
            if let reset { s += ", resets \(relative(reset))" }
            return s
        }
        var tip = "Claude week: " + describe(week, claude?.sevenDay?.resetDate)
        if fableWin != nil { tip += "\nClaude week · Fable: " + describe(fable, fableWin?.resetDate) }
        button.toolTip = tip
    }

    // MARK: - Menu

    private func rebuildMenuIfPossible() {
        if menuIsOpen { menuNeedsRebuild = true } else { rebuildMenu() }
    }

    private func rebuildMenu() {
        menuNeedsRebuild = false
        menu.removeAllItems()

        // Claude section
        menu.addItem(header("Claude" + (claudePlan.map { " · \($0.capitalized)" } ?? "") + staleNote(claudeAt)))
        if let u = claude {
            addWindow("claude5h", "Session (5h)", u.fiveHour?.utilization, u.fiveHour?.resetDate, windowSeconds: 5 * 3600)
            addWindow("claude7d", "Week · all models", u.sevenDay?.utilization, u.sevenDay?.resetDate, windowSeconds: 7 * 86400)
            for scoped in u.weeklyScoped {
                addWindow("claude7d\(scoped.model)", "Week · \(scoped.model)", scoped.window.utilization,
                          scoped.window.resetDate, windowSeconds: 7 * 86400)
            }
            let scopedNames = Set(u.weeklyScoped.map { $0.model.lowercased() })
            if let o = u.sevenDayOpus, o.utilization != nil, !scopedNames.contains("opus") { addWindow("claude7dOpus", "Week · Opus", o.utilization, o.resetDate, windowSeconds: 7 * 86400) }
            if let s = u.sevenDaySonnet, s.utilization != nil, !scopedNames.contains("sonnet") { addWindow("claude7dSonnet", "Week · Sonnet", s.utilization, s.resetDate, windowSeconds: 7 * 86400) }
            if let x = u.extraUsage, x.isEnabled == true {
                let t = String(format: "Extra usage: %.2f / %.2f %@ (%d%%)",
                               x.usedCredits ?? 0, x.monthlyLimit ?? 0, x.currency ?? "USD",
                               Int((x.utilization ?? 0).rounded()))
                menu.addItem(disabled(t))
            }
            addHistory(series: "claude5h")
        } else {
            menu.addItem(disabled("No data"))
        }
        if let e = claudeError { menu.addItem(errorItem(e)) }

        menu.addItem(.separator())

        // ChatGPT / Codex section
        menu.addItem(header("ChatGPT · Codex" + (codexPlan.map { " · \($0.capitalized)" } ?? "") + staleNote(codexAt)))
        if let r = codex?.rateLimit {
            addWindow("gpt5h", "Session (5h)", r.primaryWindow?.usedPercent, r.primaryWindow?.resetDate,
                      windowSeconds: r.primaryWindow?.limitWindowSeconds ?? 5 * 3600)
            addWindow("gpt7d", "Week", r.secondaryWindow?.usedPercent, r.secondaryWindow?.resetDate,
                      windowSeconds: r.secondaryWindow?.limitWindowSeconds ?? 7 * 86400)
            addHistory(series: "gpt5h")
        } else if codexError == nil {
            menu.addItem(disabled("No data"))
        }
        if let e = codexError { menu.addItem(errorItem(e)) }

        menu.addItem(.separator())
        if let lastUpdated {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            menu.addItem(disabled("Updated at \(f.string(from: lastUpdated))"))
        }

        menu.addItem(.separator())
        menu.addItem(action("Refresh now", #selector(refresh), key: "r"))
        menu.addItem(action("Open Claude usage page", #selector(openClaudeUsage)))
        menu.addItem(action("Open ChatGPT usage page", #selector(openChatGPTUsage)))
        if signingIn {
            menu.addItem(disabled("Waiting for sign‑in in your browser…"))
        } else if !ownSignedIn {
            menu.addItem(action("Sign in with Claude…", #selector(signInClaude)))
        } else {
            if claudeError != nil { menu.addItem(action("Sign in again with Claude…", #selector(signInClaude))) }
            menu.addItem(action("Sign out of Claude (Tank Tick)", #selector(signOutClaude)))
        }

        if #available(macOS 13.0, *) {
            let on = SMAppService.mainApp.status == .enabled
            menu.addItem(action("Launch at login · \(on ? "on" : "off")", #selector(toggleLogin)))
        }

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    // MARK: - Staleness

    /// Data older than this is not presented as current.
    private let staleAfter: TimeInterval = 15 * 60

    private func isStale(_ at: Date?) -> Bool {
        guard let at else { return true }
        return Date().timeIntervalSince(at) > staleAfter
    }

    /// nil once the window has reset — the old percentage no longer applies.
    private func live(_ pct: Double?, _ reset: Date?) -> Double? {
        if let reset, reset <= Date() { return nil }
        return pct
    }

    private func staleNote(_ at: Date?) -> String {
        guard let at, isStale(at) else { return "" }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = Calendar.current.isDateInToday(at) ? "HH:mm" : "EEE HH:mm"
        return " · data from \(f.string(from: at))"
    }

    private func addWindow(_ key: String, _ name: String, _ pct: Double?, _ reset: Date?, windowSeconds: Double? = nil) {
        guard let pct else { menu.addItem(disabled("\(name): —")); return }
        if let reset, reset <= Date() {
            menu.addItem(disabled("\(name): window reset · waiting for new data")); return
        }
        var sub = ""
        if let reset { sub = "resets \(relative(reset)) · \(absolute(reset))" }
        let forecast = paceLine(key: key, pct: pct, reset: reset, windowSeconds: windowSeconds)
        let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
        item.view = UsageRowView(title: name, percent: pct, subtitle: sub, pace: forecast,
                                 color: color(for: pct), paceColor: forecast.1)
        item.isEnabled = false
        menu.addItem(item)
    }

    /// Projection from the *recent* pace (last ~30 min, see PaceTracker):
    ///     projected = used now + recent rate × time remaining
    /// Three states: active pace, no recent increase, not enough data yet.
    /// Worded as "at current pace" — it extrapolates observed consumption,
    /// it does not predict what the user will do next.
    private func paceLine(key: String, pct: Double, reset: Date?, windowSeconds: Double?) -> (String, NSColor) {
        guard let reset, let len = windowSeconds, len > 0 else { return ("", .secondaryLabelColor) }
        let now = Date()
        let elapsed = now.timeIntervalSince(reset.addingTimeInterval(-len))
        let remaining = reset.timeIntervalSince(now)
        guard remaining > 0 else { return ("", .secondaryLabelColor) }
        if pct >= 100 { return ("Limit reached · wait for reset", Self.mutedRed) }

        func waitText(_ secs: TimeInterval) -> String {
            let m = max(1, Int((secs / 60).rounded(.up)))
            return m >= 60 ? "Forecast available in ~\(m / 60)h \(m % 60)m" : "Forecast available in ~\(m) min"
        }
        // Keep quiet at the very start of a window even if samples span the previous cycle's tail.
        let minimum = PaceTracker.minimumObservation(windowSeconds: len)
        if elapsed < minimum { return (waitText(minimum - elapsed), .secondaryLabelColor) }

        switch pace.pace(key, windowSeconds: len, now: now) {
        case .insufficient(let secs):
            return (waitText(secs), .secondaryLabelColor)

        case .rate(let rate) where rate <= 0:
            return ("No recent usage · ~\(Int(pct.rounded()))% at reset", .secondaryLabelColor)

        case .rate(let rate):
            let projected = min(pct + rate * remaining, 999)
            let secondsToEmpty = (100 - pct) / rate
            if secondsToEmpty < remaining {
                let when = now.addingTimeInterval(secondsToEmpty)
                let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = Calendar.current.isDateInToday(when) ? "HH:mm" : "EEE HH:mm"
                return ("At current pace: 100% by ~\(f.string(from: when))",
                        projected > 130 ? Self.mutedRed : Self.mutedAmber)
            } else {
                let verdict = projected > 85 ? "tight" : "fits"
                return ("At current pace: ~\(Int(projected.rounded()))% at reset · \(verdict)",
                        projected > 85 ? Self.mutedAmber : Self.mutedGreen)
            }
        }
    }

    private func recordPace() {
        if let w = claude?.fiveHour, let p = w.utilization { pace.record("claude5h", percent: p, resetAt: w.resetDate) }
        if let w = claude?.sevenDay, let p = w.utilization { pace.record("claude7d", percent: p, resetAt: w.resetDate) }
        if let w = claude?.sevenDayOpus, let p = w.utilization { pace.record("claude7dOpus", percent: p, resetAt: w.resetDate) }
        if let w = claude?.sevenDaySonnet, let p = w.utilization { pace.record("claude7dSonnet", percent: p, resetAt: w.resetDate) }
        for scoped in claude?.weeklyScoped ?? [] {
            if let p = scoped.window.utilization {
                pace.record("claude7d\(scoped.model)", percent: p, resetAt: scoped.window.resetDate)
            }
        }
        if let w = codex?.rateLimit?.primaryWindow, let p = w.usedPercent { pace.record("gpt5h", percent: p, resetAt: w.resetDate) }
        if let w = codex?.rateLimit?.secondaryWindow, let p = w.usedPercent { pace.record("gpt7d", percent: p, resetAt: w.resetDate) }
    }

    // MARK: - History

    private func recordHistory() {
        if let p = claude?.fiveHour?.utilization { history.record("claude5h", percent: p) }
        if let p = codex?.rateLimit?.primaryWindow?.usedPercent { history.record("gpt5h", percent: p) }
    }

    /// One‑line summary of the last 7 days (daily peaks of the 5h window).
    private func addHistory(series: String) {
        let days = history.recent(series, days: 7)
        let samples = days.compactMap { $0.peak }
        guard !samples.isEmpty else { return }
        let best = days.max { ($0.peak?.peak ?? -1) < ($1.peak?.peak ?? -1) }!
        var caption = "Last 7 days"
        if let bp = best.peak, bp.peak >= 1 {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "EEE HH:mm"
            caption += " · peak \(Int(bp.peak.rounded()))% \(f.string(from: Date(timeIntervalSince1970: bp.at)))"
        } else if samples.count < 2 {
            caption += " · collecting…"
        } else {
            caption += " · no usage yet"
        }
        let item = disabled(caption)
        item.attributedTitle = NSAttributedString(
            string: caption,
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        menu.addItem(item)
    }

    private func header(_ text: String) -> NSMenuItem {
        let i = disabled(text)
        i.attributedTitle = NSAttributedString(
            string: text,
            attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .bold),
                         .foregroundColor: NSColor.secondaryLabelColor])
        return i
    }

    private func errorItem(_ text: String) -> NSMenuItem {
        let i = disabled("⚠︎ \(text)")
        i.attributedTitle = NSAttributedString(
            string: "⚠︎ \(text)",
            attributes: [.foregroundColor: Self.mutedRed, .font: NSFont.menuFont(ofSize: 12)])
        return i
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func action(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self
        return i
    }

    private func relative(_ d: Date) -> String {
        let s = max(0, Int(d.timeIntervalSinceNow))
        let dd = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if dd > 0 { return "in \(dd)d \(h)h" }
        if h > 0 { return "in \(h)h \(m)m" }
        return "in \(m)m"
    }

    private func absolute(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "'today' HH:mm" : "EEE d MMM, HH:mm"
        return f.string(from: d)
    }

    // MARK: - Actions

    @objc private func openClaudeUsage() {
        NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/usage")!)
    }

    @objc private func signInClaude() {
        signingIn = true
        rebuildMenuIfPossible()
        OwnLogin.signIn { [weak self] r in
            guard let self else { return }
            self.signingIn = false
            switch r {
            case .success:
                self.ownSignedIn = true
                self.claudeError = nil
                self.refresh()
            case .failure(let e):
                self.claudeError = e.localizedDescription
                self.rebuildMenuIfPossible()
            }
        }
    }

    @objc private func signOutClaude() {
        OwnLogin.signOut()
        ownSignedIn = OwnLogin.isSignedIn
        refresh()
    }

    @objc private func openChatGPTUsage() {
        NSWorkspace.shared.open(URL(string: "https://chatgpt.com/codex/settings/usage")!)
    }

    @objc private func toggleLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            claudeError = "Launch at login: \(error.localizedDescription)"
        }
        rebuildMenu()
    }

    // MARK: - NSMenuDelegate

    /// Rebuild (fresh countdowns) right before the menu appears, never while it's open.
    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
        menuIsOpen = true
        if let t = lastUpdated, Date().timeIntervalSince(t) > 60 { refresh() }
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        if menuNeedsRebuild { rebuildMenu() }
    }
}

/// One usage window inside the menu: title + percent, a progress bar that
/// fills left‑to‑right as the quota is consumed, and the reset time below.
final class UsageRowView: NSView {
    private let percent: Double
    private let barColor: NSColor
    private let titleLabel = NSTextField(labelWithString: "")
    private let pctLabel = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "")
    private let paceLabel = NSTextField(labelWithString: "")
    /// Match the text inset of standard NSMenuItems (checkmark column) so custom
    /// rows line up with the headers and actions around them.
    private let barH: CGFloat = 6, inset: CGFloat = 14, rightInset: CGFloat = 14
    private var barY: CGFloat = 10

    init(title: String, percent: Double, subtitle: String, pace: (String, NSColor) = ("", .clear),
         color: NSColor, paceColor: NSColor = .secondaryLabelColor) {
        self.percent = min(max(percent, 0), 100)
        self.barColor = color
        let hasSub = !subtitle.isEmpty, hasPace = !pace.0.isEmpty
        let height: CGFloat = 44 + (hasSub ? 14 : 0) + (hasPace ? 14 : 0)
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: height))

        paceLabel.stringValue = pace.0
        paceLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        paceLabel.textColor = paceColor
        paceLabel.lineBreakMode = .byTruncatingTail
        paceLabel.isHidden = !hasPace

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        pctLabel.stringValue = "\(Int(self.percent.rounded()))%"
        pctLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        pctLabel.textColor = color
        pctLabel.alignment = .right
        subLabel.stringValue = subtitle
        subLabel.font = NSFont.systemFont(ofSize: 11)
        subLabel.textColor = .secondaryLabelColor
        subLabel.lineBreakMode = .byTruncatingTail

        for l in [titleLabel, pctLabel, subLabel, paceLabel] { addSubview(l) }
        let w = bounds.width, h = bounds.height
        titleLabel.frame = NSRect(x: inset, y: h - 22, width: w - inset - rightInset - 50, height: 18)
        pctLabel.frame   = NSRect(x: w - rightInset - 50, y: h - 22, width: 50, height: 18)
        // Stack from the bottom: pace line, then reset line, then the bar.
        var y: CGFloat = 4
        if hasPace { paceLabel.frame = NSRect(x: inset, y: y, width: w - inset - rightInset, height: 15); y += 14 }
        if hasSub  { subLabel.frame  = NSRect(x: inset, y: y, width: w - inset - rightInset, height: 15); y += 14 }
        subLabel.isHidden = !hasSub
        barY = y + 6
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let trackW = bounds.width - inset - rightInset
        let y = barY
        let track = NSRect(x: inset, y: y, width: trackW, height: barH)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: barH/2, yRadius: barH/2).fill()
        let fillW = trackW * CGFloat(percent / 100)
        if fillW > 0 {
            barColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: inset, y: y, width: max(fillW, barH), height: barH),
                         xRadius: barH/2, yRadius: barH/2).fill()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // no Dock icon
app.run()
