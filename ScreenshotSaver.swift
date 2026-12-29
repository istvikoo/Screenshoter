// Додатково зберігає знімок із тимчасового файлу PNG-файлом у вибрану папку
// (вмикається в налаштуваннях: «Також зберігати знімки в папку»).

import Cocoa

enum ScreenshotSaver {
    static var isEnabled: Bool {
        get { Preferences.saveToFolder }
        set { Preferences.saveToFolder = newValue }
    }

    static var folder: URL {
        get { Preferences.saveFolder }
        set { Preferences.saveFolder = newValue }
    }

    private static let fileDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter
    }()

    /// Послідовна черга: два знімки за одну секунду не виберуть одне й те саме ім'я файлу.
    private static let queue = DispatchQueue(label: "local.screenshoter.save", qos: .userInitiated)

    /// Шлях для показу: /Users/імʼя/Pictures/… → ~/Pictures/…
    static var folderDisplayPath: String { (folder.path as NSString).abbreviatingWithTildeInPath }

    // У черзі чекають лише шляхи. Дані попередніх знімків не тримаємо в пам'яті.
    static func save(_ source: URL, to target: URL, completion: @escaping (Error?) -> Void) {
        let captured = Date()
        queue.async {
            do {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: source, to: uniqueFile(in: target, date: captured))
                DispatchQueue.main.async { completion(nil) }
            } catch {
                DispatchQueue.main.async { completion(error) }
            }
        }
    }

    /// «Screenshoter 2026-10-27 17-45-12.png», а якщо такий уже є — «… (2).png».
    static func uniqueFile(in folder: URL, date: Date) -> URL {
        let base = "Screenshoter \(fileDateFormatter.string(from: date))"

        var url = folder.appendingPathComponent(base + ".png")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) (\(n)).png")
            n += 1
        }
        return url
    }

    static func openFolderInFinder() {
        let target = folder
        DispatchQueue.global(qos: .userInitiated).async {
            let ready = (try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)) != nil
            RunLoop.main.perform {
                guard ready && NSWorkspace.shared.open(target) else {
                    let alert = NSAlert()
                    alert.messageText = Text.folderFailed.format(target.path)
                    alert.runModal()
                    return
                }
            }
        }
    }
}
