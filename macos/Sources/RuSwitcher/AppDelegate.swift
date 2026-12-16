import AppKit
import ApplicationServices

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let keyboardMonitor = KeyboardMonitor()
    private let textConverter = TextConverter()
    private let settingsController = SettingsWindowController()
    private let perAppLayoutManager = PerAppLayoutManager()
    private var permissionCheckTimer: Timer?
    private var permissionsReminder: DispatchWorkItem?
    private var permissionsAlertShown = false
    private var iconRefreshTimer: Timer?
    private var updateCheckTimer: Timer?   // периодическая авто-проверка обновлений, пока приложение работает
    private var monitoringActive = false
    private var caretIndicator: CaretIndicator?   // issue #10: флаг у каретки (бета, по умолчанию OFF)
    private var startedAsLoginItem = false
    private let secureNotice = SecureInputNotice()  // issue #27: подсказка о защ. вводе без кражи фокуса
    private var manualLock = ManualLayoutLock()   // раскладку выбрал человек — автоконверсия её не трогает
    private var undoOffer = 0                     // поколение отложенного предложения «в исключения»
    private var lastFlagShown: String?            // идентичность раскладки для детекта смены (не title!)
    private var badgeCache: [String: NSImage] = [:]  // монохромные плашки, чтобы не перерисовывать 2с-опросом

    func applicationDidFinishLaunching(_ notification: Notification) {
        startedAsLoginItem = Self.launchedAsLoginItem()   // Apple-событие запуска доступно только сейчас
        setupStatusItem()
        setupSettingsCallbacks()
        syncLoginItem()
        // «Запускались раньше?» снимаем ДО визарда: он через startMonitoring →
        // offerLaunchAtLoginIfNeeded выставляет launchAtLoginAsked уже на этом же
        // первом запуске, иначе «Что нового» ложно показалось бы на свежей установке.
        let ranBefore = SettingsManager.shared.launchAtLoginAsked
        runPermissionWizard()
        showWhatsNewIfNeeded(hasRunBefore: ranBefore)
        showBetaWhatsNewIfNeeded()   // отдельная витрина для бет (текст из бета-фида)
        UpdateChecker.checkOnLaunch()
        // Периодическая авто-проверка обновлений, пока приложение работает (не только на старте).
        // Тикает каждые 6ч; сам запрос к GitHub не чаще раза в сутки (троттл в UpdateChecker) и
        // уважает настройку «Автоматически проверять обновления» (её можно снять, чтобы отключить).
        updateCheckTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
            Task { @MainActor in
                UpdateChecker.checkPeriodic()
                await FrequencyPacks.refreshIfDue()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            Task { @MainActor in await FrequencyPacks.refreshIfDue() }
        }
        // Прогрев NSSpellChecker: первый чек поднимает XPC AppleSpell (сотни мс на main) —
        // прогреваем в тихую паузу после старта, а не на первом пробеле пользователя.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            Task { @MainActor in Dict.warmUp() }
        }

        // Скрытая иконка: reopen-событие приходит только УЖЕ работающему приложению.
        // Свежий РУЧНОЙ запуск со скрытой иконкой без этого блока «тих» (ни иконки, ни
        // окна — выглядит как «не запустилось»). Показываем настройки; автологин-старт
        // (флаг login-item в oapp Apple event) остаётся тихим, как и положено.
        if SettingsManager.shared.hideMenuBarIcon && !Self.launchedAsLoginItem() {
            settingsController.showWindow()
        }
    }

    /// Запущены ли мы как login item (автостарт): loginwindow помечает oapp-событие
    /// флагом keyAELaunchedAsLogInItem в propData.
    private static func launchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == OSType(keyAELaunchedAsLogInItem)
    }

    private func setupSettingsCallbacks() {
        settingsController.onAutoSwitchChanged = { [weak self] _ in
            // Не адресуем пункт по индексу: с 2.5.0 item(at: 0) — строка версии, а со списком
            // раскладок индексы вообще динамические. Пересборка — как у соседних колбэков.
            self?.rebuildMenu()
        }
        settingsController.onPerAppLayoutChanged = { [weak self] enabled in
            guard let self else { return }
            if enabled {
                self.startPerAppLayout()
            } else {
                self.perAppLayoutManager.stop()
            }
        }
        settingsController.onLanguageChanged = { [weak self] in
            self?.rebuildMenu()
        }
        settingsController.onTriggerChanged = { [weak self] in
            self?.reconfigureTap()
        }
        settingsController.onFlagSizeChanged = { [weak self] in self?.updateStatusIcon() }
        settingsController.onAutoConvertChanged = { [weak self] enabled in
            self?.rebuildMenu()  // синхронизировать галочку в меню
            if enabled { self?.offerFrequencyPacksIfNeeded() }
        }
        settingsController.onRemoteDesktopChanged = { [weak self] _ in
            self?.reconfigureTap()  // уровень tap зависит от режима
            self?.rebuildMenu()
        }
        settingsController.onCaretFlagChanged = { [weak self] _ in
            self?.rebuildMenu()          // синхронизировать галочку в меню
            self?.syncCaretIndicator()   // создать/снести индикатор + обновить гейт onUserInput
        }
        settingsController.onHideIconChanged = { [weak self] hide in
            self?.statusItem.isVisible = !hide
        }
    }

    /// Повторный запуск приложения (двойной клик в «Программах», Spotlight, Launchpad) —
    /// стандартный для menu-bar-утилит путь добраться до настроек при СКРЫТОЙ иконке.
    /// Открываем настройки и при видимой иконке: reopen без реакции выглядит как «не работает».
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settingsController.showWindow()
        return false
    }

    // MARK: - Learn-from-undo (предложить добавить слово в never-convert)

    /// Последняя авто-конвертация: слово (как было набрано) + время. Если пользователь
    /// сразу откатывает ручным триггером — предлагаем занести слово в исключения.
    private var lastAutoConverted: (word: String, at: Date)?
    /// Анти-наг: за сессию про одно слово спрашиваем один раз.
    private var offeredExceptionWords: Set<String> = []

    /// Анти-наг для уведомления о защищённом вводе (не чаще раза в N секунд).
    private var lastSecureNoticeAt: Date?

    /// Ручной триггер нажат, но активен защищённый ввод (фокус в поле пароля — часто во
    /// вкладке браузера в фоне) → конверсия by design не трогает клавиши. Без подсказки это
    /// выглядит как «приложение сломалось» (реальный кейс: пользователь мял триггер и лез в
    /// ioreg). Показываем разовое (троттлённое) объяснение с лечением.
    private func notifySecureInputPaused() {
        guard SettingsManager.shared.secureInputNoticeEnabled else { return }
        if let last = lastSecureNoticeAt, Date().timeIntervalSince(last) < 180 { return }
        lastSecureNoticeAt = Date()
        let holder = AutoSwitchPolicy.secureInputHolderName() ?? L10n.securePausedUnknownApp
        // issue #27: неактивирующая плашка вместо NSAlert.runModal() — модалка активировала
        // приложение и уводила фокус из поля пароля (пользователь терял место в терминале).
        secureNotice.show(title: L10n.securePausedTitle,
                          body: String(format: L10n.securePausedBody, holder))
    }

    // MARK: - Смена раскладки

    private func switchByProgram(to id: String) {
        LayoutSwitcher.switchTo(layoutID: id)
        LayoutSwitcher.noteUsed(id)
        manualLock.programSwitched(to: id)
        updateStatusIcon()
    }

    private func switchByUser(to id: String) {
        LayoutSwitcher.switchTo(layoutID: id)
        LayoutSwitcher.noteUsed(id)
        manualLock.userSwitched(to: id)
        updateStatusIcon()
    }

    /// Триггер заменил текст: ставим раскладку варианта, который теперь в поле. Это исправление
    /// слова, а не ручной выбор раскладки: иначе первое же нажатие триггера глушило бы
    /// автоконверсию до смены приложения. Само слово повторно не тронем: буфер уже сброшен.
    private func followTrigger() {
        keyboardMonitor.markConverted()
        if let id = textConverter.layoutOnScreen { switchByProgram(to: id) }
    }

    /// Текущая раскладка могла смениться мимо нас (системное сочетание, меню ввода).
    private func observeLayout() {
        let id = LayoutSwitcher.currentLayoutID()
        LayoutSwitcher.noteUsed(id)
        manualLock.observe(id, secureInput: AutoSwitchPolicy.secureInputActive)
    }

    /// Триггер вернул набранное. Круг из трёх вариантов может идти дальше, и окно вопроса
    /// перебило бы его: ждём паузу без нажатий.
    private func offerExceptionWhenSettled() {
        undoOffer += 1
        guard textConverter.isBackToTyped else { return }
        guard textConverter.hasLongCycle else { offerExceptionAfterUndo(); return }
        let offer = undoOffer
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.undoOffer == offer, self.textConverter.isBackToTyped,
                  !self.keyboardMonitor.keysTypedSinceConversion else { return }
            self.offerExceptionAfterUndo()
        }
    }

    private func offerExceptionAfterUndo() {
        guard let last = lastAutoConverted, Date().timeIntervalSince(last.at) < 8 else { return }
        lastAutoConverted = nil
        let word = last.word
        let key = word.lowercased()
        guard !offeredExceptionWords.contains(key) else { return }
        offeredExceptionWords.insert(key)
        guard !SettingsManager.shared.deniedWordsSet.contains(key) else { return }

        let alert = NSAlert()
        alert.messageText = L10n.learnQuestion(word)
        alert.addButton(withTitle: L10n.learnAdd)
        alert.addButton(withTitle: L10n.learnNotNow)
        if alert.runModal() == .alertFirstButtonReturn {
            var list = SettingsManager.shared.deniedWords
            list.append(word)
            SettingsManager.shared.deniedWords = list
            settingsController.reloadExceptionLists()
            rslog("learn: added word (len=\(word.count)) to never-convert")
        }
    }

    private func startPerAppLayout() {
        perAppLayoutManager.onLayoutRestored = { [weak self] in
            self?.keyboardMonitor.markConverted()
            self?.textConverter.clearState()
            self?.manualLock.programSwitched(to: LayoutSwitcher.currentLayoutID())
            self?.updateStatusIcon()
        }
        perAppLayoutManager.start()
    }

    // MARK: - Login Item Sync

    /// Синхронизирует состояние автозагрузки с системой при старте.
    /// Если галочка включена, но Login Item потерян (переустановка/обновление) — перерегистрирует.
    /// Если галочка выключена, но Login Item есть — снимает.
    private func syncLoginItem() {
        let settings = SettingsManager.shared
        let wanted = settings.launchAtLogin
        let status = settings.loginItemStatus

        rslog("Login item sync: wanted=\(wanted) status=\(status.rawValue)")

        if wanted && status != .enabled {
            // Галочка стоит, но Login Item не активен — перерегистрируем
            rslog("Re-registering login item...")
            settings.launchAtLogin = true  // setter вызовет doUpdateLoginItem
        } else if !wanted && status == .enabled {
            // Галочка снята, но Login Item активен — убираем
            rslog("Unregistering stale login item...")
            settings.launchAtLogin = false
        }
    }

    // MARK: - Permission Wizard

    private func runPermissionWizard(interactive: Bool = false) {
        let acc = AXIsProcessTrusted()
        let inp = CGPreflightListenEventAccess()
        rslog("Permissions: accessibility=\(acc) inputMonitoring=\(inp)")

        if acc && inp {
            // Запоминаем что разрешения были даны
            SettingsManager.shared.permissionsWereGranted = true
            if !monitoringActive { startMonitoring() }
            // Ручная проверка из меню должна давать видимый отклик.
            if interactive { showPermissionsOKAlert() }
            return
        }

        // Проверяем: разрешения были раньше, а теперь сброшены (обновление)
        if SettingsManager.shared.permissionsWereGranted {
            rslog("Permissions were previously granted — reset detected after update")
            SettingsManager.shared.permissionsWereGranted = false
            armPermissionsReminder()
            showPermissionsResetAlert()
            return
        }

        // Системное окно запроса macOS показывает один раз: закрыл или не заметил — и приложение
        // молча не работает. Поэтому со второго раза объясняем сами.
        let settings = SettingsManager.shared
        let explain = interactive || settings.permissionsPrompted
        settings.permissionsPrompted = true

        // Первый запуск — обычный визард
        if acc {
            showStep_InputMonitoring()
        } else {
            showStep_Accessibility()
        }

        if explain {
            // Не из applicationDidFinishLaunching: модальное окно задержало бы остальной запуск.
            permissionsReminder?.cancel()
            DispatchQueue.main.async { [weak self] in self?.showPermissionsMissingAlert() }
        } else {
            armPermissionsReminder()
        }
    }

    private static var permissionsGranted: Bool { AXIsProcessTrusted() && CGPreflightListenEventAccess() }

    private func armPermissionsReminder() {
        permissionsReminder?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.showPermissionsMissingAlert() }
        permissionsReminder = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: work)
    }

    /// Нет разрешений и системного окна запроса больше не будет: ведём в нужный раздел настроек.
    private func showPermissionsMissingAlert() {
        guard !Self.permissionsGranted, !permissionsAlertShown else { return }
        permissionsAlertShown = true
        defer { permissionsAlertShown = false }
        let accessibility = AXIsProcessTrusted()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.permissionsMissingTitle
        alert.informativeText = L10n.permissionsMissingText
        alert.addButton(withTitle: L10n.permissionsMissingOpen)
        alert.addButton(withTitle: L10n.permissionsMissingLater)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let pane = accessibility ? "Privacy_ListenEvent" : "Privacy_Accessibility"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Подтверждение при ручной проверке, когда все разрешения уже выданы
    private func showPermissionsOKAlert() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.permissionsOkTitle
        alert.informativeText = L10n.permissionsOkText
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Уведомление о сбросе разрешений после обновления
    private func showPermissionsResetAlert() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.wizardPermissionsResetTitle
        alert.informativeText = L10n.wizardPermissionsResetText
        alert.addButton(withTitle: "OK")
        alert.runModal()

        // Сбрасываем старые записи через tccutil
        resetPermissions()

        // Запрашиваем заново
        showStep_Accessibility()
    }

    /// Сбрасывает старые записи разрешений для нашего bundle ID
    private func resetPermissions() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.ruswitcher.app"
        rslog("Resetting TCC entries for \(bundleID)")

        for service in ["Accessibility", "ListenEvent"] {
            let reset = Process()
            reset.launchPath = "/usr/bin/tccutil"
            reset.arguments = ["reset", service, bundleID]
            try? reset.run()
            reset.waitUntilExit()
        }

        rslog("TCC entries reset done")
    }

    private func showStep_Accessibility() {
        // AXIsProcessTrustedWithOptions с prompt=true показывает системный диалог
        // и добавляет программу в список Accessibility автоматически
        let options = ["AXTrustedCheckOptionPrompt" as CFString: true as CFBoolean] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        startPermissionPolling { [weak self] in
            guard let self, AXIsProcessTrusted() else { return }
            rslog("Accessibility granted!")
            self.permissionCheckTimer?.invalidate()
            self.permissionCheckTimer = nil
            self.showStep_InputMonitoring()
        }
    }

    /// Опрос идёт и пока открыто наше окно с разрешениями: в common-режимах таймер не стоит
    /// на модальном цикле.
    private func startPermissionPolling(_ check: @escaping @MainActor () -> Void) {
        permissionCheckTimer?.invalidate()
        let timer = Timer(timeInterval: 1.5, repeats: true) { _ in
            Task { @MainActor in check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionCheckTimer = timer
    }

    private func showStep_InputMonitoring() {
        // CGRequestListenEventAccess() показывает системный диалог и добавляет
        // программу в список Input Monitoring автоматически
        let preflightOK = CGPreflightListenEventAccess()
        rslog("Preflight check = \(preflightOK)")

        if preflightOK {
            // Уже есть — сразу запускаем
            SettingsManager.shared.permissionsWereGranted = true
            startMonitoring()
            return
        }

        rslog("Requesting access...")
        CGRequestListenEventAccess()

        startPermissionPolling { [weak self] in
            guard let self, CGPreflightListenEventAccess() else { return }
            rslog("Input Monitoring granted! Restarting...")
            SettingsManager.shared.permissionsWereGranted = true
            self.permissionCheckTimer?.invalidate()
            self.permissionCheckTimer = nil
            self.restartApp()
        }
    }

    private func restartApp() {
        rslog("Restarting from: \(Bundle.main.bundlePath)")
        AppRelauncher.relaunch()
    }

    // MARK: - Start Monitoring

    private func startMonitoring() {
        permissionCheckTimer?.invalidate()
        permissionCheckTimer = nil

        if !keyboardMonitor.start(
            onAltTap: { [weak self] in
                guard let self else { return }
                guard SettingsManager.shared.autoSwitchEnabled else { return }
                // Приватность: в защищённом поле (пароль) ничего не делаем — ставим ДО
                // remote-defer, чтобы поведение точно совпадало с handleAutoConvert.
                guard !AutoSwitchPolicy.secureInputActive else { rslog("trigger: bail secure-input"); self.notifySecureInputPaused(); return }
                if AutoSwitchPolicy.shouldDeferToRemoteClient {
                    // Удалёнка: текст конвертит офисный инстанс по реальным проброшенным символам
                    // (Fix №6). А здесь меняем СВОЮ раскладку — чтобы дальнейший ввод пошёл уже
                    // в правильной раскладке и не пришлось конвертить каждое слово.
                    if let t = LayoutSwitcher.targets(from: LayoutSwitcher.currentLayoutID()).first { self.switchByUser(to: t) }
                    rslog("trigger: local layout switched, conversion handled by controlled instance")
                    return
                }
                // issue #16: в Spotlight обычный путь оставляет лишнюю букву (серое
                // автодополнение съедает Backspace). Особый путь: Cmd+A + буфер, без
                // Backspace. Гейт isActive() строгий (окно видимо + Spotlight держит поле),
                // поэтому здесь мы ТОЧНО в Spotlight — конвертим только своим путём и НЕ
                // проваливаемся в буфер/count-пути (они тут дают лишнюю букву), что бы
                // convertSpotlight ни вернул.
                self.logSurface("trigger")
                if SpotlightAX.isActive() {
                    if self.textConverter.convertSpotlight() {
                        self.followTrigger()
                        self.lastAutoConverted = nil
                    }
                    return
                }
                // issue #24: режим «вся строка».
                if SettingsManager.shared.convertWholeLine {
                    let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                    if AutoSwitchPolicy.isTerminalApp(frontID) {
                        // Терминал: нет OS-выделения → перепечатываем строку по буферу нажатий.
                        // НЕПУСТОЙ буфер (в т.ч. no-op на уже верной строке) завершаем ЗДЕСЬ и НЕ
                        // проваливаемся на последнее слово — иначе безусловный флип испортил бы
                        // верное слово, напр. «git log»→«git дщп» (скептик 3.2.0). На слово падаем
                        // только при ПУСТОМ/сброшенном буфере (пунктуация/Enter/сдвиг курсора).
                        if !self.keyboardMonitor.lineKeys.isEmpty {
                            if self.textConverter.convertLineBuffer(self.keyboardMonitor.lineKeys) {
                                self.followTrigger()
                                self.lastAutoConverted = nil
                            }
                            return
                        }
                    } else {
                        // Обычные приложения: сами выделяем строку (Shift+Cmd+←) и конвертируем.
                        if self.textConverter.convertLine() {
                            self.followTrigger()
                            self.lastAutoConverted = nil
                        }
                        return   // whole-line в обычной проге — всегда завершаем (не last-word)
                    }
                }
                let keys = self.keyboardMonitor.currentWordKeys
                let prevKeys = self.keyboardMonitor.prevWordKeys
                let bc = self.keyboardMonitor.boundaryCount
                let word = keys.isEmpty ? prevKeys : keys
                let targets = LayoutCycle.wordTargets(word, from: LayoutSwitcher.currentLayoutID())
                let fix = self.twoCapsFix(word)
                if self.textConverter.convert(wordKeys: keys, prevWordKeys: prevKeys, boundaryCount: bc,
                                              targets: targets, fix: fix) {
                    self.followTrigger()
                    self.lastAutoConverted = nil
                }
            },
            onAltReconvert: { [weak self] in
                guard let self else { return }
                guard SettingsManager.shared.autoSwitchEnabled else { return }
                guard !AutoSwitchPolicy.secureInputActive else { rslog("reconvert: bail secure-input"); self.notifySecureInputPaused(); return }
                if AutoSwitchPolicy.shouldDeferToRemoteClient {
                    // Удалёнка: текст конвертит офисный инстанс по реальным проброшенным символам
                    // (Fix №6). А здесь меняем СВОЮ раскладку — чтобы дальнейший ввод пошёл уже
                    // в правильной раскладке и не пришлось конвертить каждое слово.
                    if let t = LayoutSwitcher.targets(from: LayoutSwitcher.currentLayoutID()).first { self.switchByUser(to: t) }
                    rslog("trigger: local layout switched, conversion handled by controlled instance")
                    return
                }
                // issue #16: в Spotlight реконверт — тот же путь (Cmd+A + буфер), он
                // реверсивен (конвертит текущее содержимое обратно). НЕ проваливаемся в
                // count-based reconvert() в Spotlight (skeptic: он вайпит буфер и селектит
                // по счётчику — ровно то, чего избегаем).
                if SpotlightAX.isActive() {
                    if self.textConverter.convertSpotlight() {
                        self.followTrigger()
                    }
                    return
                }
                // 3.5.0b: откат автозамены/правки раскладку не трогает (layoutOnScreen == nil).
                if self.textConverter.reconvert() {
                    self.followTrigger()
                    self.offerExceptionWhenSettled()
                }
            }
        ) {
            rslog("Event tap failed - will retry in 5s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.startMonitoring()
            }
            return
        }

        monitoringActive = true
        keyboardMonitor.onWordBoundary = { [weak self] in
            self?.handleAutoConvert()
        }
        keyboardMonitor.onWordEndSync = { [weak self] key, keys, code, flags in
            self?.handleWordEndSync(key: key, keys: keys, keyCode: code, flags: flags) ?? false
        }
        // Ревью C1: пути с Cmd+C / Shift+Cmd+← на главном потоке — при выключенном tap'е.
        textConverter.suspendTap = { [weak self] body in
            guard let self else { body(); return }
            self.keyboardMonitor.withTapSuspended(body)
        }
        keyboardMonitor.onUserInput = { [weak self] in self?.caretIndicator?.userTyped() }  // issue #10
        // issue #14: хоткей чистого переключения раскладки (без конверсии). Буфер после
        // явной смены раскладки неактуален — тот же паттерн, что per-app restore и меню.
        keyboardMonitor.onSwitchHotkey = { [weak self] in
            guard let self, SettingsManager.shared.autoSwitchEnabled,
                  let next = LayoutSwitcher.nextInRing(after: LayoutSwitcher.currentLayoutID()) else { return }
            if AutoSwitchPolicy.shouldDeferToRemoteClient {
                // Удалёнка (фокус в клиенте Screen Sharing): переключаем только СВОЮ
                // раскладку, как defer-ветка триггера. markConverted/clearState тут лишние —
                // буфер наполняется через handleForwardedChar, а проброшенные модификаторы
                // сами переключат раскладку на контролируемой машине.
                self.switchByUser(to: next)
                rslog("switch hotkey: local layout switched (remote client focused)")
                return
            }
            self.switchByUser(to: next)
            self.keyboardMonitor.markConverted()
            self.textConverter.clearState()
        }
        // «Всегда раскладка 1/2» (запрос kobygold, discussion #32): детерминированно, без
        // переключателя — не надо смотреть на индикатор. Уже стоит нужная — ничего не делаем.
        keyboardMonitor.onLayoutHotkey = { [weak self] n in
            guard let self, SettingsManager.shared.autoSwitchEnabled else { return }
            let settings = SettingsManager.shared
            let sources = LayoutSwitcher.installedLayouts()
            let id = n == 1
                ? (settings.layout1ID.isEmpty ? LayoutSwitcher.autoDetectID1(from: sources) : settings.layout1ID)
                : (settings.layout2ID.isEmpty ? LayoutSwitcher.autoDetectID2(from: sources) : settings.layout2ID)
            guard !id.isEmpty, id != LayoutSwitcher.currentLayoutID() else { return }
            guard sources.contains(where: { LayoutSwitcher.sourceID($0) == id }) else {
                rslog("layout hotkey: layout \(n) is not installed")   // удалили из системы — буфер не трогаем
                NSSound.beep()
                return
            }
            self.switchByUser(to: id)
            if !AutoSwitchPolicy.shouldDeferToRemoteClient {   // удалёнка: буфер живёт на той стороне
                self.keyboardMonitor.markConverted()
                self.textConverter.clearState()
            }
        }
        // Хоткей «в исключения» (запрос из Telegram): выделил слово или только что его набрал →
        // хоткей → слово в «Никогда не конвертировать», без похода в настройки.
        keyboardMonitor.onExceptionHotkey = { [weak self] in
            self?.addWordToExceptions()
        }
        // issue #29: хоткей смены регистра последнего слова / выделения. Раскладку не трогает,
        // в защищённом поле — пас (приватность), как у триггера.
        keyboardMonitor.onCaseHotkey = { [weak self] in
            guard let self else { return }
            guard !AutoSwitchPolicy.secureInputActive else { rslog("case: bail secure-input"); self.notifySecureInputPaused(); return }
            // Скептик #29: те же гейты, что у onAltTap/onSwitchHotkey. Удалёнка — текст правит
            // контролируемый инстанс (у нас нет своей раскладки для флипа, регистр просто пропускаем).
            if AutoSwitchPolicy.shouldDeferToRemoteClient { rslog("case: bail remote-defer"); return }
            // Spotlight: count-путь оставил бы лишнюю букву (issue #16), а AX там флейкует — не трогаем.
            if SpotlightAX.isActive() { rslog("case: bail spotlight"); return }
            // issue #29: смена регистра зеркалит триггер конверсии — уважает «Convert whole line»
            // (запрос kobygold). Терминал → по буферу строки; обычное приложение → AX-выделение строки.
            if SettingsManager.shared.convertWholeLine {
                let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                if AutoSwitchPolicy.isTerminalApp(frontID) {
                    if !self.keyboardMonitor.lineKeys.isEmpty {
                        if self.textConverter.changeCaseLineBuffer(self.keyboardMonitor.lineKeys) { self.textConverter.clearState() }
                        return   // непустой буфер строки — завершаем здесь (как onAltTap)
                    }
                    // пустой буфер → падаем на последнее слово ниже
                } else {
                    if self.textConverter.changeCaseLine() { self.textConverter.clearState() }
                    return   // обычное приложение, whole-line — всегда завершаем здесь
                }
            }
            // Скептик #29: НЕ markConverted() — буфер слова нужен, чтобы повторный тап циклил
            // регистр. Чистим reconvert-состояние, иначе следующий реконверт сработал бы по
            // устаревшим lastOriginal/lastConverted и испортил текст.
            let keys = self.keyboardMonitor.currentWordKeys
            if self.textConverter.changeCase(wordKeys: keys) {
                self.textConverter.clearState()
            }
        }
        updateStatusIcon()        // сначала выставляем флаг меню-бара, пока индикатора ещё нет
        syncCaretIndicator()      // затем создаём индикатор — без стартового ложного «попа»
        // Страховка к issue #9: системное уведомление о смене раскладки ненадёжно
        // (особенно через удалённый стол — на той машине оно часто не доходит), поэтому
        // флаг «застревает». Постоянный лёгкий опрос держит иконку в синхроне с системой.
        iconRefreshTimer?.invalidate()
        iconRefreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateStatusIcon() }
        }
        rslog("Monitoring started successfully")

        if SettingsManager.shared.perAppLayout {
            startPerAppLayout()
        }

        // Предлагаем автозагрузку и автозамену при первом запуске (по разу)
        offerLaunchAtLoginIfNeeded()
        // Словарь предлагаем не в тот же запуск, что онбординг (иначе три окна подряд), и только
        // при ручном запуске (в т.ч. перезапуск после обновления): при старте вместе с системой
        // модальное окно выскочило бы поверх входа, а отложенное — посреди набора текста.
        if !offerAutoConvertIfNeeded(), !startedAsLoginItem {
            offerFrequencyPacksIfNeeded()
        }
    }

    /// Слово на конце для конвейера (3.5.0b).
    private struct WordCtx {
        let keys: [TypedKey]
        let pair: (original: String, converted: String)
        let langs: (current: String, opposite: String)
        /// Раскладка, в которой слово набрано, и раскладка, в которую его переводим.
        let currentID: String
        let targetID: String
    }

    /// Общие гейты и решение конвейера конца слова (3.5.0b): автозамена → конверсия раскладки
    /// → правка текста. nil — конвейер тут не работает (гейт или нечего решать).
    /// Точность-first: при любой неуверенности ничего не делаем. Ручной триггер не трогаем.
    private func evaluateWordEnd(keys allKeys: [TypedKey]) -> (WordEndAction, WordCtx)? {
        let settings = SettingsManager.shared
        guard settings.autoSwitchEnabled else { rslog("auto: bail master-off"); return nil }
        guard settings.wordEndPipelineActive else { rslog("auto: bail flag-off"); return nil }
        guard !AutoSwitchPolicy.secureInputActive else { rslog("auto: bail secure-input"); return nil }
        let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if AutoSwitchPolicy.isDeniedApp(frontID) { rslog("auto: bail denied-app \(frontID ?? "?")"); return nil }
        if let captured = keyboardMonitor.prevWordBundleID, captured != frontID {
            rslog("auto: bail focus-changed"); return nil  // фокус уехал между границей и сейчас
        }
        guard !allKeys.isEmpty else { rslog("auto: bail empty-keys"); return nil }  // курсор уехал — небезопасно
        observeLayout()   // уведомление о ручной смене раскладки могло ещё не дойти
        let currentID = LayoutSwitcher.currentLayoutID()

        // Язык для детектора. Для проброшенного через удалёнку текста (все символы — char)
        // направление определяем по СКРИПТУ набранного, а не по раскладке офисной машины:
        // на офисе раскладка может не соответствовать тому, что напечатали на контроллере,
        // и тогда decide ошибочно даёт keep (это и есть «авто в удалёнке не работает»).
        let charOnly = allKeys.allSatisfy { $0.char != nil }
        // Хвост сквозь пару переводим только у своего ввода: проброшенный удалёнкой текст идёт
        // литералом, а управляющая сторона (фокус в клиенте удалёнки) должна решать так же, как
        // управляемая, иначе она переключит свою раскладку на слово, которое та не тронет (#41).
        let remoteClient = settings.remoteDesktopMode && AutoSwitchPolicy.isRemoteDesktopClient(frontID)
        let suffixConvertible = !charOnly && !remoteClient
        // Во что слово могло бы превратиться: по кандидату на каждую другую раскладку круга,
        // вероятные первыми.
        var candidates: [WordCtx] = []
        for id in LayoutSwitcher.targets(from: currentID) {
            let direction = LayoutPair(sourceID: currentID, targetID: id)
            guard let pair = DynamicKeyMapping.convertKeys(allKeys, pair: direction),
                  let l = LayoutSwitcher.languages(of: direction) else { continue }
            candidates.append(WordCtx(keys: allKeys, pair: pair, langs: l, currentID: currentID, targetID: id))
        }
        guard let first = candidates.first else { rslog("auto: bail no-candidates"); return nil }
        if charOnly {
            let typedIsCyrillic = first.pair.original.unicodeScalars.contains { $0.value >= 0x0400 && $0.value <= 0x04FF }
            candidates = [WordCtx(keys: allKeys, pair: first.pair, langs: typedIsCyrillic ? ("ru", "en") : ("en", "ru"),
                                  currentID: currentID, targetID: first.targetID)]
        }
        var chosen = candidates[0]
        let typed = first.pair.original
        func two(_ lang: String) -> String { String(lang.prefix(2)) }
        let cur = two(chosen.langs.current)
        let capsLock = allKeys.contains { $0.caps }
        // Таблицы клавиш пары — для автозамены и правок; у проброшенного удалёнкой текста
        // клавиш нет, там работает только конверсия.
        let tables = charOnly ? nil : DynamicKeyMapping.ringKeyTables()
        var cfg = WordEndConfig()
        // Раскладку выбрал человек — слова в ней не конвертируем. Автозамена сокращений и
        // правки опечаток раскладку не меняют и работают как обычно.
        let manual = settings.respectManualLayout && manualLock.blocksAuto(in: currentID)
        if manual, settings.autoConvert { rslog("auto: layout chosen by user — no conversion") }
        cfg.autoConvert = settings.autoConvert && !manual
        cfg.twoCaps = settings.fixTwoCaps && !capsLock
        cfg.typos = settings.fixTypos
        cfg.hebrewPair = candidates.contains { LayoutDetector.isHebrew($0.langs.current) || LayoutDetector.isHebrew($0.langs.opposite) }

        let deps = WordEndDeps(
            abbreviation: {
                guard let t = tables else { return nil }
                let list = settings.abbreviations
                guard !list.isEmpty else { return nil }
                let revs = ([t.current] + t.others).map(Abbreviations.reverseTable)
                return Abbreviations.match(allKeys, list: list, reverses: revs)?.full
            },
            convertPlan: {
                // Хвост слова (#15, #35): «ghbdtn,» → ядро «привет» + запятая литералом;
                // «pyf.» → «знаю» целиком; «levf.» (дума. / думаю) → неоднозначно, не трогаем.
                let plans = candidates.map { c in
                    LayoutDetector.plan(typed: c.pair.original, converted: c.pair.converted,
                                        canSplit: c.pair.original.count == allKeys.count,
                                        currentLang: c.langs.current, otherLang: c.langs.opposite,
                                        capsLock: capsLock, suffixConvertible: suffixConvertible)
                }
                guard let (index, core) = LayoutDetector.pickTarget(plans) else {
                    // слова не логируем (приватность)
                    rslog("auto: len=\(typed.count) \(cur) " + zip(candidates, plans).map { "\($0.langs.opposite)=\($1)" }.joined(separator: " "))
                    return nil
                }
                chosen = candidates[index]
                return core
            },
            convertedCore: { String(chosen.pair.converted.prefix($0)) },
            isTargetWord: { Dict.isValidTarget($0, lang: two(chosen.langs.opposite)) },
            isCurrentWord: { Dict.isValidTarget($0, lang: cur) },
            numberFix: {
                guard let t = tables else { return nil }
                return TextFixes.fixNumber(keys: allKeys, typed: typed,
                                           otherChar: { t.others[0][KeyStroke(code: $0, shift: false)] })
            },
            typoFix: {
                guard let t = tables, Dict.isAvailable(cur), !capsLock else { return nil }
                // Набрано не в той раскладке (автоконверсия выключена) — не «чиним» в чужое слово.
                if candidates.contains(where: { Dict.isValidTarget($0.pair.converted.lowercased(), lang: two($0.langs.opposite)) }) { return nil }
                let pack = FrequencyPacks.pack(for: cur)
                return TextFixes.fixTypo(
                    keys: allKeys, typed: typed,
                    charFor: { t.current[KeyStroke(code: $0, shift: $1)] },
                    isTypedWord: { Dict.isValidTarget($0, lang: cur) },
                    // Пак — первым: двоичный поиск дешевле NSSpellChecker.
                    isCandidateWord: { (pack?.contains($0) ?? true) && Dict.isValidWord($0, lang: cur) })
            },
            isDeniedWord: {
                candidates.contains { c in
                    let core = LayoutDetector.trailingCoreLength(typed: c.pair.original, converted: c.pair.converted,
                                                                 suffixConvertible: suffixConvertible)
                    return AutoSwitchPolicy.isDeniedWord(c.pair.original, c.pair.converted)
                        || AutoSwitchPolicy.isDeniedWord(String(c.pair.original.prefix(core)),
                                                         String(c.pair.converted.prefix(core)))
                }
            })
        let action = WordEndPipeline.decide(typed: typed, config: cfg, deps: deps)
        rslog("auto: len=\(typed.count) action=\(Self.logName(action))")   // слова не логируем
        return (action, chosen)
    }

    private static func logName(_ a: WordEndAction) -> String {
        switch a {
        case .none: return "none"
        case .expand: return "expand"
        case .convert(let n, let f): return "convert(\(n)\(f == nil ? "" : ",caps"))"
        case .fix(_, let k): return "fix(\(k))"
        }
    }

    /// #47: панель «Приложения» на macOS 27 не узнаётся как Spotlight. В режиме отладки пишем,
    /// что впереди при конвертации (SpotlightAX.diagnostics), с выключенным логом не тратимся.
    private func logSurface(_ path: String) {
        guard SettingsManager.shared.debugLogEnabled else { return }
        rslog("surface(\(path)): " + SpotlightAX.diagnostics())
    }

    /// #49: «Исправлять две заглавные» и на ручном триггере — «RJulf» → «Когда», а не «КОгда».
    /// От четырёх букв: на трёх это часто единицы («VDn» → «МВт», а не «Мвт»).
    /// Замыкание для TextConverter.convert: nil — исправлять нечего (или опция выключена, или Caps Lock).
    private func twoCapsFix(_ keys: [TypedKey]) -> (String, String) -> String? {
        guard SettingsManager.shared.fixTwoCaps, keys.count >= 4, !keys.contains(where: { $0.caps }) else { return { _, _ in nil } }
        return { converted, layoutID in
            guard let lang = LayoutSwitcher.language(of: layoutID) else { return nil }
            return TextFixes.fixTwoCaps(converted, isWord: { Dict.isValidTarget($0, lang: lang) })
        }
    }

    /// Конвейер на пробеле: пробел уже в поле, стираем слово с пробелами и печатаем результат.
    private func handleAutoConvert() {
        rslog("auto: fired")
        let bc = keyboardMonitor.boundaryCount
        guard let (action, ctx) = evaluateWordEnd(keys: keyboardMonitor.prevWordKeys) else { return }
        let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // Удалёнка: НЕ выходим сразу — прогоняем детектор по своему (чистому) буферу, и при
        // «не той раскладке» переключаем СВОЮ раскладку (конверсию делает инстанс на той стороне).
        let deferToRemote = SettingsManager.shared.remoteDesktopMode && AutoSwitchPolicy.isRemoteDesktopClient(frontID)
        switch action {
        case .none:
            return
        case .convert(let core, let fixedCore):
            performAutoConvert(ctx, coreLength: core, fixedCore: fixedCore, boundaryCount: bc, deferToRemote: deferToRemote)
        case .expand(let text), .fix(let text, _):
            // Автозамена и правка — только локально и не в Spotlight (там стирание по счётчику
            // оставляет лишнюю букву, #16).
            guard !deferToRemote, !SpotlightAX.isActive() else { return }
            let spaces = String(repeating: " ", count: bc)
            let onScreen = DynamicKeyMapping.screenText(ctx.keys, spaces: bc, layoutID: ctx.currentID)
                ?? ctx.pair.original + spaces
            if textConverter.replaceTail(deleteCount: onScreen.count, insert: text + spaces,
                                         undoOriginal: onScreen) {
                keyboardMonitor.markConverted()
                // Откат опечатки или числа предлагает «в исключения». Автозамены — нет (своё
                // сокращение), двух заглавных — тоже: в список ушло бы «когда» в нижнем регистре
                // и навсегда выключило бы конверсию «rjulf» → «когда» (ревью I2).
                if case .fix(_, let kind) = action, kind != .twoCaps {
                    lastAutoConverted = (ctx.pair.original, Date())
                } else {
                    lastAutoConverted = nil
                }
            }
        }
    }

    /// Конверсия раскладки по решению конвейера (бывшее тело handleAutoConvert после plan).
    private func performAutoConvert(_ ctx: WordCtx, coreLength: Int, fixedCore: String?,
                                    boundaryCount bc: Int, deferToRemote: Bool) {
        let suffix = String(ctx.pair.original.dropFirst(coreLength))
        let keys = suffix.isEmpty ? ctx.keys : Array(ctx.keys.prefix(coreLength))
        let direction = LayoutPair(sourceID: ctx.currentID, targetID: ctx.targetID)
        guard let pair = suffix.isEmpty ? ctx.pair : DynamicKeyMapping.convertKeys(keys, pair: direction) else {
            rslog("auto: bail convertKeys-nil"); return
        }
        if AutoSwitchPolicy.isDeniedWord(pair.original, pair.converted) { rslog("auto: bail denied-word"); return }
        rslog("auto: len=\(pair.original.count) \(ctx.langs.current)/\(ctx.langs.opposite) convert")

        if deferToRemote {
            // Удалёнка: текст конвертит офисный инстанс по реальным проброшенным символам.
            // Здесь меняем СВОЮ раскладку — чтобы дальнейший ввод пошёл уже в правильной.
            switchByProgram(to: ctx.targetID)
            rslog("auto: local layout switched, conversion handled by controlled instance")
            return
        }

        // issue #16 (авто): в Spotlight стирание по счётчику оставляет лишнюю букву (серое
        // автодополнение ест Backspace). Решение по буферу уже принято верно — меняем только
        // способ замены: по-словное выделение (Shift+Option+Left) + печать поверх, без
        // Backspace. Суффикс-случай (#15) в Spotlight редок и фиддловат — его не трогаем.
        logSurface("auto")
        if SpotlightAX.isActive() {
            if suffix.isEmpty,
               textConverter.convertSpotlightWord(converted: fixedCore ?? pair.converted, layoutID: ctx.targetID,
                                                   boundaryCount: bc) {
                keyboardMonitor.markConverted()
                switchByProgram(to: ctx.targetID)
                lastAutoConverted = (pair.original, Date())
            }
            return   // Spotlight: обычный count-путь неприменим
        }

        rslog("auto: convert \(keys.count) keys (+\(suffix.count) punct, +\(bc) sp)")
        // Хвост-знак (#15, #33) и варианты для остальных раскладок круга собирает convert.
        let others = LayoutSwitcher.targets(from: ctx.currentID).filter { $0 != ctx.targetID }
        if textConverter.convert(wordKeys: [], prevWordKeys: keys, boundaryCount: bc,
                                 targets: [ctx.targetID] + others,
                                 typedSuffix: Array(ctx.keys.dropFirst(coreLength)), auto: true,
                                 fix: { _, id in id == ctx.targetID ? fixedCore : nil }) {
            keyboardMonitor.markConverted()
            switchByProgram(to: ctx.targetID)
            lastAutoConverted = (pair.original, Date())
        }
    }

    /// Enter/Tab (3.5.0b): решение синхронно в колбэке tap'а (главный поток). true — клавиша
    /// придержана: перепечатка и повтор клавиши уходят асинхронно через replaceTail, отката
    /// нет (сообщение уже ушло / фокус уехал), предложения «в исключения» тоже.
    private func handleWordEndSync(key: WordEndKey, keys: [TypedKey], keyCode: UInt16, flags: CGEventFlags) -> Bool {
        if AutoSwitchPolicy.shouldDeferToRemoteClient { return false }
        // Решение — в колбэке tap'а, который держит клавишу. Дешёвые гейты идут первыми (внутри
        // evaluateWordEnd), Spotlight (CGWindowList + AX) — только если есть что менять (ревью M3).
        let started = Date()
        guard let (action, ctx) = evaluateWordEnd(keys: keys) else { return false }
        if case .none = action { return false }
        if SpotlightAX.isActive() { return false }
        // Долгое решение (холодный AppleSpell) — не рискуем таймаутом tap'а: клавиша уходит как есть.
        if Date().timeIntervalSince(started) > 0.2 { rslog("wordEnd: decision too slow — pass"); return false }
        let insert: String
        var switchLayout = false
        var isTypo = false
        switch action {
        case .none:
            return false
        case .expand(let text):
            insert = text
        case .fix(let text, let kind):
            insert = text
            isTypo = kind == .typo
        case .convert(let core, let fixedCore):
            let suffix = String(ctx.pair.original.dropFirst(core))
            let coreKeys = suffix.isEmpty ? ctx.keys : Array(ctx.keys.prefix(core))
            let direction = LayoutPair(sourceID: ctx.currentID, targetID: ctx.targetID)
            guard let pair = suffix.isEmpty ? ctx.pair : DynamicKeyMapping.convertKeys(coreKeys, pair: direction),
                  !AutoSwitchPolicy.isDeniedWord(pair.original, pair.converted) else { return false }
            // Проброшенный удалёнкой текст: хвост литералом, как в performAutoConvert (скептик #33).
            let tail = coreKeys.allSatisfy({ $0.char != nil }) ? suffix : DynamicKeyMapping.punct(suffix, pair: direction)
            insert = (fixedCore ?? pair.converted) + tail
            switchLayout = true
        }
        rslog("wordEnd \(key): replace \(ctx.keys.count) → \(insert.count)")
        // Сразу, без main.async (ревью M2): замена встаёт в очередь инжекта раньше, чем
        // успеют прийти клавиши, нажатые после Enter.
        let onScreen = DynamicKeyMapping.screenText(ctx.keys, spaces: 0, layoutID: ctx.currentID) ?? ctx.pair.original
        let replaced = textConverter.replaceTail(deleteCount: onScreen.count, insert: insert,
                                                 repostKey: (keyCode, flags), completionAfter: onScreen,
                                                 skipIfInlineCompletion: isTypo)
        lastAutoConverted = nil
        if replaced, switchLayout {   // ревью M1: замены не было — раскладку не трогаем
            switchByProgram(to: ctx.targetID)
        }
        return true
    }

    /// Предлагает включить автозагрузку при первом запуске (один раз)
    private func offerLaunchAtLoginIfNeeded() {
        let settings = SettingsManager.shared
        guard !settings.launchAtLoginAsked else { return }
        settings.launchAtLoginAsked = true

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.wizardLaunchAtLoginTitle
        alert.informativeText = L10n.wizardLaunchAtLoginText
        alert.addButton(withTitle: L10n.wizardYes)
        alert.addButton(withTitle: L10n.wizardNo)

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            settings.launchAtLogin = true
            rslog("User enabled launch at login")
        } else {
            rslog("User declined launch at login")
        }
    }

    /// Предлагает включить автозамену при первом запуске (один раз). Фича OFF по умолчанию,
    /// поэтому без явного предложения пользователь о ней не узнает.
    @discardableResult
    private func offerAutoConvertIfNeeded() -> Bool {
        let settings = SettingsManager.shared
        guard !settings.autoConvertOffered else { return false }
        settings.autoConvertOffered = true

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.onboardAutoConvertTitle
        alert.informativeText = L10n.onboardAutoConvertText
        alert.addButton(withTitle: L10n.wizardYes)
        alert.addButton(withTitle: L10n.wizardNo)

        if alert.runModal() == .alertFirstButtonReturn {
            settings.autoConvert = true
            rebuildMenu()  // синхронизировать галочку «Автоматическая конверсия» в меню
            rslog("User enabled auto-convert at onboarding")
        } else {
            rslog("User declined auto-convert at onboarding")
        }
        return true
    }

    /// Слово для хоткея «в исключения», по порядку: набираемое прямо сейчас (выделения тогда
    /// нет: клик и стрелки сбрасывают буфер) → выделение (AX, а без AX — Cmd+C в текстовом
    /// поле) → только что набранное → только что автоконвертированное (буфер после конверсии
    /// пуст, а это как раз момент, когда хоткей нужнее всего). Гейты — как у соседних хоткеев.
    private func addWordToExceptions() {
        guard SettingsManager.shared.autoSwitchEnabled else { return }
        guard !AutoSwitchPolicy.secureInputActive else { notifySecureInputPaused(); return }
        guard !AutoSwitchPolicy.shouldDeferToRemoteClient else { return }
        guard !SpotlightAX.isActive() else { NSSound.beep(); return }   // AX-выделение было бы у окна за Spotlight
        var word = ""
        if !keyboardMonitor.currentWordKeys.isEmpty {
            word = DynamicKeyMapping.convertKeys(keyboardMonitor.currentWordKeys, pair: LayoutSwitcher.currentPair())?.original ?? ""
        } else {
            let ax = textConverter.selectedTextAX()
            if let sel = ax, !sel.isEmpty {
                word = sel
            } else if ax == nil, let copied = textConverter.copySelectionInTextField() {
                word = copied
            }
            word = word.trimmingCharacters(in: .whitespacesAndNewlines)
            if word.isEmpty, !keyboardMonitor.prevWordKeys.isEmpty {
                word = DynamicKeyMapping.convertKeys(keyboardMonitor.prevWordKeys, pair: LayoutSwitcher.currentPair())?.original ?? ""
            }
            if word.isEmpty, let last = lastAutoConverted, Date().timeIntervalSince(last.at) < 8 {
                word = last.word
            }
        }
        word = word.trimmingCharacters(in: .punctuationCharacters)
        guard !word.isEmpty, word.count <= 40, !word.contains(where: { $0.isWhitespace }),
              word.contains(where: { $0.isLetter }) else {
            NSSound.beep()
            return
        }
        let settings = SettingsManager.shared
        if !settings.deniedWordsSet.contains(word.lowercased()) {
            settings.deniedWords.append(word)
            settingsController.reloadExceptionLists()
        }
        rslog("exception hotkey: added word (len \(word.count))")
        secureNotice.show(title: String(format: L10n.noticeExceptionAddedTitle, word), body: L10n.noticeExceptionAddedBody)
    }

    /// Разово предлагает скачать расширенный словарь, когда автоконверсия включена, а в паре
    /// раскладок есть русская: словарь нужен только автоконверсии, и именно на русских машинах
    /// жаловались, что простые слова не переключаются. «Позже» запоминается навсегда.
    private func offerFrequencyPacksIfNeeded() {
        let settings = SettingsManager.shared
        guard settings.autoConvert, !settings.frequencyPacks, !settings.frequencyPacksOffered,
              LayoutSwitcher.ringLanguages().contains("ru") else { return }
        settings.frequencyPacksOffered = true

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.offerFreqPacksTitle
        alert.informativeText = L10n.offerFreqPacksText
        alert.addButton(withTitle: L10n.offerFreqPacksDownload)
        alert.addButton(withTitle: L10n.offerFreqPacksLater)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            rslog("packs: offer declined")
            return
        }
        Task { @MainActor in
            let outcome = await FrequencyPacks.enable()
            rslog("packs: offer accepted, \(outcome)")
            settingsController.refreshFrequencyPacksState()
            if case .failed = outcome {
                // Согласие было, а скачать не вышло: сказать один раз. Снова не предлагаем (где
                // GitHub недоступен, окно висело бы на каждом запуске); включить можно в настройках.
                secureNotice.show(title: L10n.settingsFreqPacks, body: L10n.settingsFreqPacksError)
            }
        }
    }

    // MARK: - Status Item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Иконку можно полностью скрыть (Настройки → Расширенные). isVisible вместо
        // removeStatusItem: система помнит позицию, а объект живёт — все пути обновления
        // (updateStatusIcon/rebuildMenu) продолжают работать без nil-проверок.
        statusItem.isVisible = !SettingsManager.shared.hideMenuBarIcon
        rebuildMenu()
        // issue #9: иконка должна отражать раскладку и при СИСТЕМНОЙ смене (стандартный/
        // переопределённый хоткей), а не только при нашей конверсии. Слушаем системное
        // распределённое уведомление о смене источника ввода.
        // suspensionBehavior: .deliverImmediately — иначе для фонового menu-bar-приложения
        // распределённое уведомление коалесцируется/откладывается (App Nap / suspend), и
        // иконка после переключения глобусом 🌐 меняется с задержкой до нескольких секунд
        // (ждёт пробуждения или 2-секундного опроса). deliverImmediately обновляет флаг сразу.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(systemInputSourceChanged),
            name: NSNotification.Name("com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        // Ручной выбор раскладки действует в пределах приложения (ManualLayoutLock).
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc private func appActivated() { manualLock.appActivated() }

    @objc private func systemInputSourceChanged() {
        updateStatusIcon()
        keyboardMonitor.soundArmed = true  // issue #7: следующая буква даст звук раскладки
        keyboardMonitor.resetLineBuffer()  // скептик 3.2.0: не декодировать строку старой раскладкой
    }

    /// Собирает меню статус-бара. Вызывается заново при смене языка интерфейса,
    /// иначе пункты меню остаются на старом языке.
    private func rebuildMenu() {
        let menu = NSMenu()

        // Строка версии (с dev-меткой для непубликуемых сборок) — чтобы было видно, какой билд.
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let devTag = Bundle.main.infoDictionary?["RSDevTag"] as? String ?? ""
        let verItem = NSMenuItem(title: "RuSwitcher \(ver)\(devTag)", action: nil, keyEquivalent: "")
        verItem.isEnabled = false
        menu.addItem(verItem)
        let missingItem = NSMenuItem(title: L10n.menuPermissionsMissing, action: #selector(recheckPermissions), keyEquivalent: "")
        missingItem.target = self
        missingItem.tag = Self.permissionsItemTag
        missingItem.isHidden = Self.permissionsGranted
        menu.addItem(missingItem)
        menu.addItem(NSMenuItem.separator())

        // Список раскладок как в системном меню ввода: флаг + имя, галочка на текущей,
        // клик — переключение. Актуализируется в menuWillOpen при каждом открытии.
        for item in layoutMenuItems() { menu.addItem(item) }
        menu.addItem(NSMenuItem.separator())

        let autoItem = NSMenuItem(title: L10n.menuAutoSwitch, action: #selector(toggleAutoSwitch), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = SettingsManager.shared.autoSwitchEnabled ? .on : .off
        menu.addItem(autoItem)

        let autoConvertItem = NSMenuItem(title: L10n.menuAutoConvert, action: #selector(toggleAutoConvert), keyEquivalent: "")
        autoConvertItem.target = self
        autoConvertItem.state = SettingsManager.shared.autoConvert ? .on : .off
        menu.addItem(autoConvertItem)

        let keySoundItem = NSMenuItem(title: L10n.menuKeySound, action: #selector(toggleKeySound), keyEquivalent: "")
        keySoundItem.target = self
        keySoundItem.state = SettingsManager.shared.keySound ? .on : .off
        menu.addItem(keySoundItem)

        let caretFlagItem = NSMenuItem(title: L10n.menuCaretFlag, action: #selector(toggleCaretFlag), keyEquivalent: "")
        caretFlagItem.target = self
        caretFlagItem.state = SettingsManager.shared.caretFlag ? .on : .off
        menu.addItem(caretFlagItem)

        // Единый стиль меню-бара (Sequoia): монохромная плашка вместо цветного флага.
        let monoIconItem = NSMenuItem(title: L10n.menuMonoIcon, action: #selector(toggleMonoIcon), keyEquivalent: "")
        monoIconItem.target = self
        monoIconItem.state = SettingsManager.shared.monochromeIcon ? .on : .off
        menu.addItem(monoIconItem)

        // Режим удалённого стола отложен в 2.5 — тумблер скрыт за флагом (для тестирования).
        if SettingsManager.shared.showRemoteDesktopBeta {
            let remoteDesktopItem = NSMenuItem(title: L10n.menuRemoteDesktop, action: #selector(toggleRemoteDesktop), keyEquivalent: "")
            remoteDesktopItem.target = self
            remoteDesktopItem.state = SettingsManager.shared.remoteDesktopMode ? .on : .off
            menu.addItem(remoteDesktopItem)
        }

        menu.addItem(NSMenuItem.separator())

        let permItem = NSMenuItem(title: L10n.menuCheckPermissions, action: #selector(recheckPermissions), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)

        let settingsItem = NSMenuItem(title: L10n.menuSettings, action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let updateItem = NSMenuItem(title: L10n.menuCheckUpdates, action: #selector(checkUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())

        // Сайт: подпись — сам адрес, одинаково понятный на всех 16 языках, переводить нечего.
        let siteItem = NSMenuItem(title: "ruswitcher.app", action: #selector(openWebsite), keyEquivalent: "")
        siteItem.target = self
        siteItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        menu.addItem(siteItem)

        let donateItem = NSMenuItem(title: L10n.menuDonate, action: #selector(openDonate), keyEquivalent: "")
        donateItem.target = self
        menu.addItem(donateItem)

        let starItem = NSMenuItem(title: L10n.menuStarOnGithub, action: #selector(openGitHub), keyEquivalent: "")
        starItem.target = self
        menu.addItem(starItem)

        let shareItem = NSMenuItem(title: L10n.menuShare, action: nil, keyEquivalent: "")
        shareItem.submenu = buildShareSubmenu()
        menu.addItem(shareItem)

        let contactItem = NSMenuItem(title: L10n.menuContactDeveloper, action: #selector(openContactEmail), keyEquivalent: "")
        contactItem.target = self
        contactItem.image = NSImage(systemSymbolName: "envelope", accessibilityDescription: nil)
        menu.addItem(contactItem)

        if !SettingsManager.telegramChatURL.isEmpty {
            let tgItem = NSMenuItem(title: L10n.menuTelegramSupport, action: #selector(openTelegramSupport), keyEquivalent: "")
            tgItem.target = self
            tgItem.image = NSImage(systemSymbolName: "paperplane", accessibilityDescription: nil)
            menu.addItem(tgItem)
        }

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: L10n.menuQuit, action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem.menu = menu
        rslog("Menu (re)built with \(menu.items.count) items")
    }

    // MARK: - Layout list in menu

    /// Метка пунктов-раскладок, чтобы находить и обновлять их группу в меню.
    private static let layoutItemTag = 741
    private static let permissionsItemTag = 742

    /// Пункты списка раскладок: «флаг + локализованное имя», галочка на текущей.
    private func layoutMenuItems() -> [NSMenuItem] {
        let currentID = LayoutSwitcher.currentLayoutID()
        return LayoutSwitcher.installedLayouts().map { source in
            let id = LayoutSwitcher.sourceID(source)
            let badge = Self.regionalFlag(forLayoutID: id) ?? LayoutSwitcher.languageCode(source).map(Self.flagBadge(forLanguage:))
            let title = [badge, LayoutSwitcher.sourceName(source)].compactMap { $0 }.joined(separator: " ")
            let item = NSMenuItem(title: title, action: #selector(selectLayout(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = (id == currentID) ? .on : .off
            item.tag = Self.layoutItemTag
            return item
        }
    }

    /// Пересобирает группу раскладок при каждом открытии меню: состав и галочка должны
    /// отражать систему на момент клика (раскладки добавляют/удаляют в настройках ОС,
    /// а текущую меняют и мимо нас — системным хоткеем).
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        menu.item(withTag: Self.permissionsItemTag)?.isHidden = Self.permissionsGranted
        let insertAt = menu.items.firstIndex { $0.tag == Self.layoutItemTag } ?? 3
        for old in menu.items where old.tag == Self.layoutItemTag { menu.removeItem(old) }
        for (offset, item) in layoutMenuItems().enumerated() {
            menu.insertItem(item, at: insertAt + offset)
        }
    }

    @objc private func selectLayout(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              id != LayoutSwitcher.currentLayoutID() else { return }
        // Явная смена раскладки делает набранный буфер неактуальным — как при per-app restore.
        keyboardMonitor.markConverted()
        textConverter.clearState()
        switchByUser(to: id)
    }

    func updateStatusIcon() {
        observeLayout()   // зовётся и по уведомлению системы, и 2-секундным опросом
        let flag = flagForCurrentLayout()
        // Каретку дёргаем ТОЛЬКО при реальной смене раскладки: updateStatusIcon зовётся ещё и
        // 2-секундным опросом-страховкой, иначе флаг у каретки выскакивал бы каждые 2с.
        // Сравниваем по флагу-идентичности, а не по title — в монохромном режиме title пуст.
        let changed = lastFlagShown != flag
        lastFlagShown = flag
        if SettingsManager.shared.monochromeIcon {
            statusItem.button?.title = ""
            statusItem.button?.image = badgeImage(for: currentBadgeLabel())
        } else {
            statusItem.button?.image = nil
            statusItem.button?.attributedTitle = Self.flagTitle(flag, size: SettingsManager.shared.flagSize)
        }
        if changed { caretIndicator?.layoutChanged() }
    }

    /// Флаг-эмодзи для строки меню. Эмодзи сидит выше центра строки, и тем выше, чем крупнее
    /// шрифт; поправки измерены по пикселям кнопки статус-айтема (флаги ru/ua/us одинаково):
    /// системный размер −1 pt, 16 pt −2, 18 pt −2,5, 20 pt −3,5. Текстом, а не картинкой:
    /// цветной эмодзи и Retina остаются за системой.
    static func flagTitle(_ flag: String, size: Int) -> NSAttributedString {
        let offsets: [Int: CGFloat] = [0: -1, 16: -2, 18: -2.5, 20: -3.5]
        let font = size > 0 ? NSFont.systemFont(ofSize: CGFloat(size)) : NSFont.menuBarFont(ofSize: 0)
        return NSAttributedString(string: flag, attributes: [.font: font, .baselineOffset: offsets[size] ?? 0])
    }

    /// Подпись монохромной плашки — родная аббревиатура языка, как у системного индикатора.
    private func currentBadgeLabel() -> String {
        if let lang = LayoutSwitcher.currentLanguageCode()?.lowercased(), !lang.isEmpty {
            // 'iw' — устаревший код иврита: нормализуем, как и flagBadge.
            let code = LayoutDetector.isHebrew(lang) ? "he" : String(lang.prefix(2))
            let labels: [String: String] = [
                "ru": "РУ", "en": "EN", "uk": "УК", "be": "БЕ",
                "de": "DE", "fr": "FR", "es": "ES", "it": "IT",
                "pt": "PT", "pl": "PL", "ja": "あ", "zh": "拼", "ko": "한",
                "he": "עב",   // иврит (3.0)
                "el": "ΕΛ", "bg": "БГ", "hy": "ՀԱ", "ka": "ქა",
            ]
            return labels[code] ?? code.uppercased()
        }
        // Язык раскладки недоступен — мягкий фолбэк по ID (как у flagForCurrentLayout).
        let id = LayoutSwitcher.currentLayoutID().lowercased()
        return (id.contains("russian") || id.hasSuffix(".ru")) ? "РУ" : "EN"
    }

    /// Монохромная плашка в стиле системного индикатора раскладки Sequoia: скруглённый
    /// прямоугольник с «выбитыми» буквами. Template-image — система сама красит её под
    /// светлый/тёмный меню-бар и пользовательский тинт.
    private func badgeImage(for label: String) -> NSImage {
        if let cached = badgeCache[label] { return cached }
        let font = NSFont.systemFont(ofSize: 10, weight: .bold)
        let textSize = label.size(withAttributes: [.font: font])
        let size = NSSize(width: max(ceil(textSize.width) + 8, 20), height: 15)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 3.5, yRadius: 3.5).fill()
            // Буквы «выбиваются» из плашки (прозрачные), как у системного индикатора.
            NSGraphicsContext.current?.cgContext.setBlendMode(.destinationOut)
            label.draw(at: NSPoint(x: (rect.width - textSize.width) / 2,
                                   y: (rect.height - textSize.height) / 2),
                       withAttributes: [.font: font, .foregroundColor: NSColor.white])
            return true
        }
        image.isTemplate = true
        badgeCache[label] = image
        return image
    }

    /// Флаг текущей раскладки по коду языка (BCP-47), а не по подстроке в ID — иначе
    /// "Belarusian" ложно матчил "ru", а любая не-RU/EN пара показывалась как 🇺🇸.
    func flagForCurrentLayout() -> String {
        if let regional = Self.regionalFlag(forLayoutID: LayoutSwitcher.currentLayoutID()) { return regional }
        guard let lang = LayoutSwitcher.currentLanguageCode()?.lowercased(), !lang.isEmpty else {
            // Язык раскладки недоступен — мягкий фолбэк по ID.
            let id = LayoutSwitcher.currentLayoutID().lowercased()
            return (id.contains("russian") || id.hasSuffix(".ru")) ? "🇷🇺" : "🇺🇸"
        }
        return Self.flagBadge(forLanguage: lang)
    }

    /// Флаг страны для региональных раскладок Apple. Язык у них общий (британская, австралийская
    /// и US все отдают «en», бразильская — «pt»), поэтому по языку британская показывалась
    /// флагом США. Страну берём из названия раскладки и только там, где она однозначна.
    private static func regionalFlag(forLayoutID id: String) -> String? {
        let prefix = "com.apple.keylayout."
        guard id.hasPrefix(prefix) else { return nil }
        let name = id.dropFirst(prefix.count)
        let regions: [(String, String)] = [
            ("British", "🇬🇧"), ("Australian", "🇦🇺"), ("Irish", "🇮🇪"), ("NewZealand", "🇳🇿"),
            ("Canadian", "🇨🇦"), ("Brazilian", "🇧🇷"), ("Austrian", "🇦🇹"), ("Swiss", "🇨🇭"), ("Belgian", "🇧🇪"),
        ]
        return regions.first { name.hasPrefix($0.0) }?.1
    }

    /// Единый бейдж раскладки для иконки меню-бара и списка раскладок в меню:
    /// «🇷🇺» для известных языков, иначе код («EL»).
    private static func flagBadge(forLanguage lang: String) -> String {
        // Иврит может прийти устаревшим кодом 'iw' — движок его понимает (isHebrew),
        // индикация должна тоже, иначе в баре будет «IW» вместо 🇮🇱.
        let code = LayoutDetector.isHebrew(lang) ? "he" : String(lang.lowercased().prefix(2))
        let flags: [String: String] = [
            "ru": "🇷🇺", "en": "🇺🇸", "uk": "🇺🇦", "be": "🇧🇾",
            "de": "🇩🇪", "fr": "🇫🇷", "es": "🇪🇸", "it": "🇮🇹",
            "pt": "🇵🇹", "pl": "🇵🇱", "ja": "🇯🇵", "zh": "🇨🇳", "ko": "🇰🇷",
            "he": "🇮🇱",   // иврит (3.0). Арабский в 3.1 — глифом ع (флага нет), см. дизайн 3.0.
        ]
        return flags[code] ?? code.uppercased()
    }

    /// issue #10: создаёт/освобождает индикатор каретки по флагу настроек. Создаётся лениво,
    /// только когда фича включена И мониторинг запущен (нужны разрешения).
    private func syncCaretIndicator() {
        keyboardMonitor.caretFlagEnabled = SettingsManager.shared.caretFlag   // гейт диспатча onUserInput
        if SettingsManager.shared.caretFlag, monitoringActive {
            if caretIndicator == nil {
                let ci = CaretIndicator()
                ci.flagProvider = { [weak self] in self?.flagForCurrentLayout() ?? "" }
                caretIndicator = ci
            }
        } else {
            caretIndicator?.teardown()
            caretIndicator = nil
        }
    }

    // MARK: - Actions

    @objc private func toggleAutoSwitch(_ sender: NSMenuItem) {
        SettingsManager.shared.autoSwitchEnabled.toggle()
        let enabled = SettingsManager.shared.autoSwitchEnabled
        sender.state = enabled ? .on : .off
        settingsController.updateAutoSwitchState(enabled)
    }

    @objc private func toggleAutoConvert(_ sender: NSMenuItem) {
        SettingsManager.shared.autoConvert.toggle()
        sender.state = SettingsManager.shared.autoConvert ? .on : .off
        settingsController.updateAutoConvertState(SettingsManager.shared.autoConvert)   // #4
        if SettingsManager.shared.autoConvert { offerFrequencyPacksIfNeeded() }
    }

    @objc private func toggleKeySound(_ sender: NSMenuItem) {
        SettingsManager.shared.keySound.toggle()
        sender.state = SettingsManager.shared.keySound ? .on : .off
    }

    @objc private func toggleCaretFlag(_ sender: NSMenuItem) {
        SettingsManager.shared.caretFlag.toggle()
        sender.state = SettingsManager.shared.caretFlag ? .on : .off
        settingsController.updateCaretFlagState(SettingsManager.shared.caretFlag)
        syncCaretIndicator()   // создать/снести индикатор и обновить гейт onUserInput
    }

    @objc private func toggleMonoIcon(_ sender: NSMenuItem) {
        SettingsManager.shared.monochromeIcon.toggle()
        settingsController.refreshFlagSizeState()
        sender.state = SettingsManager.shared.monochromeIcon ? .on : .off
        updateStatusIcon()   // перерисовать в новом стиле сразу
    }

    @objc private func toggleRemoteDesktop(_ sender: NSMenuItem) {
        SettingsManager.shared.remoteDesktopMode.toggle()
        sender.state = SettingsManager.shared.remoteDesktopMode ? .on : .off
        settingsController.updateRemoteDesktopState(SettingsManager.shared.remoteDesktopMode)   // #5
        reconfigureTap()  // уровень event tap зависит от режима
    }

    /// Пересоздаёт event tap и, если создание не удалось (например, session-tap отклонён),
    /// ретраит — иначе тумблер «вкл», а tap'а нет, и приложение молча не реагирует на триггер.
    private func reconfigureTap() {
        guard !keyboardMonitor.reconfigure() else { return }
        rslog("reconfigure failed (tap denied) — retry in 3s")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.keyboardMonitor.reconfigure() == false { rslog("reconfigure retry failed") }
        }
    }

    @objc private func recheckPermissions() {
        runPermissionWizard(interactive: true)
    }

    @objc private func openSettings() {
        settingsController.showWindow()
    }

    @objc private func checkUpdates() {
        UpdateChecker.checkNow()
    }

    @objc private func openDonate() {
        if let url = URL(string: SettingsManager.shared.donateURL) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openGitHub() {
        if let url = URL(string: SettingsManager.githubURL) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openWebsite() {
        if let url = SettingsManager.websiteLink(medium: "menu") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Окно «Что нового» — один раз после обновления, на языке приложения.
    /// НЕ показываем на свежей установке (там визард первого запуска): отличаем по
    /// launchAtLoginAsked — он выставляется на первом запуске, значит приложение уже
    /// работало ⇒ пустой lastWhatsNewVersion при hasRunBefore = обновление со старой версии.
    private func showWhatsNewIfNeeded(hasRunBefore: Bool) {
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        guard !current.isEmpty else { return }
        // Бета-версии (с буквой, напр. «3.2.0a») имеют ОТДЕЛЬНУЮ витрину
        // (showBetaWhatsNewIfNeeded) с текстом из бета-фида; локализованный whatsnew.body
        // под беты не обновляется (иначе тестер увидел бы устаревший текст).
        guard current.last?.isLetter != true else { return }
        let settings = SettingsManager.shared
        // Показываем только на РЕАЛЬНОМ повышении версии: current строго новее сохранённой
        // (numeric-сравнение, не строковое) — иначе даунгрейд 3.2→3.1 снова показал бы окно.
        guard current.compare(settings.lastWhatsNewVersion, options: .numeric) == .orderedDescending else { return }
        // Текст окна описывает минорную версию (3.5). Патч внутри неё (3.5.0 → 3.5.1) — это
        // исправления, окно не показываем и версию не фиксируем; с 3.4 на 3.5.1 — показываем.
        func minor(_ v: String) -> String { v.split(separator: ".").prefix(2).joined(separator: ".") }
        guard minor(current).compare(minor(settings.lastWhatsNewVersion), options: .numeric) == .orderedDescending
            || !hasRunBefore else { return }
        guard hasRunBefore else {                          // свежая установка: не показываем,
            settings.lastWhatsNewVersion = current         // но фиксируем версию (и на 2-м запуске молчим)
            return
        }
        // После обновления macOS мог сбросить права — идёт визард, мониторинг ещё не поднят.
        // Не наваливаем промо поверх запроса прав: откладываем до следующего запуска,
        // версию НЕ фиксируем (покажем, когда права выданы и мониторинг активен).
        guard monitoringActive else { return }
        settings.lastWhatsNewVersion = current             // фиксируем только когда реально показываем

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "\(L10n.whatsNewTitle) \(current)"
        alert.informativeText = L10n.whatsNewBody
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: L10n.whatsNewMore)
        if alert.runModal() == .alertSecondButtonReturn,
           let url = URL(string: "\(SettingsManager.githubURL)/releases/latest") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Отдельная витрина для БЕТ: текст изменений берётся из notes бета-фида
    /// (version-beta.json), а не из локализованного whatsnew.body — так его можно менять под
    /// каждую бету без пересборки и ×16-локализации. Только для подписчиков беты, один раз на
    /// версию. Текст двуязычный (RU+EN) — аудитория беты небольшая и приглашённая.
    private func showBetaWhatsNewIfNeeded() {
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        guard current.last?.isLetter == true else { return }         // только беты
        guard SettingsManager.shared.betaChannelEnabled else { return }  // только подписчики беты
        guard SettingsManager.shared.lastBetaNotesShown != current else { return }
        guard monitoringActive else { return }                        // не поверх запроса прав
        Task { @MainActor in
            guard let notes = await UpdateChecker.fetchBetaNotes(), !notes.isEmpty else { return }
            // перепроверяем после await (мог показаться параллельно / версия изменилась)
            guard SettingsManager.shared.lastBetaNotesShown != current else { return }
            SettingsManager.shared.lastBetaNotesShown = current
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "\(L10n.whatsNewTitle) \(current) \(L10n.updateBeta)"
            alert.informativeText = notes
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: L10n.whatsNewMore)
            if alert.runModal() == .alertSecondButtonReturn,
               let url = URL(string: "\(SettingsManager.githubURL)/releases") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// Подменю «Поделиться» — прямые share-intent ссылки на площадки, актуальные для
    /// аудитории (Telegram/VK — главные для RU), + копирование. Нативный NSSharingServicePicker
    /// на macOS для этого слаб (нет соцсетей/мессенджеров), поэтому свои web-intent'ы.
    private func buildShareSubmenu() -> NSMenu {
        // Делимся сайтом (там кнопка скачивания и описание), с меткой площадки для Метрики.
        func link(_ medium: String) -> String {
            SettingsManager.websiteLink(source: "share", medium: medium)?.absoluteString ?? SettingsManager.websiteURL
        }
        let text = L10n.shareMessage
        let menu = NSMenu()

        let copyItem = NSMenuItem(title: L10n.menuShareCopy, action: #selector(copyShareLink), keyEquivalent: "")
        copyItem.target = self
        copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        menu.addItem(copyItem)
        menu.addItem(NSMenuItem.separator())

        // (заголовок, icon-slug, base, параметры). icon: ключ ShareIcons или "sf:<symbol>".
        let targets: [(String, String, String, [(String, String)])] = [
            ("Telegram", "telegram", "https://t.me/share/url",                 [("url", link("telegram")), ("text", text)]),
            ("VK",       "vk",       "https://vk.com/share.php",                [("url", link("vk")), ("title", text)]),
            ("X",        "x",        "https://twitter.com/intent/tweet",        [("text", text), ("url", link("x"))]),
            ("WhatsApp", "whatsapp", "https://wa.me/",                          [("text", "\(text) \(link("whatsapp"))")]),
            ("Facebook", "facebook", "https://www.facebook.com/sharer/sharer.php", [("u", link("facebook"))]),
            ("Reddit",   "reddit",   "https://www.reddit.com/submit",           [("url", link("reddit")), ("title", text)]),
            (L10n.menuShareEmail, "sf:envelope", "mailto:",                     [("subject", "RuSwitcher"), ("body", "\(text) \(link("email"))")]),
        ]
        for (title, icon, base, params) in targets {
            guard let shareURL = Self.buildQueryURL(base, params) else { continue }
            let item = NSMenuItem(title: title, action: #selector(openShareLink(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = shareURL
            if icon.hasPrefix("sf:") {
                item.image = NSImage(systemSymbolName: String(icon.dropFirst(3)), accessibilityDescription: nil)
            } else {
                item.image = ShareIcons.image(icon)
            }
            menu.addItem(item)
        }
        return menu
    }

    /// Собирает URL с корректно закодированными query-параметрами (в т.ч. mailto).
    private static func buildQueryURL(_ base: String, _ params: [(String, String)]) -> String? {
        var comps = URLComponents(string: base)
        comps?.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
        // URLComponents кодирует пробел как %20 (не '+'), а литеральный '+' в значении
        // оставляет как есть — но многие сервисы трактуют '+' как пробел. Поэтому
        // однозначно кодируем именно '+' → %2B (пробелы уже %20, их не трогаем).
        return comps?.url?.absoluteString.replacingOccurrences(of: "+", with: "%2B")
    }

    /// «Связаться с разработчиком»: открывает почту с предзаполненными темой и телом
    /// (версия + macOS + активные раскладки — для полезного баг-репорта). Пока адрес не задан
    /// (SettingsManager.contactEmail пуст) — фолбэк на GitHub Issues, чтобы кнопка не была мёртвой.
    @objc private func openContactEmail() {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        guard !SettingsManager.contactEmail.isEmpty else {
            if let url = URL(string: "\(SettingsManager.githubURL)/issues") { NSWorkspace.shared.open(url) }
            return
        }
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let layouts = LayoutSwitcher.ringLanguages().joined(separator: "/")
        let subject = "RuSwitcher \(ver) — \(L10n.contactSubject)"
        let body = "\n\n\n———\nRuSwitcher \(ver)\nmacOS \(os)\nLayouts: \(layouts)"
        if let s = Self.buildQueryURL("mailto:\(SettingsManager.contactEmail)",
                                      [("subject", subject), ("body", body)]),
           let url = URL(string: s) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openTelegramSupport() {
        if let url = URL(string: SettingsManager.telegramChatURL) { NSWorkspace.shared.open(url) }
    }

    @objc private func openShareLink(_ sender: NSMenuItem) {
        if let s = sender.representedObject as? String, let url = URL(string: s) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func copyShareLink() {
        let pb = NSPasteboard.general
        pb.clearContents()
        let link = SettingsManager.websiteLink(source: "share", medium: "copy")?.absoluteString ?? SettingsManager.websiteURL
        pb.setString("\(L10n.shareMessage) \(link)", forType: .string)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Не теряем буфер обмена в 2-секундном окне отложенного восстановления
        // (актуально и при само-обновлении, которое завершает процесс).
        textConverter.flushPendingClipboardRestore()
    }

    @objc private func quit() {
        textConverter.flushPendingClipboardRestore()
        perAppLayoutManager.stop()
        keyboardMonitor.stop()
        NSApplication.shared.terminate(nil)
    }
}
