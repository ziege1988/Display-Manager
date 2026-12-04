import AppKit
import ApplicationServices

/// Beobachtet alle laufenden Apps, speichert Fensterpositionen und stellt sie wieder her.
final class WindowTracker {
    static let shared = WindowTracker()

    /// Apps, die keine eigenen Fenster im üblichen Sinn haben.
    static let ignoredBundleIDs: Set<String> = [
        "com.apple.dock", "com.apple.systemuiserver", "com.apple.controlcenter",
        "com.apple.notificationcenterui", "com.apple.loginwindow", "com.apple.Spotlight",
        "com.apple.WindowManager", "com.apple.screencaptureui",
    ]

    let store = WindowStore.shared
    let displays = DisplayRegistry.shared
    let prefs = Preferences.shared

    private(set) var isRunning = false
    private var observers: [pid_t: AppObserver] = [:]
    private var notificationTokens: [NSObjectProtocol] = []
    private var snapshotTimer: Timer?

    /// Während Bildschirm-Umbauten/Ruhezustand verschiebt macOS Fenster selbst – das darf nicht gespeichert werden.
    private var displayChangeInProgress = false
    private var isAsleep = false
    private var suppressSavingUntil = Date.distantPast
    private var displaySettleWork: DispatchWorkItem?

    var savingAllowed: Bool {
        !prefs.paused && !displayChangeInProgress && !isAsleep && Date() >= suppressSavingUntil
    }

    func restoreAllowed(for bundleID: String) -> Bool {
        prefs.restoreEnabled && !prefs.paused && !store.isExcluded(bundleID) && !isRestoreSuppressed(bundleID)
    }

    /// Fenster, die Display Manager selbst verwaltet (z. B. Photoshop-Duplikate) – werden weder gespeichert noch verschoben.
    private var ignoredWindows: Set<WindowKey> = []
    private var restoreSuppressedUntil: [String: Date] = [:]

    func ignore(_ window: AXUIElement) {
        ignoredWindows.insert(WindowKey(window))
        for observer in observers.values { observer.forget(window) }
    }

    func isIgnored(_ window: AXUIElement) -> Bool {
        if ignoredWindows.isEmpty { return false }
        return ignoredWindows.contains(WindowKey(window))
    }

    /// Neue Fenster dieser App für kurze Zeit nicht automatisch verschieben.
    func suppressRestore(bundleID: String, for seconds: TimeInterval) {
        restoreSuppressedUntil[bundleID] = Date().addingTimeInterval(seconds)
    }

    func isRestoreSuppressed(_ bundleID: String) -> Bool {
        guard let until = restoreSuppressedUntil[bundleID] else { return false }
        return Date() < until
    }

    func suppressSaving(for seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        if until > suppressSavingUntil { suppressSavingUntil = until }
    }

    // MARK: - Start/Stopp

    func start() {
        guard !isRunning else { return }
        isRunning = true
        displays.refresh()

        let ws = NSWorkspace.shared.notificationCenter
        notificationTokens = [
            ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.attach(app, inLaunchPhase: true)
            },
            ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.detach(pid: app.processIdentifier)
            },
            ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.snapshot()
                self?.isAsleep = true
                self?.store.saveNow()
            },
            ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.handleWake()
            },
            ws.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
                self?.snapshot()
                self?.store.saveNow()
            },
        ]

        CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback,
                                                 Unmanaged.passUnretained(self).toOpaque())

        // Direkt nach dem Hochfahren/Anmelden: auch bereits laufende Apps korrigieren,
        // denn macOS stellt Fenster beim Anmelden oft falsch wieder her.
        let freshLogin = ProcessInfo.processInfo.systemUptime < 600
        ActivityLog.add("──── Start \(Bundle.main.shortVersion) · Mac läuft seit \(Int(ProcessInfo.processInfo.systemUptime)) s · \(freshLogin ? "frisch angemeldet: laufende Apps werden korrigiert" : "laufende Apps werden nur gemerkt")")
        ActivityLog.add("Bildschirme: \(displays.connected.map { "\($0.name) \(ActivityLog.frame($0.bounds))" }.joined(separator: " | "))")
        for app in NSWorkspace.shared.runningApplications {
            attach(app, inLaunchPhase: freshLogin)
        }

        snapshotTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.snapshot()
        }
        Log.windows.info("Fensterüberwachung gestartet (\(self.observers.count) Apps)")
    }

    private func shouldTrack(_ app: NSRunningApplication) -> Bool {
        guard app.activationPolicy == .regular,
              let bundleID = app.bundleIdentifier,
              app.processIdentifier != getpid(),
              !Self.ignoredBundleIDs.contains(bundleID) else { return false }
        return true
    }

    private func attach(_ app: NSRunningApplication, inLaunchPhase: Bool) {
        guard shouldTrack(app), observers[app.processIdentifier] == nil else { return }
        let observer = AppObserver(app: app, tracker: self, inLaunchPhase: inLaunchPhase)
        if inLaunchPhase, isRunning, observers.count > 0 { ActivityLog.add("App gestartet: \(observer.name)") }
        observers[app.processIdentifier] = observer
        observer.start()
    }

    private func detach(pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        observer.stop()
        store.scheduleSave()
    }

    // MARK: - Aktionen

    /// Speichert die aktuellen Rahmen aller offenen Fenster und findet neue Fenster.
    func snapshot() {
        ignoredWindows = ignoredWindows.filter { AX.copy($0.element, kAXRoleAttribute as String) != nil }
        for observer in observers.values { observer.snapshot() }
    }

    /// Setzt alle offenen Fenster an ihre gespeicherte Position (z. B. nach Anstecken eines Monitors).
    func restoreAll(force: Bool = false) {
        guard force || (prefs.restoreEnabled && !prefs.paused) else { return }
        displays.refresh()
        suppressSaving(for: 2)
        for observer in observers.values { observer.restoreOpenWindows() }
    }

    // MARK: - Bildschirm-Änderungen & Ruhezustand

    fileprivate func displayReconfiguration(begin: Bool) {
        if begin {
            displayChangeInProgress = true
            displaySettleWork?.cancel()
            return
        }
        // Mehrere Ereignisse kommen kurz hintereinander – erst nach Ruhe reagieren.
        displaySettleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.displaysSettled() }
        displaySettleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func displaysSettled() {
        displays.refresh()
        displayChangeInProgress = false
        suppressSaving(for: 5)
        Log.displays.info("Bildschirm-Konfiguration geändert: \(self.displays.configurationKey, privacy: .public)")
        ActivityLog.add("Bildschirme geändert: \(displays.connected.map { "\($0.name) \(ActivityLog.frame($0.bounds))" }.joined(separator: " | "))")
        PhotoshopDuplicator.shared.replaceDuplicates()
        guard prefs.restoreOnDisplayChange else { return }
        restoreAll()
        // Manche Apps/macOS verschieben verspätet – ein zweiter Durchgang.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.restoreAll() }
    }

    private func handleWake() {
        suppressSaving(for: 8)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self else { return }
            self.isAsleep = false
            self.displays.refresh()
            if self.prefs.restoreOnDisplayChange { self.restoreAll() }
        }
    }
}

private func displayReconfigurationCallback(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags,
                                            userInfo: UnsafeMutableRawPointer?) {
    guard let userInfo else { return }
    let tracker = Unmanaged<WindowTracker>.fromOpaque(userInfo).takeUnretainedValue()
    let begin = flags.contains(.beginConfigurationFlag)
    DispatchQueue.main.async { tracker.displayReconfiguration(begin: begin) }
}

// MARK: - Beobachter je App

private func axObserverCallback(observer: AXObserver, element: AXUIElement, notification: CFString,
                                refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let appObserver = Unmanaged<AppObserver>.fromOpaque(refcon).takeUnretainedValue()
    appObserver.handle(notification as String, element: element)
}

/// Beobachtet die Fenster einer einzelnen App über AXObserver.
final class AppObserver {
    /// Zustand eines aktuell offenen Fensters.
    final class TrackedWindow {
        let element: AXUIElement
        var recordID: UUID?
        /// Bis zu diesem Zeitpunkt läuft die Wiederherstellung; Bewegungen werden nicht gespeichert.
        var graceUntil: Date
        var userTookOver = false
        var lastSaved: CGRect?
        /// Ziel der Wiederherstellung. Bis `protectUntil` werden Verschiebungen, die nicht vom
        /// Nutzer kommen (z. B. Photoshop lädt verspätet seinen Arbeitsbereich), rückgängig gemacht
        /// statt gespeichert.
        var restoredTarget: CGRect?
        var protectUntil = Date.distantPast
        var protectCorrections = 0
        var protectWork: DispatchWorkItem?
        var saveWork: DispatchWorkItem?

        var kind: AX.WindowKind = .standard
        /// Mitten in der Sitzung neu geöffnet (z. B. ⌘N im Finder), nicht beim App-Start.
        var newlyCreated = false
        var followedParent = false

        init(element: AXUIElement, graceUntil: Date) {
            self.element = element
            self.graceUntil = graceUntil
        }

        var inGrace: Bool { Date() < graceUntil }
    }

    /// Prüfzeitpunkte nach dem Öffnen eines Fensters. Mehrfach, weil manche Apps ihre
    /// eigene (evtl. falsche) Position erst nachträglich setzen.
    static let restoreDelays: [TimeInterval] = [0.25, 0.9, 2.0, 3.5, 5.0]
    /// Pop-ups erscheinen sofort an ihrer Stelle – schnell eingreifen, damit sie nicht sichtbar springen.
    static let dialogRestoreDelays: [TimeInterval] = [0.03, 0.15, 0.5, 1.2]
    static let dialogGraceDuration: TimeInterval = 1.8
    static let graceDuration: TimeInterval = 6.5
    static let launchPhaseDuration: TimeInterval = 20
    /// So lange nach dem Öffnen werden fremde (nicht vom Nutzer ausgelöste) Änderungen korrigiert.
    static let protectDuration: TimeInterval = 25
    static let maxProtectCorrections = 6

    let pid: pid_t
    let bundleID: String
    let name: String
    let appElement: AXUIElement
    private var launchPhaseUntil: Date
    private weak var tracker: WindowTracker?
    private var axObserver: AXObserver?
    private var windows: [WindowKey: TrackedWindow] = [:]
    private var setupAttempts = 0
    private var stopped = false

    init(app: NSRunningApplication, tracker: WindowTracker, inLaunchPhase: Bool) {
        pid = app.processIdentifier
        bundleID = app.bundleIdentifier ?? "pid.\(app.processIdentifier)"
        name = app.localizedName ?? bundleID
        appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 1.0)
        self.tracker = tracker
        launchPhaseUntil = inLaunchPhase ? Date().addingTimeInterval(Self.launchPhaseDuration) : .distantPast
    }

    private var inLaunchPhase: Bool { Date() < launchPhaseUntil }
    private var refcon: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    func start() { setUp() }

    func stop() {
        stopped = true
        if let axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(axObserver), .commonModes)
        }
        axObserver = nil
        for w in windows.values { w.saveWork?.cancel() }
        windows.removeAll()
    }

    /// Frisch gestartete Apps sind oft noch nicht per AX ansprechbar – daher mit Wiederholungen.
    private func setUp() {
        guard !stopped else { return }
        setupAttempts += 1
        var created: AXObserver?
        guard AXObserverCreate(pid, axObserverCallback, &created) == .success, let observer = created else {
            retrySetUp()
            return
        }
        let result = AXObserverAddNotification(observer, appElement, "AXWindowCreated" as CFString, refcon)
        guard result == .success || result == .notificationAlreadyRegistered else {
            retrySetUp()
            return
        }
        AXObserverAddNotification(observer, appElement, "AXFocusedWindowChanged" as CFString, refcon)
        AXObserverAddNotification(observer, appElement, "AXMainWindowChanged" as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        axObserver = observer
        scanWindows()
    }

    private func retrySetUp() {
        guard setupAttempts < 20 else {
            Log.windows.notice("\(self.name, privacy: .public): AX nicht verfügbar – wird nur per Abfrage beobachtet")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.setUp() }
    }

    // MARK: - Ereignisse

    func handle(_ notification: String, element: AXUIElement) {
        guard !stopped else { return }
        switch notification {
        case "AXWindowCreated":
            discover(element, allowRestore: true, newlyCreated: true)
        case "AXFocusedWindowChanged", "AXMainWindowChanged":
            // Manche Apps melden neue Fenster nicht – über den Fokus trotzdem finden.
            discover(element, allowRestore: inLaunchPhase)
            if let tracked = windows[WindowKey(element)], let recordID = tracked.recordID, !tracked.inGrace {
                tracker?.store.markActive(bundleID: bundleID, recordID: recordID)
            }
        case "AXMoved", "AXResized":
            windowChanged(element)
        case "AXUIElementDestroyed":
            windowClosed(element)
        default:
            break
        }
    }

    private func scanWindows() {
        for window in AX.windows(of: appElement) {
            discover(window, allowRestore: inLaunchPhase)
        }
    }

    private func discover(_ element: AXUIElement, allowRestore: Bool, isRetry: Bool = false, newlyCreated: Bool = false) {
        let key = WindowKey(element)
        guard windows[key] == nil, tracker?.isIgnored(element) != true else { return }
        guard let kind = AX.windowKind(element) else {
            // Rolle/Subrolle sind direkt nach dem Erzeugen manchmal noch nicht gesetzt.
            if !isRetry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.discover(element, allowRestore: allowRestore, isRetry: true, newlyCreated: newlyCreated)
                }
            }
            return
        }

        let restore = allowRestore && (tracker?.restoreAllowed(for: bundleID) ?? false)
        let grace = kind == .dialog ? Self.dialogGraceDuration : Self.graceDuration
        let tracked = TrackedWindow(element: element,
                                    graceUntil: restore ? Date().addingTimeInterval(grace) : .distantPast)
        tracked.kind = kind
        tracked.newlyCreated = newlyCreated && !inLaunchPhase
        windows[key] = tracked

        if let axObserver {
            for n in ["AXMoved", "AXResized", "AXUIElementDestroyed"] {
                AXObserverAddNotification(axObserver, element, n as CFString, refcon)
            }
        }

        if restore, inLaunchPhase, let frame = AX.frame(element) {
            ActivityLog.add("\(name): \(kind == .dialog ? "Pop-up" : "Fenster") „\(AX.title(element))“ erschienen auf \(ActivityLog.describe(frame))")
        }
        if restore {
            for delay in (kind == .dialog ? Self.dialogRestoreDelays : Self.restoreDelays) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak tracked] in
                    guard let self, let tracked else { return }
                    self.attemptRestore(tracked)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + grace + 0.1) { [weak self, weak tracked] in
                guard let self, let tracked else { return }
                tracked.graceUntil = .distantPast
                self.save(tracked)
            }
        } else {
            // Bereits offenes Fenster: nur zuordnen und aktuellen Stand merken.
            tracked.recordID = match(tracked, allowFallback: false)?.id
            save(tracked)
        }
    }

    private func windowChanged(_ element: AXUIElement) {
        guard let tracked = windows[WindowKey(element)] else {
            discover(element, allowRestore: false)
            return
        }
        let userDriven = NSEvent.pressedMouseButtons != 0
        if userDriven {
            // Zieht der Nutzer selbst am Fenster, hat er immer Vorrang.
            tracked.userTookOver = true
            tracked.graceUntil = .distantPast
            tracked.protectUntil = .distantPast
            tracked.restoredTarget = nil
        } else if tracked.inGrace {
            return
        } else if let target = tracked.restoredTarget, Date() < tracked.protectUntil,
                  tracked.protectCorrections < Self.maxProtectCorrections {
            // Die App hat das Fenster nach der Wiederherstellung selbst verschoben/verkleinert –
            // zurücksetzen statt diese Position als neue Vorgabe zu speichern.
            tracked.protectWork?.cancel()
            let work = DispatchWorkItem { [weak self, weak tracked] in
                guard let self, let tracked, !self.stopped, NSEvent.pressedMouseButtons == 0,
                      let current = AX.frame(tracked.element), !current.isClose(to: target) else { return }
                tracked.protectCorrections += 1
                AX.applyFrame(tracked.element, target, app: self.appElement)
                Log.windows.info("\(self.name, privacy: .public): Fremde Änderung korrigiert (\(tracked.protectCorrections))")
                ActivityLog.add("\(self.name): „\(AX.title(tracked.element))“ wurde von der App/macOS verschoben \(ActivityLog.describe(current)) – zurückgesetzt → \(ActivityLog.describe(target))")
            }
            tracked.protectWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
            return
        }
        tracked.saveWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak tracked] in
            guard let self, let tracked else { return }
            self.save(tracked)
        }
        tracked.saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Fenster aus der Beobachtung entfernen (wird von Display Manager selbst verwaltet).
    func forget(_ element: AXUIElement) {
        guard let tracked = windows.removeValue(forKey: WindowKey(element)) else { return }
        tracked.saveWork?.cancel()
    }

    private func windowClosed(_ element: AXUIElement) {
        guard let tracked = windows.removeValue(forKey: WindowKey(element)) else { return }
        tracked.saveWork?.cancel()
        tracked.protectWork?.cancel()
        // Das zuletzt geschlossene Fenster ist beim nächsten Öffnen das „zuletzt verwendete“.
        if let recordID = tracked.recordID { tracker?.store.markActive(bundleID: bundleID, recordID: recordID) }
    }

    // MARK: - Abgleich & Wiederherstellung

    private func otherRecordIDs(than tracked: TrackedWindow) -> Set<UUID> {
        Set(windows.values.compactMap { $0 === tracked ? nil : $0.recordID })
    }

    private func match(_ tracked: TrackedWindow, allowFallback: Bool) -> WindowRecord? {
        guard let store = tracker?.store else { return nil }
        let title = AX.title(tracked.element)
        return store.matchRecord(bundleID: bundleID, title: title,
                                 document: AX.document(tracked.element), kind: tracked.kind,
                                 excluding: otherRecordIDs(than: tracked),
                                 allowFallback: allowFallback && tracked.kind == .standard,
                                 currentSize: AX.size(tracked.element))
    }

    private func targetRect(for tracked: TrackedWindow, useAppFallback: Bool) -> CGRect? {
        guard let tracker else { return nil }
        let displays = tracker.displays
        guard let saved = tracker.store.targetFrame(bundleID: bundleID, recordID: tracked.recordID,
                                                    configKey: displays.configurationKey,
                                                    useAppFallback: useAppFallback,
                                                    currentSize: AX.size(tracked.element),
                                                    isConnected: { displays.isConnected($0) }) else { return nil }
        return displays.globalRect(for: saved)
    }

    private var openStandardWindowCount: Int { windows.values.filter { $0.kind == .standard }.count }

    private func attemptRestore(_ tracked: TrackedWindow) {
        guard !stopped, tracked.inGrace, !tracked.userTookOver,
              windows[WindowKey(tracked.element)] === tracked,
              let tracker, tracker.restoreAllowed(for: bundleID) else { return }
        // Während der Nutzer klickt/zieht, nicht eingreifen.
        guard NSEvent.pressedMouseButtons == 0 else { return }
        guard AX.windowKind(tracked.element) != nil, let current = AX.frame(tracked.element) else { return }

        if tracked.kind == .dialog {
            restoreDialog(tracked, current: current)
            return
        }

        // Titel ändern sich beim Laden (z. B. Browser) – daher bei jedem Versuch neu zuordnen.
        // Rückgriff auf ein früheres Fenster ohne gleichen Titel ist erlaubt:
        //  - beim Start der App oder wenn es ihr einziges Fenster ist,
        //  - bei neu geöffneten Fenstern (z. B. ⌘N im Finder): dann das zuletzt geschlossene Fenster.
        let isOnlyWindow = openStandardWindowCount == 1
        let allowFallback = inLaunchPhase || isOnlyWindow || tracked.newlyCreated
        tracked.recordID = match(tracked, allowFallback: allowFallback)?.id
        guard var target = targetRect(for: tracked, useAppFallback: inLaunchPhase || isOnlyWindow) else { return }
        target = cascadedIfOccupied(target, besides: tracked)
        tracked.restoredTarget = target
        tracked.protectUntil = Date().addingTimeInterval(Self.protectDuration)

        if !current.isClose(to: target) {
            AX.applyFrame(tracked.element, target, app: appElement)
            Log.windows.info("\(self.name, privacy: .public): Fenster wiederhergestellt → \(NSStringFromRect(target), privacy: .public)")
            ActivityLog.add("\(name): „\(AX.title(tracked.element))“ wiederhergestellt (\(matchReason(tracked))) \(ActivityLog.describe(current)) → \(ActivityLog.describe(target))")
        }
    }

    /// Warum wurde dieser Eintrag gewählt? (für das Protokoll)
    private func matchReason(_ tracked: TrackedWindow) -> String {
        guard let id = tracked.recordID, let record = tracker?.store.record(bundleID: bundleID, id: id) else {
            return "zuletzt genutzte Größe der App"
        }
        if let doc = AX.document(tracked.element), record.document == doc { return "gleiches Dokument" }
        if !record.title.isEmpty, record.title == AX.title(tracked.element) { return "gleicher Titel" }
        return "zuletzt verwendetes Fenster „\(record.title)“"
    }

    /// Liegt an der Zielstelle schon ein anderes Fenster dieser App, versetzt daneben öffnen (wie macOS).
    private func cascadedIfOccupied(_ target: CGRect, besides tracked: TrackedWindow) -> CGRect {
        let others = windows.values.filter { $0 !== tracked && $0.kind == .standard }.compactMap { AX.frame($0.element) }
        var rect = target
        var steps = 0
        while steps < 8, others.contains(where: { abs($0.minX - rect.minX) < 6 && abs($0.minY - rect.minY) < 6 }) {
            rect = rect.offsetBy(dx: 24, dy: 24)
            steps += 1
        }
        guard steps > 0, let display = tracker?.displays.display(for: target) else { return target }
        let b = display.bounds
        if rect.maxX > b.maxX || rect.maxY > b.maxY { return target } // passt nicht mehr – dann deckungsgleich
        return rect
    }

    /// Pop-ups: gemerkte Position (nach Titel) – sonst zumindest auf den Bildschirm des Programmfensters holen.
    private func restoreDialog(_ tracked: TrackedWindow, current: CGRect) {
        tracked.recordID = match(tracked, allowFallback: false)?.id
        if tracked.recordID != nil, let target = targetRect(for: tracked, useAppFallback: false) {
            if !current.isClose(to: target) {
                if AX.isSettable(tracked.element, kAXSizeAttribute as String) {
                    AX.applyFrame(tracked.element, target, app: appElement)
                } else {
                    // Feste Größe: nur die Position setzen.
                    AX.setPosition(tracked.element, target.origin)
                }
                Log.windows.info("\(self.name, privacy: .public): Pop-up „\(AX.title(tracked.element), privacy: .public)“ wiederhergestellt")
                ActivityLog.add("\(name): Pop-up „\(AX.title(tracked.element))“ wiederhergestellt \(ActivityLog.describe(current)) → \(ActivityLog.describe(target))")
            }
            return
        }
        // Unbekanntes Pop-up auf einem anderen Bildschirm als das Programmfenster? Dann dorthin holen.
        // Nur echte Dialoge, die während der Arbeit neu aufgehen – niemals schwebende Fenster
        // (Widgets, Paletten, Mini-Player) und nichts, was die App beim Start selbst platziert.
        let subrole = AX.string(tracked.element, kAXSubroleAttribute as String)
        guard tracked.newlyCreated, subrole == "AXDialog" || subrole == "AXSystemDialog" else { return }
        // Pop-ups ohne Titel sind meist Sprechblasen/Hinweise, die zu einer bestimmten Stelle gehören.
        guard !AX.title(tracked.element).isEmpty else { return }
        guard !tracked.followedParent, let tracker,
              let mainValue = AX.copy(appElement, kAXMainWindowAttribute as String) ?? AX.copy(appElement, kAXFocusedWindowAttribute as String),
              CFGetTypeID(mainValue) == AXUIElementGetTypeID() else { return }
        let mainWindow = mainValue as! AXUIElement // swiftlint:disable:this force_cast
        guard !CFEqual(mainWindow, tracked.element), AX.windowKind(mainWindow) == .standard,
              let parentFrame = AX.frame(mainWindow),
              let parentDisplay = tracker.displays.display(for: parentFrame),
              let dialogDisplay = tracker.displays.display(for: current),
              parentDisplay.uuid != dialogDisplay.uuid else { return }
        // Hat die App auf diesem Bildschirm noch ein anderes Fenster (Seitenleiste, Palette …),
        // gehört das Pop-up vermutlich dorthin – dann nicht verschieben.
        let anchoredHere = AX.windows(of: appElement).contains { window in
            !CFEqual(window, tracked.element) && AX.windowKind(window) != nil &&
                AX.frame(window).flatMap { tracker.displays.display(for: $0)?.uuid } == dialogDisplay.uuid
        }
        guard !anchoredHere else { return }
        tracked.followedParent = true
        let area = tracker.displays.visibleRect(for: parentDisplay)
        var origin = CGPoint(x: parentFrame.midX - current.width / 2, y: parentFrame.midY - current.height / 2)
        origin.x = min(max(origin.x, area.minX), area.maxX - current.width)
        origin.y = min(max(origin.y, area.minY), area.maxY - current.height)
        AX.setPosition(tracked.element, origin)
        Log.windows.info("\(self.name, privacy: .public): Pop-up zum Programmfenster auf „\(parentDisplay.name, privacy: .public)“ geholt")
        ActivityLog.add("\(name): Pop-up „\(AX.title(tracked.element))“ zum Programmfenster geholt: „\(dialogDisplay.name)“ → „\(parentDisplay.name)“")
    }

    /// Bereits offene Fenster an ihre gespeicherte Position setzen (nach Bildschirmwechsel).
    func restoreOpenWindows() {
        guard !stopped, let tracker, tracker.restoreAllowed(for: bundleID) else { return }
        for tracked in windows.values where !tracked.inGrace {
            guard AX.windowKind(tracked.element) != nil, let current = AX.frame(tracked.element) else { continue }
            if tracked.recordID == nil { tracked.recordID = match(tracked, allowFallback: false)?.id }
            guard tracked.recordID != nil, let target = targetRect(for: tracked, useAppFallback: false) else { continue }
            if !current.isClose(to: target) {
                AX.applyFrame(tracked.element, target, app: appElement)
                tracked.lastSaved = target
                ActivityLog.add("\(name): „\(AX.title(tracked.element))“ nach Bildschirmwechsel zurückgeholt \(ActivityLog.describe(current)) → \(ActivityLog.describe(target))")
            }
        }
    }

    // MARK: - Speichern

    func snapshot() {
        guard !stopped else { return }
        // Fenster finden, die ohne Benachrichtigung entstanden sind.
        let current = AX.windows(of: appElement)
        for window in current where windows[WindowKey(window)] == nil {
            discover(window, allowRestore: inLaunchPhase)
        }
        // Verschwundene Fenster aufräumen.
        let alive = Set(current.map(WindowKey.init))
        for key in windows.keys where !alive.contains(key) {
            windows[key]?.saveWork?.cancel()
            windows.removeValue(forKey: key)
        }
        for tracked in windows.values where !tracked.inGrace && !(tracked.restoredTarget != nil && Date() < tracked.protectUntil) {
            save(tracked)
        }
    }

    private func save(_ tracked: TrackedWindow) {
        guard !stopped, let tracker, tracker.savingAllowed, !tracker.store.isExcluded(bundleID),
              AX.windowKind(tracked.element) != nil,
              let frame = AX.frame(tracked.element) else { return }
        if let last = tracked.lastSaved, tracked.recordID != nil, last.isClose(to: frame, tolerance: 0.5) { return }
        guard let display = tracker.displays.display(for: frame) else { return }

        let saved = SavedFrame(displayUUID: display.uuid,
                               relX: Double(frame.minX - display.bounds.minX),
                               relY: Double(frame.minY - display.bounds.minY),
                               width: Double(frame.width), height: Double(frame.height),
                               savedAt: Date())
        tracked.recordID = tracker.store.save(bundleID: bundleID, appName: name, recordID: tracked.recordID,
                                              title: AX.title(tracked.element), document: AX.document(tracked.element),
                                              kind: tracked.kind, frame: saved, configKey: tracker.displays.configurationKey,
                                              excluding: otherRecordIDs(than: tracked))
        tracked.lastSaved = frame
    }
}
