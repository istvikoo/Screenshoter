// Скріншотер для macOS: глобальні гарячі клавіші -> скріншот одразу в буфер обміну.
//
// Стандартні комбінації (змінюються в «Налаштування…» в меню іконки):
//   ⌥⇧S  — виділити область мишкою (Esc — скасувати, Пробіл — вибрати вікно)
//   ⌥⇧A  — весь екран
//
// Гарячі клавіші реєструються через Carbon RegisterEventHotKey (див. Shortcuts.swift):
// це не потребує дозволу «Універсальний доступ». Сам знімок робить системна утиліта
// screencapture з ключем -c (копіювати в буфер, без файлу).

import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let hotKeys = HotKeyManager()
    private var settingsWindow: SettingsWindowController?
    private var actionItems: [Action: NSMenuItem] = [:]
    private let updater = Updater()
    private var updateItem: NSMenuItem?
    private var openFolderItem: NSMenuItem?
    /// Меню іконки. У режимі «лівий клік — знімок» воно не прикріплене до іконки постійно,
    /// а показується лише на правий клік.
    private var menu = NSMenu()

    /// Звичайна іконка і «галочка» після знімка — створюються один раз.
    private let icon = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: nil)
    private let doneIcon = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
    private var flashGeneration = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchAtLogin.applyDefaultOnFirstLaunch()   // до будь-якого запису налаштувань
        setupMenuBar()
        NotificationCenter.default.addObserver(self, selector: #selector(buildMenu),
                                               name: .languageChanged, object: nil)
        hotKeys.onPress = { [weak self] action in self?.capture(action) }
        hotKeys.reload()
        updater.onStateChange = { [weak self] in self?.updateUpdateItem() }
        updater.start()
    }

    // Повторне відкриття Screenshoter.app (коли він уже працює) — показати налаштування.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return false
    }

    // MARK: - Рядок меню

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = icon
        statusItem.isVisible = Preferences.showStatusIcon
        NotificationCenter.default.addObserver(forName: .statusIconVisibilityChanged, object: nil, queue: .main) {
            [weak self] _ in self?.statusItem.isVisible = Preferences.showStatusIcon
        }
        NotificationCenter.default.addObserver(forName: .iconClickModeChanged, object: nil, queue: .main) {
            [weak self] _ in self?.applyClickMode()
        }
        // Кліки по іконці ловимо самі, щоб розрізняти лівий і правий.
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseDown])
        buildMenu()
    }

    /// Звичайний режим: меню на будь-який клік (macOS відкриває його сама).
    /// Режим «лівий клік — знімок»: меню не прикріплене, кліки обробляє statusItemClicked.
    private func applyClickMode() {
        statusItem.menu = Preferences.leftClickCapture ? nil : menu
        statusItem.button?.toolTip = Preferences.leftClickCapture ? Text.iconTooltipLeftClick.s : Text.appName.s
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true
        if wantsMenu {
            // Тимчасово прикріплюємо меню й «клікаємо» — так воно відкривається на штатному місці.
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
        } else {
            capture(.area)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        // Після показу на правий клік знову відкріплюємо меню, щоб лівий клік робив знімок.
        if Preferences.leftClickCapture {
            DispatchQueue.main.async { [weak self] in self?.statusItem.menu = nil }
        }
    }

    /// Меню будується заново при зміні мови.
    @objc private func buildMenu() {
        icon?.accessibilityDescription = Text.appName.s
        doneIcon?.accessibilityDescription = Text.done.s
        actionItems = [:]
        menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false   // інакше macOS сама вмикає пункт «Завантаження…»
        for action in Action.allCases {
            let item = NSMenuItem(title: action.title, action: #selector(menuCapture(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(action.rawValue)
            actionItems[action] = item
            menu.addItem(item)
        }
        let openFolder = NSMenuItem(title: Text.menuOpenFolder.s, action: #selector(openScreenshotsFolder), keyEquivalent: "")
        openFolder.target = self
        openFolder.isHidden = !ScreenshotSaver.isEnabled
        openFolderItem = openFolder
        menu.addItem(openFolder)
        menu.addItem(.separator())
        let update = NSMenuItem(title: "", action: #selector(updateClicked), keyEquivalent: "")
        update.target = self
        updateItem = update
        menu.addItem(update)
        updateUpdateItem()
        let settings = NSMenuItem(title: Text.menuSettings.s, action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: Text.menuQuit.s, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        applyClickMode()
        updateMenuTitles()
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateMenuTitles()
        openFolderItem?.isHidden = !ScreenshotSaver.isEnabled
    }

    @objc private func openScreenshotsFolder() { ScreenshotSaver.openFolderInFinder() }

    private func updateMenuTitles() {
        for (action, item) in actionItems {
            let sc = ShortcutStore.shortcut(for: action)?.displayString ?? "—"
            item.title = "\(action.title)    \(sc)"
        }
    }

    @objc private func menuCapture(_ sender: NSMenuItem) {
        guard let action = Action(rawValue: UInt32(sender.tag)) else { return }
        // Даємо меню закритися, щоб воно не потрапило на знімок.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.capture(action) }
    }

    // MARK: - Оновлення

    private func updateUpdateItem() {
        guard let item = updateItem else { return }
        switch updater.state {
        case .idle:               item.title = Text.menuCheckUpdates.s; item.isEnabled = true
        case .checking:           item.title = Text.menuCheckUpdates.s; item.isEnabled = false
        case .available(let r):   item.title = Text.menuUpdateAvailable.format(r.version); item.isEnabled = true
        case .downloading:        item.title = Text.menuDownloading.s; item.isEnabled = false
        }
    }

    @objc private func updateClicked() { updater.checkOrOffer() }

    @objc private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(hotKeys: hotKeys, updater: updater, onShortcutsChanged: { [weak self] in
                self?.hotKeys.reload()
                self?.updateMenuTitles()
            }, onClose: { [weak self] in
                // Вікно потрібне рідко — звільняємо його після закриття, щоб наступне
                // відкриття перевикористало цю пам'ять, а не додавало нову.
                self?.settingsWindow = nil
            })
        }
        settingsWindow?.show()
    }

    // MARK: - Знімок

    private var isCapturing = false

    func capture(_ action: Action) {
        guard !isCapturing else { return }
        isCapturing = true

        // Лічильник змін буфера: якщо знімок скасували (Esc), він не зміниться,
        // і ми не збережемо старий вміст буфера як новий знімок.
        let changeCountBefore = NSPasteboard.general.changeCount

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = action.captureArgs
        task.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isCapturing = false
                guard NSPasteboard.general.changeCount != changeCountBefore else {
                    // Скасовано (Esc) або немає дозволу на запис екрана.
                    if !CGPreflightScreenCaptureAccess() { self.showAlert(Text.noScreenAccess.s) }
                    return
                }
                self.flashIcon()
                if ScreenshotSaver.isEnabled {
                    ScreenshotSaver.saveClipboard { error in
                        if let error { self.showAlert(Text.saveFailed.format(ScreenshotSaver.folderDisplayPath, error)) }
                    }
                }
            }
        }
        do {
            try task.run()
        } catch {
            isCapturing = false
            NSLog("Помилка запуску screencapture: \(error)")
        }
    }

    private func showAlert(_ text: String) {
        RunLoop.main.perform {   // чому не прямо — див. Updater.offer
            let alert = NSAlert()
            alert.messageText = Text.appName.s
            alert.informativeText = text
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    // Коротко міняємо іконку, щоб було видно, що знімок у буфері.
    // Лічильник потрібен, щоб при двох знімках поспіль іконку повертала лише остання анімація.
    private func flashIcon() {
        flashGeneration += 1
        let generation = flashGeneration
        statusItem.button?.image = doneIcon
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, generation == self.flashGeneration else { return }
            self.statusItem.button?.image = self.icon
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // без іконки в Dock
app.run()
