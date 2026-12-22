import Foundation

/// Konfiguration als lesbares JSON. Mit iCloud Drive liegt sie in iCloud Drive › Software › ShareMount und
/// wird so zwischen allen Macs mit derselben Apple-ID abgeglichen; sonst lokal in Application Support.
/// Passwörter wandern NICHT mit – die bleiben im Schlüsselbund des jeweiligen Macs.
enum Store {
    static let localDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ShareMount")
    static let iCloudRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")

    static var isSynced: Bool { FileManager.default.fileExists(atPath: iCloudRoot.path) }
    static var dir: URL { isSynced ? iCloudRoot.appendingPathComponent("Software/ShareMount") : localDir }
    static var file: URL { dir.appendingPathComponent("shares.json") }
    /// Ort bis v1.6 (iCloud Drive › ShareMount).
    static var oldDir: URL { iCloudRoot.appendingPathComponent("ShareMount") }

    /// Bestehende Konfiguration an den aktuellen Ort holen: lokal → iCloud Drive (einmalig) und
    /// iCloud Drive › ShareMount → iCloud Drive › Software › ShareMount. Läuft beim Start und danach stündlich
    /// (Engine), damit ein Mac mit alter Version, der noch an den alten Ort schreibt, nicht abgehängt wird.
    static func migrateIfNeeded() {
        let fm = FileManager.default
        guard isSynced else { return }
        let old = oldDir.appendingPathComponent("shares.json")
        if fm.fileExists(atPath: old.path), (try? JSONDecoder().decode([Share].self, from: Data(contentsOf: old))) != nil {
            let oldDate = (try? fm.attributesOfItem(atPath: old.path))?[.modificationDate] as? Date
            if !fm.fileExists(atPath: file.path) || (oldDate ?? .distantPast) > (modificationDate() ?? .distantPast) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try? fm.removeItem(at: file)
                if (try? fm.moveItem(at: old, to: file)) != nil {
                    Log.write(L("Einstellungen nach iCloud Drive › Software › ShareMount verschoben", "Settings moved to iCloud Drive › Software › ShareMount"))
                }
            } else {
                try? fm.removeItem(at: old)
            }
            if (try? fm.contentsOfDirectory(atPath: oldDir.path))?.filter({ !$0.hasPrefix(".") }).isEmpty == true {
                try? fm.removeItem(at: oldDir)
            }
        }
        let local = localDir.appendingPathComponent("shares.json")
        guard !fm.fileExists(atPath: file.path), fm.fileExists(atPath: local.path) else { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if (try? fm.copyItem(at: local, to: file)) != nil {
            Log.write(L("Einstellungen nach iCloud Drive übernommen", "Settings copied to iCloud Drive"))
        }
    }

    static func modificationDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    /// nil = Datei fehlt oder ist (noch) nicht lesbar, z. B. weil iCloud sie gerade schreibt.
    static func loadIfValid() -> [Share]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode([Share].self, from: data)
    }

    static func load() -> [Share] { loadIfValid() ?? [] }

    /// State at launch. The file date is only remembered once the file was actually read: right after a boot
    /// iCloud Drive may not deliver shares.json yet, and the 10-s poll must then try again instead of keeping 0 shares.
    static func startState(fileStamp: Date? = modificationDate(),
                           load: () -> [Share]? = loadIfValid) -> (shares: [Share], stamp: Date?) {
        loadIfChanged(since: nil, fileStamp: fileStamp, load: load) ?? ([], nil)
    }

    /// Reads shares.json if its date differs from `stamp`. nil = unchanged or not readable (yet); the caller
    /// keeps its stamp then, so the next poll tries again.
    static func loadIfChanged(since stamp: Date?, fileStamp: Date? = modificationDate(),
                              load: () -> [Share]? = loadIfValid) -> (shares: [Share], stamp: Date?)? {
        guard fileStamp != stamp, let shares = load() else { return nil }
        return (shares, fileStamp)
    }

    /// The file is there and differs from what was read last: writing now would lose its shares.
    static func hasUnreadChanges(since stamp: Date?, fileStamp: Date? = modificationDate()) -> Bool {
        fileStamp != nil && fileStamp != stamp
    }

    static var unreadableText: String {
        L("Die Liste der Freigaben (shares.json) ist gerade nicht lesbar. Bis dahin lässt sie sich nicht ändern, damit nichts verloren geht. Vielleicht lädt iCloud Drive sie noch. Bleibt der Hinweis, ist sie beschädigt: durch shares.backup.json im selben Ordner ersetzen.",
          "The list of shares (shares.json) can’t be read right now. It can’t be changed until then, so that nothing gets lost. iCloud Drive may still be downloading it. If this message stays, the file is damaged: replace it with shares.backup.json from the same folder.")
    }

    /// Vor dem Überschreiben eine Kopie (shares.backup.json) – falls eine Bearbeitung danebengeht.
    /// false = nicht geschrieben (z. B. iCloud Drive nicht beschreibbar, Platte voll); steht dann im Protokoll.
    @discardableResult
    static func save(_ shares: [Share]) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let backup = dir.appendingPathComponent("shares.backup.json")
        if fm.fileExists(atPath: file.path) {
            try? fm.removeItem(at: backup)
            try? fm.copyItem(at: file, to: backup)
        }
        do {
            try encode(shares).write(to: file, options: .atomic)
            return true
        } catch {
            Log.write(L("Einstellungen konnten nicht gespeichert werden (\(file.path)): \(error.localizedDescription)",
                        "Could not save settings (\(file.path)): \(error.localizedDescription)"), problem: true)
            return false
        }
    }

    static func encode(_ shares: [Share]) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(shares)
    }
}

/// Protokoll unter ~/Library/Logs/ShareMount.log (in der Konsole-App lesbar).
enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/ShareMount.log")
    static var oldURL: URL { url.deletingPathExtension().appendingPathExtension("old.log") }
    private static let queue = DispatchQueue(label: "sharemount.log")
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// Über 512 KB → nach ShareMount.old.log verschieben (beim Start und, weil die App wochenlang läuft,
    /// auch unterwegs beim Schreiben).
    static func rotate() {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > 512_000 else { return }
        try? FileManager.default.removeItem(at: oldURL)
        try? FileManager.default.moveItem(at: url, to: oldURL)
    }

    /// Kennzeichen für Problemzeilen, direkt hinter der Uhrzeit. Die Protokoll-Ansicht filtert und färbt danach;
    /// ältere Zeilen ohne Kennzeichen erkennt sie weiter über eine Wortliste.
    static let problemMarker = "[!]"

    static func write(_ msg: String, problem: Bool = false) {
        let line = "\(fmt.string(from: Date()))  \(problem ? problemMarker + " " : "")\(msg)\n"
        queue.async {
            if let h = try? FileHandle(forWritingTo: url) {
                let end = h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
                if end > 512_000 { rotate() }
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    /// Die letzten Zeilen (für die Protokoll-Ansicht in den Einstellungen).
    static func tail(_ lines: Int = 400) -> [String] {
        queue.sync {}   // ausstehende Schreibvorgänge abwarten
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return Array(text.split(separator: "\n", omittingEmptySubsequences: true).suffix(lines).map(String.init))
    }
}
