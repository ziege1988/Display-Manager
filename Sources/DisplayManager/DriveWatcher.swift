import AppKit
import Foundation

/// Was beim Anschließen eines Laufwerks passieren soll.
struct DriveRule: Codable, Identifiable, Equatable {
    enum Action: String, Codable, CaseIterable, Identifiable {
        case openInFinder
        case runShortcut
        var id: String { rawValue }
        var label: String {
            switch self {
            case .openInFinder: return "Im Finder öffnen"
            case .runShortcut: return "Kurzbefehl ausführen"
            }
        }
    }

    var id: UUID
    /// Name des Laufwerks, wie er im Finder steht.
    var name: String
    /// Kennung des Laufwerks (falls bekannt) – erkennt es auch nach dem Umbenennen.
    var volumeUUID: String?
    var enabled: Bool
    var action: Action
    /// Name des Kurzbefehls (nur bei `.runShortcut`).
    var shortcutName: String
}

/// Ein aktuell eingebundenes Laufwerk.
struct MountedVolume: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let name: String
    let uuid: String?
}

/// Öffnet ausgewählte Laufwerke automatisch, sobald sie angeschlossen werden.
final class DriveWatcher: ObservableObject {
    static let shared = DriveWatcher()
    private static let defaultsKey = "driveRules"

    @Published var rules: [DriveRule] { didSet { persist() } }
    @Published private(set) var mounted: [MountedVolume] = []
    private var observers: [NSObjectProtocol] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([DriveRule].self, from: data) {
            rules = decoded
        } else {
            rules = []
        }
    }

    func start() {
        guard observers.isEmpty else { return }
        refreshMounted()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] note in
            self?.refreshMounted()
            if let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                self?.volumeMounted(url)
            }
        })
        for name in [NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshMounted()
            })
        }
    }

    // MARK: - Laufwerke

    func refreshMounted() {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeUUIDStringKey, .volumeIsBrowsableKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        mounted = urls.compactMap(Self.volume(at:)).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func volume(at url: URL) -> MountedVolume? {
        // Nur zusätzliche Laufwerke (unter /Volumes), nicht die Systemfestplatte.
        guard url.path.hasPrefix("/Volumes/") else { return nil }
        let values = try? url.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey, .volumeIsBrowsableKey])
        if values?.volumeIsBrowsable == false { return nil }
        let name = values?.volumeName ?? url.lastPathComponent
        return MountedVolume(url: url, name: name, uuid: values?.volumeUUIDString)
    }

    private func ruleIndex(for volume: MountedVolume) -> Int? {
        if let uuid = volume.uuid, let i = rules.firstIndex(where: { $0.volumeUUID == uuid }) { return i }
        return rules.firstIndex { $0.name.compare(volume.name, options: [.caseInsensitive]) == .orderedSame }
    }

    func hasRule(for volume: MountedVolume) -> Bool { ruleIndex(for: volume) != nil }

    func isMounted(_ rule: DriveRule) -> MountedVolume? {
        mounted.first { volume in
            if let uuid = rule.volumeUUID, uuid == volume.uuid { return true }
            return rule.name.compare(volume.name, options: [.caseInsensitive]) == .orderedSame
        }
    }

    func addRule(for volume: MountedVolume) {
        guard !hasRule(for: volume) else { return }
        rules.append(DriveRule(id: UUID(), name: volume.name, volumeUUID: volume.uuid, enabled: true,
                               action: .openInFinder, shortcutName: ""))
    }

    func removeRule(_ rule: DriveRule) {
        rules.removeAll { $0.id == rule.id }
    }

    // MARK: - Auslösen

    private func volumeMounted(_ url: URL) {
        guard let volume = Self.volume(at: url), let i = ruleIndex(for: volume) else { return }
        // Kennung und aktuellen Namen nachtragen.
        if rules[i].volumeUUID == nil, let uuid = volume.uuid { rules[i].volumeUUID = uuid }
        if rules[i].name != volume.name { rules[i].name = volume.name }
        let rule = rules[i]
        guard rule.enabled else { return }
        // Kurz warten, bis das Laufwerk vollständig bereit ist.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.perform(rule, volume: volume)
        }
    }

    /// Führt die Aktion aus (auch für den Test-Knopf in den Einstellungen).
    func perform(_ rule: DriveRule, volume: MountedVolume? = nil) {
        switch rule.action {
        case .openInFinder:
            guard let volume = volume ?? isMounted(rule) else {
                ActivityLog.add("Laufwerk „\(rule.name)“ ist nicht angeschlossen")
                return
            }
            NSWorkspace.shared.open(volume.url)
            ActivityLog.add("Laufwerk „\(volume.name)“ angeschlossen – im Finder geöffnet")
        case .runShortcut:
            let name = rule.shortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                ActivityLog.add("Laufwerk „\(rule.name)“: kein Kurzbefehl eingetragen")
                return
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            process.arguments = ["run", name]
            process.terminationHandler = { p in
                let status = p.terminationStatus
                DispatchQueue.main.async {
                    ActivityLog.add(status == 0
                        ? "Laufwerk „\(rule.name)“: Kurzbefehl „\(name)“ ausgeführt"
                        : "Laufwerk „\(rule.name)“: Kurzbefehl „\(name)“ fehlgeschlagen (Code \(status)) – Name prüfen")
                }
            }
            do {
                try process.run()
            } catch {
                ActivityLog.add("Laufwerk „\(rule.name)“: Kurzbefehle konnten nicht gestartet werden (\(error.localizedDescription))")
            }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(rules) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}
