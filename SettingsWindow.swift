// Вікно налаштувань: для кожної дії — поле, куди можна записати свою комбінацію клавіш.

import Cocoa
import Carbon.HIToolbox

// MARK: - Поле запису комбінації

/// Кнопка: клікнули → вона чекає натискання → запам'ятовує комбінацію.
/// Esc — скасувати, ⌫ — прибрати комбінацію.
final class ShortcutField: NSButton {
    var shortcut: Shortcut? { didSet { updateTitle() } }

    /// Повертає false, якщо комбінацію треба відхилити (наприклад, вона вже зайнята).
    var onChange: ((Shortcut?) -> Bool)?
    var onRecordingChanged: ((Bool) -> Void)?

    private var monitor: Any?
    private(set) var isRecording = false

    init(shortcut: Shortcut?) {
        self.shortcut = shortcut
        super.init(frame: .zero)
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(toggleRecording)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 180).isActive = true
        updateTitle()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    func startRecording() {
        guard !isRecording else { return }
        isRecording = true
        onRecordingChanged?(true)
        title = Text.pressShortcut.s

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        updateTitle()
        onRecordingChanged?(false)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        let mods = Shortcut.carbonModifiers(from: event.modifierFlags)

        if event.type == .flagsChanged {
            // Поки тримають модифікатори — показуємо їх наживо.
            title = mods == 0 ? Text.pressShortcut.s : Shortcut.modifierSymbols(mods) + "…"
            return nil
        }

        let code = Int(event.keyCode)
        if mods == 0 && code == kVK_Escape {
            stopRecording()
            return nil
        }
        if mods == 0 && (code == kVK_Delete || code == kVK_ForwardDelete) {
            if onChange?(nil) ?? true { shortcut = nil }
            stopRecording()
            return nil
        }

        let candidate = Shortcut(event: event)
        // Без модифікаторів (або лише з ⇧) дозволяємо тільки F1–F20, щоб не зламати звичайне
        // друкування: ⇧S перехопив би велику «S» у всіх програмах.
        guard candidate.modifiers & ~UInt32(shiftKey) != 0 || candidate.isFunctionKey else {
            NSSound.beep()
            return nil
        }
        if onChange?(candidate) ?? true { shortcut = candidate }
        stopRecording()
        return nil
    }

    private func updateTitle() {
        title = shortcut?.displayString ?? Text.notAssigned.s
    }
}

// MARK: - Вікно

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let hotKeys: HotKeyManager
    private let updater: Updater
    private let onShortcutsChanged: () -> Void
    private let onClose: () -> Void

    /// Ширина вмісту вікна; довгі підказки переносяться в її межах.
    private static let contentWidth: CGFloat = 400

    /// Де стояло вікно, коли його закрили (вікно звільняється після закриття).
    private static var lastTopLeft: NSPoint?

    private var fields: [Action: ShortcutField] = [:]
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    /// Помилка від останньої спроби запису — показується замість звичайного статусу.
    private var pendingError: String?
    private var registrationUpdated = false
    private weak var iconHint: NSTextField?
    private weak var launchCheckbox: NSButton?
    private weak var approvalRow: NSView?
    private weak var folderPathLabel: NSTextField?
    private weak var folderRow: NSStackView?

    init(hotKeys: HotKeyManager, updater: Updater,
         onShortcutsChanged: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.hotKeys = hotKeys
        self.updater = updater
        self.onShortcutsChanged = onShortcutsChanged
        self.onClose = onClose

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.contentWidth + 40, height: 200),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()

        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged),
                                               name: .languageChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show() {
        refreshStatus()
        refreshLaunchAtLogin()   // користувач міг змінити це в Системних параметрах
        // Вперше — по центру, далі — там, де вікно було востаннє (поки програма працює).
        if !(window?.isVisible ?? false) {
            if let point = Self.lastTopLeft { window?.setFrameTopLeftPoint(point) } else { window?.center() }
        }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Будує вміст вікна заново — викликається і при зміні мови.
    private func buildUI() {
        guard let window, let content = window.contentView else { return }
        fields.values.forEach { $0.stopRecording() }
        content.subviews.forEach { $0.removeFromSuperview() }
        fields = [:]
        window.title = Text.settingsTitle.s

        // Мова
        let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for lang in Language.allCases {
            languagePopup.addItem(withTitle: lang.nativeName)
            languagePopup.lastItem?.representedObject = lang.rawValue
        }
        languagePopup.selectItem(at: Language.allCases.firstIndex(of: Language.current) ?? 0)
        languagePopup.target = self
        languagePopup.action = #selector(languageSelected(_:))

        var rows: [[NSView]] = [[NSTextField(labelWithString: Text.language.s), languagePopup]]

        // Комбінації клавіш
        for action in Action.allCases {
            let label = NSTextField(labelWithString: action.title + ":")
            let field = ShortcutField(shortcut: ShortcutStore.shortcut(for: action))
            field.onChange = { [weak self] new in self?.apply(new, to: action) ?? false }
            field.onRecordingChanged = { [weak self, weak field] recording in
                guard let self else { return }
                if recording {
                    // Записує лише одне поле: інше, якщо воно чекало натискання, зупиняємо.
                    self.fields.values.filter { $0 !== field }.forEach { $0.stopRecording() }
                    // Поки записуємо — вимикаємо гарячі клавіші, щоб не спрацював скріншот.
                    self.registrationUpdated = false
                    self.hotKeys.unregisterAll()
                } else {
                    if !self.registrationUpdated { self.hotKeys.reload() }
                    self.refreshStatus()
                }
            }
            fields[action] = field
            rows.append([label, field])
        }

        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.row(at: 0).bottomPadding = 8   // відступ між мовою і клавішами

        let showIcon = NSButton(checkboxWithTitle: Text.showIcon.s, target: self, action: #selector(showIconToggled(_:)))
        showIcon.state = Preferences.showStatusIcon ? .on : .off

        let leftClick = NSButton(checkboxWithTitle: Text.leftClickCapture.s, target: self,
                                 action: #selector(leftClickToggled(_:)))
        leftClick.state = Preferences.leftClickCapture ? .on : .off

        let iconHint = NSTextField(wrappingLabelWithString: Text.iconHiddenHint.s)
        iconHint.textColor = .secondaryLabelColor
        iconHint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        iconHint.isHidden = Preferences.showStatusIcon
        self.iconHint = iconHint

        let launch = NSButton(checkboxWithTitle: Text.launchAtLogin.s, target: self,
                              action: #selector(launchAtLoginToggled(_:)))
        launchCheckbox = launch

        let approvalText = NSTextField(wrappingLabelWithString: Text.launchNeedsApproval.s)
        approvalText.textColor = .systemOrange
        approvalText.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let openLoginItems = NSButton(title: Text.openLoginItems.s, target: self, action: #selector(openLoginItems))
        openLoginItems.controlSize = .small
        let approval = NSStackView(views: [approvalText, openLoginItems])
        approval.orientation = .vertical
        approval.alignment = .leading
        approval.spacing = 6
        approvalRow = approval

        // Збереження в папку
        let saveToFolder = NSButton(checkboxWithTitle: Text.saveToFolder.s, target: self,
                                    action: #selector(saveToFolderToggled(_:)))
        saveToFolder.state = ScreenshotSaver.isEnabled ? .on : .off

        let folderPath = NSTextField(labelWithString: ScreenshotSaver.folderDisplayPath)
        folderPath.textColor = .secondaryLabelColor
        folderPath.lineBreakMode = .byTruncatingMiddle
        folderPath.toolTip = ScreenshotSaver.folder.path
        folderPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folderPathLabel = folderPath
        let choose = NSButton(title: Text.chooseFolder.s, target: self, action: #selector(chooseFolder))
        choose.controlSize = .small
        let reveal = NSButton(title: Text.showInFinder.s, target: self, action: #selector(revealFolder))
        reveal.controlSize = .small
        let folder = NSStackView(views: [folderPath, choose, reveal])
        folder.spacing = 8
        folder.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)  // під галочкою
        folderRow = folder

        // Оновлення
        let autoUpdate = NSButton(checkboxWithTitle: Text.autoCheckUpdates.s, target: self,
                                  action: #selector(autoUpdateToggled(_:)))
        autoUpdate.state = Preferences.autoCheckUpdates ? .on : .off
        let version = NSTextField(labelWithString: Text.versionLabel.format(Updater.currentVersion))
        version.textColor = .secondaryLabelColor
        let checkNow = NSButton(title: Text.checkNow.s, target: self, action: #selector(checkUpdatesNow))
        checkNow.controlSize = .small
        let versionRow = NSStackView(views: [version, checkNow])
        versionRow.spacing = 8

        let hint = NSTextField(wrappingLabelWithString: Text.hint.s)
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let reset = NSButton(title: Text.resetDefaults.s, target: self, action: #selector(resetDefaults))
        // «Вийти» тут потрібна, бо коли іконку сховано, меню з цим пунктом недоступне.
        let quit = NSButton(title: Text.menuQuit.s, target: NSApp, action: #selector(NSApplication.terminate(_:)))
        let buttons = NSStackView(views: [reset, quit])
        buttons.spacing = 8

        let stack = NSStackView(views: [grid, hint, statusLabel, showIcon, iconHint, leftClick, launch, approval, saveToFolder, folder, autoUpdate, versionRow, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            hint.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            statusLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            iconHint.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            approvalText.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            folder.widthAnchor.constraint(lessThanOrEqualToConstant: Self.contentWidth - 30),
        ])
        refreshStatus()
        refreshLaunchAtLogin()
        refreshFolderRow()
    }

    @objc private func leftClickToggled(_ sender: NSButton) {
        Preferences.leftClickCapture = sender.state == .on
    }

    @objc private func saveToFolderToggled(_ sender: NSButton) {
        ScreenshotSaver.isEnabled = sender.state == .on
        refreshFolderRow()
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = Text.chooseFolderMessage.s
        panel.prompt = Text.chooseFolder.s.replacingOccurrences(of: "…", with: "")
        panel.directoryURL = ScreenshotSaver.folder
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            ScreenshotSaver.folder = url
            self?.refreshFolderRow()
        }
    }

    @objc private func revealFolder() { ScreenshotSaver.openFolderInFinder() }

    private func refreshFolderRow() {
        folderPathLabel?.stringValue = ScreenshotSaver.folderDisplayPath
        folderPathLabel?.toolTip = ScreenshotSaver.folder.path
        // Рядок з папкою активний тільки разом з галочкою.
        folderRow?.views.forEach { ($0 as? NSControl)?.isEnabled = ScreenshotSaver.isEnabled }
    }

    @objc private func launchAtLoginToggled(_ sender: NSButton) {
        if let error = LaunchAtLogin.set(sender.state == .on) {
            showStatus(Text.launchFailed.format(error), isError: true)
        }
        refreshLaunchAtLogin()
    }

    @objc private func autoUpdateToggled(_ sender: NSButton) {
        Preferences.autoCheckUpdates = sender.state == .on
    }

    @objc private func checkUpdatesNow() { updater.checkOrOffer() }

    @objc private func openLoginItems() { LaunchAtLogin.openSystemSettings() }

    private func refreshLaunchAtLogin() {
        // «Потребує підтвердження» теж показуємо як увімкнене — користувач його вже обрав.
        let status = LaunchAtLogin.status   // запит до системи — один раз
        launchCheckbox?.state = (status == .enabled || status == .requiresApproval) ? .on : .off
        approvalRow?.isHidden = status != .requiresApproval
    }

    @objc private func languageSelected(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let lang = Language(rawValue: raw), lang != Language.current else { return }
        Language.current = lang   // розсилає .languageChanged
    }

    @objc private func showIconToggled(_ sender: NSButton) {
        Preferences.showStatusIcon = sender.state == .on
        iconHint?.isHidden = Preferences.showStatusIcon
    }

    @objc private func languageChanged() {
        buildUI()
    }

    /// Зберегти нову комбінацію. false — якщо її вже використовує інша дія.
    private func apply(_ shortcut: Shortcut?, to action: Action) -> Bool {
        if let shortcut,
           let other = Action.allCases.first(where: { $0 != action && ShortcutStore.shortcut(for: $0) == shortcut }) {
            NSSound.beep()
            pendingError = Text.duplicate.format(shortcut.displayString, other.title)
            return false
        }
        hotKeys.reload(replacing: action, with: shortcut)
        guard !hotKeys.failed.contains(action) else {
            pendingError = Text.registerFailed.format("«\(action.title)»")
            return false // stopRecording відновить попередні комбінації
        }
        registrationUpdated = true
        ShortcutStore.set(shortcut, for: action)
        onShortcutsChanged()
        return true
    }

    @objc private func resetDefaults() {
        // Інакше поле лишилося б у режимі запису з уже ввімкненими гарячими клавішами.
        fields.values.forEach { $0.stopRecording() }
        ShortcutStore.resetAll()
        for (action, field) in fields { field.shortcut = ShortcutStore.shortcut(for: action) }
        hotKeys.reload()
        onShortcutsChanged()
        refreshStatus()
    }

    private func refreshStatus() {
        if let error = pendingError {
            pendingError = nil
            showStatus(error, isError: true)
        } else if hotKeys.failed.isEmpty {
            showStatus("", isError: false)
        } else {
            let names = hotKeys.failed.map { "«\($0.title)»" }.sorted().joined(separator: ", ")
            showStatus(Text.registerFailed.format(names), isError: true)
        }
    }

    private func showStatus(_ text: String, isError: Bool) {
        statusLabel.stringValue = text
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        statusLabel.isHidden = text.isEmpty
    }

    /// Повернулися, напр., із Системних параметрів — автозапуск там могли щойно дозволити.
    func windowDidBecomeKey(_ notification: Notification) { refreshLaunchAtLogin() }

    /// Пішли з вікна посеред запису — скасовуємо його, інакше гарячі клавіші лишаться вимкненими.
    func windowDidResignKey(_ notification: Notification) {
        fields.values.forEach { $0.stopRecording() }
    }

    func windowWillClose(_ notification: Notification) {
        fields.values.forEach { $0.stopRecording() }
        if let frame = window?.frame { Self.lastTopLeft = NSPoint(x: frame.minX, y: frame.maxY) }
        // Звільняємо вікно вже після того, як AppKit його закриє.
        DispatchQueue.main.async { [onClose] in onClose() }
    }
}
