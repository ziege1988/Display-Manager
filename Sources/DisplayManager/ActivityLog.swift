import AppKit

/// Lesbares Protokoll aller Entscheidungen (Wiederherstellen, Bildschirmwechsel, Start) –
/// zur Fehlersuche: „Wer hat dieses Fenster wohin verschoben und warum?“
/// Datei: ~/Library/Application Support/Display Manager/Protokoll.txt (die letzten ~3000 Zeilen).
enum ActivityLog {
    static var url: URL { Paths.appSupport.appendingPathComponent("Protokoll.txt") }
    private static let maxLines = 3000
    private static var handle: FileHandle?
    private static var linesSinceTrim = 0

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "dd.MM. HH:mm:ss"
        return f
    }()

    static func add(_ message: String) {
        let line = "\(formatter.string(from: Date()))  \(message)\n"
        if handle == nil {
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            trim()
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
        }
        handle?.write(Data(line.utf8))
        linesSinceTrim += 1
        if linesSinceTrim > 500 {
            linesSinceTrim = 0
            try? handle?.close()
            handle = nil
            trim()
        }
    }

    private static func trim() {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > maxLines else { return }
        let kept = lines.suffix(maxLines).joined(separator: "\n")
        try? kept.write(to: url, atomically: true, encoding: .utf8)
    }

    static func frame(_ rect: CGRect) -> String {
        "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))×\(Int(rect.height))"
    }

    /// Bildschirmname zu einem Rahmen.
    static func screenName(_ rect: CGRect) -> String {
        DisplayRegistry.shared.display(for: rect)?.name ?? "?"
    }

    static func describe(_ rect: CGRect) -> String {
        "„\(screenName(rect))“ \(frame(rect))"
    }

    static func reveal() {
        if !FileManager.default.fileExists(atPath: url.path) { add("Protokoll angelegt") }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func copyToClipboard() {
        try? handle?.synchronize()
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(text.suffix(60_000)), forType: .string)
    }
}
