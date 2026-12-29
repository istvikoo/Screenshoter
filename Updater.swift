// Оновлення з GitHub Releases.
//
// 1. Раз на добу (або вручну) питаємо GitHub про останній реліз.
// 2. Якщо версія новіша — пропонуємо оновитися.
// 3. Завантажуємо Screenshoter-<версія>.pkg і Screenshoter-<версія>.pkg.sig.
// 4. Перевіряємо підпис Ed25519 вшитим публічним ключем. Не збігся — нічого не встановлюємо.
// 5. Відкриваємо .pkg у системному установщику (користувач вводить пароль).
//
// Підписують реліз скриптом release.sh (див. Tools/updatekey.swift).

import Cocoa
import CryptoKit

final class Updater {
    /// Публічна частина ключа, яким release.sh підписує установщик.
    private static let publicKeyBase64 = "X0p3HR/Z3rlj86oanXJpkEVSJ2hSEX/BKaX0B+RYfeE="

    private static let defaultAPI = URL(string: "https://api.github.com/repos/istvikoo/Screenshoter/releases/latest")!

    /// Для тестів можна підмінити адресу: defaults write local.screenshoter updateAPIURL <url>.
    /// Підпис перевіряється все одно, тож чужий файл так не підсунути.
    private var apiURL: URL {
        if let s = UserDefaults.standard.string(forKey: Keys.updateAPIURL), let url = URL(string: s) { return url }
        return Updater.defaultAPI
    }

    struct Release {
        let version: String
        let pkgURL: URL
        let sigURL: URL
        let pkgName: String
    }

    enum State {
        case idle
        case checking
        case available(Release)
        case downloading
    }

    private(set) var state: State = .idle { didSet { onStateChange?() } }
    var onStateChange: (() -> Void)?

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private var timer: Timer?

    // MARK: - Автоперевірка

    func start() {
        // Перша перевірка — трохи після запуску, далі щогодини дивимося, чи минула доба.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkIfDue() }
        let timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.checkIfDue() }
        timer.tolerance = 600   // система може зсунути пробудження й об'єднати його з іншими — економія енергії
        self.timer = timer
    }

    private func checkIfDue() {
        guard Preferences.autoCheckUpdates else { return }
        let last = UserDefaults.standard.object(forKey: Keys.lastUpdateCheck) as? Date ?? .distantPast
        if Date().timeIntervalSince(last) > 24 * 3600 { check(userInitiated: false) }
    }

    // MARK: - Перевірка

    /// Кнопка в меню й у налаштуваннях: оновлення вже знайдено — запропонувати, інакше перевірити.
    func checkOrOffer() {
        if case .available(let release) = state { offer(release) } else { check(userInitiated: true) }
    }

    /// Користувач натиснув «Перевірити» під час автоперевірки — покажемо йому її результат.
    private var userWaiting = false

    func check(userInitiated: Bool) {
        if case .checking = state {
            if userInitiated { userWaiting = true }
            return
        }
        if case .downloading = state { return }
        let previous = state
        state = .checking

        var request = URLRequest(url: apiURL, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Screenshoter/\(Updater.currentVersion)", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                self?.handleCheck(data: data, response: response, error: error,
                                  userInitiated: userInitiated, previous: previous)
            }
        }.resume()
    }

    private struct GHRelease: Decodable {
        let tag_name: String
        let draft: Bool?
        let prerelease: Bool?
        let assets: [GHAsset]
    }

    private struct GHAsset: Decodable {
        let name: String
        let browser_download_url: URL
    }

    private func handleCheck(data: Data?, response: URLResponse?, error: Error?,
                             userInitiated: Bool, previous: State) {
        let userInitiated = userInitiated || userWaiting
        userWaiting = false
        guard case .checking = state else { return }   // тим часом уже почали завантаження
        // Невдала перевірка (немає інтернету, збій GitHub) не рахується: спробуємо знову
        // за годину, а вже знайдене оновлення лишається в меню.
        if let error {
            state = previous
            if userInitiated { alert(Text.updateCheckFailed.format(error.localizedDescription)) }
            return
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let data, let gh = try? JSONDecoder().decode(GHRelease.self, from: data),
              gh.draft != true, gh.prerelease != true
        else {
            state = previous
            if userInitiated { alert(Text.updateCheckFailed.format("HTTP \(status)")) }
            return
        }

        let version = gh.tag_name.hasPrefix("v") ? String(gh.tag_name.dropFirst()) : gh.tag_name
        guard Updater.components(version) != nil else {
            state = previous
            if userInitiated { alert(Text.updateCheckFailed.format(gh.tag_name)) }
            return
        }
        guard Updater.isNewer(version, than: Updater.currentVersion) else {
            state = .idle
            UserDefaults.standard.set(Date(), forKey: Keys.lastUpdateCheck)
            if userInitiated { alert(Text.upToDate.format(Updater.currentVersion)) }
            return
        }
        guard let pkg = gh.assets.first(where: { $0.name == "Screenshoter-\(version).pkg" }),
              let sig = gh.assets.first(where: { $0.name == pkg.name + ".sig" })
        else {
            state = previous
            if userInitiated { alert(Text.updateNoInstaller.s) }
            return
        }

        UserDefaults.standard.set(Date(), forKey: Keys.lastUpdateCheck)
        let release = Release(version: version, pkgURL: pkg.browser_download_url,
                              sigURL: sig.browser_download_url, pkgName: pkg.name)
        state = .available(release)

        // Автоперевірка не набридає версією, яку користувач вирішив пропустити.
        if !userInitiated && UserDefaults.standard.string(forKey: Keys.skippedUpdateVersion) == version { return }
        offer(release, automatic: !userInitiated)
    }

    static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        return numbers.count == parts.count ? numbers : nil
    }

    /// Порівняння версій «1.0.10» > «1.0.9».
    static func isNewer(_ a: String, than b: String) -> Bool {
        guard let pa = components(a), let pb = components(b) else { return false }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - Пропозиція оновитися

    /// Показати діалог «Доступна версія …». Викликається і з меню.
    /// Через RunLoop, а не прямо: runModal усередині DispatchQueue.main.async зупинив би
    /// головну чергу, і гарячі клавіші не працювали б, поки діалог відкритий.
    func offer(_ release: Release, automatic: Bool = false) {
        RunLoop.main.perform { [weak self] in self?.showOffer(release, automatic: automatic) }
    }

    private func showOffer(_ release: Release, automatic: Bool) {
        guard case .available = state else { return }
        let alert = NSAlert()
        alert.messageText = Text.updateAvailableTitle.format(release.version)
        alert.informativeText = Text.updateAvailableBody.format(Updater.currentVersion)
        alert.addButton(withTitle: Text.updateInstall.s)
        alert.addButton(withTitle: Text.updateLater.s)
        alert.addButton(withTitle: Text.updateSkip.s)
        // Діалог з'явився сам — Enter, натиснутий під час друку, не має почати оновлення.
        if automatic { alert.buttons[0].keyEquivalent = "" }
        NSApp.activate(ignoringOtherApps: true)

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            UserDefaults.standard.removeObject(forKey: Keys.skippedUpdateVersion)
            install(release)
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(release.version, forKey: Keys.skippedUpdateVersion)
        default:
            break
        }
    }

    // MARK: - Завантаження й встановлення

    private func install(_ release: Release) {
        state = .downloading

        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("local.screenshoter/Updates", isDirectory: true)
        let pkgFile = dir.appendingPathComponent(release.pkgName)

        download(release.sigURL) { [weak self] sigResult in
            guard let self else { return }
            guard case .success(let sigTemp) = sigResult else { return self.downloadFailed(sigResult, release) }
            self.download(release.pkgURL) { pkgResult in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result { () throws -> Bool in
                        let fm = FileManager.default
                        defer { try? fm.removeItem(at: sigTemp) }
                        let pkgTemp = try pkgResult.get()
                        defer { try? fm.removeItem(at: pkgTemp) }
                        let signature = try String(contentsOf: sigTemp, encoding: .utf8)
                        guard Updater.verify(file: pkgTemp, signatureBase64: signature) else { return false }
                        if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
                        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                        try fm.moveItem(at: pkgTemp, to: pkgFile)
                        return true
                    }
                    DispatchQueue.main.async {
                        self.state = .available(release)
                        switch result {
                        case .success(true):
                            if !NSWorkspace.shared.open(pkgFile) {
                                self.alert(Text.updateDownloadFailed.format(release.pkgName))
                            }
                        case .success(false): self.alert(Text.updateBadSignature.s)
                        case .failure(let error): self.alert(Text.updateDownloadFailed.format(error.localizedDescription))
                        }
                    }
                }
            }
        }
    }

    private func download(_ url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("Screenshoter/\(Updater.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.downloadTask(with: request) { temp, response, error in
            // Тимчасовий файл видаляється після повернення з цього блоку — переносимо його.
            var result: Result<URL, Error>
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error {
                result = .failure(error)
            } else if let temp, status == 200 {
                let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                do {
                    try FileManager.default.moveItem(at: temp, to: keep)
                    result = .success(keep)
                } catch {
                    result = .failure(error)
                }
            } else {
                result = .failure(NSError(domain: "Screenshoter", code: status,
                                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(status)"]))
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    private func downloadFailed(_ result: Result<URL, Error>, _ release: Release) {
        state = .available(release)   // оновлення лишається в меню — можна спробувати ще раз
        if case .failure(let error) = result {
            alert(Text.updateDownloadFailed.format(error.localizedDescription))
        }
    }

    /// Перевірка підпису Ed25519 вшитим публічним ключем.
    static func verify(file: URL, signatureBase64: String) -> Bool {
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let sig = Data(base64Encoded: signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              let data = try? Data(contentsOf: file)
        else { return false }
        return key.isValidSignature(sig, for: data)
    }

    // MARK: -

    private func alert(_ text: String) {
        RunLoop.main.perform {   // чому не прямо — див. offer
            let alert = NSAlert()
            alert.messageText = Text.appName.s
            alert.informativeText = text
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}
